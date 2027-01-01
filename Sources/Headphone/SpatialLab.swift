import Foundation
import Observation
import AVFoundation
import CoreMotion
import ARKit

@MainActor @Observable
final class SpatialLab {
    enum Mode: String, CaseIterable {
        case camera = "前置摄像头"
        case headphones = "耳机传感器"
        case manual = "手动"
    }

    var mode: Mode = ARFaceTrackingConfiguration.isSupported ? .camera : .manual
    var center: Double = 0 { didSet { render() } }
    var width: Double = 60 { didSet { render() } }
    var manual: Double = 0 { didSet { if mode == .manual { pose = HeadPose(yaw: manual); render() } } }
    var reverse = false { didSet { render() } }
    var fixed = true { didSet { render() } }
    var volume: Float = 0.45 { didSet { stage?.engine.mainMixerNode.outputVolume = volume } }
    var message = ""
    private(set) var clip: SpatialClip?
    private(set) var pose = HeadPose()
    private(set) var running = false
    private(set) var waiting = false
    private(set) var tracking = false
    private(set) var loading = false
    private(set) var outputName = ""
    @ObservationIgnored private var camera: ARSession?
    @ObservationIgnored private var motion: CMHeadphoneMotionManager?
    @ObservationIgnored private var stage: SpatialStage?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var neutral: HeadPose?
    @ObservationIgnored private var latest: HeadPose?
    @ObservationIgnored private var timestamp: TimeInterval = -1
    @ObservationIgnored private var activated = false
    @ObservationIgnored private var routeID = ""

    var direction: HeadPose { HeadPose(yaw: reverse ? -pose.yaw : pose.yaw, pitch: pose.pitch) }

    private var output: AVAudioSessionPortDescription? {
        AVAudioSession.sharedInstance().currentRoute.outputs.first {
            [.headphones, .bluetoothA2DP, .bluetoothLE].contains($0.portType)
        }
    }

    func load(_ url: URL?) {
        stop()
        loadTask?.cancel()
        message = ""
        loading = true
        loadTask = Task {
            let work = Task.detached(priority: .userInitiated) {
                if let url { return try SpatialClip.load(url) }
                return try SpatialClip.demo()
            }
            do {
                let result = try await withTaskCancellationHandler(operation: { try await work.value },
                                                                   onCancel: { work.cancel() })
                guard !Task.isCancelled else { return }
                clip = result
                width = 60
            } catch {
                guard !Task.isCancelled else { return }
                message = LabError.audioFile.localizedDescription
            }
            loading = false
        }
    }

    func start() {
        guard let clip, !waiting, !running else { return }
        message = ""
        waiting = true
        task = Task {
            do {
                guard output != nil else { throw LabError.headphones }
                switch mode {
                case .camera:
                    guard ARFaceTrackingConfiguration.isSupported else { throw LabError.unavailable }
                    let granted = await AVCaptureDevice.requestAccess(for: .video)
                    try Task.checkCancellation()
                    guard granted else { throw LabError.permission }
                    let config = ARFaceTrackingConfiguration()
                    config.maximumNumberOfTrackedFaces = 1
                    config.providesAudioData = false
                    let session = ARSession()
                    camera = session
                    session.run(config)
                case .headphones:
                    let manager = CMHeadphoneMotionManager()
                    guard manager.isDeviceMotionAvailable else { throw LabError.unavailable }
                    motion = manager
                    manager.startDeviceMotionUpdates()
                case .manual:
                    pose = HeadPose(yaw: manual)
                }
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .default)
                try session.setActive(true)
                activated = true
                guard let port = output else { throw LabError.headphones }
                routeID = port.uid
                outputName = port.portName
                let graph = try SpatialStage(clip: clip, sampleRate: session.sampleRate)
                graph.engine.mainMixerNode.outputVolume = volume
                stage = graph
                render()
                try graph.start()
                waiting = false
                running = true
                var last = ProcessInfo.processInfo.systemUptime
                while !Task.isCancelled {
                    try await Task.sleep(for: .milliseconds(16))
                    let now = ProcessInfo.processInfo.systemUptime
                    if mode == .manual { continue }
                    if let sample = sample(), sample.0 > timestamp {
                        timestamp = sample.0
                        latest = sample.1
                        let origin = neutral ?? sample.1
                        neutral = origin
                        let next = sample.1.relative(to: origin)
                        pose = pose.smoothed(toward: next, interval: now - last)
                        last = now
                        tracking = true
                        render()
                    } else if now - last > 0.45 {
                        tracking = false
                        if now - last > 10 { throw LabError.tracking }
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                stop()
                message = (error as? LabError)?.localizedDescription ?? "无法启动空间音频，请检查耳机连接后重试。"
            }
        }
    }

    private func sample() -> (TimeInterval, HeadPose)? {
        if let frame = camera?.currentFrame,
           let face = frame.anchors.compactMap({ $0 as? ARFaceAnchor }).first, face.isTracked {
            return (frame.timestamp, .fromFace(face.transform))
        }
        if let value = motion?.deviceMotion {
            return (value.timestamp, HeadPose(yaw: -value.attitude.yaw * 180 / .pi,
                                              pitch: value.attitude.pitch * 180 / .pi))
        }
        return nil
    }

    func recenter() {
        if mode == .manual { manual = 0 }
        neutral = latest
        pose = HeadPose()
        render()
    }

    private func render() {
        stage?.orient(fixed ? direction : HeadPose(), center: center, width: width)
    }

    func routeChanged() {
        if running && output?.uid != routeID {
            stop()
            message = "音频输出已改变，已停止试听。"
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        stage?.stop()
        stage = nil
        camera?.pause()
        camera = nil
        motion?.stopDeviceMotionUpdates()
        motion = nil
        if activated {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            activated = false
        }
        neutral = nil
        latest = nil
        timestamp = -1
        pose = HeadPose()
        manual = 0
        running = false
        waiting = false
        tracking = false
    }

    func close() {
        stop()
        loadTask?.cancel()
        loadTask = nil
        loading = false
        clip = nil
    }
}
