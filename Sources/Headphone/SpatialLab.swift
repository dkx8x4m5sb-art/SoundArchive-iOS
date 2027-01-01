import Foundation
import Observation
import AVFoundation
import ARKit
import Demucs

@MainActor @Observable
final class SpatialLab {
    enum Renderer: String, CaseIterable { case app = "App 声场", system = "iPhone 系统" }
    enum Mode: String, CaseIterable {
        case automatic = "自动"
        case headphones = "耳机传感器"
        case camera = "前置追踪"
        case manual = "手动"
    }

    var renderer = Renderer.app
    var mode: Mode = .automatic
    var center: Double = 0 { didSet { render() } }
    var width: Double = 60 { didSet { render() } }
    var manual: Double = 0 { didSet { if mode == .manual { pose = HeadPose(yaw: manual); render() } } }
    var reverse = false { didSet { render() } }
    var fixed = true { didSet { render() } }
    var reflections: Float = 0.45 { didSet { render() } }
    var mix = StageMix() { didSet { render() } }
    var volume: Float = 0.45 {
        didSet {
            stage?.engine.mainMixerNode.outputVolume = volume
            systemAudio?.player.volume = volume
        }
    }
    var message = ""
    private(set) var clip: SpatialClip?
    private(set) var pose = HeadPose()
    private(set) var running = false
    private(set) var waiting = false
    private(set) var tracking = false
    private(set) var loading = false
    private(set) var cancelling = false
    private(set) var progress = 0.0
    private(set) var progressName = ""
    private(set) var modelReady = false
    private(set) var outputName = ""
    private(set) var spatialEnabled = false
    private(set) var source: Mode?
    private(set) var depthCM: Int?
    private(set) var frequency = 0
    private(set) var fallback = ""
    let trueDepth = FaceFeed.hasTrueDepth

    @ObservationIgnored private var original: SpatialClip?
    @ObservationIgnored private var camera: FaceFeed?
    @ObservationIgnored private var motion: HeadphoneFeed?
    @ObservationIgnored private var stage: SpatialStage?
    @ObservationIgnored private var systemAudio: SystemSpatialAudio?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var operation = UUID()
    @ObservationIgnored private var filter = TrackingFilter()
    @ObservationIgnored private var previousSession: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions, Bool)?
    @ObservationIgnored private var routeID = ""

    var direction: HeadPose {
        HeadPose(yaw: reverse && mode != .manual ? -pose.yaw : pose.yaw, pitch: pose.pitch)
    }
    var active: Bool { running || waiting }

    private var output: AVAudioSessionPortDescription? {
        AVAudioSession.sharedInstance().currentRoute.outputs.first {
            [.headphones, .bluetoothA2DP, .bluetoothLE].contains($0.portType)
        }
    }

    func open() {
        routeChanged()
        modelReady = StemSeparator.hasModel
        if clip == nil && !loading { load(nil) }
    }

    func load(_ url: URL?) {
        guard !loading else { return }
        process("准备试听") { _ in
            if let url {
                // DocumentPicker(asCopy: true) 会将副本交给 App；仅清除系统临时目录中的副本。
                defer {
                    let root = URL.temporaryDirectory.resolvingSymlinksInPath().path + "/"
                    if url.resolvingSymlinksInPath().path.hasPrefix(root) { try? FileManager.default.removeItem(at: url) }
                }
                return try SpatialClip.load(url)
            }
            return try SpatialClip.demo()
        }
    }

    func separate(model: Bool, download: Bool = false) {
        guard !loading, let input = original else { return }
        process(model ? "准备模型" : "分析频谱") { update in
            if model { return try await StemSeparator.separate(input, allowDownload: download, progress: update) }
            return try StemSeparator.quick(input, progress: update)
        }
    }

    func restore() {
        guard !loading, let original else { return }
        stop()
        clip = original
        mix = StageMix()
        width = 60
        message = ""
    }

    func removeModel() {
        guard !loading else { return }
        StemSeparator.removeModel()
        modelReady = StemSeparator.hasModel
        if modelReady { message = "暂时无法清除模型。" }
    }

    private func process(_ label: String,
                         work: @escaping @Sendable (@escaping StemSeparator.Progress) async throws -> SpatialClip) {
        stop()
        let id = UUID()
        operation = id
        loading = true
        cancelling = false
        message = ""
        progressName = label
        progress = 0
        let update: StemSeparator.Progress = { [weak self] name, fraction in
            Task { @MainActor [weak self] in
                guard let self, self.operation == id, self.loading, !self.cancelling else { return }
                self.progress = min(1, max(name == self.progressName ? self.progress : 0, fraction))
                self.progressName = name
            }
        }
        loadTask = Task {
            let job = Task.detached(priority: .userInitiated) { try await work(update) }
            defer {
                if operation == id {
                    loading = false
                    cancelling = false
                    modelReady = StemSeparator.hasModel
                    loadTask = nil
                }
            }
            do {
                let result = try await withTaskCancellationHandler(operation: { try await job.value },
                                                                   onCancel: { job.cancel() })
                guard !Task.isCancelled, operation == id else { return }
                if !result.split { original = result.kind == .original ? result : nil }
                clip = result
                width = result.split ? 132 : 60
                mix = StageMix()
            } catch {
                guard !Task.isCancelled, operation == id else { return }
                if let issue = error as? DemucsError {
                    switch issue {
                    case .downloadFailed, .notDownloaded:
                        message = "模型未下载完成。请检查网络或选择离线快速分层。"
                    default: message = LabError.separation.localizedDescription
                    }
                } else {
                    message = (error as? LabError)?.localizedDescription ?? LabError.audioFile.localizedDescription
                }
            }
        }
    }

    func cancelWork() {
        guard loading else { return }
        cancelling = true
        loadTask?.cancel()
    }

    func start() {
        guard let clip, !active, !loading else { return }
        message = ""
        fallback = ""
        waiting = true
        task = Task {
            do {
                try Task.checkCancellation()
                guard let port = output else { throw LabError.headphones }
                routeID = port.uid
                if renderer == .system {
                    let settings = mix
                    let job = Task.detached(priority: .userInitiated) {
                        try SystemSpatialFile.prepare(clip, mix: settings)
                    }
                    let file = try await withTaskCancellationHandler(operation: { try await job.value },
                                                                       onCancel: { job.cancel() })
                    try Task.checkCancellation()
                    try activate(surround: file.surround)
                    let audio = SystemSpatialAudio(file: file, volume: volume)
                    systemAudio = audio
                    for _ in 0..<100 {
                        try await Task.sleep(for: .milliseconds(100))
                        if audio.failed { throw LabError.playback }
                        if audio.player.timeControlStatus == .playing { break }
                    }
                    guard audio.player.timeControlStatus == .playing else { throw LabError.playback }
                    waiting = false
                    running = true
                    while !Task.isCancelled {
                        try await Task.sleep(for: .milliseconds(400))
                        if audio.failed { throw LabError.playback }
                    }
                } else {
                    try await beginTracking()
                    try Task.checkCancellation()
                    try activate(surround: false)
                    let graph = try SpatialStage(clip: clip, sampleRate: AVAudioSession.sharedInstance().sampleRate)
                    graph.engine.mainMixerNode.outputVolume = volume
                    stage = graph
                    render()
                    try graph.start()
                    waiting = false
                    running = true
                    if mode != .manual { try await followPose() }
                }
            } catch {
                guard !Task.isCancelled else { return }
                stop()
                message = (error as? LabError)?.localizedDescription ?? "无法启动空间音频，请检查耳机连接后重试。"
            }
        }
    }

    private func activate(surround: Bool) throws {
        guard output?.uid == routeID else { throw LabError.headphones }
        let session = AVAudioSession.sharedInstance()
        previousSession = (session.category, session.mode, session.categoryOptions, session.supportsMultichannelContent)
        try session.setCategory(.playback, mode: .default)
        try session.setSupportsMultichannelContent(surround)
        try session.setActive(true)
        guard output?.uid == routeID else { throw LabError.headphones }
        refreshOutput()
    }

    private func beginTracking() async throws {
        switch mode {
        case .camera: try await startCamera()
        case .manual:
            source = .manual
            pose = HeadPose(yaw: manual)
        case .automatic, .headphones:
            let feed = HeadphoneFeed()
            motion = feed
            source = .headphones
            do { try feed.start() }
            catch let reason as LabError { try await switchToCamera(reason) }
        }
    }

    private func startCamera() async throws {
        source = .camera
        let feed = FaceFeed()
        camera = feed
        try await feed.start()
        try Task.checkCancellation()
    }

    private func switchToCamera(_ reason: LabError) async throws {
        guard mode == .automatic, ARFaceTrackingConfiguration.isSupported else { throw reason }
        motion?.stop()
        motion = nil
        tracking = false
        filter = TrackingFilter()
        pose = HeadPose()
        frequency = 0
        fallback = reason == .deniedMotion ? "运动访问受限，已切换到前置追踪。" : "未收到连续耳机姿态，已切换到前置追踪。"
        render()
        try await startCamera()
    }

    private func followPose() async throws {
        var last = ProcessInfo.processInfo.systemUptime
        var lastUI = last
        while !Task.isCancelled {
            try await Task.sleep(for: .milliseconds(16))
            let now = ProcessInfo.processInfo.systemUptime
            do {
                let sample = try motion?.read() ?? camera?.read()
                if let sample, filter.accept(sample) {
                    last = now
                    pose = filter.pose
                    tracking = true
                    if now - lastUI > 0.25 {
                        lastUI = now
                        frequency = filter.frequency
                        depthCM = filter.distance.map { Int(($0 * 100).rounded()) }
                    }
                    render()
                } else if now - last > 0.45 {
                    tracking = false
                    frequency = 0
                    depthCM = nil
                    if motion != nil && now - last > 2.2 { throw LabError.noMotion }
                    if now - last > 10 { throw LabError.tracking }
                }
            } catch let reason as LabError {
                guard motion != nil else { throw reason }
                try await switchToCamera(reason)
                last = ProcessInfo.processInfo.systemUptime
            }
        }
    }

    func recenter() {
        manual = 0
        filter.recenter()
        pose = HeadPose()
        render()
    }

    private func render() {
        stage?.orient(fixed ? direction : HeadPose(), center: center, width: width, mix: mix,
                      reflections: reflections, distance: fixed ? filter.offset : 0)
    }

    func refreshOutput() {
        let port = output
        outputName = port?.portName ?? "未选择耳机"
        spatialEnabled = port?.isSpatialAudioEnabled == true
    }

    func routeChanged() {
        refreshOutput()
        if active && !routeID.isEmpty && output?.uid != routeID {
            stop()
            message = "音频输出已改变，已停止试听。"
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        stage?.stop()
        stage = nil
        systemAudio?.stop()
        systemAudio = nil
        camera?.stop()
        camera = nil
        motion?.stop()
        motion = nil
        if let previous = previousSession {
            let session = AVAudioSession.sharedInstance()
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            try? session.setSupportsMultichannelContent(previous.3)
            try? session.setCategory(previous.0, mode: previous.1, options: previous.2)
            previousSession = nil
        }
        routeID = ""
        filter = TrackingFilter()
        pose = HeadPose()
        manual = 0
        running = false
        waiting = false
        tracking = false
        source = nil
        depthCM = nil
        frequency = 0
        fallback = ""
    }

    func close() {
        stop()
        operation = UUID()
        loadTask?.cancel()
        loadTask = nil
        loading = false
        original = nil
        clip = nil
    }
}
