import Foundation
import ExternalAccessory
import Observation

/// 通过 iOS External Accessory（iAP2）连接 Sony 耳机，使用 MDR v2 协议读取状态并切换降噪模式。
///
/// 说明：
/// - iOS 不允许第三方 App 直接使用蓝牙 RFCOMM/SPP，Sound Connect 在 iOS 上走的是
///   `jp.co.sony.songpal.mdr.link2`（v2）/ `jp.co.sony.songpal.mdr.link`（v1）iAP2 协议，
///   这里使用同一路径。
/// - 同一时间只能有一个 App 持有配件会话，使用前需要先退出 Sony Sound Connect。
/// - 仅当耳机已在系统蓝牙中与 iPhone 连接时，`connectedAccessories` 才会列出它。
@MainActor
@Observable
final class SonyHeadphoneController {
    static let shared = SonyHeadphoneController()

    static let protocolV2 = "jp.co.sony.songpal.mdr.link2"
    static let protocolV1 = "jp.co.sony.songpal.mdr.link"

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
    private(set) var modelName = ""
    private(set) var firmwareVersion = ""
    private(set) var protocolVersion = ""
    private(set) var battery: MDRBatteryState?
    private(set) var noise: MDRNoiseState?
    private(set) var log: [String] = []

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

    init() {
        let center = NotificationCenter.default
        for name in [Notification.Name.EAAccessoryDidConnect, Notification.Name.EAAccessoryDidDisconnect] {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.refreshAccessories() }
            }
            observers.append(token)
        }
        EAAccessoryManager.shared().registerForLocalNotifications()
        refreshAccessories()
    }

    // MARK: - 配件发现

    func refreshAccessories() {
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

    // MARK: - 连接

    func connect(_ info: AccessoryInfo) {
        disconnect()
        guard info.supportsMDR else {
            state = .failed("该设备未声明 Sony 控制协议（需要 \(Self.protocolV2)）")
            appendLog("设备 \(info.name) 不支持 MDR 协议：\(info.protocols)")
            return
        }
        let protocolString = info.protocols.contains(Self.protocolV2) ? Self.protocolV2 : Self.protocolV1
        guard let newSession = EASession(accessory: info.accessory, forProtocol: protocolString) else {
            state = .failed("无法打开控制会话：请先退出 Sony Sound Connect 再重试")
            appendLog("EASession 创建失败，可能被 Sound Connect 占用")
            return
        }
        guard let input = newSession.inputStream, let output = newSession.outputStream else {
            state = .failed("无法获取控制通道")
            return
        }
        session = newSession
        connectedName = info.name
        modelName = info.modelNumber
        firmwareVersion = info.firmware
        protocolVersion = ""
        battery = nil
        noise = nil
        parser.reset()
        txBuffer.removeAll()
        openedStreams = 0
        handshakeSent = false
        nextSeq = 0
        state = .connecting
        appendLog("打开会话：\(info.name) · \(protocolString)")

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
    }

    func disconnect() {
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
        state = .disconnected
        connectedName = ""
        modelName = ""
        firmwareVersion = ""
        protocolVersion = ""
        battery = nil
        noise = nil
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
        guard state != .disconnected || session != nil else { return }
        appendLog(reason)
        disconnect()
        state = .failed(reason)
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
