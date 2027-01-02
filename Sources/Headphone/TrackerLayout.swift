import Foundation

/// Android Head Tracker 的报告编号由 HID 描述符指定。只消费明确声明的标准输入，
/// 不根据长度猜测厂商私有消息。读入的身份特征中可能有设备地址，解析后只保留协议名。
struct TrackerLayout: Hashable, Sendable {
    let inputID: UInt8
    let identityID: UInt8
    let magicLength: Int
    let identifierLength: Int

    private struct Globals {
        var page = 0
        var width = 0
        var count = 0
        var id = 0
        var min = 0
        var max = 0
    }

    private struct Item {
        let usage: Int
        let id: Int
        let width: Int
        let count: Int
        let min: Int
        let max: Int
        let flags: Int
        let input: Bool
        let collection: Int
    }

    /// 仅支持标准的旋转向量、角速度、重置计数布局。
    /// 对未知新布局保持只读，不能把其他 HID 输入当成头部动作。
    static func parse(_ data: Data) -> [Self] {
        guard !data.isEmpty, data.count <= 4096 else { return [] }
        let bytes = Array(data)
        var state = Globals()
        var saved = [Globals]()
        var items = [Item]()
        var depth = 0, group = 0, nextGroup = 0, usage = -1, i = 0
        while i < bytes.count {
            let tag = Int(bytes[i])
            i += 1
            let size = [0, 1, 2, 4][tag & 3]
            guard tag != 0xfe, i + size <= bytes.count else { return [] }
            var value = 0
            for j in 0..<size { value |= Int(bytes[i+j]) << (8*j) }
            i += size
            switch tag & 0xfc {
            case 0x04: state.page = value
            case 0x08:
                let page = size == 4 ? value >> 16 : state.page
                usage = page == 0x20 && usage == -1 ? value & 0xffff : -2
            case 0x14:
                let shift = size * 8
                guard shift > 0 else { return [] }
                state.min = value >= (1 << (shift-1)) ? value - (1 << shift) : value
            case 0x24: state.max = value
            case 0x74: state.width = value
            case 0x84:
                guard (1...255).contains(value) else { return [] }
                state.id = value
            case 0x94: state.count = value
            case 0xa4: saved.append(state)
            case 0xb4:
                guard let old = saved.popLast() else { return [] }
                state = old
            case 0xa0:
                if depth == 0, usage == 0xe1, value == 1 { nextGroup += 1; group = nextGroup }
                depth += 1
                usage = -1
            case 0xc0:
                guard depth > 0 else { return [] }
                depth -= 1
                if depth == 0 { group = 0 }
                usage = -1
            case 0x80, 0xb0:
                items.append(Item(usage: usage, id: state.id, width: state.width, count: state.count,
                                  min: state.min, max: state.max, flags: value,
                                  input: tag & 0xfc == 0x80, collection: group))
                usage = -1
            case 0x90: usage = -1
            default: break
            }
        }
        guard depth == 0, saved.isEmpty, nextGroup > 0, nextGroup <= 16 else { return [] }
        var result: [Self] = []
        for group in 1...nextGroup {
            let block = items.filter { $0.collection == group }
            let samples = block.filter(\.input)
            let descriptions = block.filter { !$0.input && $0.usage == 0x308 }
            guard descriptions.count == 1, let desc = descriptions.first,
                  desc.id != 0, desc.width == 8, [23,25].contains(desc.count),
                  samples.count == 3, let first = samples.first, first.id != 0,
                  samples.map(\.usage) == [0x544, 0x545, 0x546],
                  samples.map(\.width) == [16,16,8], samples.map(\.count) == [3,3,1],
                  samples.allSatisfy({ $0.id == first.id && $0.flags == 2 }),
                  samples.prefix(2).allSatisfy({ $0.min == -32767 && $0.max == 32767 }),
                  !items.contains(where: { $0.input && $0.id == first.id && $0.collection != group })
            else { continue }
            let features = items.filter { !$0.input && $0.id == desc.id }
            guard let firstFeature = features.first, firstFeature.collection == group,
                  firstFeature.usage == 0x308, features.count <= 2 else { continue }
            if features.count == 2 {
                let uid = features[1]
                guard uid.collection == group, uid.usage == 0x302, uid.width == 8, uid.count == 16 else { continue }
            }
            result.append(Self(inputID: UInt8(first.id), identityID: UInt8(desc.id),
                               magicLength: desc.count, identifierLength: features.count == 2 ? 16 : 0))
        }
        return result
    }

    /// GATT 的报告编号通常在 0x2908 中。也接受首字节恰为声明编号的完整报告。
    func marker(_ data: Data) -> Data? {
        let size = magicLength + identifierLength
        guard data.count == size || (data.count == size + 1 && data.first == identityID) else { return nil }
        let text = Data(data.suffix(size).prefix(magicLength))
        let prefix = Array("#AndroidHeadTracker#".utf8)
        let version = Array(text.dropFirst(prefix.count))
        guard text.starts(with: prefix), version.count >= 3,
              version[1] == 46, (48...57).contains(version[2]) else { return nil }
        if version.count == 3 && version[0] == 49 { return text }
        if version.count == 5 && version[0] == 50 && version[3] == 35 &&
            [49,51].contains(version[4]) { return text }
        return nil
    }

    func payload(_ data: Data) -> Data? {
        if data.count == 13 { return data }
        guard data.count == 14, data.first == inputID else { return nil }
        return Data(data.dropFirst())
    }
}

/// 已见于 WF-1000XM5 的 Sony 服务。扩展检查只发现特征和包含的服务，
/// 仅在存在 Report Map 和 Report 的情况下读取标准头追描述，不读私有特征值。
enum TrackerServices {
    static let sony = [
        "5B833E06-6BC7-4802-8E9A-723CECA4BD8F", "5B833E26-6BC7-4802-8E9A-723CECA4BD8F",
        "5B833E27-6BC7-4802-8E9A-723CECA4BD8F", "45C93E07-D90D-4B93-A9DB-91E5DD734E35",
        "76C13020-FE8F-416A-B4C3-EE59D3EF95DC", "F76ACB00-7CAB-495F-BB1A-E664598FD77F"
    ]
    static let hid = "1812"
    static func mayInspect(_ uuid: String, xm5: Bool) -> Bool {
        uuid == hid || (xm5 && sony.contains(uuid))
    }

    static func mayActivate(_ layout: TrackerLayout, primary: Bool, uuid: String, requested: Bool) -> Bool {
        requested && primary && uuid == hid && layout.inputID == 1 && layout.identityID == 2
    }
}

/// Android Head Tracker v1/v2，标准 16 位旋转向量、角速度与坐标系重置计数。
struct TrackerPacket {
    let pose: HeadPose
    let epoch: UInt8
    let velocity: SIMD3<Double>

    static func validMap(_ data: Data) -> Bool {
        !TrackerLayout.parse(data).isEmpty
    }

    // 部分固件的角速度三轴恒为零，仍可用相邻旋转向量求转速。
    var yawRate: Double? { velocity == .zero ? nil : -velocity.z * 180 / .pi }

    init?(_ data: Data) {
        guard data.count == 13 else { return nil }
        let bytes = Array(data)
        func axis(_ i: Int) -> Double {
            let value = UInt16(bytes[i]) | (UInt16(bytes[i+1]) << 8)
            return Double(Int16(bitPattern: value)) * Double.pi / 32767
        }
        let v = SIMD3<Double>(axis(0),axis(2),axis(4))
        let angle = sqrt(v.x*v.x + v.y*v.y + v.z*v.z)
        guard angle <= Double.pi + 0.001 else { return nil }
        // 旋转向量转单位四元数，再取鼻子、右耳和头顶在参考系中的轴向分量。
        let k = angle > 1e-10 ? sin(angle/2) / angle : 0.5
        let x = v.x*k, y = v.y*k, z = v.z*k, w = cos(angle/2)
        let forwardX = 2 * (x*y - w*z), forwardY = 1 - 2 * (x*x + z*z)
        let forwardZ = 2 * (y*z + w*x)
        let rightZ = 2 * (x*z - w*y), upZ = 1 - 2 * (x*x + y*y)
        pose = HeadPose(yaw: atan2(forwardX,forwardY) * 180 / .pi,
                        pitch: asin(min(1,max(-1,forwardZ))) * 180 / .pi,
                        roll: atan2(-rightZ,upZ) * 180 / .pi)
        velocity = SIMD3<Double>(axis(6),axis(8),axis(10)) * (32 / Double.pi)
        epoch = bytes[12]
    }
}
