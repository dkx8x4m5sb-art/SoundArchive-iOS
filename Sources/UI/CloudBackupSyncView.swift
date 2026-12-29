import SwiftUI
import SwiftData

private struct CloudSyncOutcome: Identifiable {
    let key: String
    let title: String
    let inserted: Int
    let duplicates: Int
    let devices: Int
    let error: String?
    var id: String { key }
}

/// 云端备份同步：登录 Sony 账号 → 列出 Sound Connect 云端备份 → 只读下载并导入本机档案。
struct CloudBackupSyncView: View {
    @Environment(\.modelContext) private var context

    @State private var accessToken = ""
    @State private var showLogin = false
    @State private var medias: [SonyCloudBackupMedia] = []
    @State private var isLoadingList = false
    @State private var syncingKeys: Set<String> = []
    @State private var isSyncingAll = false
    @State private var outcomes: [CloudSyncOutcome] = []
    @State private var errorMessage: String?
    @AppStorage("cloudBackupLastSyncAt") private var lastSyncAt: Double = 0

    private let client = SonyCloudBackupClient()

    private var coreMedias: [SonyCloudBackupMedia] { medias.filter(\.isImportable) }

    var body: some View {
        List {
            Section {
                Label("云端备份（只读）", systemImage: "icloud.and.arrow.down").font(.headline)
                Text("登录 Sony 账号后读取你在 Sound Connect 中的云端备份并导入本机档案。只向索尼云端发送只读 GET 请求，不会上传、修改或覆盖云端备份。")
                    .font(.footnote).foregroundStyle(.secondary)
            }

            Section("Sony 账号") {
                if accessToken.isEmpty {
                    Button {
                        showLogin = true
                    } label: {
                        Label("登录 Sony 账号（手机号 / 验证码）", systemImage: "person.crop.circle.badge.checkmark")
                    }
                    Text("Access Token 只保存在当前页面内存，离开页面即清空；不写入本机档案或日志。")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    HStack {
                        Label("已登录 Sony 账号", systemImage: "checkmark.seal.fill")
                            .foregroundStyle(.green)
                        Spacer()
                        Button("退出登录", role: .destructive) { signOut() }
                            .font(.footnote)
                    }
                }
            }

            if !accessToken.isEmpty {
                Section("云端备份列表") {
                    if isLoadingList && medias.isEmpty {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("正在读取云端备份列表…").font(.footnote).foregroundStyle(.secondary)
                        }
                    } else if medias.isEmpty {
                        Text("云端没有返回备份条目。")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else {
                        ForEach(medias) { media in
                            mediaRow(media)
                        }
                    }
                }

                Section {
                    Button {
                        Task { await syncAllCore() }
                    } label: {
                        HStack {
                            if isSyncingAll { ProgressView() }
                            Text(isSyncingAll ? "正在同步云端备份…" : "同步核心备份到本机")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .disabled(isSyncingAll || coreMedias.isEmpty)
                    Text("同步会下载「Safe Listening 备份」与「Your Headphones 备份」，解析 Realm 数据库后写入本机档案。已存在的记录自动跳过，重复同步不会重复计数。BRIR 空间音频参数备份目前只列出、不解析。")
                        .font(.caption).foregroundStyle(.secondary)
                    if lastSyncAt > 0 {
                        Text("上次同步：\(Date(timeIntervalSince1970: lastSyncAt).formatted(.dateTime.year().month().day().hour().minute()))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } header: {
                    Text("同步")
                }
            }

            if !outcomes.isEmpty {
                Section("同步结果") {
                    ForEach(outcomes) { outcome in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(outcome.title).font(.subheadline.weight(.semibold))
                                Spacer()
                                Image(systemName: outcome.error == nil ? "checkmark.circle.fill" : "xmark.circle.fill")
                                    .foregroundStyle(outcome.error == nil ? .green : .red)
                            }
                            if let error = outcome.error {
                                Text(error).font(.caption).foregroundStyle(.red)
                            } else {
                                Text("新增 \(outcome.inserted) 条 · 重复 \(outcome.duplicates) 条 · 设备 \(outcome.devices) 个")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 3)
                    }
                }
            }
        }
        .navigationTitle("云端备份同步")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showLogin) {
            SonyLoginSheet { token in
                accessToken = token
                outcomes = []
                Task { await loadMedias() }
            }
        }
        .alert("云端备份", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("确定", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    @ViewBuilder
    private func mediaRow(_ media: SonyCloudBackupMedia) -> some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(media.displayName).font(.subheadline.weight(.medium))
                Text(media.detail).font(.caption2).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if media.isImportable {
                if syncingKeys.contains(media.key) {
                    ProgressView()
                } else {
                    Button("同步") {
                        Task { await sync(media) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isSyncingAll || !syncingKeys.isEmpty)
                }
            } else {
                Text("暂不解析").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    @MainActor
    private func loadMedias() async {
        let token = accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return }
        isLoadingList = true
        defer { isLoadingList = false }
        do {
            medias = try await client.fetchMedias(accessToken: token)
        } catch {
            errorMessage = "读取云端备份列表失败：\(error.localizedDescription)"
        }
    }

    @MainActor
    private func syncAllCore() async {
        guard !isSyncingAll, syncingKeys.isEmpty else { return }
        isSyncingAll = true
        defer { isSyncingAll = false }
        for media in coreMedias {
            await sync(media)
        }
    }

    @MainActor @discardableResult
    private func sync(_ media: SonyCloudBackupMedia) async -> CloudSyncOutcome {
        guard !syncingKeys.contains(media.key) else {
            return outcomes.first { $0.key == media.key }
                ?? CloudSyncOutcome(key: media.key, title: media.displayName, inserted: 0, duplicates: 0, devices: 0, error: "正在同步中。")
        }
        syncingKeys.insert(media.key)
        defer { syncingKeys.remove(media.key) }

        let outcome: CloudSyncOutcome
        do {
            let data = try await client.download(key: media.key, accessToken: accessToken)
            let report = try CloudRealmImporter().importData(data, mediaKey: media.key, into: context)
            context.insert(ImportSession(sourceName: "云端备份 · \(media.displayName)",
                                         recordCount: report.inserted,
                                         duplicateCount: report.duplicates,
                                         warnings: report.warnings))
            try context.save()
            outcome = CloudSyncOutcome(key: media.key, title: media.displayName,
                                       inserted: report.inserted, duplicates: report.duplicates,
                                       devices: report.devices, error: nil)
        } catch {
            outcome = CloudSyncOutcome(key: media.key, title: media.displayName,
                                       inserted: 0, duplicates: 0, devices: 0,
                                       error: error.localizedDescription)
        }
        outcomes.removeAll { $0.key == media.key }
        outcomes.append(outcome)
        if outcome.error == nil { lastSyncAt = Date().timeIntervalSince1970 }
        return outcome
    }

    private func signOut() {
        accessToken = ""
        medias = []
        outcomes = []
    }
}
