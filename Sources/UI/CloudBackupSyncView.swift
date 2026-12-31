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

    @State private var session = SonySessionStore.shared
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
                if let account = session.currentAccount {
                    NavigationLink {
                        SonyAccountManagerView()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "person.crop.circle.fill")
                                .font(.title2)
                                .foregroundStyle(.green)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(account.label.isEmpty ? "Sony 账号" : account.label)
                                    .font(.headline)
                                    .monospacedDigit()
                                Text(session.accounts.count > 1
                                     ? "已登录 · 共 \(session.accounts.count) 个账号，点此切换"
                                     : "已登录 · 点此管理账号")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                } else {
                    HStack(spacing: 12) {
                        Image(systemName: "person.crop.circle")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                        Text("未登录 Sony 账号")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("当前账号")
            } footer: {
                Text("登录状态保存在本机钥匙串，Access Token 过期时自动续期；点上方账号栏可切换或退出账号。")
            }

            Section {
                Button {
                    showLogin = true
                } label: {
                    Label(session.accounts.isEmpty
                          ? "登录 Sony 账号（手机号 / 验证码）"
                          : "登录其他 Sony 账号（手机号 / 验证码）",
                          systemImage: "person.crop.circle.badge.checkmark")
                }
            } header: {
                Text("登录入口")
            } footer: {
                Text("多个 Sony 账号可同时保留并随时切换；新登录不会顶掉已有账号。登录页为官方页面，令牌不写入本机档案或日志。")
            }

            if session.isSignedIn {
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
                    Text("同步会下载「Safe Listening 备份」与「Your Headphones 备份」，自动识别 SQLite（新版）或 Realm（旧版）后写入本机档案。已存在的记录自动跳过，重复同步不会重复计数。BRIR 空间音频参数备份目前只列出、不解析。")
                        .font(.caption).foregroundStyle(.secondary)
                    if lastSyncAt > 0 {
                        Text("上次同步：\(ArchiveFormat.dayTime(Date(timeIntervalSince1970: lastSyncAt)))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } header: {
                    Text("同步")
                }
            }

            if session.isSignedIn {
                Section {
                    NavigationLink {
                        CloudAlignmentView()
                    } label: {
                        Label("云端与本机数据对齐", systemImage: "arrow.triangle.merge")
                    }
                    Text("把本机官方数据包里云端缺少的记录合并进云端 SQLite 备份，预览确认后再上传；上传前会自动保存原云端备份。")
                        .font(.caption).foregroundStyle(.secondary)
                } header: {
                    Text("数据对齐")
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
        .refreshable { await loadMedias() }
        .task(id: session.currentAccount?.id) {
            outcomes = []
            errorMessage = nil
            if session.isSignedIn {
                await loadMedias()
            } else {
                medias = []
            }
        }
        .sheet(isPresented: $showLogin) {
            SonyLoginSheet { response, account in
                session.signIn(response: response, account: account)
                outcomes = []
                errorMessage = nil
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
        guard session.isSignedIn, !isLoadingList else { return }
        isLoadingList = true
        defer { isLoadingList = false }
        do {
            let token = try await session.validAccessToken()
            medias = try await client.fetchMedias(accessToken: token)
        } catch {
            if handleSessionFailure(error) { return }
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
            let token = try await session.validAccessToken()
            let data = try await client.download(key: media.key, accessToken: token)
            let report = try CloudBackupImportService().importData(data, mediaKey: media.key, into: context)
            context.insert(ImportSession(sourceName: "云端备份 · \(media.displayName)",
                                         recordCount: report.inserted,
                                         duplicateCount: report.duplicates,
                                         warnings: report.warnings))
            try context.save()
            outcome = CloudSyncOutcome(key: media.key, title: media.displayName,
                                       inserted: report.inserted, duplicates: report.duplicates,
                                       devices: report.devices, error: nil)
        } catch {
            let message: String
            if handleSessionFailure(error) {
                message = SonySessionError.expired.localizedDescription
            } else {
                message = error.localizedDescription
            }
            outcome = CloudSyncOutcome(key: media.key, title: media.displayName,
                                       inserted: 0, duplicates: 0, devices: 0, error: message)
        }
        outcomes.removeAll { $0.key == media.key }
        outcomes.append(outcome)
        if outcome.error == nil { lastSyncAt = Date().timeIntervalSince1970 }
        return outcome
    }

    /// 登录过期（本地会话过期或云端返回 401）时清空登录态并提示重新登录。
    @MainActor
    private func handleSessionFailure(_ error: Error) -> Bool {
        let expired: Bool
        if error is SonySessionError {
            expired = true
        } else if let backupError = error as? SonyCloudBackupError,
                  case .httpStatus(let code, _) = backupError, code == 401 {
            expired = true
        } else {
            expired = false
        }
        guard expired else { return false }
        session.signOut()
        medias = []
        errorMessage = SonySessionError.expired.localizedDescription
        return true
    }
}
