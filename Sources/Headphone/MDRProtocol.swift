import Foundation

/// Sony MDR v2 协议（Sound Connect 使用的控制协议）的帧编解码与消息解析。
///
/// 帧格式：`0x3E | 转义( type:u8 | seq:u8 | len:u32be | payload | checksum:u8 ) | 0x3C`
/// - 转义：0x3C → 3D 2C，0x3D → 3D 2D，0x3E → 3D 2E（作用于标记之间全部字节，含校验和）
/// - 校验和：type、seq、len 四字节、payload 逐字节相加取低 8 位
/// - ACK：type=0x01，payload 为空，seq = 1 - 收到的 seq
enum MDRFrameCodec {
    static let startMarker: UInt8 = 0x3E
    static let endMarker: UInt8 = 0x3C
    static let escapePrefix: UInt8 = 0x3D

    enum DataType: UInt8 {
        case ack = 0x01
        case dataMDR = 0x0C
        case dataMDRNo2 = 0x0E
    }

    static func checksum(_ bytes: [UInt8]) -> UInt8 {
        bytes.reduce(0, &+)
    }

    static func escape(_ bytes: [UInt8]) -> [UInt8] {
        var result: [UInt8] = []
        result.reserveCapacity(bytes.count * 2)
        for byte in bytes {
            switch byte {
            case endMarker:
                result.append(escapePrefix); result.append(0x2C)
            case escapePrefix:
                result.append(escapePrefix); result.append(0x2D)
            case startMarker:
                result.append(escapePrefix); result.append(0x2E)
            default:
                result.append(byte)
            }
        }
        return result
    }

    static func unescape(_ bytes: [UInt8]) -> [UInt8]? {
        var result: [UInt8] = []
        result.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            guard byte == escapePrefix else {
                result.append(byte)
                continue
            }
            guard index < bytes.count else { return nil }
            let next = bytes[index]
            index += 1
            switch next {
            case 0x2C: result.append(endMarker)
            case 0x2D: result.append(escapePrefix)
            case 0x2E: result.append(startMarker)
            default: return nil
            }
        }
        return result
    }

    static func encode(type: UInt8, seq: UInt8, payload: [UInt8]) -> Data {
        var raw: [UInt8] = [type, seq]
        let length = UInt32(payload.count)
        raw.append(UInt8((length >> 24) & 0xFF))
        raw.append(UInt8((length >> 16) & 0xFF))
        raw.append(UInt8((length >> 8) & 0xFF))
        raw.append(UInt8(length & 0xFF))
        raw.append(contentsOf: payload)
        raw.append(checksum(raw))
        return Data([startMarker] + escape(raw) + [endMarker])
    }

    /// 解码一帧（含首尾标记）。
    static func decode(_ frame: [UInt8]) -> MDRFrame? {
        guard frame.count >= 9, frame.first == startMarker, frame.last == endMarker else { return nil }
        guard let raw = unescape(Array(frame[1..<(frame.count - 1)])), raw.count >= 7 else { return nil }
        let type = raw[0]
        let seq = raw[1]
        let length = Int(raw[2]) << 24 | Int(raw[3]) << 16 | Int(raw[4]) << 8 | Int(raw[5])
        let body = Array(raw[6..<(raw.count - 1)])
        guard body.count == length else { return nil }
        guard checksum(Array(raw[0..<(raw.count - 1)])) == raw[raw.count - 1] else { return nil }
        return MDRFrame(type: type, seq: seq, payload: body)
    }
}

struct MDRFrame: Equatable {
    let type: UInt8
    let seq: UInt8
    let payload: [UInt8]

    var isAck: Bool { type == MDRFrameCodec.DataType.ack.rawValue }
}

/// 流式解析器：从字节流中切出完整帧，容忍分片、粘包与杂散字节。
struct MDRFrameParser {
    private var buffer: [UInt8] = []

    mutating func reset() {
        buffer.removeAll(keepingCapacity: false)
    }

    mutating func append(_ data: Data) -> [MDRFrame] {
        buffer.append(contentsOf: data)
        var frames: [MDRFrame] = []
        while true {
            guard let start = buffer.firstIndex(of: MDRFrameCodec.startMarker) else {
                buffer.removeAll(keepingCapacity: true)
                break
            }
            if start > 0 { buffer.removeFirst(start) }
            guard let end = buffer.dropFirst().firstIndex(of: MDRFrameCodec.endMarker) else { break }
            let candidate = Array(buffer[0...end])
            buffer.removeFirst(end + 1)
            if let frame = MDRFrameCodec.decode(candidate) {
                frames.append(frame)
            }
        }
        if buffer.count > 8192 { buffer.removeAll(keepingCapacity: true) }
        return frames
    }
}

// MARK: - 命令与状态

enum MDRNoiseMode: String, CaseIterable, Identifiable {
    case noiseCancelling
    case ambient
    case off

    var id: String { rawValue }

    var title: String {
        switch self {
        case .noiseCancelling: return "降噪"
        case .ambient: return "通透"
        case .off: return "关闭"
        }
    }
}

struct MDRNoiseState: Equatable {
    var isOn: Bool
    var mode: MDRNoiseMode
    var ambientLevel: Int
    var voiceFocus: Bool
}

struct MDRBatteryState: Equatable {
    enum Charging: UInt8 {
        case notCharging = 0
        case charging = 1
        case unknown = 2
        case charged = 3

        var symbolName: String {
            switch self {
            case .charging: return "bolt.batteryblock.fill"
            case .charged: return "battery.100.bolt"
            default: return "battery.100"
            }
        }
    }

    var singleLevel: Int?
    var leftLevel: Int?
    var rightLevel: Int?
    var caseLevel: Int?
    var singleCharging: Charging = .notCharging
    var leftCharging: Charging = .notCharging
    var rightCharging: Charging = .notCharging
}

enum MDRMessage {
    // 连接初始化
    static let getProtocolInfo: [UInt8] = [0x00, 0x00]
    static let getCapabilityInfo: [UInt8] = [0x02, 0x00]
    static func getDeviceInfo(_ type: UInt8) -> [UInt8] { [0x04, type] }

    // 电量
    static let getBattery: [UInt8] = [0x22, 0x00]
    static let getLeftRightBattery: [UInt8] = [0x22, 0x01]
    static let getCradleBattery: [UInt8] = [0x22, 0x02]

    // 降噪 / 通透（InquiredType 0x17）
    static let getNoiseControl: [UInt8] = [0x66, 0x17]

    static func setNoiseControl(mode: MDRNoiseMode, ambientLevel: Int, voiceFocus: Bool) -> [UInt8] {
        let level = UInt8(max(0, min(20, ambientLevel)))
        switch mode {
        case .noiseCancelling:
            return [0x68, 0x17, 0x01, 0x01, 0x00, 0x00, 0x00]
        case .ambient:
            return [0x68, 0x17, 0x01, 0x01, 0x01, voiceFocus ? 0x01 : 0x00, level]
        case .off:
            return [0x68, 0x17, 0x01, 0x00, 0x00, 0x00, 0x00]
        }
    }

    static func parseProtocolInfo(_ payload: [UInt8]) -> String? {
        guard payload.count >= 8, payload[0] == 0x01 else { return nil }
        let version = Int(payload[2]) << 24 | Int(payload[3]) << 16 | Int(payload[4]) << 8 | Int(payload[5])
        return String(format: "0x%08X", version)
    }

    static func parseDeviceInfo(_ payload: [UInt8]) -> (type: UInt8, text: String)? {
        guard payload.count >= 3, payload[0] == 0x05 else { return nil }
        let type = payload[1]
        switch type {
        case 0x01, 0x02:
            let length = Int(payload[2])
            guard payload.count >= 3 + length else { return nil }
            let bytes = Array(payload[3..<(3 + length)])
            return (type, String(bytes: bytes, encoding: .utf8) ?? "")
        case 0x03:
            guard payload.count >= 4 else { return nil }
            return (type, String(format: "系列 0x%02X · 颜色 0x%02X", payload[2], payload[3]))
        default:
            return nil
        }
    }

    static func parseBattery(_ payload: [UInt8]) -> MDRBatteryState? {
        guard payload.count >= 4, payload[0] == 0x23 else { return nil }
        var state = MDRBatteryState()
        switch payload[1] {
        case 0x00:
            state.singleLevel = Int(payload[2])
            state.singleCharging = MDRBatteryState.Charging(rawValue: payload[3]) ?? .unknown
        case 0x01, 0x09:
            guard payload.count >= 6 else { return nil }
            state.leftLevel = Int(payload[2])
            state.leftCharging = MDRBatteryState.Charging(rawValue: payload[3]) ?? .unknown
            state.rightLevel = Int(payload[4])
            state.rightCharging = MDRBatteryState.Charging(rawValue: payload[5]) ?? .unknown
        case 0x02, 0x0A:
            state.caseLevel = Int(payload[2])
        default:
            return nil
        }
        return state
    }

    static func parseNoiseControl(_ payload: [UInt8]) -> MDRNoiseState? {
        guard payload.count >= 7, payload[0] == 0x67 || payload[0] == 0x69,
              payload[1] == 0x17 || payload[1] == 0x18 else { return nil }
        let isOn = payload[3] == 0x01
        let mode: MDRNoiseMode
        if !isOn {
            mode = .off
        } else {
            mode = payload[4] == 0x00 ? .noiseCancelling : .ambient
        }
        return MDRNoiseState(isOn: isOn,
                             mode: mode,
                             ambientLevel: Int(payload[6]),
                             voiceFocus: payload[5] == 0x01)
    }
}
