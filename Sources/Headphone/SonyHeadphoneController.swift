import Foundation
import ExternalAccessory
import Observation
import UIKit
import AVFAudio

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
    private(set) var equalizer = HeadphoneEqualizer()
    private(set) var handshake = MDRHandshake()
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
    @ObservationIgnored private var connectionTimeout: Task<Void, Never>?
    @ObservationIgnored private var eqConfirmation: Task<Void, Never>?
    @ObservationIgnored private var transport = MDRTransport()
    @ObservationIgnored private var ackTimeout: Task<Void, Never>?
    @ObservationIgnored private var batteryPoll: Task<Void, Never>?
    @ObservationIgnored private var functions: Set<UInt8>?
    private(set) var colorCode: UInt8?
    private(set) var settings = DeviceSettings()
    @ObservationIgnored private var settingsRequested = false
    @ObservationIgnored private var settingTimer: Task<Void, Never>?
    private var colorKey: String {
        "soundarchive.lastColor." + SonyModel.name(connectedName.isEmpty ? preferredAccessoryModel : connectedModelNumber,
                                                    connectedName.isEmpty ? preferredAccessoryName : connectedName)
    }
    var artworkColor: UInt8? {
        colorCode ?? (UserDefaults.standard.object(forKey: colorKey) as? NSNumber)?.uint8Value
    }
    var hasArtwork: Bool {
        state.isConnected || ((!preferredAccessoryName.isEmpty || !preferredAccessoryModel.isEmpty)
            && displayName == SonyModel.name(preferredAccessoryModel, preferredAccessoryName))
    }

    func refreshSettings() {
        guard state.isConnected else { return }
        settingsRequested = true
        if functions == nil { send(MDRMessage.getSupportedFunctions) }
        for query in settings.queries { send(query) }
    }

    func changeSetting(_ option: DeviceSettings.Option, value: UInt8, side: Int? = nil) {
        guard state.isConnected else { return }
        let commands = settings.request(option, value: value, side: side)
        guard !commands.isEmpty else { return }
        for command in commands { send(command) }
        settingTimer?.cancel()
        settingTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            guard let self, self.settings.pending == option else { return }
            self.settings.pending = nil
            self.settings.failed = true
            self.refreshSettings()
        }
    }
    private(set) var sessionID = UUID()
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    private(set) var manualDisconnect = false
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
            return SonyModel.name(modelName, connectedModelNumber, connectedName)
        }
        if let candidate = reconnectCandidate() {
            return SonyModel.name(candidate.modelNumber, candidate.name)
        }
        return SonyModel.name(preferredAccessoryModel, preferredAccessoryName)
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
            scheduleAutoReconnect(reason: "已开启自动连接")
        } else if isAutoReconnecting {
            cancelAutoReconnect()
            tearDownSession()
            state = .disconnected
        }
    }

    private func rememberPreferred() {
        preferredAccessoryName = connectedName
        preferredAccessoryModel = connectedModelNumber
        let defaults = UserDefaults.standard
        defaults.set(connectedName, forKey: DefaultsKey.preferredName)
        defaults.set(connectedModelNumber, forKey: DefaultsKey.preferredModel)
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
        sessionID = UUID()
        connectedName = info.name
        connectedModelNumber = info.modelNumber
        modelName = info.modelNumber
        firmwareVersion = info.firmware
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
        input.schedule(in: RunLoop.main, forMode: .common)
        output.schedule(in: RunLoop.main, forMode: .common)
        connectionTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            guard let self, self.state == .connecting else { return }
            self.handleDisconnect(reason: self.handshake.awaitingReply
                                  ? "耳机未响应握手，请退出 Sound Connect 后重试"
                                  : "打开控制通道超时")
        }
        input.open()
        output.open()
        return true
    }

    private func tearDownSession() {
        gestureTimer?.cancel()
        gestures.disconnect()
        gestureRoute = nil
        connectionTimeout?.cancel()
        connectionTimeout = nil
        ackTimeout?.cancel()
        ackTimeout = nil
        batteryPoll?.cancel()
        batteryPoll = nil
        transport = MDRTransport()
        motionAudit = nil
        gattTimeout?.cancel()
        gatt = SonyGATTControl()
        gattRoute = nil
        motionCounts = nil
        functions = nil
        settingTimer?.cancel()
        settings = DeviceSettings()
        settingsRequested = false
        colorCode = nil
        eqConfirmation?.cancel()
        eqConfirmation = nil
        if let input = inputStream {
            input.delegate = nil
            input.close()
            input.remove(from: RunLoop.main, forMode: .common)
        }
        if let output = outputStream {
            output.delegate = nil
            output.close()
            output.remove(from: RunLoop.main, forMode: .common)
        }
        inputStream = nil
        outputStream = nil
        bridge = nil
        session = nil
        parser.reset()
        txBuffer.removeAll()
        handshake = MDRHandshake()
        connectedName = ""
        connectedModelNumber = ""
        modelName = ""
        firmwareVersion = ""
        protocolVersion = ""
        battery = nil
        noise = nil
        equalizer = HeadphoneEqualizer()
    }

    // MARK: - 前后台与自动重连

    /// 回到前台：释放后台保活任务，刷新配件列表；未连接时自动重连，已连接时刷新状态。
    func handleForeground() {
        endBackgroundTaskIfNeeded()
        refreshAccessories()
        if state.isConnected {
            refreshStatus()
        } else {
            scheduleAutoReconnect(reason: "回到前台")
        }
    }

    /// 进入后台：申请一段后台执行时间；长时保持依赖 Info.plist 的 external-accessory 后台模式。
    func handleBackground() {
        stopGestures()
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
        refreshBattery()
        send(MDRMessage.getNoiseControl)
        refreshEqualizer()
        appendLog("刷新耳机状态")
    }

    private func refreshBattery() {
        guard state.isConnected else { return }
        if functions?.contains(0x11) == true || (functions == nil && displayName == SonyModel.xm5) {
            send(MDRMessage.getEarbudConnection)
        }
        for query in MDRMessage.batteryQueries(functions: functions, model: displayName) { send(query) }
    }

    private func startBatteryUpdates() {
        batteryPoll?.cancel()
        batteryPoll = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                guard let self, self.state.isConnected else { return }
                if UIApplication.shared.applicationState == .active { self.refreshBattery() }
            }
        }
    }

    func refreshEqualizer() {
        guard state.isConnected, equalizer.pending == nil else { return }
        send(MDRMessage.getEqCapability)
        send(MDRMessage.getEqStatus)
        send(MDRMessage.getEqParam)
    }

    private func handleAccessoryAvailable() {
        scheduleAutoReconnect(reason: "耳机已连接")
    }

    // 每次只安排一次重试。通道失败或握手超时后由 handleDisconnect 安排下一次。
    private func scheduleAutoReconnect(reason: String) {
        guard autoConnect, !manualDisconnect, !state.isConnected, session == nil,
              reconnectTask == nil, reconnectCandidate() != nil else { return }
        let policy = AutoReconnectPolicy()
        lastDisconnectReason = reason
        guard reconnectAttempt < policy.maxAttempts else {
            cancelAutoReconnect()
            state = .failed("自动重连已停止：\(reason)")
            appendLog("自动重连停止：已尝试 \(policy.maxAttempts) 次")
            return
        }
        isAutoReconnecting = true
        reconnectAttempt += 1
        state = .connecting
        let delay = policy.delay(forAttempt: reconnectAttempt)
        appendLog("自动重连第 \(reconnectAttempt) 次（等待 \(Int(delay)) 秒）")
        reconnectTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self else { return }
            self.reconnectTask = nil
            self.refreshAccessories()
            guard let info = self.reconnectCandidate() else {
                self.cancelAutoReconnect()
                self.state = .disconnected
                self.appendLog("自动重连暂停：耳机未连接")
                return
            }
            if !self.openSession(info, automatic: true) {
                self.scheduleAutoReconnect(reason: "无法打开控制会话，请退出 Sound Connect 后重试")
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

    func setEqPreset(_ presetId: UInt8) {
        guard state.isConnected, equalizer.request(presetId) else { return }
        appendLog("请求切换均衡器：\(equalizer.name(for: presetId))")
        send(MDRMessage.setEqPreset(presetId))
    }

    func setEqCurve(_ curve: EqualizerCurve) {
        guard state.isConnected, equalizer.requestCurve(curve) else { return }
        appendLog("请求写入自定义均衡器")
        send(MDRMessage.setCustomEqualizer(curve))
    }

    private func awaitEqConfirmation(_ presetId: UInt8) {
        eqConfirmation?.cancel()
        // 优先等耳机推送，未收到再主动查询一次。超时不重发写入命令。
        eqConfirmation = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(750)) } catch { return }
            guard self?.equalizer.pending == presetId else { return }
            self?.send(MDRMessage.getEqParam)
            do { try await Task.sleep(for: .milliseconds(2250)) } catch { return }
            guard let self, self.equalizer.pending == presetId else { return }
            self.equalizer.expireRequest()
            self.appendLog("耳机未确认均衡器切换")
        }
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
        guard isInput || outputStream.map({ ObjectIdentifier($0) }) == streamID else { return }
        switch event {
        case .openCompleted:
            if handshake.opened(input: isInput) {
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
        tearDownSession()
        if manualDisconnect || reconnectCandidate() == nil {
            cancelAutoReconnect()
            state = .disconnected
        } else {
            state = .failed(reason)
            scheduleAutoReconnect(reason: reason)
        }
    }

    private func readAvailable() {
        guard let input = inputStream else { return }
        var buffer = [UInt8](repeating: 0, count: 1024)
        while inputStream === input, input.hasBytesAvailable {
            let count = input.read(&buffer, maxLength: buffer.count)
            if count > 0 {
                let frames = parser.append(Data(buffer[0..<count]))
                for frame in frames {
                    guard inputStream === input else { return }
                    handle(frame)
                }
            } else if count < 0 {
                handleDisconnect(reason: "读取失败：\(input.streamError?.localizedDescription ?? "未知错误")")
                return
            } else {
                break
            }
        }
    }

    @ObservationIgnored private var motionCounts: [String:Int]?
    @ObservationIgnored private var motionAudit: MDRMotionAudit?

    private(set) var gatt = SonyGATTControl()
    @ObservationIgnored private var gattTimeout: Task<Void, Never>?
    @ObservationIgnored private var gattRoute: String?

    private var matchingRoute: String? {
        guard state.isConnected, session != nil, displayName == SonyModel.xm5,
              let port = AVAudioSession.sharedInstance().currentRoute.outputs.first,
              [.bluetoothA2DP, .bluetoothLE].contains(port.portType), !port.uid.isEmpty,
              SonyModel.name(port.portName) == displayName || port.portName == connectedName else { return nil }
        return port.uid
    }

    private(set) var gestures = HeadGestureSession()
    @ObservationIgnored private var gestureTimer: Task<Void, Never>?
    @ObservationIgnored private var gestureRoute: String?
    private(set) var gestureNotice = ""
    var labBusy: Bool { gatt.busy || gestures.busy }

    func startGestures() {
        guard !labBusy, motionCounts == nil, let route = matchingRoute,
              functions?.contains(0xff) == true, transport.sending == nil else {
            gestureNotice = "请确认 WF-1000XM5 是当前输出，待控制通道空闲后重试。"
            return
        }
        gestureNotice = ""
        gestureRoute = route
        gestures.begin()
        gestureTimer?.cancel()
        gestureTimer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, self.gestures.busy else { return }
                if self.matchingRoute != route { self.stopGestures() }
                if self.gestures.tick() { self.send(HeadGestureSession.finish) }
            }
        }
        send(HeadGestureSession.start)
    }

    func stopGestures() {
        if gestures.requestEnd() { send(HeadGestureSession.finish) }
    }

    func readGATT(route: String) {
        guard matchingRoute == route, !labBusy, motionCounts == nil,
              functions?.contains(0xB2) == true else { return }
        gattRoute = route
        gatt.startReading()
        armGATTTimeout()
        send([0xB2, 0x10])
        send([0xB6, 0x10])
    }

    private func armGATTTimeout() {
        gattTimeout?.cancel()
        gattTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            self?.gatt.expire()
        }
    }

    private func verifyGATT(route: String) {
        gattTimeout?.cancel()
        gattTimeout = Task { [weak self] in
            // 从写入开始计时，查询约在 0.7、2、4 和 6 秒发出，不再次修改耳机。
            for delay in [700, 1300, 2000, 2000] {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                guard let self, self.gatt.pending != nil else { return }
                guard self.matchingRoute == route, self.gattRoute == route else {
                    self.gatt.expire()
                    return
                }
                self.send([0xB6, 0x10])
                self.send([0xB2, 0x10])
            }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            self?.gatt.expire()
        }
    }

    func changeGATT(to target: Bool, route: String) {
        guard matchingRoute == route, gattRoute == route, functions?.contains(0xB2) == true,
              !gestures.busy, motionCounts == nil, let packet = gatt.request(target) else { return }
        armGATTTimeout()
        send(packet)
    }

    func beginMotionAudit(output: String) {
        guard !labBusy else { return }
        gatt = SonyGATTControl()
        gattRoute = matchingRoute
        guard state.isConnected, session != nil, displayName == SonyModel.xm5,
              SonyModel.name(output) == displayName || output == connectedName else { return }
        motionCounts = [:]
        if let functions { startMotionQueries(functions) }
        else { send(MDRMessage.getSupportedFunctions) }
    }

    private func startMotionQueries(_ supported: Set<UInt8>) {
        guard motionCounts != nil, motionAudit == nil else { return }
        let audit = MDRMotionAudit(functions: supported)
        motionAudit = audit
        for query in audit.queries { send(query) }
    }

    func endMotionAudit() -> String {
        defer { motionCounts = nil; motionAudit = nil }
        guard let motionCounts else { return "MDR · 未连接匹配的 WF-1000XM5 控制通道" }
        let codes = (functions ?? []).sorted().map { String(format: "%02X", $0) }
        let stats = motionCounts.map { "\($0.key)×\($0.value)" }.sorted()
        return (motionAudit?.summary ?? "MDR 功能表未回复") +
            "\nMDR 能力 · " + (codes.isEmpty ? "未读取" : codes.joined(separator: " ")) +
            "\nMDR 控制帧（类型/命令/长度）· " + (stats.isEmpty ? "无" : stats.joined(separator: " "))
    }

    private func handle(_ frame: MDRFrame) {
        if motionCounts != nil, !frame.isAck, let id = frame.payload.first {
            let key = String(format: "%02X/%02X/", frame.type, id) + String(frame.payload.count)
            motionCounts?[key, default: 0] += 1
        }
        if frame.isAck {
            if frame.payload.isEmpty, transport.acknowledge(frame.seq) {
                ackTimeout?.cancel()
                sendNext()
            }
            return
        }
        guard frame.type == MDRFrameCodec.DataType.dataMDR.rawValue
                || frame.type == MDRFrameCodec.DataType.dataMDRNo2.rawValue else { return }
        enqueue(MDRFrameCodec.encode(type: MDRFrameCodec.DataType.ack.rawValue,
                                     seq: 1 - frame.seq, payload: []))
        // 第二张命令表与第一张存在同号命令，只确认收到，不混入第一张表的状态。
        guard session != nil, frame.type == MDRFrameCodec.DataType.dataMDR.rawValue,
              transport.receive(frame), let command = frame.payload.first else { return }
        if !state.isConnected {
            guard let version = handshake.accept(frame.payload) else { return }
            connectionTimeout?.cancel()
            connectionTimeout = nil
            protocolVersion = version
            state = .connected
            rememberPreferred()
            cancelAutoReconnect()
            lastDisconnectReason = ""
            appendLog("握手成功，协议版本 \(version)")
            send(MDRMessage.getCapabilityInfo)
            send(MDRMessage.getDeviceInfo(0x01))
            send(MDRMessage.getDeviceInfo(0x02))
            send(MDRMessage.getDeviceInfo(0x03))
            send(MDRMessage.getSupportedFunctions)
            send(MDRMessage.getNoiseControl)
            refreshEqualizer()
            startBatteryUpdates()
            // 不提供功能表的旧固件仍可按型号回退查询。
            if functions == nil { refreshBattery() }
            return
        }
        if gattRoute != nil, functions?.contains(0xB2) == true {
            gatt.receive(frame.payload)
            if !gatt.busy { gattTimeout?.cancel() }
        }
        if gestures.busy {
            if gestureRoute != matchingRoute { stopGestures() }
            gestures.receive(frame.payload)
        }
        motionAudit?.receive(frame.payload)
        for reply in settings.receive(frame.payload) { send(reply) }
        switch command {
        case 0x05:
            if let info = MDRMessage.parseDeviceInfo(frame.payload) {
                switch info.type {
                case 0x01:
                    modelName = info.text
                    equalizer.inferXM5IfNeeded(model: displayName)
                case 0x03:
                    colorCode = frame.payload[3]
                    UserDefaults.standard.set(Int(frame.payload[3]), forKey: colorKey)
                case 0x02: firmwareVersion = info.text
                default: break
                }
            }
        case 0x07:
            if let supported = MDRMessage.supportedFunctions(frame.payload) {
                functions = supported
                startMotionQueries(supported)
                settings.functions = supported
                refreshBattery()
                if settingsRequested { refreshSettings() }
            }
        case 0x13, 0x15:
            if let online = MDRMessage.parseEarbudConnection(frame.payload) {
                var merged = battery ?? MDRBatteryState()
                let changed = merged.leftOnline != online.left || merged.rightOnline != online.right
                merged.setConnection(left: online.left, right: online.right)
                battery = merged
                if changed && command == 0x15 { refreshBattery() }
            }
        case 0x23, 0x25:
            if let parsed = MDRMessage.parseBattery(frame.payload) {
                var merged = battery ?? MDRBatteryState()
                merged.apply(parsed)
                battery = merged
            }
        case 0x67, 0x69:
            if let parsed = MDRMessage.parseNoiseControl(frame.payload) {
                noise = parsed
                appendLog("降噪状态：\(parsed.mode.title) · 环境声 \(parsed.ambientLevel)")
            }
        case 0x51:
            if let capability = MDRMessage.parseEqCapability(frame.payload), frame.payload[1] == 0 {
                equalizer.configure(bands: capability.band, steps: capability.step, presets: capability.presets)
                appendLog("均衡器：\(capability.presets.count) 个预设 · \(capability.band) 段")
            }
        case 0x53, 0x55:
            if let available = MDRMessage.parseEqStatus(frame.payload), frame.payload[1] == 0 {
                equalizer.updateAvailability(available)
            }
        case 0x57, 0x59:
            if let param = MDRMessage.parseEqParam(frame.payload), frame.payload[1] == 0 {
                let nextCurve = equalizer.receive(param.presetId, steps: param.bandSteps)
                equalizer.inferXM5IfNeeded(model: displayName)
                if equalizer.pending == nil { eqConfirmation?.cancel() }
                if let nextCurve { setEqCurve(nextCurve) }
                appendLog("均衡器预设：\(equalizer.name(for: param.presetId))")
            }
        default:
            break
        }
    }

    // MARK: - 发送

    private func send(_ payload: [UInt8]) {
        guard session != nil else { return }
        transport.append(payload)
        sendNext()
    }

    private func sendNext() {
        while let packet = transport.begin() {
            if packet.payload.starts(with: [0xB8, 0x10]) {
                guard let gattRoute, matchingRoute == gattRoute, gatt.beginWrite(packet.payload) else {
                    transport.discardUnsent()
                    gatt.expire()
                    continue
                }
                verifyGATT(route: gattRoute)
            } else if packet.payload == [0xB6, 0x10] {
                gatt.beginReadback()
            }
            if packet.payload.first == 0x58 {
                guard let id = equalizer.pending, equalizer.matchesPending(packet.payload) else {
                    transport.discardUnsent()
                    continue
                }
                awaitEqConfirmation(id)
            }
            armAckTimeout()
            enqueue(packet.bytes)
            break
        }
    }

    private func armAckTimeout() {
        ackTimeout?.cancel()
        ackTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(750)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            switch self.transport.timeout() {
            case .advance: self.sendNext()
            case .retry(let bytes):
                self.armAckTimeout()
                self.enqueue(bytes)
            case .failed:
                self.handleDisconnect(reason: "耳机未确认控制指令")
            }
        }
    }

    private func enqueue(_ data: Data) {
        txBuffer.append(data)
        flush()
    }

    private func flush() {
        guard let output = outputStream, output.hasSpaceAvailable else { return }
        while !txBuffer.isEmpty && output.hasSpaceAvailable {
            let written = txBuffer.withUnsafeBytes { raw -> Int in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return output.write(base, maxLength: min(txBuffer.count, 2048))
            }
            if written > 0 {
                txBuffer.removeFirst(written)
            } else if written < 0 {
                handleDisconnect(reason: "写入失败：\(output.streamError?.localizedDescription ?? "未知错误")")
                return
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
