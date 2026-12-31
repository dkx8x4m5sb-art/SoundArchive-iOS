import SwiftUI

struct SonyCloudProbeView: View {
    @State private var session = SonySessionStore.shared
    @State private var accessToken = ""
    @State private var anonymousShare = ""
    @State private var isRunning = false
    @State private var results: [SonyCloudProbeResult] = []
    @State private var errorMessage: String?
    @State private var showTokenFields = false
    @State private var acknowledgeAnonymousIdentity = false
    @State private var showSonyLogin = false
    @State private var loginNotice: String?

    var body: some View {
        List {
            Section {
                Label("中国区 Sound Connect 13.4.0", systemImage: "icloud")
                    .font(.headline)
                Text("只读接口测试。只发送 GET 请求，不包含备份上传、恢复覆盖或删除操作。")
                    .font(.footnote).foregroundStyle(.secondary)
            }

            Section("测试凭据") {
                if session.isSignedIn {
                    HStack {
                        Label(session.accountLabel.isEmpty ? "Sony 账号" : session.accountLabel,
                              systemImage: "person.crop.circle.fill")
                            .foregroundStyle(.green)
                            .monospacedDigit()
                        Spacer()
                        Button("退出登录", role: .destructive) {
                            session.signOut()
                            loginNotice = "已退出 Sony 账号。"
                        }
                        .font(.footnote)
                    }
                    Text("登录状态保存在本机钥匙串，Access Token 过期时自动续期；测试结束后页面内存中的凭据仍会清空。")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Button {
                        showSonyLogin = true
                    } label: {
                        Label("登录 Sony 账号（手机号 / 验证码）", systemImage: "person.crop.circle.badge.checkmark")
                    }
                }
                if let loginNotice {
                    Text(loginNotice).font(.caption).foregroundStyle(.secondary)
                }
                DisclosureGroup("填写临时凭据", isExpanded: $showTokenFields) {
                    SecureField("Sony Access Token（不含 Bearer 前缀）", text: $accessToken)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("x-anon-share 请求头", text: $anonymousShare)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Text("Access Token 填入 /token 响应中的 access_token；x-anon-share 填入 /anoid 请求的同名请求头。两者都属于敏感凭据，只在本机页面内存中使用，切勿发送给他人。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Toggle(isOn: $acknowledgeAnonymousIdentity) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("允许请求匿名身份接口")
                        Text("/anoid 可能在 Sony 服务端创建临时匿名身份；这不是备份上传，但并非完全无副作用。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Button {
                    Task { await runProbe() }
                } label: {
                    HStack {
                        if isRunning { ProgressView() }
                        Text(isRunning ? "正在执行只读测试…" : "测试云端只读接口")
                    }
                    .frame(maxWidth: .infinity)
                }
                .disabled(isRunning || accessToken.isEmpty || anonymousShare.isEmpty || !acknowledgeAnonymousIdentity)
            }

            Section("接口测试结果") {
                if results.isEmpty {
                    ContentUnavailableView("尚未测试", systemImage: "network", description: Text("填写凭据后执行只读请求。"))
                } else {
                    ForEach(results) { result in
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Text(result.title).font(.subheadline.weight(.semibold))
                                Spacer()
                                Image(systemName: result.success ? "checkmark.circle.fill" : "xmark.circle.fill")
                                    .foregroundStyle(result.success ? .green : .red)
                            }
                            Text(result.endpoint).font(.caption.monospaced()).foregroundStyle(.secondary)
                            Text(result.summary).font(.caption)
                            if let code = result.statusCode {
                                Text("HTTP \(code)").font(.caption2.monospaced()).foregroundStyle(.secondary)
                            }
                        }.padding(.vertical, 3)
                    }
                }
            }

            Section("当前已知限制") {
                Text("可通过「登录 Sony 账号」用手机号 + 验证码登录并自动获取 Access Token；Token 仅保存在当前页面内存，测试结束后清空，不写入磁盘或日志。")
                Text("登录使用 OAuth2 授权码 + PKCE，登录页为索尼中国会员页（login.sonystyle.com.cn）；需要配置 Sound Connect 的 client_id 才能发起。")
                Text("Realm 元数据 GET 返回成功不代表备份文件已下载。当前 HAR 尚未证明存在可直接下载备份文件的接口。")
                Text("若返回 401/403，可能是令牌过期、匿名身份不匹配、接口权限限制或请求头要求尚未完整确认。")
            }
        }
        .navigationTitle("索尼云端接口")
        .navigationBarTitleDisplayMode(.inline)
        .alert("接口测试", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("确定", role: .cancel) { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
        .sheet(isPresented: $showSonyLogin) {
            SonyLoginSheet { response, account in
                session.signIn(response: response, account: account)
                accessToken = response.accessToken
                showTokenFields = true
                let label = session.accountLabel.isEmpty ? "Sony 账号" : session.accountLabel
                loginNotice = "已登录 \(label)，Access Token 已自动填入（仅保存在当前页面内存）。"
            }
        }
    }

    @MainActor
    private func runProbe() async {
        isRunning = true
        results = []
        defer {
            isRunning = false
            accessToken = ""
            anonymousShare = ""
        }
        do {
            let report = try await SonyCloudReadOnlyClient().probe(
                accessToken: accessToken,
                anonymousShare: anonymousShare
            )
            results = report.results
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
