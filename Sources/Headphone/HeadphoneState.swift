/// 通道打开后只发一次握手请求。收到有效协议版本后才开放控制。
struct MDRHandshake {
    private var inputOpen = false
    private var outputOpen = false
    private(set) var version: String?

    var awaitingReply: Bool { inputOpen && outputOpen && version == nil }

    mutating func opened(input: Bool) -> Bool {
        guard !awaitingReply, version == nil else { return false }
        if input { inputOpen = true } else { outputOpen = true }
        return awaitingReply
    }

    mutating func accept(_ payload: [UInt8]) -> String? {
        guard awaitingReply, let reply = MDRMessage.parseProtocolInfo(payload) else { return nil }
        version = reply
        return reply
    }
}

/// 当前预设始终来自耳机。写入后可能先收到上一次查询的结果，再收到变更通知。
struct HeadphoneEqualizer {
    private(set) var presets: [MDREqPreset] = []
    private(set) var available: Bool?
    private(set) var current: UInt8?
    private(set) var pending: UInt8?
    private(set) var timedOut = false
    private(set) var receivedCapability = false

    func name(for id: UInt8) -> String {
        presets.first { $0.id == id }?.displayName ?? MDREqPreset.localizedName(id: id, fallback: "")
    }

    mutating func updatePresets(_ values: [MDREqPreset]) {
        receivedCapability = true
        presets = values
        if let pending, !values.contains(where: { $0.id == pending }) {
            self.pending = nil
        }
    }

    mutating func updateAvailability(_ value: Bool) {
        available = value
        if !value {
            pending = nil
            timedOut = false
        }
    }

    mutating func request(_ id: UInt8) -> Bool {
        guard available != false, pending == nil, current != id,
              presets.contains(where: { $0.id == id }) else { return false }
        pending = id
        timedOut = false
        return true
    }

    mutating func receive(_ id: UInt8) {
        current = id
        if pending == id { pending = nil }
        timedOut = false
    }

    mutating func expireRequest() {
        guard pending != nil else { return }
        pending = nil
        timedOut = true
    }
}
