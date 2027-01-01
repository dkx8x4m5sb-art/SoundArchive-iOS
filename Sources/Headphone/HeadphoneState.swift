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

    private(set) var bandCount = 0
    private(set) var stepCount = 0
    private(set) var curve: EqualizerCurve?
    private(set) var pendingCurve: EqualizerCurve?
    private(set) var queuedCurve: EqualizerCurve?
    var displayedCurve: EqualizerCurve? { queuedCurve ?? pendingCurve ?? curve }

    private mutating func clearWrite() {
        pending = nil
        pendingCurve = nil
        queuedCurve = nil
    }

    var supportsCustom: Bool {
        bandCount == 6 && stepCount == 21 && presets.contains { $0.id == 0xA0 }
    }

    mutating func configure(bands: Int, steps: Int, presets: [MDREqPreset]) {
        bandCount = bands
        stepCount = steps
        updatePresets(presets)
        if !supportsCustom, pendingCurve != nil {
            clearWrite()
        }
    }

    // 少数固件只返回参数。只在已确认型号和六段值后采用 XM5 的内置预设表。
    mutating func inferXM5IfNeeded(model: String) {
        guard !receivedCapability, curve != nil, model == SonyModel.xm5 || model == "WH-1000XM5" else { return }
        let ids: [UInt8] = [0, 0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0xA0, 0xA1, 0xA2]
        configure(bands: 6, steps: 21, presets: ids.map { MDREqPreset(id: $0, name: "") })
    }

    func name(for id: UInt8) -> String {
        presets.first { $0.id == id }?.displayName ?? MDREqPreset.localizedName(id: id, fallback: "")
    }

    mutating func updatePresets(_ values: [MDREqPreset]) {
        receivedCapability = true
        presets = values
        if let pending, !values.contains(where: { $0.id == pending }) {
            clearWrite()
        }
    }

    mutating func updateAvailability(_ value: Bool) {
        available = value
        if !value {
            clearWrite()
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

    mutating func requestCurve(_ newCurve: EqualizerCurve) -> Bool {
        guard available != false, supportsCustom else { return false }
        // 耳机确认上一条命令时允许继续调节，只保留用户最后一次松手时的完整曲线。
        if let pendingCurve {
            queuedCurve = pendingCurve == newCurve ? nil : newCurve
            return false
        }
        guard pending == nil, current != 0xA0 || curve != newCurve else { return false }
        pending = 0xA0
        pendingCurve = newCurve
        timedOut = false
        return true
    }

    /// 仅在写入已确认时返回队列中较新的曲线。过时的通知不得触发下一次写入。
    @discardableResult
    mutating func receive(_ id: UInt8, steps: [UInt8] = []) -> EqualizerCurve? {
        current = id
        curve = EqualizerCurve(steps: steps)
        timedOut = false
        guard pending == id, pendingCurve == nil || pendingCurve == curve else { return nil }
        let next = queuedCurve
        clearWrite()
        return next
    }

    func matchesPending(_ payload: [UInt8]) -> Bool {
        guard let pending else { return false }
        if let pendingCurve { return payload == MDRMessage.setCustomEqualizer(pendingCurve) }
        return payload == MDRMessage.setEqPreset(pending)
    }

    mutating func expireRequest() {
        guard pending != nil else { return }
        clearWrite()
        timedOut = true
    }
}
