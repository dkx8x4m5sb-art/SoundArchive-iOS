import SwiftUI
import SwiftData
import UniformTypeIdentifiers

/// 设置：账号、云端同步、数据管理与诊断。
struct MenuView: View {
    @State private var session = SonySessionStore.shared
    @State private var sync = ArchiveSyncCoordinator.shared

    var body: some View {
        List {
            Section {
                NavigationLink {
                    SonyAccountManagerView()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: session.currentAccount == nil ? "person.crop.circle" : "person.crop.circle.fill")
                            .font(.title2)
                            .foregroundStyle(session.currentAccount == nil ? Color.secondary : Color.green)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(session.currentAccount.map { $0.label.isEmpty ? "Sony 账号" : $0.label } ?? "登录 Sony 账号")
                                .font(.headline)
                                .monospacedDigit()
                            Text(session.accounts.count > 1
                                 ? "共 \(session.accounts.count) 个账号，点此切换"
                                 : (session.isSignedIn ? "已登录 · 点此管理账号" : "手机号 / 验证码登录"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                Text("Sony 账号")
            }

            Section {
                NavigationLink {
                    ArchiveSyncView()
                } label: {
                    HStack {
                        Label("云端同步", systemImage: "icloud")
                        Spacer()
                        if sync.busy { ProgressView().controlSize(.small) }
                        else if sync.hasError && sync.messageOwner == session.currentAccount?.id {
                            Text("需要重试").font(.subheadline).foregroundStyle(.orange)
                        } else {
                            Text(sync.enabled ? "自动" : "手动").foregroundStyle(.secondary)
                        }
                    }
                }
            } footer: {
                Text("管理自动上传、历史记录归属和云端恢复。")
            }

            Section {
                NavigationLink {
                    DataCenterView()
                } label: {
                    Label("数据管理", systemImage: "internaldrive")
                }
                NavigationLink {
                    HeadphoneDiagnosticsView()
                } label: {
                    Label("诊断与连接说明", systemImage: "stethoscope")
                }
            } header: {
                Text("数据与设备")
            }

            Section("关于") {
                LabeledContent("版本", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—")
                LabeledContent("应用", value: "Sound Archive")
                Text("本应用为独立的 Sony 耳机数据档案与控制工具，与 Sony 官方无隶属关系。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("设置")
    }
}

/// 数据管理：导入 Sound Connect ZIP、导出档案 JSON、查看导入历史。
struct DataCenterView: View {
    @State private var session = SonySessionStore.shared
    @State private var sync = ArchiveSyncCoordinator.shared
    @Environment(\.modelContext) private var context

    @Query(sort: \ArchiveRecord.timestamp, order: .reverse) private var records: [ArchiveRecord]
    @Query(sort: \ArchiveDevice.name) private var devices: [ArchiveDevice]
    @Query(sort: \ImportSession.importedAt, order: .reverse) private var sessions: [ImportSession]

    @State private var showImporter = false
    @State private var isImporting = false
    @State private var importAccount: String?
    @State private var alertMessage: String?
    @State private var showExporter = false
    @State private var exportDocument = DataCenterExportDocument(data: Data())

    var body: some View {
        List {
            Section("本地数据") {
                Button {
                    importAccount = session.currentAccount?.id
                    showImporter = true
                } label: { Label("导入 Sound Connect ZIP", systemImage: "doc.zipper") }
                    .disabled(isImporting || sync.manualUpload)
                Button { prepareExport() } label: { Label("导出档案数据 JSON", systemImage: "square.and.arrow.up") }
                Text(importNote)
                    .font(.footnote).foregroundStyle(.secondary)
                Text("导出包含已解析记录、设备档案、导入历史和原始行负载。")
                    .font(.caption).foregroundStyle(.secondary)
                if isImporting { HStack { ProgressView(); Text("正在解析数据…").font(.footnote) } }
            }
            Section("导入历史") {
                if sessions.isEmpty { Text("暂无导入历史").foregroundStyle(.secondary) }
                ForEach(sessions) { session in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(session.sourceName).font(.subheadline.weight(.medium))
                        Text("新增 \(session.recordCount) · 重复 \(session.duplicateCount)")
                            .font(.caption).foregroundStyle(.secondary)
                        Text(ArchiveFormat.dayTime(session.importedAt))
                            .font(.caption2).foregroundStyle(.tertiary)
                    }.padding(.vertical, 3)
                }
            }
        }
        .navigationTitle("数据管理")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showImporter) {
            DocumentPicker(
                contentTypes: [.zip, .data],
                onPick: { url in
                    showImporter = false
                    Task { await performImport(url) }
                },
                onCancel: { showImporter = false }
            )
            .ignoresSafeArea()
        }
        .fileExporter(isPresented: $showExporter, document: exportDocument, contentType: .json,
                      defaultFilename: "SoundArchive-Backup") { result in
            switch result {
            case .success(let url): alertMessage = "档案已导出：\(url.lastPathComponent)"
            case .failure(let error): alertMessage = "导出失败：\(error.localizedDescription)"
            }
        }
        .alert("Sound Archive", isPresented: Binding(get: { alertMessage != nil }, set: { if !$0 { alertMessage = nil } })) {
            Button("确定", role: .cancel) { alertMessage = nil }
        } message: { Text(alertMessage ?? "") }
    }

    private var importNote: String {
        guard session.isSignedIn else { return "未登录，新导入的数据将保留在本机。登录后可在「云端同步」中确认归属。" }
        let label = session.accountLabel.isEmpty ? "当前 Sony 账号" : session.accountLabel
        return sync.enabled
            ? "新导入的使用记录和聆听数据会自动同步到 \(label)。可在「云端同步」中关闭。"
            : "新记录会归入 \(label)，待你手动同步。"
    }

    private func prepareExport() {
        let valid = records.filter { $0.timestamp > .distantPast }
        let formatter = ISO8601DateFormatter()
        let recordObjects: [[String: Any]] = valid.map { record in
            ["timestamp": formatter.string(from: record.timestamp), "device_id": record.deviceID,
             "device_name": record.deviceName, "category": record.category, "metric": record.metric,
             "value": record.value, "unit": record.unit, "source": record.source,
             "dedup_key": record.dedupKey, "payload_json": record.payloadJSON]
        }
        let deviceObjects: [[String: Any]] = devices.map { device in
            ["device_id": device.deviceID, "name": device.name, "color_code": device.colorCode,
             "firmware": device.firmware,
             "first_seen": device.firstSeen.map { formatter.string(from: $0) } ?? "",
             "last_seen": device.lastSeen.map { formatter.string(from: $0) } ?? ""]
        }
        let sessionObjects: [[String: Any]] = sessions.map { session in
            ["imported_at": formatter.string(from: session.importedAt), "source_name": session.sourceName,
             "record_count": session.recordCount, "duplicate_count": session.duplicateCount,
             "warnings_json": session.warningsJSON]
        }
        let root: [String: Any] = ["format": "SoundArchiveBackup", "version": 3,
                                   "exported_at": formatter.string(from: .now),
                                   "records": recordObjects, "devices": deviceObjects,
                                   "import_sessions": sessionObjects]
        do {
            exportDocument = DataCenterExportDocument(data: try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]))
            showExporter = true
        } catch { alertMessage = "无法生成导出文件：\(error.localizedDescription)" }
    }

    @MainActor
    private func performImport(_ url: URL) async {
        isImporting = true
        defer { isImporting = false }
        let owner = importAccount
        guard owner == session.currentAccount?.id else {
            alertMessage = "账号已更换。请核对当前账号后重新选择数据包。"
            return
        }
        do {
            let report = try await ArchiveImportWorker.shared.importDocument(url, container: context.container, ownerID: owner)
            if owner != nil, owner == session.currentAccount?.id, sync.enabled {
                Task { await sync.sync(in: context) }
            }
            let warningText = report.warnings.isEmpty ? "无" : report.warnings.joined(separator: "\n")
            alertMessage = "导入完成\n新增：\(report.inserted) 条\n重复：\(report.duplicates) 条\n发现文件：\(report.discoveredFiles.count) 个\n提示：\(warningText)"
        } catch { alertMessage = "导入失败：\(error.localizedDescription)" }
    }
}

private struct DataCenterExportDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
