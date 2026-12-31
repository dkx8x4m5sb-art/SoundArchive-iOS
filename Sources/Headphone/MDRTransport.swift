import Foundation

/// MDR 的 ACK 表示下一帧的序号。收、发两个方向各自维护序号，回复可能比 ACK 先到。
struct MDRTransport {
    struct Outgoing: Equatable {
        let sequence: UInt8
        let payload: [UInt8]
        var retry = 0
        var answered = false

        var bytes: Data {
            MDRFrameCodec.encode(type: MDRFrameCodec.DataType.dataMDR.rawValue,
                                 seq: sequence, payload: payload)
        }
    }

    private var next: UInt8 = 0
    private var queue = [[UInt8]]()
    private(set) var sending: Outgoing?
    private var lastReceived: MDRFrame?

    mutating func append(_ payload: [UInt8]) {
        guard !payload.isEmpty else { return }
        // 下拉刷新或前后台切换不重复排队。快速调节只保留尚未发出的最后一档。
        if payload.first == 0x68 {
            queue.removeAll { $0.first == 0x68 }
        } else if queue.contains(payload) { return }
        queue.append(payload)
    }

    mutating func begin() -> Outgoing? {
        guard sending == nil, !queue.isEmpty else { return nil }
        sending = Outgoing(sequence: next, payload: queue.removeFirst())
        return sending
    }

    mutating func discardUnsent() { sending = nil }

    mutating func acknowledge(_ sequence: UInt8) -> Bool {
        guard let sending, sequence == 1 - sending.sequence else { return false }
        next = sequence
        self.sending = nil
        return true
    }

    /// 对重复帧仍要回 ACK，但不重复执行其业务逻辑。
    mutating func receive(_ frame: MDRFrame) -> Bool {
        if let request = sending?.payload, request.count >= 2, frame.payload.count >= 2,
           request[0] &+ 1 == frame.payload[0], request[1] == frame.payload[1] {
            sending?.answered = true
        }
        guard frame != lastReceived else { return false }
        lastReceived = frame
        return true
    }

    enum Timeout { case advance, retry(Data), failed }

    mutating func timeout() -> Timeout {
        guard let packet = sending else { return .advance }
        if packet.answered {
            _ = acknowledge(1 - packet.sequence)
            return .advance
        }
        guard packet.retry < 2 else { return .failed }
        sending?.retry += 1
        return .retry(packet.bytes)
    }
}

extension MDRMessage {
    static let getSupportedFunctions: [UInt8] = [0x06, 0x00]

    static func supportedFunctions(_ payload: [UInt8]) -> Set<UInt8>? {
        guard payload.count >= 3, payload[0] == 7, payload[1] == 0,
              payload.count == 3 + Int(payload[2]) * 2 else { return nil }
        return Set(stride(from: 3, to: payload.count, by: 2).map { payload[$0] })
    }

    static func batteryQueries(functions: Set<UInt8>?, model: String) -> [[UInt8]] {
        if let functions {
            var queries: [[UInt8]] = []
            for basic: UInt8 in [0x00, 0x01, 0x02] {
                if functions.contains(0x28 + basic) { queries.append([0x22, 0x08 + basic]) }
                else if functions.contains(0x20 + basic) { queries.append([0x22, basic]) }
            }
            if !queries.isEmpty { return queries }
        }
        if model == SonyModel.xm5 { return [[0x22, 0x09], [0x22, 0x0A]] }
        if model.hasPrefix("WH-") { return [getBattery] }
        return [getBattery, getLeftRightBattery, getCradleBattery]
    }
}
