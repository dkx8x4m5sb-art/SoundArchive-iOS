import Foundation

/// 每种系统读取方式最多启动一次。只有在没有新鲜样本时才切换。
struct MotionAcquisition {
    enum Phase: String { case callback = "回调", poll = "轮询", retry = "重新订阅" }
    private(set) var phase = Phase.callback
    private var since: TimeInterval

    init(at time: TimeInterval) { since = time }

    mutating func transition(at time: TimeInterval, silent: Bool, error: Bool) -> Phase? {
        if !silent { since = time; return nil }
        switch phase {
        case .callback where error || time - since >= 2.4: phase = .poll
        case .poll where time - since >= 2.4: phase = .retry
        default: return nil
        }
        since = time
        return phase
    }
}

/// 保留各环节的计数。轮询返回上一次的同一对象时，不能按轮询次数增加帧数。
struct MotionIntake {
    private var lastTime = -Double.infinity
    private(set) var distinct = 0
    private(set) var outdated = 0
    private(set) var invalid = 0

    mutating func consume(_ sample: PoseSample?, at now: Double) -> PoseSample? {
        guard let sample else { return nil }
        guard sample.time.isFinite, now.isFinite else { invalid += 1; return nil }
        guard sample.time != lastTime else { return nil }
        if sample.time < lastTime { outdated += 1; return nil }
        if sample.time > now + 0.05 { outdated += 1; return nil }
        lastTime = sample.time
        distinct += 1
        guard sample.pose.yaw.isFinite, sample.pose.pitch.isFinite, sample.pose.roll.isFinite else {
            invalid += 1
            return nil
        }
        guard now - sample.time <= 0.45 else { outdated += 1; return nil }
        return sample
    }
}

/// 只采用原始耳机通道的姿态，不含声源自动绕行、预测、相机和手动旋转。
/// 两侧需要多帧且持续一小段时间，避免把单帧毛刺或坐标系重置计为成功。
struct MotionEvidence: Equatable {
    private(set) var frames = 0
    private(set) var left = false
    private(set) var right = false
    private(set) var continuous = false
    private(set) var lost = false
    private(set) var maxLeft = 0
    private(set) var maxRight = 0
    private var side = 0
    private var since: TimeInterval = 0
    private var last: TimeInterval?
    private var epoch: UInt8?
    private var sideCount = 0

    var verified: Bool { continuous && left && right && !lost }

    mutating func record(_ sample: PoseSample, relative: HeadPose, accepted: Bool) {
        guard sample.time.isFinite, relative.yaw.isFinite, sample.time > (last ?? -1) else { return }
        if let last, sample.time - last > 0.45 || epoch != sample.epoch { resetAngles() }
        epoch = sample.epoch
        last = sample.time
        frames += 1
        continuous = accepted
        lost = false
        guard accepted else { return }
        let degrees = max(-180, min(180, relative.yaw))
        maxLeft = max(maxLeft, Int(-degrees))
        maxRight = max(maxRight, Int(degrees))
        let direction = degrees < -8 ? -1 : (degrees > 8 ? 1 : 0)
        if direction != side {
            side = direction
            since = sample.time
            sideCount = 0
        }
        sideCount += 1
        guard sideCount >= 3, sample.time - since >= 0.08 else { return }
        if side < 0 { left = true }
        if side > 0 { right = true }
    }

    mutating func expire(at now: TimeInterval) {
        guard let last, now - last > 0.45 else { return }
        lost = true
        continuous = false
    }

    mutating func resetAngles() {
        left = false
        right = false
        side = 0
        sideCount = 0
        maxLeft = 0
        maxRight = 0
    }

    var guidance: String {
        if lost { return "耳机姿态中断，等待新帧" }
        if !continuous { return "请正视前方，等待连续姿态" }
        if verified { return "已检测到左右转头" }
        if left { return "请缓慢向右转头" }
        if right { return "请缓慢向左转头" }
        return "请缓慢左右转头，各停一瞬"
    }

    var summary: String {
        let outcome: String
        if frames == 0 { outcome = "未收到耳机姿态" }
        else if lost { outcome = "耳机姿态已中断" }
        else if !continuous { outcome = "未收到连续姿态" }
        else if verified { outcome = "已验证左右转头" }
        else { outcome = "已收到姿态，尚未验证双向转头" }
        return "\(outcome) · \(frames) 帧" + (frames == 0 ? "" : " · 左 \(maxLeft)° / 右 \(maxRight)°")
    }
}
