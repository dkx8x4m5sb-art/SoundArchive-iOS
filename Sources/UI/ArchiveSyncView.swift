import SwiftUI
import SwiftData

struct ArchiveSyncView: View {
    @Environment(\.modelContext) private var context
    @State private var sync = ArchiveSyncCoordinator.shared
    @State private var session = SonySessionStore.shared
    @State private var counts: [Int]?

    var body: some View {
        List {
            Section {
                Toggle("启动和导入时自动同步", isOn: $sync.enabled)
                if let account = session.currentAccount {
                    NavigationLink {
                        SonyAccountManagerView()
                    } label: {
                        LabeledContent("当前账号", value: account.label.isEmpty ? "Sony 账号" : account.label)
                    }
                    LabeledContent("待上传", value: counts.map { "\($0[1]) 条" } ?? "—")
                    if let date = sync.lastSuccess(for: account.id) {
                        LabeledContent("最近同步", value: ArchiveFormat.dayTime(date))
                    }
                    if sync.messageOwner == account.id, !sync.message.isEmpty {
                        HStack {
                            if sync.isRunning { ProgressView().controlSize(.small) }
                            Text(sync.message)
                                .font(.footnote)
                                .foregroundStyle(sync.hasError ? Color.orange : Color.secondary)
                        }
                    }
                    Button {
                        Task { await sync.sync(in: context, automatic: false) }
                    } label: {
                        Label(sync.hasError && sync.messageOwner == account.id ? "重试同步" : "立即同步",
                              systemImage: "arrow.triangle.2.circlepath")
                    }.disabled(sync.busy)
                } else {
                    NavigationLink("登录 Sony 账号") { SonyAccountManagerView() }
                }
            } footer: {
                Text("新导入的使用记录和聆听数据归属导入时的账号。只上传属于当前账号的记录，云端已有的行会保留。关闭自动同步后仍可手动上传。")
            }

            Section {
                NavigationLink {
                    ArchiveOwnershipView()
                } label: {
                    LabeledContent("确认历史记录归属", value: counts.map { "\($0[0]) 条" } ?? "—")
                }
                .disabled(!session.isSignedIn || sync.busy)
            } footer: {
                Text("旧版档案和未登录时导入的记录不会自动上传。可按设备和数据类型选择归属。")
            }

            Section {
                NavigationLink { CloudBackupSyncView() } label: {
                    Label("从云端恢复到本机", systemImage: "arrow.down.circle")
                }
                NavigationLink { CloudAlignmentView() } label: {
                    Label("手动对齐官方数据包", systemImage: "arrow.triangle.merge")
                }
            } footer: {
                Text("恢复只向本机导入。自动同步和手动对齐写入前会将原备份保存在「文件」中 App 目录的 SoundArchive-CloudOriginals 文件夹。")
            }
        }
        .navigationTitle("云端同步")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: (session.currentAccount?.id ?? "") + (sync.busy ? "-busy" : "-ready")) {
            guard !sync.busy else { return }
            counts = nil
            let value = try? await ArchiveDataWorker.shared.counts(context.container, account: session.currentAccount?.id)
            if !Task.isCancelled { counts = value }
        }
        .onChange(of: sync.enabled) { _, value in
            if value { Task { await sync.sync(in: context) } }
        }
    }

}

private struct ArchiveOwnershipView: View {
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @State private var sync = ArchiveSyncCoordinator.shared
    @State private var session = SonySessionStore.shared
    @State private var groups: [ArchiveOwnershipGroup] = []
    @State private var loading = true
    @State private var selected = Set<ArchiveOwnershipGroup.Key>()
    @State private var confirming = false
    @State private var confirmedAccount: String?
    @State private var confirmedRows = Set<UUID>()
    @State private var failure: String?

    var body: some View {
        let count = groups.filter { selected.contains($0.id) }.reduce(0) { $0 + $1.count }
        let accountName = session.accountLabel.isEmpty ? "当前 Sony 账号" : session.accountLabel
        List {
            if loading {
                ProgressView("正在整理历史记录…")
            } else if groups.isEmpty, let failure {
                Text(failure)
            } else if groups.isEmpty {
                ContentUnavailableView("没有待确认的记录", systemImage: "checkmark.circle")
            } else {
                Section {
                    ForEach(groups) { group in
                        Button {
                            if !selected.insert(group.id).inserted { selected.remove(group.id) }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: selected.contains(group.id) ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selected.contains(group.id) ? Color.accentColor : .secondary)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(group.name).foregroundStyle(.primary)
                                    let suffix = group.id.device.isEmpty ? "" : " · 尾号 \(group.id.device.suffix(6))"
                                    Text("\(group.id.domain.title)\(suffix)").font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text("\(group.count) 条").font(.subheadline).foregroundStyle(.secondary)
                            }
                            .frame(minHeight: 44)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected.contains(group.id) ? .isSelected : [])
                    }
                } header: {
                    Text("选择属于 \(accountName) 的本机记录")
                } footer: {
                    Text("未选择的记录仍留在本机。已从云端下载的记录和其他账号的记录不在此列表。")
                }
                Section {
                    Button("确认归属并同步 \(count) 条") {
                        confirmedAccount = session.currentAccount?.id
                        confirmedRows = Set(groups.filter { selected.contains($0.id) }.flatMap(\.ids))
                        confirming = !confirmedRows.isEmpty
                    }.disabled(count == 0 || sync.busy || !session.isSignedIn)
                    if let failure { Text(failure).foregroundStyle(.secondary).font(.footnote) }
                }
            }
        }
        .navigationTitle("历史记录归属")
        .task(id: session.currentAccount?.id) {
            loading = true
            failure = nil
            do {
                let result = try await ArchiveDataWorker.shared.groups(context.container)
                guard !Task.isCancelled else { return }
                groups = result
            } catch {
                guard !Task.isCancelled else { return }
                failure = "未能读取历史记录，请返回重试。"
            }
            loading = false
        }
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: session.currentAccount?.id) { _, _ in
            selected.removeAll()
            confirming = false
            confirmedAccount = nil
            confirmedRows.removeAll()
        }
        .confirmationDialog("将 \(confirmedRows.count) 条记录归入 \(accountName) 并上传？", isPresented: $confirming, titleVisibility: .visible) {
            Button("确认归属并上传") {
                guard let account = confirmedAccount, account == session.currentAccount?.id else { return }
                let ids = confirmedRows
                Task {
                    do {
                        try await sync.claim(recordIDs: ids, accountID: account, in: context)
                        guard session.currentAccount?.id == account else { return }
                        dismiss()
                        await sync.sync(in: context, automatic: false)
                    } catch { failure = "未能确认归属，请重新检查当前账号和本机记录。" }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("合并后将更新该账号的云端备份。确认后，这些记录不会自动转给其他账号。")
        }
    }
}
