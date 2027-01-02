import Foundation

/// 只接受 Android 参考布局中确定的 Feature 1。GATT Report Reference 单独携带 ID。
enum TrackerControl {
    struct Field: Equatable {
        let usage: Int
        let bits: Int
        let count: Int
        init(_ usage: Int, _ bits: Int, _ count: Int) {
            self.usage = usage
            self.bits = bits
            self.count = count
        }
    }

    static func activation(map: Data, description: Data, original: Data) -> Data? {
        func matches(_ magic: String) -> Bool {
            let size = magic.utf8.count
            return (description.count == size || description.count == size + 16) &&
                description.starts(with: magic.utf8)
        }
        let v1 = matches("#AndroidHeadTracker#1.0")
        let v2 = matches("#AndroidHeadTracker#2.0#1") || matches("#AndroidHeadTracker#2.0#3")
        guard (v1 || v2), original.count == (v1 ? 1 : 2),
              let initial = original.first, initial & 3 == 0,
              !v2 || original.last == 0 else { return nil }
        let bytes = Array(map)
        var page = 0, id = 0, width = 0, count = 0, usage = 0, cursor = 0
        var selectors = [Int]()
        var stack = [Int](), fields = [Field](), inputs = [Field]()
        while cursor < bytes.count {
            let tag = Int(bytes[cursor])
            cursor += 1
            let n = [0,1,2,4][tag & 3]
            guard tag != 0xfe, cursor + n <= bytes.count else { return nil }
            var arg = 0
            for j in 0..<n { arg |= Int(bytes[cursor+j]) << (8*j) }
            cursor += n
            switch tag & 0xfc {
            case 0x04: page = arg
            case 0x08:
                usage = page == 0x20 ? arg : -1
                if id == 1 && [0x840,0x841,0x855,0x851,0xf800,0xf801].contains(usage) {
                    selectors.append(usage)
                }
            case 0x74: width = arg
            case 0x84: id = arg
            case 0x94: count = arg
            case 0xa4, 0xb4: return nil // 不解释 HID 全局 Push/Pop
            case 0xa0:
                stack.append(usage)
                usage = 0
            case 0xc0:
                guard stack.popLast() != nil else { return nil }
                usage = 0
            case 0xb0, 0x80:
                if id == 1 {
                    let owner = stack.last ?? -1
                    let key = [0x316,0x319,0xf410].contains(owner) ? owner : usage
                    let field = Field(key, width, count)
                    if tag & 0xfc == 0xb0 {
                        guard arg == (key == 0x30e ? 2 : 0) else { return nil }
                        fields.append(field)
                    }
                    else { inputs.append(field) }
                }
                usage = 0
            default: break
            }
        }
        var expected = [Field(0x316,1,1),Field(0x319,1,1),Field(0x30e,6,1)]
        if v2 {
            guard fields.last == Field(0xf410,1,1) else { return nil }
            // 已有 ACL 选择位不变；不切换到 ISO。
            expected.append(Field(0xf410,1,1))
        }
        let required: [Int] = [0x840,0x841,0x855,0x851] + (v2 ? [0xf800,0xf801] : [])
        guard selectors == required, stack.isEmpty, fields == expected,
              inputs == [Field(0x544,16,3), Field(0x545,16,3), Field(0x546,8,1)] else { return nil }
        // 请求描述符规定的最短间隔、全功率以及全部事件。
        return Data(v1 ? [UInt8(3)] : [UInt8(3),0])
    }
}
