import Foundation
import Observation
import AVFoundation
import ARKit

/// 播放和检测独立计时。只用实际到达的连续姿态刷新计时器。
struct MotionWindow {
    private var last: TimeInterval
    private var extended: Bool
    init(start: TimeInterval, searching: Bool) {
        last = start
        extended = searching
    }
    mutating func received(at time: TimeInterval) {
        last = time
        extended = false
    }
    func stale(at time: TimeInterval) -> Bool { time - last > 0.45 }
    func cameraExpired(at time: TimeInterval) -> Bool { time - last >= 10 }
    func expired(at time: TimeInterval) -> Bool { time - last >= (extended ? 16 : 8) }
}

@MainActor @Observable
final class SpatialLab {
    enum Renderer: String, CaseIterable { case app = "App 声场", system = "iPhone 系统" }
    enum Mode: String, CaseIterable {
        case still = "静态声场"
        case headphones = "耳机传感器"
        case camera = "前置追踪"
        case manual = "手动"
    }

    var renderer = Renderer.app {
        didSet { elapsed = 0; message = "" }
    }
    var exported: SpatialExport?
    var bypass = false { didSet { stage?.mixer.original = bypass } }
    var looping = true { didSet { stage?.mixer.looping = looping } }
    var orbit = true { didSet { render() } }
    var timing: Float = 1 { didSet { render() } }
    var focus: Float = 0.70 { didSet { render() } }
    private(set) var elapsed = 0.0
    private(set) var paused = false
    private(set) var trackingNote = ""
    var orbiting: Bool { orbit && clip?.kind == .demo && renderer == .app }
    var sceneCenter: Double { HeadPose.wrap(center + (orbiting ? SpatialClip.orbitAngle(at: elapsed) : 0)) }
    var mode: Mode = .headphones
    var center: Double = 0 { didSet { render() } }
    var width: Double = ListeningRoom.cinema.preset.width { didSet { render() } }
    var manual: Double = 0 { didSet { if mode == .manual { pose = HeadPose(yaw: manual); render() } } }
    var reverse = false { didSet { render() } }
    var fixed = true { didSet { render() } }
    var reflections: Float = ListeningRoom.cinema.preset.wet { didSet { render() } }
    var room = ListeningRoom.cinema {
        didSet { width = room.preset.width; reflections = room.preset.wet; render() }
    }
    var mix = StageMix() { didSet { render() } }
    var volume: Float = 0.45 {
        didSet {
            stage?.setVolume(volume)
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
    private(set) var sixReady = false
    private(set) var outputName = ""
    private(set) var spatialEnabled = false
    private(set) var source: Mode?
    private(set) var depthCM: Int?
    private(set) var frequency = 0
    var bluetoothMotion = false
    var searchTracker = false
    var activateTracker = false
    var prediction = true
    private(set) var outputLatency = 0.0
    private(set) var motionPath = "Core Motion"
    private(set) var diagnostic = ""
    private(set) var playbackDiagnostic = ""
    private(set) var evidence = MotionEvidence()
    @ObservationIgnored private var reportRoute = ""
    private(set) var probing = false
    @ObservationIgnored private var probeTask: Task<Void, Never>?

    @ObservationIgnored private var previousServices = ServiceComparison()

    // 只订阅运动数据，不启动音频会话，避免中断外部播放器。
    func clearDiagnostic() { diagnostic = ""; playbackDiagnostic = "" }

    /// 只使用正在连接的耳机。固定雨声供听感核对，左右验证使用未经预测的实际角度。
    func testHeadTurn() {
        guard !active, !loading, !probing, renderer == .app, mode == .headphones,
              clip?.kind == .demo, !SonyHeadphoneController.shared.labBusy else { return }
        guard output != nil else { message = LabError.headphones.localizedDescription; return }
        orbit = false
        center = 0
        fixed = true
        bypass = false
        looping = true
        elapsed = 0
        start()
    }

    func probe() {
        guard !SonyHeadphoneController.shared.labBusy else { return }
        guard !active, !probing, !loading, output != nil else {
            diagnostic = "请先连接耳机，并在控制中心选择它作为输出。"
            return
        }
        let route = output?.uid ?? ""
        reportRoute = route
        probing = true
        diagnostic = "正在检测，请缓慢左右转头…"
        probeTask = Task {
            let feed = HeadphoneFeed()
            let sony = SonyHeadphoneController.shared
            defer {
                let report = sony.endMotionAudit()
                if !Task.isCancelled, output?.uid == route {
                    diagnostic += "\n" + feed.details + "\n" + report
                    let delta = previousServices.compare(route: route, services: feed.services)
                    if !delta.isEmpty { diagnostic += "\n" + delta }
                }
                feed.stop()
                probing = false
                probeTask = nil
            }
            do {
                try Task.checkCancellation()
                try feed.start(bluetoothOutput: bluetoothMotion ? output?.portName : nil, route: output?.uid ?? "", activate: activateTracker, search: searchTracker)
                sony.beginMotionAudit(output: output?.portName ?? "")
                var measurements = TrackingFilter()
                var observation = MotionEvidence()
                let duration: TimeInterval = bluetoothMotion && searchTracker ? 16 : 8
                let finish = ProcessInfo.processInfo.systemUptime + duration
                var lastUpdate = 0.0
                while ProcessInfo.processInfo.systemUptime < finish {
                    try await Task.sleep(for: .milliseconds(12))
                    guard output?.uid == route else { return }
                    let now = ProcessInfo.processInfo.systemUptime
                    if let sample = try feed.read() {
                        let ready = measurements.accept(sample)
                        observation.record(sample, relative: measurements.measured, accepted: ready)
                    }
                    if now - lastUpdate >= 0.20 {
                        lastUpdate = now
                        observation.expire(at: now)
                        let remaining = max(0, Int(ceil(finish - now)))
                        diagnostic = observation.guidance + " · \(remaining) 秒\n" + observation.summary
                    }
                }
                observation.expire(at: ProcessInfo.processInfo.systemUptime)
                diagnostic = observation.summary
                if observation.frames > 0 {
                    diagnostic += feed.usingHID ? "\n来源 · 蓝牙 HID" : "\n来源 · Core Motion"
                }
            } catch {
                if !Task.isCancelled { diagnostic = error.localizedDescription }
            }
        }
    }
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
        HeadPose(yaw: reverse && mode != .manual ? -pose.yaw : pose.yaw, pitch: pose.pitch, roll: pose.roll)
    }
    var active: Bool { running || waiting }

    private var output: AVAudioSessionPortDescription? {
        AVAudioSession.sharedInstance().currentRoute.outputs.first {
            [.headphones, .bluetoothA2DP, .bluetoothLE].contains($0.portType)
        }
    }

    func open(initialAudio: URL? = nil) {
        routeChanged()
        modelReady = StemSeparator.hasModel; sixReady = StemSeparator.hasSix
        if clip == nil && !loading { load(initialAudio) }
    }

    func load(_ url: URL?, pickerCopy: Bool = false) {
        guard !loading else { return }
        process("准备试听") { _ in
            if let url {
                // DocumentPicker(asCopy: true) 会将副本交给 App；仅清除系统临时目录中的副本。
                defer {
                    let root = URL.temporaryDirectory.resolvingSymlinksInPath().path + "/"
                    if pickerCopy, url.resolvingSymlinksInPath().path.hasPrefix(root) { try? FileManager.default.removeItem(at: url) }
                }
                return try SpatialClip.importDocument(url)
            }
            return try SpatialClip.demo()
        }
    }

    func separate(model: Bool, download: Bool = false, six: Bool = false) {
        guard !loading, let input = original else { return }
        process(model ? "准备模型" : "分析频谱") { update in
            if model {
                do { return try await StemSeparator.separate(input, allowDownload: download, six: six, progress: update) }
                catch {
                    try Task.checkCancellation()
                    let reason: String
                    if let issue = error as? SeparationIssue { reason = issue.detail }
                    else if error is URLError { reason = "模型下载失败 · " + error.localizedDescription }
                    else { reason = "Core ML 分离失败 · " + String(error.localizedDescription.prefix(180)) }
                    update("AI 失败，正在快速分层", 0)
                    let layers = try StemSeparator.quick(input, progress: update)
                    return SpatialClip(layers.channels, title: input.title, kind: .quick,
                                       notice: reason + " 已改用快速分层，可重试 AI。")
                }
            }
            return try StemSeparator.quick(input, progress: update)
        }
    }

    func restore() {
        guard !loading, let original else { return }
        stop(keepPosition: true)
        bypass = false
        clip = original
        mix = StageMix()
        width = room.preset.width
        message = ""
    }

    func removeModel(six: Bool) {
        guard !loading else { return }
        StemSeparator.removeModel(six: six)
        modelReady = StemSeparator.hasModel; sixReady = StemSeparator.hasSix
        if (six ? sixReady : modelReady) { message = "暂时无法清除模型。" }
    }

    private func process(_ label: String,
                         work: @escaping @Sendable (@escaping StemSeparator.Progress) async throws -> SpatialClip) {
        perform(label, work: work) { [self] result in
            if !result.split {
                original = result.kind == .original ? result : nil
                looping = result.kind == .demo
                elapsed = 0
            }
            clip = result
            bypass = false
            width = result.split && room == .cinema ? 132 : room.preset.width
            mix = StageMix()
        }
    }

    func exportMix() {
        guard let clip, renderer == .app, !loading, !probing, !bypass else { return }
        var settings = scene
        settings.center = center
        let snapshot = settings
        let rotate = orbiting
        perform("导出双耳 WAV", export: true) { update in
            try SpatialExport.render(clip, settings: snapshot, orbit: rotate) {
                update("导出双耳 WAV", $0)
            }
        } apply: { [self] result in
            exported = result
        }
    }

    private func perform<T: Sendable>(_ label: String, export: Bool = false,
                                      work: @escaping @Sendable (@escaping StemSeparator.Progress) async throws -> T,
                                      apply: @escaping @MainActor (T) -> Void) {
        stop(keepPosition: true)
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
                    modelReady = StemSeparator.hasModel; sixReady = StemSeparator.hasSix
                    loadTask = nil
                }
            }
            do {
                let result = try await withTaskCancellationHandler(operation: { try await job.value },
                                                                   onCancel: { job.cancel() })
                guard !Task.isCancelled, operation == id else { return }
                apply(result)
            } catch {
                guard !Task.isCancelled, operation == id else { return }
                message = export ? "无法导出双耳混音。请检查剩余存储空间后重试。" :
                    ((error as? AudioImportFailure)?.reason ?? (error as? LabError)?.localizedDescription ?? LabError.audioFile.localizedDescription)
            }
        }
    }

    func cancelWork() {
        guard loading else { return }
        cancelling = true
        loadTask?.cancel()
    }

    func start() {
        guard let clip, !active, !loading, !probing, !SonyHeadphoneController.shared.labBusy else { return }
        message = ""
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
                        try await Task.sleep(for: .milliseconds(200))
                        if audio.failed { throw LabError.playback }
                        let time = audio.player.currentTime().seconds
                        if time.isFinite { elapsed = max(0, min(time, clip.duration)) }
                    }
                } else {
                    let reference = original
                    let compare = bypass
                    let repeatAudio = looping
                    let job = Task.detached(priority: .userInitiated) {
                        try Task.checkCancellation()
                        let bank = try KEMAR(rate: clip.rate)
                        try Task.checkCancellation()
                        return try SpatialMixer(clip: clip, reference: reference, bank: bank,
                                                original: compare, looping: repeatAudio)
                    }
                    let mixer = try await withTaskCancellationHandler(operation: { try await job.value },
                                                                      onCancel: { job.cancel() })
                    try Task.checkCancellation()
                    if mode != .headphones { try await beginTracking() }
                    try Task.checkCancellation()
                    try activate(surround: false)
                    let graph = try SpatialStage(mixer: mixer)
                    graph.setVolume(volume)
                    mixer.original = bypass
                    mixer.looping = looping
                    if elapsed > 0 && elapsed < clip.duration { mixer.seek(to: Int(elapsed * clip.rate)) }
                    else { elapsed = 0 }
                    stage = graph
                    render()
                    try graph.start()
                    // 先建立耳机输出，再订阅运动，避免路由切换时订阅了旧设备。
                    if mode == .headphones {
                        try await beginTracking()
                        try Task.checkCancellation()
                    }
                    waiting = false
                    running = true
                    try await monitor(mixer)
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
        case .still: source = .still
        case .headphones:
            guard output?.uid == routeID else { throw LabError.headphones }
            reportRoute = routeID
            playbackDiagnostic = ""
            evidence = MotionEvidence()
            let feed = HeadphoneFeed()
            motion = feed
            source = .headphones
            do {
                try feed.start(bluetoothOutput: bluetoothMotion ? output?.portName : nil,
                               route: output?.uid ?? "", activate: activateTracker, search: searchTracker)
            } catch {
                continueWithoutMotion(error)
            }
        }
    }

    private func startCamera() async throws {
        source = .camera
        let feed = FaceFeed()
        camera = feed
        try await feed.start()
        try Task.checkCancellation()
    }

    @ObservationIgnored private var recovery = PoseRecovery()

    private func endTracking() {
        if let motion, !routeID.isEmpty, output?.uid == routeID {
            evidence.expire(at: ProcessInfo.processInfo.systemUptime)
            playbackDiagnostic = "播放中检测 · " + evidence.summary + "\n" + motion.details
        }
        motion?.stop()
        motion = nil
        camera?.stop()
        camera = nil
        filter = TrackingFilter()
        recovery = PoseRecovery()
        tracking = false
        pose = HeadPose()
        source = nil
        frequency = 0
        depthCM = nil
    }

    private func continueWithoutMotion(_ reason: Error) {
        endTracking()
        source = .still
        if case LabError.deniedMotion = reason {
            trackingNote = "运动权限受限，已继续播放固定声场。可在系统设置中允许运动访问。"
        } else {
            trackingNote = "未收到连续耳机姿态，已继续播放固定声场。"
        }
        render()
    }

    func retryMotion() {
        guard running, !paused, source == .still, mode == .headphones else { return }
        trackingNote = ""
        source = nil
    }

    func seek(_ seconds: Double) {
        guard renderer == .app, let clip, clip.frames > 0, seconds.isFinite else { return }
        elapsed = max(0, min(seconds, Double(clip.frames - 1) / clip.rate))
        stage?.mixer.seek(to: Int(elapsed * clip.rate))
        if orbiting { render() }
    }

    func togglePause() {
        guard running else { return }
        if !paused {
            stage?.pause()
            systemAudio?.player.pause()
            if let mixer = stage?.mixer {
                elapsed = Double(mixer.frame) / mixer.rate
                // 暂停时也关闭传感器，手动开启的摄像头不会在后台继续采样。
                if source != .still { endTracking() }
            }
            paused = true
            return
        }
        do {
            guard output?.uid == routeID else { throw LabError.headphones }
            try stage?.start()
            systemAudio?.player.play()
            paused = false
        } catch {
            stop(keepPosition: true)
            message = (error as? LabError)?.localizedDescription ?? "无法继续播放，请检查耳机连接。"
        }
    }

    private func monitor(_ mixer: SpatialMixer) async throws {
        var lastUI = 0.0
        var lastPosition = 0.0
        var window = MotionWindow(start: ProcessInfo.processInfo.systemUptime, searching: bluetoothMotion && searchTracker)
        while !Task.isCancelled {
            let fast = !paused && (orbiting || motion != nil || camera != nil)
            try await Task.sleep(for: .milliseconds(fast ? 16 : 80))
            if paused { continue }
            if source == nil {
                try await beginTracking()
                try Task.checkCancellation()
                guard !paused else { endTracking(); continue }
                window = MotionWindow(start: ProcessInfo.processInfo.systemUptime, searching: bluetoothMotion && searchTracker)
                render()
            }
            if mixer.finished { stop(); return }
            let now = ProcessInfo.processInfo.systemUptime
            if orbiting || now - lastPosition >= 0.10 {
                lastPosition = now
                elapsed = Double(mixer.frame) / mixer.rate
                if orbiting { render() }
            }
            guard motion != nil || camera != nil else { continue }
            do {
                let sample = try motion?.read() ?? camera?.read()
                let accepted = sample.map { filter.accept($0) } ?? false
                if let sample, motion != nil {
                    evidence.record(sample, relative: filter.measured, accepted: accepted)
                }
                if accepted {
                    window.received(at: now)
                    motionPath = motion?.usingHID == true ? "蓝牙 HID" : "Core Motion"
                    let target = prediction && motion != nil ? filter.projected(latency: outputLatency) : filter.pose
                    pose = motion == nil ? target : recovery.step(target, now: now)
                    tracking = true
                    if now - lastUI > 0.25 {
                        lastUI = now
                        frequency = filter.frequency
                        depthCM = filter.distance.map { Int(($0 * 100).rounded()) }
                    }
                    render()
                } else if window.stale(at: now) {
                    tracking = false
                    frequency = 0
                    depthCM = nil
                    if motion != nil {
                        if !evidence.lost { evidence.expire(at: now) }
                        let centered = recovery.step(nil, now: now)
                        if pose != centered { pose = centered; render() }
                        if window.expired(at: now) { continueWithoutMotion(LabError.noMotion) }
                    } else if camera != nil && window.cameraExpired(at: now) {
                        throw LabError.tracking
                    }
                }
            } catch {
                if motion != nil { continueWithoutMotion(error) }
                else { throw error }
            }
        }
    }

    func recenter() {
        manual = 0
        recovery = PoseRecovery()
        filter.recenter()
        evidence.resetAngles()
        pose = HeadPose()
        render()
    }

    private var scene: SpatialSettings {
        SpatialSettings(pose: fixed ? direction : HeadPose(), center: sceneCenter, width: width, mix: mix,
                        reflections: reflections, distance: fixed ? filter.offset : 0,
                        room: room, timing: timing, focus: focus)
    }

    private func render() {
        stage?.mixer.orient(scene)
    }

    func refreshOutput() {
        let port = output
        outputName = port?.portName ?? "未选择耳机"
        spatialEnabled = port?.isSpatialAudioEnabled == true
        outputLatency = AVAudioSession.sharedInstance().outputLatency
    }

    func routeChanged() {
        let previousOutput = outputName
        refreshOutput()
        if previousOutput != outputName || (!reportRoute.isEmpty && output?.uid != reportRoute) {
            probeTask?.cancel()
            clearDiagnostic()
            reportRoute = ""
        }
        if active && !routeID.isEmpty && output?.uid != routeID {
            stop()
            message = "音频输出已改变，已停止试听。"
        }
    }

    func stop(keepPosition: Bool = false) {
        if !keepPosition || renderer == .system { elapsed = 0 }
        else if let mixer = stage?.mixer, !paused { elapsed = Double(mixer.frame) / mixer.rate }
        probeTask?.cancel()
        task?.cancel()
        task = nil
        stage?.stop()
        stage = nil
        systemAudio?.stop()
        systemAudio = nil
        endTracking()
        if let previous = previousSession {
            let session = AVAudioSession.sharedInstance()
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            try? session.setSupportsMultichannelContent(previous.3)
            try? session.setCategory(previous.0, mode: previous.1, options: previous.2)
            previousSession = nil
        }
        routeID = ""
        manual = 0
        running = false
        paused = false
        waiting = false
        trackingNote = ""
    }

    func close() {
        stop()
        operation = UUID()
        loadTask?.cancel()
        loadTask = nil
        loading = false
        original = nil
        exported = nil
        clip = nil
    }
}
