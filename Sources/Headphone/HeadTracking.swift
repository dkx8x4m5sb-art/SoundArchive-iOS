import Foundation
import ARKit
import CoreMotion
import AVFoundation
import Synchronization

struct PoseSample: Sendable {
    let time: TimeInterval
    let pose: HeadPose
    var distance: Float?
    var epoch: UInt8?
    var yawRate: Double?
}

/// 只接受新鲜、连续的角度数据。蓝牙连通或耳机支持点头接听，均不等于有运动流。
struct TrackingFilter {
    private var latest: PoseSample?
    private var origin: HeadPose?
    private var lastDepth: TimeInterval?
    private var baseDepth: Float?
    private var count = 0
    private var velocity: Double = 0

    func projected(latency: TimeInterval) -> HeadPose {
        let lead = min(0.08, max(0, latency))
        var result = pose
        result.yaw = HeadPose.wrap(pose.yaw + max(-10, min(10, velocity * lead)))
        return result
    }
    private(set) var distance: Float?
    private(set) var pose = HeadPose()
    private(set) var measured = HeadPose()
    private(set) var frequency = 0

    var offset: Float { (distance ?? 0) - (baseDepth ?? distance ?? 0) }

    mutating func accept(_ value: PoseSample) -> Bool {
        guard value.time.isFinite, value.pose.yaw.isFinite, value.pose.pitch.isFinite, value.pose.roll.isFinite,
              value.time > (latest?.time ?? -1) else { return false }
        if let latest, latest.epoch != value.epoch { self = TrackingFilter() }
        let dt = value.time - (latest?.time ?? value.time)
        if dt > 0.45 { count = 0; frequency = 0; velocity = 0 }
        if dt > 0 && dt < 0.45 {
            let rate = min(240, 1 / dt)
            frequency = Int((frequency == 0 ? rate : Double(frequency) * 0.85 + rate * 0.15).rounded())
        }
        let relative = value.pose.relative(to: origin ?? value.pose)
        if let rate = value.yawRate, rate.isFinite {
            velocity = min(400, max(-400, rate))
        } else if latest != nil, dt > 0.002 && dt < 0.12 {
            let speed = HeadPose.wrap(relative.yaw - measured.yaw) / dt
            velocity = velocity * 0.55 + 0.45 * min(400, max(-400, speed))
        } else { velocity = 0 }
        latest = value
        count += 1
        if origin == nil { origin = value.pose }
        measured = relative
        pose = pose.smoothed(toward: measured, interval: dt)
        if let depth = value.distance, (0.18...1.8).contains(depth) {
            let previous = distance ?? depth
            distance = previous + (depth - previous) * 0.22
            lastDepth = value.time
            if baseDepth == nil { baseDepth = depth }
        } else if value.time - (lastDepth ?? 0) > 0.6 {
            distance = nil
            baseDepth = nil
        }
        return count >= 3
    }

    mutating func recenter() {
        velocity = 0
        origin = latest?.pose
        baseDepth = distance
        measured = HeadPose()
        pose = HeadPose()
    }
}

/// 两条通道独立检查时间戳。仅在当前通道中断且另一条有连续新帧时切换。
struct MotionSelector {
    private struct Stream {
        var time = -Double.infinity
        var arrival = -Double.infinity
        var count = 0
        mutating func update(_ frame: PoseSample?, now: Double) -> PoseSample? {
            guard let frame, frame.time.isFinite, frame.time > time,
                  frame.pose.yaw.isFinite, frame.pose.pitch.isFinite, frame.pose.roll.isFinite,
                  now - frame.time <= 0.45, frame.time <= now + 0.05 else { return nil }
            if now - arrival > 0.45 || frame.time - time > 0.45 { count = 0 }
            count += 1
            time = frame.time
            arrival = now
            return frame
        }
    }
    private var core = Stream()
    private var hid = Stream()
    private(set) var usingHID = false
    private var selected = false

    func coreSilent(at now: Double) -> Bool { now - core.arrival > 0.45 }

    mutating func read(coreMotion: PoseSample?, bluetooth: PoseSample?, now: Double) -> PoseSample? {
        let a = core.update(coreMotion, now: now)
        let b = hid.update(bluetooth, now: now)
        if !selected {
            guard a != nil || b != nil else { return nil }
            selected = true
            usingHID = b != nil
        } else if usingHID {
            if now - hid.arrival > 0.45 && core.count >= 3 && a != nil { usingHID = false }
        } else if coreSilent(at: now) && hid.count >= 3 && b != nil {
            usingHID = true
        }
        return usingHID ? b : a
    }
}

/// 失去姿态后逐渐回正。恢复时限制单帧变化，避免坐标系重新校准造成声场跳变。
struct PoseRecovery {
    private var recovering = false
    private var previous = HeadPose()
    private var last: Double?

    mutating func step(_ target: HeadPose?, now: Double) -> HeadPose {
        let dt = min(0.04, max(0, now - (last ?? now)))
        last = now
        if target == nil { recovering = true }
        let destination = target ?? HeadPose()
        guard recovering else { previous = destination; return destination }
        let limit = dt * (target == nil ? 90 : 240)
        func advance(_ value: Double, _ end: Double) -> Double {
            let delta = HeadPose.wrap(end - value)
            return abs(delta) <= limit ? end : HeadPose.wrap(value + min(limit, max(-limit, delta)))
        }
        previous = HeadPose(yaw: advance(previous.yaw, destination.yaw),
                            pitch: advance(previous.pitch, destination.pitch),
                            roll: advance(previous.roll, destination.roll))
        if target != nil && previous == destination { recovering = false }
        return previous
    }
}

/// Core Motion 在非主队列推送，主线程只取最新一帧。停止后迟到的回调不会进入新会话。
final class HeadphoneFeed: NSObject, CMHeadphoneMotionManagerDelegate, @unchecked Sendable {
    private struct State: Sendable {
        var sample: PoseSample?
        var disconnected = false
        var failed = false
        var generation = 0
        var callbackCount = 0
        var errors = 0
        var lastError: Int?
        var connections = 0
        var disconnections = 0
    }
    private let state = Mutex(State())
    private let manager = CMHeadphoneMotionManager()
    private let queue = OperationQueue()
    @MainActor private var link: SonyMotionLink?
    @MainActor private var selector = MotionSelector()
    @MainActor var usingHID: Bool { selector.usingHID }
    @MainActor var services: [String] { link?.services ?? [] }
    @MainActor var details: String {
        guard let link else { return summary }
        return summary + "\n蓝牙 · " + link.status + "\n" + link.reportSummary + "\n查找 · " + link.lookup + "\n公开服务 · " +
            (link.services.isEmpty ? "未获得服务列表" : link.services.joined(separator: "、"))
    }
    @MainActor private var acquisition = MotionAcquisition(at: 0)
    @MainActor private var intake = MotionIntake()
    @MainActor private var pollFrames = 0
    @MainActor private var lastPoll: Double?
    @MainActor private var selectedCore = 0
    @MainActor private var selectedHID = 0
    private var began = 0.0
    private var lastAttempt = -1.0
    @MainActor var summary: String {
        let mode = acquisition.phase.rawValue
        let counts = state.withLock { $0 }
        let permission: String
        switch CMHeadphoneMotionManager.authorizationStatus() {
        case .authorized: permission = "已授权"
        case .notDetermined: permission = "未请求权限"
        default: permission = "权限受限"
        }
        let code = counts.lastError.map { "（最近代码 \($0)）" } ?? ""
        return [
            "\(permission) · \(mode)\(manager.isDeviceMotionActive ? "已启动" : "未启动")",
            "Core Motion · 接口\(available ? "可用" : "不可用") · 连接通知 \(counts.connections) · 断开 \(counts.disconnections)",
            "回调样本 \(counts.callbackCount) · 轮询新样本 \(pollFrames) · 错误 \(counts.errors)\(code)",
            "时间异常 \(intake.outdated) · 无效值 \(intake.invalid) · 采用系统 \(selectedCore) / HID \(selectedHID) 帧"
        ].joined(separator: "\n")
    }

    @MainActor func start(bluetoothOutput: String? = nil, route: String = "", activate: Bool = false, search: Bool = false) throws {
        let status = CMHeadphoneMotionManager.authorizationStatus()
        guard status != .restricted && status != .denied else { throw LabError.deniedMotion }
        if let bluetoothOutput {
            let direct = SonyMotionLink()
            link = direct
            direct.start(bluetoothOutput, route: route, activate: activate, search: search)
        }
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInteractive
        began = ProcessInfo.processInfo.systemUptime
        acquisition = MotionAcquisition(at: began)
        manager.delegate = self
        manager.startConnectionStatusUpdates()
        requestUpdates()
    }

    @MainActor var available: Bool { manager.isDeviceMotionAvailable }
    @MainActor func retryIfAvailable() {
        if manager.delegate != nil { requestUpdates() }
    }

    @MainActor private func requestUpdates() {
        if acquisition.phase == .poll {
            if manager.isDeviceMotionAvailable && !manager.isDeviceMotionActive { manager.startDeviceMotionUpdates() }
            return
        }
        guard manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
        let token = state.withLock { $0.generation }
        manager.startDeviceMotionUpdates(to: queue) { [weak self] motion, error in
            guard let motion, error == nil else {
                let code = (error as NSError?)?.code
                self?.state.withLock { current in
                    guard current.generation == token else { return }
                    current.failed = true
                    current.sample = nil
                    current.errors += 1
                    current.lastError = code
                }
                return
            }
            let pose = HeadPose(yaw: -motion.attitude.yaw * 180 / .pi, pitch: motion.attitude.pitch * 180 / .pi, roll: motion.attitude.roll * 180 / .pi)
            let sample = PoseSample(time: motion.timestamp, pose: pose)
            self?.state.withLock { current in
                guard current.generation == token else { return }
                current.callbackCount += 1
                current.sample = sample
                current.disconnected = false
                current.failed = false
            }
        }
    }

    func headphoneMotionManagerDidConnect(_ manager: CMHeadphoneMotionManager) {
        state.withLock { $0.disconnected = false; $0.connections += 1 }
        Task { @MainActor [weak self] in
            guard let self, self.manager.delegate != nil else { return }
            self.requestUpdates()
        }
    }

    func headphoneMotionManagerDidDisconnect(_ manager: CMHeadphoneMotionManager) {
        state.withLock { $0.disconnected = true; $0.sample = nil; $0.disconnections += 1 }
    }

    @MainActor func read() throws -> PoseSample? {
        let status = CMHeadphoneMotionManager.authorizationStatus()
        if status == .restricted || status == .denied { throw LabError.deniedMotion }
        let now = ProcessInfo.processInfo.systemUptime
        let snapshot = state.withLock { $0 }
        // 先处理已经送达的样本。不能在超时切换的这个时刻丢掉首帧。
        var frame = snapshot.disconnected || snapshot.failed ? nil : snapshot.sample
        if acquisition.phase == .poll, let motion = manager.deviceMotion {
            if lastPoll != motion.timestamp { pollFrames += 1; lastPoll = motion.timestamp }
            frame = PoseSample(time: motion.timestamp,
                               pose: HeadPose(yaw: -motion.attitude.yaw * 180 / .pi,
                                              pitch: motion.attitude.pitch * 180 / .pi,
                                              roll: motion.attitude.roll * 180 / .pi))
        }
        let clean = intake.consume(frame, at: now)
        let chosen = selector.read(coreMotion: clean, bluetooth: link?.latest, now: now)
        if chosen != nil {
            if usingHID { selectedHID += 1 } else { selectedCore += 1 }
        }
        if let next = acquisition.transition(at: now, silent: selector.coreSilent(at: now), error: snapshot.failed) {
            manager.stopDeviceMotionUpdates()
            state.withLock { $0.generation += 1; $0.sample = nil; $0.failed = false }
            if next == .retry {
                manager.stopConnectionStatusUpdates()
                manager.startConnectionStatusUpdates()
            }
            requestUpdates()
        }
        let elapsed = now - began
        if elapsed - lastAttempt >= 1 {
            retryIfAvailable()
            lastAttempt = elapsed
        }
        return chosen
    }

    @MainActor func stop() {
        link?.stop()
        link = nil
        manager.delegate = nil
        manager.stopDeviceMotionUpdates()
        manager.stopConnectionStatusUpdates()
        state.withLock { $0.generation += 1; $0.sample = nil }
        queue.cancelAllOperations()
    }
}

@MainActor
final class FaceFeed {
    static var hasTrueDepth: Bool {
        AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front) != nil
    }
    private let session = ARSession()
    private var lastFrame: TimeInterval = -1
    private var lastDepth: TimeInterval = -1

    func start() async throws {
        guard ARFaceTrackingConfiguration.isSupported else { throw LabError.unavailable }
        let granted = await AVCaptureDevice.requestAccess(for: .video)
        try Task.checkCancellation()
        guard granted else { throw LabError.permission }
        let config = ARFaceTrackingConfiguration()
        config.maximumNumberOfTrackedFaces = 1
        config.providesAudioData = false
        config.isLightEstimationEnabled = false
        session.run(config)
    }

    func stop() { session.pause() }

    func read() -> PoseSample? {
        guard let frame = session.currentFrame, frame.timestamp > lastFrame else { return nil }
        lastFrame = frame.timestamp
        guard let face = frame.anchors.compactMap({ $0 as? ARFaceAnchor }).first, face.isTracked else { return nil }
        var sample = PoseSample(time: frame.timestamp, pose: .fromFace(face.transform))
        // 原深感的深度帧与彩色帧不同步。每秒最多取 12 次面部中心附近的有效深度。
        if frame.capturedDepthDataTimestamp - lastDepth >= 0.08, let depth = frame.capturedDepthData {
            lastDepth = frame.capturedDepthDataTimestamp
            let local = simd_inverse(frame.camera.transform) * face.transform.columns.3
            sample.distance = Self.depth(depth, local: local, camera: frame.camera)
        }
        return sample
    }

    private static func depth(_ depth: AVDepthData, local: SIMD4<Float>, camera: ARCamera) -> Float? {
        let z = -local.z
        guard z.isFinite, z > 0.1 else { return nil }
        let image = camera.imageResolution
        let intrinsics = camera.intrinsics
        let u = (intrinsics.columns.0.x * local.x / z + intrinsics.columns.2.x) / Float(image.width)
        let v = (intrinsics.columns.2.y - intrinsics.columns.1.y * local.y / z) / Float(image.height)
        guard (0..<1).contains(u), (0..<1).contains(v) else { return nil }
        let map = depth.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32).depthDataMap
        guard CVPixelBufferLockBaseAddress(map, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(map) else { return nil }
        let width = CVPixelBufferGetWidth(map), height = CVPixelBufferGetHeight(map)
        let x = Int(u * Float(width)), y = Int(v * Float(height))
        var samples: [Float] = []
        for row in max(0, y - 3)...min(height - 1, y + 3) {
            let pixels = base.advanced(by: row * CVPixelBufferGetBytesPerRow(map)).assumingMemoryBound(to: Float.self)
            for col in max(0, x - 3)...min(width - 1, x + 3) {
                let d = pixels[col]
                if d.isFinite && abs(d - z) < 0.16 { samples.append(d) }
            }
        }
        guard samples.count >= 8 else { return nil }
        return samples.sorted()[samples.count / 2]
    }
}
