import Foundation
import ExternalAccessory
import Observation
import UIKit

/// 自动重连策略（纯值类型，便于单元测试）。
struct AutoReconnectPolicy: Sendable, Equatable {
    /// 最多尝试次数；用尽后停止并提示。
    var maxAttempts: Int = 20
    /// 首次重试间隔（秒）。
    var baseDelay: TimeInterval = 1.0
    /// 单次重试间隔上限（秒）。
    var maxDelay: TimeInterval = 8.0

    /// 第 `attempt` 次（从 1 开始）重试前等待的时间：1s、2s…8s、8s…
    func delay(forAttempt attempt: Int) -> TimeInterval {
        guard attempt > 0 else { return 0 }
        return min(baseDelay * Double(attempt), maxDelay)
    }
}

/// 自动重连时用来匹配耳机的最小字段集。
struct AccessoryCandidate: Equatable, Sendable {
    let name: String
    let modelNumber: String
    let supportsMDR: Bool
}

/// 通过 iOS External Accessory（iAP2）连接 Sony 耳机，使用 MDR v2 协议读取状态并切换降噪模式。
///
/// 说明：
/// - iOS 不允许第三方 App 直接使用蓝牙 RFCOMM/SPP，Sound Connect 在 iOS 上走的是
///   `jp.co.sony.songpal.mdr.link2`（v2）/ `jp.co.sony.songpal.mdr.link`（v1）iAP2 协议，
///   这里使用同一路径。
/// - 同一时间只能有一个 App 持有配件会话，使用前需要先退出 Sony Sound Connect。
/// - 仅当耳机已在系统蓝牙中与 iPhone 连接时，`connectedAccessories` 才会列出它。
/// - 进入后台依靠 `UIBackgroundModes = external-accessory` 保持会话；若系统仍回收了会话或
///   耳机重连，控制器会自动重连（可在首页关闭「自动连接」）。
@MainActor
@Observable
final class SonyHeadphoneController {
    static let shared = SonyHeadphoneController()

    static let protocolV2 = "jp.co.sony.songpal.mdr.link2"
    static let protocolV1 = "jp.co.sony.songpal.mdr.link"

    private enum DefaultsKey {
        static let autoConnect = "soundarchive.headphone.autoConnect"
        static let preferredName = "soundarchive.headphone.preferredName"
        static let preferredModel = "soundarchive.headphone.preferredModel"
    }

    enum ConnectionState: Equatable {
        case disconnected
        case connecting
        case connected
        case failed(String)

        var title: String {
            switch self {
            case .disconnected: return "未连接"
            case .connecting: return "正在连接…"
            case .connected: return "已连接"
            case .failed(let message): return "连接失败：\(message)"
            }
        }

        var isConnected: Bool { self == .connected }
    }

    struct AccessoryInfo: Identifiable {
        let id: Int
        let name: String
        let modelNumber: String
        let firmware: String
        let protocols: [String]
        let supportsMDR: Bool
        let accessory: EAAccessory
    }

    private(set) var accessories: [AccessoryInfo] = []
    private(set) var state: ConnectionState = .disconnected
    private(set) var connectedName = ""
    /// External Accessory 提供的市场型号（如 WF-1000XM5），用于首页主标题。
    private(set) var connectedModelNumber = ""
    private(set) var modelName = ""
    private(set) var firmwareVersion = ""
    private(set) var protocolVersion = ""
    private(set) var battery: MDRBatteryState?
    private(set) var noise: MDRNoiseState?
    /// 均衡器：历史预设、当前预设与是否可用（耳机不支持时保持为空）。
    private(set) var eqPresets: [MDREqPreset] = []
    private(set) var eqPresetId: UInt8?
    private(set) var eqAvailable: Bool?
    /// 是否已收到任何均衡器回复，用于界面区分“读取中”和“不支持”。
    private(set) var eqResponded = false
    private(set) var log: [String] = []

    /// 是否在回到前台 / 耳机重新可用时自动连接。默认开启，保存在 UserDefaults。
    private(set) var autoConnect: Bool = true
    /// 当前是否正在自动重连。
    private(set) var isAutoReconnecting = false
    /// 当前自动重连第几次尝试（从 1 开始）。
    private(set) var reconnectAttempt = 0
    /// 最近一次断开 / 重连等待的原因，用于界面提示。
    private(set) var lastDisconnectReason = ""

    /// 上次成功连接过的耳机名称 / 型号，用于自动重连优先匹配。
    private(set) var preferredAccessoryName = ""
    private var preferredAccessoryModel = ""

    @ObservationIgnored private var session: EASession?
    @ObservationIgnored private var inputStream: InputStream?
    @ObservationIgnored private var outputStream: OutputStream?
    @ObservationIgnored private var bridge: StreamEventBridge?
    @ObservationIgnored private var parser = MDRFrameParser()
    @ObservationIgnored private var txBuffer = Data()
    @ObservationIgnored private var openedStreams = 0
    @ObservationIgnored private var handshakeSent = false
    @ObservationIgnored private var nextSeq: UInt8 = 0
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var manualDisconnect = false
    @ObservationIgnored private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var isAccessoryManagerRegistered = false

    init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: DefaultsKey.autoConnect) != nil {
            autoConnect = defaults.bool(forKey: DefaultsKey.autoConnect)
        }
        preferredAccessoryName = defaults.string(forKey: DefaultsKey.preferredName) ?? ""
        preferredAccessoryModel = defaults.string(forKey: DefaultsKey.preferredModel) ?? ""

        let center = NotificationCenter.default
        for name in [Notification.Name.EAAccessoryDidConnect, Notification.Name.EAAccessoryDidDisconnect] {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let didConnect = note.name == Notification.Name.EAAccessoryDidConnect
                Task { @MainActor in
                    guard let self else { return }
                    self.refreshAccessories()
                    if didConnect { self.handleAccessoryAvailable() }
                }
            }
            observers.append(token)
        }
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.willEnterForegroundNotification] {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let enteringBackground = note.name == UIApplication.didEnterBackgroundNotification
                Task { @MainActor in
                    if enteringBackground {
                        self?.handleBackground()
                    } else {
                        self?.handleForeground()
                    }
                }
            }
            observers.append(token)
        }
        // 配件的注册与首次枚举延迟到首页出现时（refreshAccessories / handleForeground），
        // 避免拖慢 App 冷启动首屏。
    }

    // MARK: - 展示

    /// 首页主标题：优先显示型号（如 WF-1000XM5），没有型号时回退到配件名称。
    var displayName: String {
        if !connectedName.isEmpty {
            return connectedModelNumber.isEmpty ? connectedName : connectedModelNumber
        }
        if let candidate = reconnectCandidate() {
            return candidate.modelNumber.isEmpty ? candidate.name : candidate.modelNumber
        }
        if !preferredAccessoryModel.isEmpty { return preferredAccessoryModel }
        return preferredAccessoryName.isEmpty ? "Sony 耳机" : preferredAccessoryName
    }

    // MARK: - 配件发现

    func refreshAccessories() {
        if !isAccessoryManagerRegistered {
            isAccessoryManagerRegistered = true
            EAAccessoryManager.shared().registerForLocalNotifications()
        }
        let connected = EAAccessoryManager.shared().connectedAccessories
        accessories = connected.map { accessory in
            let protocols = accessory.protocolStrings
            let name = accessory.name.isEmpty ? (accessory.modelNumber.isEmpty ? "Sony 耳机" : accessory.modelNumber) : accessory.name
            return AccessoryInfo(id: accessory.connectionID,
                                 name: name,
                                 modelNumber: accessory.modelNumber,
                                 firmware: accessory.firmwareRevision,
                                 protocols: protocols,
                                 supportsMDR: protocols.contains(Self.protocolV2) || protocols.contains(Self.protocolV1),
                                 accessory: accessory)
        }
        if let session, let current = session.accessory,
           !connected.contains(where: { $0.connectionID == current.connectionID }) {
            handleDisconnect(reason: "耳机已断开连接")
        }
    }

    /// 在候选配件中选出要自动连接的耳机：优先同名，其次同型号，最后任意支持 MDR 的配件。
    nonisolated static func selectAccessory(from candidates: [AccessoryCandidate],
                                            preferredName: String,
                                            preferredModel: String) -> Int? {
        if !preferredName.isEmpty,
           let index = candidates.firstIndex(where: { $0.supportsMDR && $0.name == preferredName }) {
            return index
        }
        if !preferredModel.isEmpty,
           let index = candidates.firstIndex(where: { $0.supportsMDR && $0.modelNumber == preferredModel }) {
            return index
        }
        return candidates.firstIndex(where: { $0.supportsMDR })
    }

    private func reconnectCandidate() -> AccessoryInfo? {
        let candidates = accessories.map { item in
            AccessoryCandidate(name: item.name, modelNumber: item.modelNumber, supportsMDR: item.supportsMDR)
        }
        guard let index = Self.selectAccessory(from: candidates,
                                               preferredName: preferredAccessoryName,
                                               preferredModel: preferredAccessoryModel),
              accessories.indices.contains(index) else { return nil }
        return accessories[index]
    }

    // MARK: - 连接

    /// 用户主动连接某个耳机。
    func connect(_ info: AccessoryInfo) {
        manualDisconnect = false
        cancelAutoReconnect()
        rememberPreferred(info)
        _ = openSession(info, automatic: false)
    }

    func disconnect() {
        manualDisconnect = true
        cancelAutoReconnect()
        endBackgroundTaskIfNeeded()
        tearDownSession()
        state = .disconnected
        lastDisconnectReason = ""
        appendLog("已断开控制会话")
    }

    func setAutoConnect(_ enabled: Bool) {
        guard autoConnect != enabled else { return }
        autoConnect = enabled
        UserDefaults.standard.set(enabled, forKey: DefaultsKey.autoConnect)
        if enabled {
            guard !state.isConnected, !manualDisconnect else { return }
            restartAutoReconnect(reason: "已开启自动连接")
        } else {
            cancelAutoReconnect()
            if !state.isConnected {
                if case .connecting = state { state = .disconnected }
            }
        }
    }

    private func rememberPreferred(_ info: AccessoryInfo) {
        preferredAccessoryName = info.name
        preferredAccessoryModel = info.modelNumber
        let defaults = UserDefaults.standard
        defaults.set(info.name, forKey: DefaultsKey.preferredName)
        defaults.set(info.modelNumber, forKey: DefaultsKey.preferredModel)
    }

    /// 打开控制会话。返回是否成功创建 EASession 并开始打开流。
    @discardableResult
    private func openSession(_ info: AccessoryInfo, automatic: Bool) -> Bool {
        tearDownSession()
        guard info.supportsMDR else {
            appendLog("设备 \(info.name) 不支持 MDR 协议：\(info.protocols)")
            if !automatic {
                state = .failed("该设备未声明 Sony 控制协议（需要 \(Self.protocolV2)）")
            }
            return false
        }
        let protocolString = info.protocols.contains(Self.protocolV2) ? Self.protocolV2 : Self.protocolV1
        guard let newSession = EASession(accessory: info.accessory, forProtocol: protocolString) else {
            appendLog("EASession 创建失败，可能被 Sound Connect 占用")
            if !automatic {
                state = .failed("无法打开控制会话：请先退出 Sony Sound Connect 再重试")
            }
            return false
        }
        guard let input = newSession.inputStream, let output = newSession.outputStream else {
            appendLog("无法获取控制通道")
            if !automatic { state = .failed("无法获取控制通道") }
            return false
        }
        session = newSession
        connectedName = info.name
        connectedModelNumber = info.modelNumber
        modelName = info.modelNumber
        firmwareVersion = info.firmware
        protocolVersion = ""
        battery = nil
        noise = nil
        eqPresets = []
        eqPresetId = nil
        eqAvailable = nil
        eqResponded = false
        parser.reset()
        txBuffer.removeAll()
        openedStreams = 0
        handshakeSent = false
        nextSeq = 0
        state = .connecting
        appendLog("\(automatic ? "自动连接" : "打开会话")：\(info.name) · \(protocolString)")

        let bridge = StreamEventBridge { [weak self] streamID, event in
            self?.handleStreamEvent(streamID, event: event)
        }
        self.bridge = bridge
        inputStream = input
        outputStream = output
        input.delegate = bridge
        output.delegate = bridge
        input.schedule(in: RunLoop.main, forMode: .default)
        output.schedule(in: RunLoop.main, forMode: .default)
        input.open()
        output.open()
        return true
    }

    private func tearDownSession() {
        if let input = inputStream {
            input.delegate = nil
            input.close()
            input.remove(from: RunLoop.main, forMode: .default)
        }
        if let output = outputStream {
            output.delegate = nil
            output.close()
            output.remove(from: RunLoop.main, forMode: .default)
        }
        inputStream = nil
        outputStream = nil
        bridge = nil
        session = nil
        parser.reset()
        txBuffer.removeAll()
        openedStreams = 0
        handshakeSent = false
        connectedName = ""
        connectedModelNumber = ""
        modelName = ""
        firmwareVersion = ""
        protocolVersion = ""
        battery = nil
        noise = nil
        eqPresets = []
        eqPresetId = nil
        eqAvailable = nil
        eqResponded = false
    }

    // MARK: - 前后台与自动重连

    /// 回到前台：释放后台保活任务，刷新配件列表；未连接时自动重连，已连接时刷新状态。
    func handleForeground() {
        endBackgroundTaskIfNeeded()
        refreshAccessories()
        guard autoConnect, !manualDisconnect else { return }
        if state.isConnected {
            refreshStatus()
        } else {
            restartAutoReconnect(reason: "回到前台")
        }
    }

    /// 进入后台：申请一段后台执行时间；长时保持依赖 Info.plist 的 external-accessory 后台模式。
    func handleBackground() {
        refreshAccessories()
        guard state.isConnected || session != nil || isAutoReconnecting else { return }
        if backgroundTask == .invalid {
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "SonyHeadphoneSession") { [weak self] in
                Task { @MainActor in
                    self?.appendLog("后台保活时间已到")
                    self?.endBackgroundTaskIfNeeded()
                }
            }
        }
        appendLog("进入后台：保持耳机控制会话")
    }

    /// 已连接后重新查询电量与降噪状态。
    func refreshStatus() {
        guard state.isConnected else { return }
        send(MDRMessage.getBattery)
        send(MDRMessage.getLeftRightBattery)
        send(MDRMessage.getCradleBattery)
        send(MDRMessage.getNoiseControl)
        send(MDRMessage.getEqCapability)
        send(MDRMessage.getEqStatus)
        send(MDRMessage.getEqParam)
        appendLog("回到前台，刷新耳机状态")
    }

    private func handleAccessoryAvailable() {
        guard autoConnect, !manualDisconnect, !state.isConnected else { return }
        restartAutoReconnect(reason: "耳机已连接")
    }

    private func restartAutoReconnect(reason: String) {
        guard autoConnect, !manualDisconnect, reconnectCandidate() != nil else { return }
        cancelAutoReconnect()
        scheduleAutoReconnect(reason: reason, force: true)
    }

    private func scheduleAutoReconnect(reason: String, force: Bool = false) {
        guard autoConnect, !manualDisconnect else { return }
        if isAutoReconnecting, reconnectTask != nil, !force { return }
        if isAutoReconnecting, reconnectTask != nil, force { cancelAutoReconnect() }
        guard reconnectTask == nil else { return }
        isAutoReconnecting = true
        reconnectAttempt = 0
        lastDisconnectReason = reason
        state = .connecting
        let policy = AutoReconnectPolicy()
        reconnectTask = Task { [weak self] in
            guard let self else { return }
            var lastReason = reason
            while !Task.isCancelled {
                guard self.autoConnect, !self.manualDisconnect else { break }
                if self.state.isConnected { break }
                let attempt = self.reconnectAttempt + 1
                if attempt > policy.maxAttempts {
                    self.isAutoReconnecting = false
                    self.reconnectTask = nil
                    self.lastDisconnectReason = lastReason
                    self.state = .failed("自动重连已停止：\(lastReason)")
                    self.appendLog("自动重连停止：已尝试 \(policy.maxAttempts) 次")
                    return
                }
                self.reconnectAttempt = attempt
                self.state = .connecting
                self.appendLog("自动重连第 \(attempt) 次（等待 \(Int(policy.delay(forAttempt: attempt))) 秒）")
                try? await Task.sleep(nanoseconds: UInt64(policy.delay(forAttempt: attempt) * 1_000_000_000))
                if Task.isCancelled { break }
                self.refreshAccessories()
                guard let info = self.reconnectCandidate() else {
                    // 耳机已不在系统已连接配件里，停止轮询，等 EAAccessoryDidConnect 通知再连。
                    self.isAutoReconnecting = false
                    self.reconnectTask = nil
                    self.reconnectAttempt = 0
                    self.lastDisconnectReason = "未发现已连接的耳机"
                    self.state = .disconnected
                    self.appendLog("自动重连暂停：耳机未连接")
                    return
                }
                let opened = self.openSession(info, automatic: true)
                if opened {
                    let deadline = Date().addingTimeInterval(5)
                    while Date() < deadline {
                        if self.state.isConnected { break }
                        if self.session == nil { break }
                        try? await Task.sleep(nanoseconds: 200_000_000)
                        if Task.isCancelled { break }
                    }
                    if self.state.isConnected {
                        self.isAutoReconnecting = false
                        self.reconnectAttempt = 0
                        self.reconnectTask = nil
                        self.lastDisconnectReason = ""
                        self.appendLog("自动重连成功")
                        return
                    }
                    if self.session != nil { self.tearDownSession() }
                    lastReason = "会话未完成握手"
                } else {
                    lastReason = "无法打开控制会话（可能被 Sound Connect 占用）"
                }
                self.lastDisconnectReason = lastReason
            }
        }
    }

    private func cancelAutoReconnect() {
        reconnectTask?.cancel()
        reconnectTask = nil
        isAutoReconnecting = false
        reconnectAttempt = 0
    }

    private func endBackgroundTaskIfNeeded() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    // MARK: - 控制

    func setNoiseMode(_ mode: MDRNoiseMode) {
        guard state.isConnected, let current = noise else { return }
        let level = mode == .ambient ? max(current.ambientLevel, 1) : 0
        send(MDRMessage.setNoiseControl(mode: mode, ambientLevel: level, voiceFocus: current.voiceFocus))
        appendLog("切换模式：\(mode.title)")
        noise = MDRNoiseState(isOn: mode != .off,
                              mode: mode,
                              ambientLevel: mode == .ambient ? level : current.ambientLevel,
                              voiceFocus: current.voiceFocus)
    }

    func setAmbientLevel(_ level: Int) {
        guard state.isConnected, let current = noise, current.mode == .ambient else { return }
        let clamped = max(0, min(20, level))
        send(MDRMessage.setNoiseControl(mode: .ambient, ambientLevel: clamped, voiceFocus: current.voiceFocus))
        appendLog("环境声等级：\(clamped)")
        noise = MDRNoiseState(isOn: true, mode: .ambient, ambientLevel: clamped, voiceFocus: current.voiceFocus)
    }

    /// 选择均衡器预设。耳机最终会通过 NTFY 回传预设，界面以回传值为准。
    func setEqPreset(_ presetId: UInt8) {
        guard state.isConnected else { return }
        eqPresetId = presetId
        appendLog("设置均衡器：\(MDREqPreset.localizedName(id: presetId, fallback: ""))")
        send(MDRMessage.setEqPreset(presetId))
        send(MDRMessage.getEqParam)
    }

    func setVoiceFocus(_ enabled: Bool) {
        guard state.isConnected, let current = noise, current.mode == .ambient else { return }
        send(MDRMessage.setNoiseControl(mode: .ambient, ambientLevel: max(current.ambientLevel, 1), voiceFocus: enabled))
        appendLog(enabled ? "开启关注语音" : "关闭关注语音")
        noise = MDRNoiseState(isOn: true, mode: .ambient, ambientLevel: current.ambientLevel, voiceFocus: enabled)
    }

    func clearLog() {
        log.removeAll()
    }

    // MARK: - 会话事件

    private func handleStreamEvent(_ streamID: ObjectIdentifier, event: Stream.Event) {
        let isInput = inputStream.map { ObjectIdentifier($0) } == streamID
        switch event {
        case .openCompleted:
            openedStreams |= (isInput ? 1 : 2)
            if openedStreams == 3, !handshakeSent {
                handshakeSent = true
                state = .connected
                isAutoReconnecting = false
                reconnectAttempt = 0
                lastDisconnectReason = ""
                appendLog("会话已打开，发送握手")
                send(MDRMessage.getProtocolInfo)
            }
        case .hasBytesAvailable:
            readAvailable()
        case .hasSpaceAvailable:
            flush()
        case .errorOccurred:
            let failingStream = isInput ? inputStream : outputStream
            handleDisconnect(reason: "连接错误：\(failingStream?.streamError?.localizedDescription ?? "未知错误")")
        case .endEncountered:
            handleDisconnect(reason: "耳机已关闭连接")
        default:
            break
        }
    }

    private func handleDisconnect(reason: String) {
        guard session != nil || inputStream != nil || outputStream != nil else { return }
        appendLog(reason)
        lastDisconnectReason = reason
        let wasManual = manualDisconnect
        tearDownSession()
        if wasManual {
            state = .disconnected
        } else if reconnectCandidate() != nil {
            state = .failed(reason)
            // 自动重连进行中时，让当前重试循环继续处理，不重置尝试次数。
            if !isAutoReconnecting {
                scheduleAutoReconnect(reason: reason)
            }
        } else {
            // 耳机已断开（例如关机或离开蓝牙范围）：等它重新连接时由系统通知触发自动连接。
            state = .disconnected
            appendLog("耳机已不可用，等待重新连接")
        }
    }

    private func readAvailable() {
        guard let input = inputStream else { return }
        var buffer = [UInt8](repeating: 0, count: 1024)
        while input.hasBytesAvailable {
            let count = input.read(&buffer, maxLength: buffer.count)
            if count > 0 {
                let frames = parser.append(Data(buffer[0..<count]))
                for frame in frames { handle(frame) }
            } else if count < 0 {
                handleDisconnect(reason: "读取失败：\(input.streamError?.localizedDescription ?? "未知错误")")
                return
            } else {
                break
            }
        }
    }

    private func handle(_ frame: MDRFrame) {
        guard !frame.isAck else { return }
        let isData = frame.type == MDRFrameCodec.DataType.dataMDR.rawValue
            || frame.type == MDRFrameCodec.DataType.dataMDRNo2.rawValue
        if isData {
            // 对收到的每个数据帧回 ACK，序列号取反。
            enqueue(MDRFrameCodec.encode(type: MDRFrameCodec.DataType.ack.rawValue,
                                         seq: 1 - frame.seq, payload: []))
        }
        guard let command = frame.payload.first else { return }
        switch command {
        case 0x01:
            if let version = MDRMessage.parseProtocolInfo(frame.payload) {
                protocolVersion = version
                appendLog("协议版本 \(version)")
            }
            send(MDRMessage.getCapabilityInfo)
            send(MDRMessage.getDeviceInfo(0x01))
            send(MDRMessage.getDeviceInfo(0x02))
            send(MDRMessage.getDeviceInfo(0x03))
            send(MDRMessage.getBattery)
            send(MDRMessage.getLeftRightBattery)
            send(MDRMessage.getCradleBattery)
            send(MDRMessage.getNoiseControl)
            send(MDRMessage.getEqCapability)
            send(MDRMessage.getEqStatus)
            send(MDRMessage.getEqParam)
        case 0x05:
            if let info = MDRMessage.parseDeviceInfo(frame.payload) {
                switch info.type {
                case 0x01: modelName = info.text
                case 0x02: firmwareVersion = info.text
                default: break
                }
            }
        case 0x23:
            if let parsed = MDRMessage.parseBattery(frame.payload) {
                var merged = battery ?? MDRBatteryState()
                if let value = parsed.singleLevel {
                    merged.singleLevel = value
                    merged.singleCharging = parsed.singleCharging
                }
                if let value = parsed.leftLevel {
                    merged.leftLevel = value
                    merged.leftCharging = parsed.leftCharging
                }
                if let value = parsed.rightLevel {
                    merged.rightLevel = value
                    merged.rightCharging = parsed.rightCharging
                }
                if let value = parsed.caseLevel {
                    merged.caseLevel = value
                }
                battery = merged
            }
        case 0x67, 0x69:
            if let parsed = MDRMessage.parseNoiseControl(frame.payload) {
                noise = parsed
                appendLog("降噪状态：\(parsed.mode.title) · 环境声 \(parsed.ambientLevel)")
            }
        case 0x51:
            if let capability = MDRMessage.parseEqCapability(frame.payload) {
                eqResponded = true
                eqPresets = capability.presets
                appendLog("均衡器：\(capability.presets.count) 个预设 · \(capability.band) 段")
            }
        case 0x53, 0x55:
            if let available = MDRMessage.parseEqStatus(frame.payload) {
                eqResponded = true
                eqAvailable = available
            }
        case 0x57, 0x59:
            if let param = MDRMessage.parseEqParam(frame.payload) {
                eqResponded = true
                eqPresetId = param.presetId
                appendLog("均衡器预设：\(MDREqPreset.localizedName(id: param.presetId, fallback: ""))")
            }
        default:
            break
        }
    }

    // MARK: - 发送

    private func send(_ payload: [UInt8]) {
        let frame = MDRFrameCodec.encode(type: MDRFrameCodec.DataType.dataMDR.rawValue,
                                         seq: nextSeq, payload: payload)
        nextSeq = 1 - nextSeq
        enqueue(frame)
    }

    private func enqueue(_ data: Data) {
        txBuffer.append(data)
        flush()
    }

    private func flush() {
        guard let output = outputStream, output.hasSpaceAvailable else { return }
        while !txBuffer.isEmpty {
            let written = txBuffer.withUnsafeBytes { raw -> Int in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return output.write(base, maxLength: min(txBuffer.count, 2048))
            }
            if written > 0 {
                txBuffer.removeFirst(written)
            } else {
                break
            }
        }
    }

    private func appendLog(_ line: String) {
        log.append(line)
        if log.count > 80 { log.removeFirst(log.count - 80) }
    }
}

/// 把 StreamDelegate 回调转发到主 Actor。流被调度在主 RunLoop，回调发生在主线程。
/// 只传递 Sendable 的流标识与事件值，避免把非 Sendable 的 Stream 跨隔离域传递。
private final class StreamEventBridge: NSObject, StreamDelegate, @unchecked Sendable {
    private let onEvent: @MainActor (ObjectIdentifier, Stream.Event) -> Void

    init(onEvent: @escaping @MainActor (ObjectIdentifier, Stream.Event) -> Void) {
        self.onEvent = onEvent
    }

    func stream(_ stream: Stream, handle eventCode: Stream.Event) {
        let id = ObjectIdentifier(stream)
        let raw = eventCode.rawValue
        MainActor.assumeIsolated {
            onEvent(id, Stream.Event(rawValue: raw))
        }
    }
}
