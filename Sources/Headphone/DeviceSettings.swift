import Foundation

/// MDR v2 table 1. Keep device-confirmed values separate from commands awaiting readback.
struct DeviceSettings {
    enum Option: Hashable {
        case chat, dsee, multipoint, pause, gestures, quality, touch
    }
    var values = [Option: UInt8]()
    var touch = [UInt8]()
    var choices = [[UInt8]]()
    var slot: UInt8?
    var functions = Set<UInt8>()
    var dseeAvailable: Bool?
    var pending: Option?
    var expected = [UInt8]()
    var failed = false

    var queries: [[UInt8]] {
        var result = [[UInt8]]()
        if functions.contains(0xfc) { result.append([0xf6, 12]) }
        if functions.contains(0xe2) { result += [[0xe2, 1], [0xe6, 1]] }
        if functions.contains(0xf1) { result.append([0xf6, 1]) }
        if functions.contains(0xff) { result.append([0xf6, 15]) }
        if functions.contains(0xf3) { result += [[0xf0, 3], [0xf6, 3]] }
        if functions.contains(0xe1) { result.append([0xe6, 0]) }
        for code in UInt8(0xd1)...UInt8(0xd4) where functions.contains(code) {
            result.append([0xd0, code, 1])
        }
        return result
    }

    func enabled(_ option: Option) -> Bool {
        values[option] == (option == .dsee ? 1 : 0)
    }

    mutating func request(_ option: Option, value: UInt8, side: Int? = nil) -> [[UInt8]] {
        guard pending == nil else { return [] }
        var target = [value]
        var command: [UInt8]
        var read: [UInt8]
        if option != .touch {
            guard value <= 1, let old = values[option], old != value else { return [] }
        }
        switch option {
        case .chat: command = [0xf8,12,value,1]; read = [0xf6,12]
        case .dsee:
            guard dseeAvailable != false else { return [] }
            command = [0xe8,1,value]; read = [0xe6,1]
        case .gestures: command = [0xf8,15,value]; read = [0xf6,15]
        case .pause: command = [0xf8,1,value]; read = [0xf6,1]
        case .quality: command = [0xe8,0,value]; read = [0xe6,0]
        case .multipoint:
            guard let slot, functions.contains(0x90) else { return [] }
            command = [0xd8,slot,0,value]; read = [0xd6,slot]
        case .touch:
            guard let side, touch.count == 2, choices.count == 2, touch.indices.contains(side),
                  choices[side].contains(value), touch[side] != value else { return [] }
            target = touch
            target[side] = value
            command = [0xf8,3,2] + target
            read = [0xf6,3]
        }
        pending = option
        expected = target
        failed = false
        return option == .multipoint ? [[0x94,0,0], command, read] : [command, read]
    }

    mutating func receive(_ p: [UInt8]) -> [[UInt8]] {
        guard p.count >= 3 else { return [] }
        if p[0] == 0xd1, functions.contains(p[1]), (0xd1...0xd4).contains(p[1]),
           p.count >= 23, p[2] == 0, p[3] == 1, p[4] == 18,
           p[5..<23].elementsEqual("MULTIPOINT_SETTING".utf8) {
            slot = p[1]
            return [[0xd6, p[1]]]
        }
        if p[0] == 0x99, pending == .multipoint, p.count == 4, p[1] == 0,
           [6,7,0x70].contains(p[2]), p[3] == 1 { return [[0x98,0,p[2],1]] }
        if p[0] == 0xf1, p[1] == 3, functions.contains(0xf3) {
            choices = Self.touchChoices(p)
            return []
        }
        var key: Option
        var value = p[2]
        switch (p[0], p[1]) {
        case (0xe3,1), (0xe5,1): dseeAvailable = value == 0; return []
        case (0xe7,1), (0xe9,1):
            guard functions.contains(0xe2) else { return [] }
            key = .dsee
        case (0xe7,0), (0xe9,0):
            guard functions.contains(0xe1) else { return [] }
            key = .quality
        case (0xd7,_), (0xd9,_):
            guard p[1] == slot, p.count == 4, p[2] == 0 else { return [] }
            key = .multipoint
            value = p[3]
        case (0xf7,_), (0xf9,_):
            switch p[1] {
            case 1 where functions.contains(0xf1): key = .pause
            case 12 where functions.contains(0xfc): key = .chat
            case 15 where functions.contains(0xff): key = .gestures
            case 3 where functions.contains(0xf3):
                guard p.count == 5, p[2] == 2 else { return [] }
                touch = Array(p.suffix(2))
                key = .touch
            default: return []
            }
        default: return []
        }
        if key != .touch {
            guard value <= 1 else { return [] }
            values[key] = value
        }
        if pending == key, expected == (key == .touch ? touch : [value]) {
            pending = nil
            expected = []
        }
        return []
    }

    static func touchChoices(_ p: [UInt8]) -> [[UInt8]] {
        guard p.starts(with: [0xf1,3,2]) else { return [] }
        var i = 3
        var result = [[UInt8]]()
        for side in 0...1 {
            guard i + 4 <= p.count, p[i] == UInt8(side), p[i+1] == 0 else { return [] }
            let count = Int(p[i+3])
            i += 4
            var ids = [UInt8]()
            for _ in 0..<count {
                guard i + 3 <= p.count else { return [] }
                ids.append(p[i])
                let custom = Int(p[i+2])
                i += 3 + 2 * Int(p[i+1])
                for _ in 0..<custom {
                    guard i + 3 <= p.count else { return [] }
                    i += 3 + Int(p[i+2])
                }
            }
            result.append(ids)
        }
        return i == p.count ? result : []
    }
}
