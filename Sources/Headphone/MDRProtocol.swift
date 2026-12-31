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
        guard seq <= 1 else { return nil }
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
            // 丢失结束标记后，从最近的未转义起始标记恢复，避免吞掉下一帧。
            let startIndex = buffer[..<end].lastIndex(of: MDRFrameCodec.startMarker) ?? 0
            let candidate = Array(buffer[startIndex...end])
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

/// 均衡器预设（EQEBB，PRESET_EQ）。
struct MDREqPreset: Identifiable, Equatable, Hashable {
    let id: UInt8
    let name: String

    var displayName: String { Self.localizedName(id: id, fallback: name) }

    static func localizedName(id: UInt8, fallback: String) -> String {
        switch id {
        case 0x00: return "关闭"
        case 0x01: return "摇滚"
        case 0x02: return "流行"
        case 0x03: return "爵士"
        case 0x04: return "舞曲"
        case 0x05: return "EDM"
        case 0x06: return "嘻哈"
        case 0x07: return "原声"
        case 0x10: return "明亮"
        case 0x11: return "激昂"
        case 0x12: return "柔和"
        case 0x13: return "放松"
        case 0x14: return "人声"
        case 0x15: return "高音增强"
        case 0x16: return "低音增强"
        case 0x17: return "语音"
        case 0x20: return "游戏"
        case 0x30: return "重低音"
        case 0x31: return "清晰"
        case 0xA0: return "自定义"
        case 0xA1...0xA5: return "我的预设 \(id - 0xA0)"
        default:
            return fallback.isEmpty ? String(format: "预设 0x%02X", id) : fallback
        }
    }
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

    var leftOnline: Bool?
    var rightOnline: Bool?
    var singleLevel: Int?
    var leftLevel: Int?
    var rightLevel: Int?
    var caseLevel: Int?
    var caseCharging: Charging = .unknown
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

    // 均衡器（EQEBB，InquiredType 0x00 = PRESET_EQ）
    static let getEqCapability: [UInt8] = [0x50, 0x00, 0x01] // 最后一个字节为预设名称语言
    static let getEqStatus: [UInt8] = [0x52, 0x00]
    static let getEqParam: [UInt8] = [0x56, 0x00]

    /// 选择预设：presetId + 空的 bandSteps 列表（由耳机使用该预设自带的曲线）。
    static func setEqPreset(_ presetId: UInt8) -> [UInt8] {
        [0x58, 0x00, presetId, 0x00]
    }

    /// 解析 EQEBB_RET_CAPABILITY（0x51）：[type, band, step, presetCount, (presetId, nameLen, name)...]。
    /// type 0x03（PRESET_EQ_AND_ULT_MODE）在 band/step 后多一个 ult 步进字节。
    static func parseEqCapability(_ payload: [UInt8]) -> (band: Int, step: Int, presets: [MDREqPreset])? {
        guard payload.count >= 5, payload[0] == 0x51 else { return nil }
        let type = payload[1]
        let index: Int
        switch type {
        case 0x00, 0x02, 0x04:
            index = 4
        case 0x03:
            index = 5
        default:
            return nil
        }
        guard index < payload.count else { return nil }
        let band = Int(payload[2])
        let step = Int(payload[3])
        let count = Int(payload[index])
        var cursor = index + 1
        var presets: [MDREqPreset] = []
        var seen = Set<UInt8>()
        for _ in 0..<count {
            guard cursor < payload.count else { return nil }
            let presetID = payload[cursor]
            cursor += 1
            guard cursor < payload.count else { return nil }
            let length = Int(payload[cursor])
            cursor += 1
            guard cursor + length <= payload.count else { return nil }
            let name = String(bytes: Array(payload[cursor..<(cursor + length)]), encoding: .utf8) ?? ""
            cursor += length
            if seen.insert(presetID).inserted {
                presets.append(MDREqPreset(id: presetID, name: name))
            }
        }
        return (band, step, presets)
    }

    /// 解析 EQEBB_RET_STATUS（0x53）/ EQEBB_NTFY_STATUS（0x55）：第 3 字节 0 = 可用，1 = 禁用。
    static func parseEqStatus(_ payload: [UInt8]) -> Bool? {
        guard payload.count >= 3, payload[0] == 0x53 || payload[0] == 0x55,
              [0x00, 0x02, 0x03, 0x04].contains(payload[1]), payload[2] <= 1 else { return nil }
        return payload[2] == 0x00
    }

    /// 解析 EQEBB_RET_PARAM（0x57）/ EQEBB_NTFY_PARAM（0x59）：[presetId, bandCount, bandSteps...]。
    static func parseEqParam(_ payload: [UInt8]) -> (presetId: UInt8, bandSteps: [UInt8])? {
        guard payload.count >= 4, payload[0] == 0x57 || payload[0] == 0x59,
              [0x00, 0x02, 0x03, 0x04].contains(payload[1]) else { return nil }
        let presetID = payload[2]
        let index = payload[1] == 0x03 ? 4 : 3
        guard payload.count > index else { return nil }
        let count = Int(payload[index])
        guard payload.count >= index + 1 + count else { return nil }
        return (presetID, Array(payload.dropFirst(index + 1).prefix(count)))
    }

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

    static let getEarbudConnection: [UInt8] = [0x12, 0x01]

    static func parseEarbudConnection(_ payload: [UInt8]) -> (left: Bool, right: Bool)? {
        guard payload.count == 4, payload[0] == 0x13 || payload[0] == 0x15,
              payload[1] == 1, payload[2] <= 1, payload[3] <= 1 else { return nil }
        return (payload[2] == 1, payload[3] == 1)
    }

    static func parseBattery(_ payload: [UInt8]) -> MDRBatteryState? {
        guard payload.count >= 4, payload[0] == 0x23 || payload[0] == 0x25 else { return nil }
        var state = MDRBatteryState()
        switch payload[1] {
        case 0x00, 0x08:
            guard payload[2] <= 100 else { return nil }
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
            state.caseCharging = MDRBatteryState.Charging(rawValue: payload[3]) ?? .unknown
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
