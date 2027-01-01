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
    private(set) var frequency = 0

    var offset: Float { (distance ?? 0) - (baseDepth ?? distance ?? 0) }

    mutating func accept(_ value: PoseSample) -> Bool {
        guard value.time.isFinite, value.pose.yaw.isFinite, value.pose.pitch.isFinite, value.pose.roll.isFinite,
              value.time > (latest?.time ?? -1) else { return false }
        if let latest, latest.epoch != value.epoch { self = TrackingFilter() }
        let dt = value.time - (latest?.time ?? value.time)
        if dt > 0.45 { count = 0; frequency = 0 }
        if dt > 0 && dt < 0.45 {
            let rate = min(240, 1 / dt)
            frequency = Int((frequency == 0 ? rate : Double(frequency) * 0.85 + rate * 0.15).rounded())
        }
        if let rate = value.yawRate, rate.isFinite {
            velocity = min(400, max(-400, rate))
        } else if let latest, dt > 0.002 && dt < 0.12 {
            let speed = HeadPose.wrap(value.pose.yaw - latest.pose.yaw) / dt
            velocity = velocity * 0.55 + 0.45 * min(400, max(-400, speed))
        } else { velocity = 0 }
        latest = value
        count += 1
        if origin == nil { origin = value.pose }
        pose = pose.smoothed(toward: value.pose.relative(to: origin ?? value.pose), interval: dt)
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
        pose = HeadPose()
    }
}

/// Core Motion 在非主队列推送，主线程只取最新一帧。停止后迟到的回调不会进入新会话。
final class HeadphoneFeed: NSObject, CMHeadphoneMotionManagerDelegate, @unchecked Sendable {
    private struct State: Sendable {
        var sample: PoseSample?
        var disconnected = false
        var failed = false
    }
    private let state = Mutex(State())
    private let manager = CMHeadphoneMotionManager()
    private let queue = OperationQueue()
    @MainActor private var link: SonyMotionLink?
    @MainActor private(set) var usingHID = false
    @MainActor var details: String {
        guard let link else { return summary }
        return summary + "\n蓝牙 · " + link.status + "\n公开服务 · " +
            (link.services.isEmpty ? "无" : link.services.joined(separator: "、"))
    }
    private var polling = false
    private var began = 0.0
    private var received = false
    private var lastAttempt = -1.0
    @MainActor var summary: String {
        let mode = polling ? "轮询" : "回调"
        let permission: String
        switch CMHeadphoneMotionManager.authorizationStatus() {
        case .authorized: permission = "已授权"
        case .notDetermined: permission = "未请求权限"
        default: permission = "权限受限"
        }
        return "\(permission) · \(mode)\(manager.isDeviceMotionActive ? "已启动" : "未启动")"
    }

    @MainActor func start(bluetoothOutput: String? = nil, activate: Bool = false) throws {
        let status = CMHeadphoneMotionManager.authorizationStatus()
        guard status != .restricted && status != .denied else { throw LabError.deniedMotion }
        if let bluetoothOutput {
            let direct = SonyMotionLink()
            link = direct
            direct.start(bluetoothOutput, activate: activate)
        }
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInteractive
        began = ProcessInfo.processInfo.systemUptime
        manager.delegate = self
        manager.startConnectionStatusUpdates()
        requestUpdates()
    }

    @MainActor var available: Bool { manager.isDeviceMotionAvailable }
    @MainActor func retryIfAvailable() {
        if manager.delegate != nil { requestUpdates() }
    }

    private func requestUpdates() {
        if polling {
            if manager.isDeviceMotionAvailable && !manager.isDeviceMotionActive { manager.startDeviceMotionUpdates() }
            return
        }
        guard manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
        manager.startDeviceMotionUpdates(to: queue) { [weak self] motion, error in
            guard let motion, error == nil else {
                self?.state.withLock { $0.failed = true; $0.sample = nil }
                return
            }
            let pose = HeadPose(yaw: -motion.attitude.yaw * 180 / .pi, pitch: motion.attitude.pitch * 180 / .pi, roll: motion.attitude.roll * 180 / .pi)
            let sample = PoseSample(time: motion.timestamp, pose: pose)
            self?.state.withLock { $0.sample = sample; $0.failed = false }
        }
    }

    func headphoneMotionManagerDidConnect(_ manager: CMHeadphoneMotionManager) {
        state.withLock { $0.disconnected = false }
        Task { @MainActor [weak self] in
            guard let self, self.manager.delegate != nil else { return }
            self.requestUpdates()
        }
    }

    func headphoneMotionManagerDidDisconnect(_ manager: CMHeadphoneMotionManager) {
        state.withLock { $0.disconnected = true; $0.sample = nil }
    }

    @MainActor func read() throws -> PoseSample? {
        let status = CMHeadphoneMotionManager.authorizationStatus()
        if status == .restricted || status == .denied { throw LabError.deniedMotion }
        if let sample = link?.latest, !received || usingHID {
            usingHID = true
            return sample
        }
        if usingHID { return nil }
        let snapshot = state.withLock { $0 }
        if snapshot.disconnected && link == nil { throw LabError.noMotion }
        let elapsed = ProcessInfo.processInfo.systemUptime - began
        if !polling && !received && (elapsed >= 2.5 || snapshot.failed) {
            manager.stopDeviceMotionUpdates()
            polling = true
            requestUpdates()
        }
        if elapsed - lastAttempt >= 1 {
            retryIfAvailable()
            lastAttempt = elapsed
        }
        if polling {
            guard let motion = manager.deviceMotion else { return nil }
            return PoseSample(time: motion.timestamp,
                              pose: HeadPose(yaw: -motion.attitude.yaw * 180 / .pi,
                                             pitch: motion.attitude.pitch * 180 / .pi, roll: motion.attitude.roll * 180 / .pi))
        }
        if snapshot.failed { throw LabError.noMotion }
        if snapshot.sample != nil { received = true }
        return snapshot.sample
    }

    @MainActor func stop() {
        link?.stop()
        link = nil
        manager.delegate = nil
        manager.stopDeviceMotionUpdates()
        manager.stopConnectionStatusUpdates()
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
