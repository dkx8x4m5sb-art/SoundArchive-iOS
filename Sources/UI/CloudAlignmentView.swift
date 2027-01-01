import SwiftUI
import UniformTypeIdentifiers

private struct AlignmentPlan: Identifiable {
    let key: String
    let title: String
    let mergedData: Data
    let report: OfficialBackupAlignmentReport
    let originalCloud: Data
    let fileURL: URL

    var id: String { key }
}

/// 云端与本机数据对齐：读取本机官方容器 SQLite 与云端 SQLite 备份，
/// 以云端为底补入本机独有的行，预览差异后由用户确认再上传覆盖云端备份。
struct CloudAlignmentView: View {
    @State private var session = SonySessionStore.shared
    @State private var sync = ArchiveSyncCoordinator.shared
    @State private var plannedFor: String?
    @State private var showPicker = false
    @State private var showLogin = false
    @State private var localDatabases: [String: Data] = [:]
    @State private var localSourceName = ""
    @State private var isLoadingLocal = false
    @State private var isAligning = false
    @State private var isUploading = false
    @State private var plans: [AlignmentPlan] = []
    @State private var notice: String?
    @State private var showUploadConfirm = false

    private let client = SonyCloudBackupClient()
    private let remote = SonyArchiveRemote()

    private var documentsDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    var body: some View {
        List {
            Section {
                Button {
                    showPicker = true
                } label: {
                    Label(localDatabases.isEmpty ? "选择 Sound Connect 数据包（ZIP）" : "重新选择数据包",
                          systemImage: "doc.zipper")
                }
                .disabled(isLoadingLocal || isAligning || isUploading)
                if isLoadingLocal {
                    HStack(spacing: 8) { ProgressView(); Text("正在读取本机数据库…").font(.footnote) }
                } else if !localDatabases.isEmpty {
                    Text("已读取：\(localSourceName)")
                        .font(.footnote.weight(.medium))
                    ForEach(localDatabases.keys.sorted(), id: \.self) { name in
                        HStack {
                            Text(name).font(.caption.monospaced())
                            Spacer()
                            Text(byteText(localDatabases[name]?.count ?? 0))
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
            } header: {
                Text("① 本机官方数据")
            } footer: {
                Text("选择从 Sound Connect 导出的容器 ZIP（包含 sl_main_data_repository.db 或 your_headphones.db）。只在临时目录读取，不会修改原文件。")
            }

            Section {
                if session.isSignedIn {
                    Button {
                        Task { await buildPlans() }
                    } label: {
                        HStack {
                            if isAligning { ProgressView() }
                            Text(isAligning ? "正在下载云端并对比…" : "从云端下载并对齐")
                        }
                    }
                    .disabled(isAligning || isUploading || isLoadingLocal || sync.busy || localDatabases.isEmpty)
                } else {
                    Button {
                        showLogin = true
                    } label: {
                        Label("登录 Sony 账号", systemImage: "person.crop.circle.badge.checkmark")
                    }
                    .sheet(isPresented: $showLogin) {
                        SonyLoginSheet { response, account, clientID in
                            session.signIn(response: response, account: account, clientID: clientID)
                        }
                    }
                }
            } header: {
                Text("② 云端备份")
            } footer: {
                Text("只下载云端核心备份（sl_realm_backup_file / yh_backup_file）做对比，这一步不会上传或修改云端数据。若云端还是旧版 Realm 格式，需要先在 Sound Connect 里完成一次同步升级为 SQLite。")
            }

            if !plans.isEmpty {
                Section("③ 对齐预览") {
                    ForEach(plans) { plan in
                        planRow(plan)
                    }
                }

                Section {
                    Button(role: .destructive) {
                        showUploadConfirm = true
                    } label: {
                        HStack {
                            if isUploading { ProgressView() }
                            Text(isUploading ? "正在上传…" : "上传合并结果到云端（覆盖云端备份）")
                        }
                    }
                    .disabled(isUploading || isAligning || isLoadingLocal || sync.busy || !hasChanges)
                    Text("上传前会先把原云端备份保存到「文件 → SoundArchive-CloudOriginals」。上传按实测流程执行：取预签名地址 → PUT 文件 → 更新 meta_data。")
                        .font(.caption).foregroundStyle(.secondary)
                } header: {
                    Text("④ 写回云端")
                }
            }

            if let notice {
                Section("结果") {
                    Text(notice)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
        }
        .navigationTitle("数据对齐")
        .onChange(of: session.currentAccount?.id) { _, _ in
            plans = []
            plannedFor = nil
            showUploadConfirm = false
            notice = nil
        }
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showPicker) {
            DocumentPicker(contentTypes: [.zip], onPick: { url in
                showPicker = false
                Task { await loadLocal(url) }
            }, onCancel: { showPicker = false })
            .ignoresSafeArea()
        }
        .confirmationDialog("覆盖云端备份？", isPresented: $showUploadConfirm, titleVisibility: .visible) {
            Button("上传并覆盖云端备份", role: .destructive) {
                Task { await uploadPlans() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("上传会用合并后的 SQLite 替换云端的核心备份。原云端备份会先保存到本机「文件」中，但仍建议你确认合并结果无误。")
        }
    }

    private func planRow(_ plan: AlignmentPlan) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(plan.title).font(.subheadline.weight(.semibold))
                Spacer()
                Text(byteText(plan.mergedData.count))
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Text("云端 \(plan.report.cloudRows) 行 · 本机 \(plan.report.localRows) 行 · 合并 \(plan.report.mergedRows) 行 · 新增 \(plan.report.addedRows) 行")
                .font(.caption)
                .foregroundStyle(.secondary)
            if !plan.report.warnings.isEmpty {
                Text(plan.report.warnings.joined(separator: "\n"))
                    .font(.caption2).foregroundStyle(.orange)
            }
            DisclosureGroup("各表明细") {
                ForEach(plan.report.tables) { table in
                    HStack(spacing: 8) {
                        Text(table.table).font(.caption2.monospaced()).lineLimit(1)
                        Spacer(minLength: 6)
                        Text("云端 \(table.cloudRows) + 新增 \(table.addedRows) = \(table.mergedRows)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .font(.caption)
            ShareLink(item: plan.fileURL) {
                Label("导出合并后的数据库文件", systemImage: "square.and.arrow.up")
                    .font(.caption)
            }
        }
        .padding(.vertical, 4)
    }

    private func byteText(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    // MARK: - 操作

    @MainActor
    private func loadLocal(_ url: URL) async {
        plans = []
        localDatabases = [:]
        isLoadingLocal = true
        defer { isLoadingLocal = false }
        var staged: URL?
        do {
            let local = try PickedFile.materialize(url)
            staged = local
            let databases = try await Task.detached(priority: .userInitiated) {
                try LocalContainerReader.readDatabases(from: local)
            }.value
            localDatabases = databases
            localSourceName = url.lastPathComponent
            plans = []
            notice = nil
        } catch {
            notice = "读取失败：\(error.localizedDescription)"
        }
        if let staged { try? FileManager.default.removeItem(at: staged) }
    }

    @MainActor
    private func buildPlans() async {
        guard let account = session.currentAccount?.id, !localDatabases.isEmpty else { return }
        isAligning = true
        notice = nil
        plans = []
        defer { isAligning = false }
        do {
            let token = try await session.validAccessToken()
            let medias = try await client.fetchMedias(accessToken: token)
            let core = medias.filter { $0.key == "sl_realm_backup_file" || $0.key == "yh_backup_file" }
            guard !core.isEmpty else {
                notice = "云端没有找到核心备份。"
                return
            }
            let directory = documentsDirectory.appendingPathComponent("SoundArchive-Alignment", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

            var newPlans: [AlignmentPlan] = []
            var notes: [String] = []
            for media in core {
                let localName: String
                if media.key == "sl_realm_backup_file" {
                    localName = localDatabases[LocalContainerReader.slMain] != nil
                        ? LocalContainerReader.slMain
                        : LocalContainerReader.slBackup
                } else {
                    localName = LocalContainerReader.yhMain
                }
                guard let localData = localDatabases[localName] else {
                    notes.append("缺少本机 \(localName)，跳过 \(media.displayName)")
                    continue
                }
                let cloudData = try await client.download(key: media.key, accessToken: token)
                guard OfficialBackupAligner.isSQLite(cloudData) else {
                    notes.append("\(media.displayName) 仍是旧版 Realm 格式，暂不支持对齐")
                    continue
                }
                let key = media.key
                let result = try await Task.detached(priority: .userInitiated) {
                    try OfficialBackupAligner.merge(cloud: cloudData, local: localData, key: key)
                }.value
                let fileURL = directory.appendingPathComponent("merged-\(key).sqlite")
                try result.data.write(to: fileURL, options: .atomic)
                newPlans.append(AlignmentPlan(key: key, title: media.displayName,
                                              mergedData: result.data, report: result.report,
                                              originalCloud: cloudData, fileURL: fileURL))
            }
            guard session.currentAccount?.id == account else { throw ArchiveSyncError.accountChanged }
            plannedFor = account
            plans = newPlans
            if !newPlans.isEmpty, !hasChanges { notes.append("没有可安全上传的新增数据。存在警告时请先检查预览。") }
            if !notes.isEmpty { notice = notes.joined(separator: "\n") }
            if newPlans.isEmpty && notes.isEmpty { notice = "没有可对齐的数据。" }
        } catch {
            notice = "对齐失败：\(error.localizedDescription)"
        }
    }

    private var hasChanges: Bool {
        plans.contains { $0.report.addedRows > 0 && $0.report.warnings.isEmpty }
    }

    @MainActor
    private func uploadPlans() async {
        guard let account = plannedFor, account == session.currentAccount?.id,
              hasChanges, sync.beginManualUpload() else { return }
        isUploading = true
        defer {
            sync.endManualUpload()
            isUploading = false
            plans = []
        }
        var lines: [String] = []
        do {
            let token = try await session.validAccessToken()
            let folder = documentsDirectory.appendingPathComponent("SoundArchive-CloudOriginals", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let store = session
            for plan in plans {
                guard store.currentAccount?.id == account else { throw ArchiveSyncError.accountChanged }
                guard plan.report.addedRows > 0, plan.report.warnings.isEmpty,
                      let domain = SonyBackupDomain(rawValue: plan.key) else {
                    lines.append("\(plan.title)已跳过，请查看差异或警告。")
                    continue
                }
                let originalURL = folder.appendingPathComponent("\(plan.key)-\(UUID().uuidString).sqlite")
                try plan.originalCloud.write(to: originalURL, options: [.atomic, .completeFileProtection])
                try await remote.write(plan.mergedData, domain: domain, original: plan.originalCloud, account: account, token: token) {
                    guard await store.currentAccount?.id == account else { throw ArchiveSyncError.accountChanged }
                }
                guard try await remote.read(domain, token: token) == plan.mergedData else { throw ArchiveSyncError.verification }
                lines.append("\(plan.title)已上传并验证，新增 \(plan.report.addedRows) 行。")
            }
        } catch { lines.append("上传未完成，\(error.localizedDescription)") }
        notice = lines.joined(separator: "\n")
    }
}
