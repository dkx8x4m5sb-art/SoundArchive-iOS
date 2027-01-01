import SwiftUI
import SwiftData
import MediaPlayer
import AVFAudio
import UniformTypeIdentifiers

@MainActor @Observable
final class MusicMonitor {
    static let shared = MusicMonitor()
    var revision = 0
    var status = ""
    static let key = "music.recordSystemPlayer"
    private var generation = UUID()

    func stop() { generation = UUID(); status = "" }

    func observe(in container: ModelContainer) async {
        let token = UUID()
        generation = token
        var previous: (id: String, date: Date, position: Double, session: UUID)?
        var event: MusicEvent?
        let controller = SonyHeadphoneController.shared
        while !Task.isCancelled && token == generation && UserDefaults.standard.bool(forKey: Self.key) {
            guard MPMediaLibrary.authorizationStatus() == .authorized else {
                status = "请在系统设置中允许访问媒体与 Apple Music。"
                return
            }
            let route = AVAudioSession.sharedInstance().currentRoute.outputs.contains { port in
                (port.portType == .bluetoothA2DP || port.portType == .bluetoothLE) &&
                (SonyModel.name(port.portName) == controller.displayName || port.portName == controller.connectedName)
            }
            let player = MPMusicPlayerController.systemMusicPlayer
            if controller.state.isConnected, route, player.playbackState == .playing,
               let song = player.nowPlayingItem, let title = song.title, !title.isEmpty {
                let artist = song.artist ?? ""
                let identity = "\(song.persistentID)|\(title)|\(artist)"
                let now = Date()
                let position = player.currentPlaybackTime
                status = "正在播放 · " + title
                if let last = previous, last.id == identity, last.session == controller.sessionID,
                   let current = event, now.timeIntervalSince(last.date) <= 9,
                   now > last.date, position > last.position, position - last.position <= now.timeIntervalSince(last.date) + 1 {
                    var update = current
                    update.seconds += min(position - last.position, now.timeIntervalSince(last.date))
                    event = update
                    do {
                        try await MusicLibrary.shared.save(update, in: container)
                        if current.seconds == 0 || Int(current.seconds / 30) != Int(update.seconds / 30) { revision += 1 }
                    } catch { status = "未能保存歌曲记录。" }
                } else {
                    event = MusicEvent(id: UUID().uuidString, date: now, title: title, artist: artist,
                                       album: song.albumTitle ?? "", seconds: 0,
                                       source: "系统音乐", device: controller.displayName)
                }
                previous = (identity, now, position, controller.sessionID)
            } else {
                previous = nil
                event = nil
                status = route && controller.state.isConnected ? "等待系统音乐播放" : "等待耳机连接并成为音频输出"
            }
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
        }
    }
}

struct MusicReportView: View {
    @Environment(\.modelContext) private var context
    @AppStorage(MusicMonitor.key) private var enabled = false
    @State private var monitor = MusicMonitor.shared
    @State private var dimension = MusicReport.Dimension.track
    @State private var days = 0
    @State private var source = ""
    @State private var report: MusicReport?
    @State private var picker = false
    @State private var confirm = false
    @State private var busy = false
    @State private var message = ""

    var body: some View {
        List {
            Section {
                Picker("来源", selection: $source) {
                    Text("全部").tag("")
                    Text("系统音乐").tag("系统音乐")
                    Text("Spotify").tag("Spotify")
                    Text("Apple Music 导入").tag("Apple Music")
                    Text("本地 CSV").tag("本地 CSV")
                }
                Picker("范围", selection: $days) {
                    Text("7 天").tag(7)
                    Text("30 天").tag(30)
                    Text("全部").tag(0)
                }.pickerStyle(.segmented)
                if let report, report.count > 0 {
                    Text(duration(report.seconds)).font(.title.bold()).fontDesign(.rounded)
                    Text("\(report.unique) 首歌 · \(report.count) 个播放片段").foregroundStyle(.secondary)
                    if let last = report.recent.first {
                        Text("截至 \(ArchiveFormat.day(last.date))").font(.caption).foregroundStyle(.secondary)
                    }
                } else if report != nil {
                    Text("还没有歌曲记录。可开启系统音乐记录，或导入播放历史。").foregroundStyle(.secondary)
                } else { ProgressView() }
            }

            Section {
                Toggle("记录系统音乐", isOn: Binding(get: { enabled }, set: { value in
                    if value {
                        MPMediaLibrary.requestAuthorization { result in
                            Task { @MainActor in
                                enabled = result == .authorized
                                if !enabled { message = "请在系统设置中允许媒体与 Apple Music 访问。" }
                            }
                        }
                    } else { enabled = false; monitor.stop() }
                }))
                if enabled { Text(monitor.status).font(.footnote).foregroundStyle(.secondary) }
                Button("导入听歌历史文件") { picker = true }.disabled(busy)
                DisclosureGroup("支持哪些文件？") {
                    Text("Apple Music Play Activity.csv、Spotify 播放历史 JSON，或 UTF-8 CSV。自备表头为「歌曲名,歌手,专辑,播放时间,播放时长秒」，时间示例为 2026-12-31 18:30:00。")
                        .font(.footnote).textSelection(.enabled)
                }
                if busy { ProgressView() }
                if !message.isEmpty { Text(message).font(.footnote) }
                Button("清除本机歌曲记录", role: .destructive) { confirm = true }.disabled(busy)
            } header: { Text("数据来源") } footer: {
                Text("仅在本应用前台且已连接耳机为音频输出时，采样系统音乐播放器的进度。暂停、跳转或切换应用会中断片段。导入历史无法确认耳机型号。同一时段导入记录可能与本机采样重叠，可按来源分开查看。歌曲记录仅保存在本机，不上传 Sony。")
            }
            if let report, report.count > 0 {
                Section("按播放时长排行") {
                    Picker("维度", selection: $dimension) {
                        ForEach(MusicReport.Dimension.allCases, id: \.self) { item in Text(item.rawValue).tag(item) }
                    }.pickerStyle(.segmented)
                    ForEach(Array(report.ranks.prefix(15))) { row in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(row.id).font(.subheadline.weight(.medium))
                            ProgressView(value: row.seconds, total: max(1, report.ranks.first?.seconds ?? 1))
                            Text("\(duration(row.seconds)) · \(row.plays) 个片段")
                                .font(.caption).foregroundStyle(.secondary)
                        }.padding(.vertical, 4)
                    }
                }
                Section("最近播放") {
                    ForEach(report.recent) { event in
                        VStack(alignment: .leading, spacing: 4) {
                            LabeledContent(event.title, value: duration(event.seconds))
                            if !event.artist.isEmpty { Text(event.artist).font(.subheadline) }
                            Text("\(ArchiveFormat.dayTime(event.date)) · \(event.source) · \(event.device)")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle("听歌报告")
        .task(id: "\(dimension.rawValue)|\(days)|\(source)|\(monitor.revision)") {
            do {
                let result = try await MusicLibrary.shared.report(context.container, dimension: dimension, days: days, source: source)
                if !Task.isCancelled { report = result }
            } catch { message = "无法加载听歌记录。" }
        }
        .sheet(isPresented: $picker) {
            DocumentPicker(contentTypes: [.json, .commaSeparatedText], onPick: { file in
                picker = false
                busy = true
                Task {
                    defer { busy = false }
                    do {
                        let count = try await MusicLibrary.shared.load(file, in: context.container)
                        message = "新增 \(count) 个播放片段，已跳过重复记录。"
                        monitor.revision += 1
                    } catch { message = "无法导入。请检查历史文件格式、字段与大小（最多 64 MB）。" }
                }
            }, onCancel: { picker = false })
        }
        .confirmationDialog("删除所有本机歌曲记录并停止记录？", isPresented: $confirm, titleVisibility: .visible) {
            Button("删除歌曲记录", role: .destructive) {
                enabled = false
                monitor.stop()
                Task {
                    do {
                        try await MusicLibrary.shared.clear(context.container)
                        monitor.revision += 1
                        message = "已清除本机歌曲记录。"
                    } catch { message = "清除失败，请重试。" }
                }
            }
        }
    }

    private func duration(_ seconds: Double) -> String {
        seconds < 60 ? "\(Int(seconds.rounded())) 秒" : ArchiveFormat.minutes(seconds / 60)
    }
}
