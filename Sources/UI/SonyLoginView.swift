import SwiftUI
import WebKit

/// 内嵌 WKWebView 打开 Sony 授权页；登录页（login.sonystyle.com.cn）由官方页面自行渲染。
/// 授权完成后页面会跳转到 `headphonesconnect://signin?code=…`，由 Coordinator 拦截并回传。
struct SonyLoginWebView: UIViewRepresentable {
    let url: URL
    let redirectScheme: String
    let onRedirect: @MainActor (URL) -> Void

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(redirectScheme: redirectScheme, onRedirect: onRedirect)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        private let redirectScheme: String
        private let onRedirect: @MainActor (URL) -> Void

        init(redirectScheme: String, onRedirect: @escaping @MainActor (URL) -> Void) {
            self.redirectScheme = redirectScheme
            self.onRedirect = onRedirect
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction
        ) async -> WKNavigationActionPolicy {
            if let url = navigationAction.request.url,
               url.scheme?.lowercased() == redirectScheme.lowercased() {
                onRedirect(url)
                return .cancel
            }
            return .allow
        }
    }
}

/// Sony 账号登录面板：走 Sound Connect 同款 OAuth2 授权码 + PKCE 流程。
struct SonyLoginSheet: View {
    let onSuccess: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var pkce = SonyPKCE()
    @State private var manualClientID = ""
    @State private var isExchanging = false
    @State private var errorMessage: String?

    private let config = SonyAuthConfig.cn()

    /// Info.plist 未配置时，允许在当前会话手动粘贴 client_id（仅内存，不落盘）。
    private var effectiveConfig: SonyAuthConfig {
        let trimmed = manualClientID.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? config : SonyAuthConfig.cn(clientID: trimmed)
    }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("登录 Sony 账号")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { dismiss() }
                    }
                }
                .alert("登录失败", isPresented: Binding(
                    get: { errorMessage != nil },
                    set: { if !$0 { errorMessage = nil } }
                )) {
                    Button("确定", role: .cancel) { errorMessage = nil }
                } message: {
                    Text(errorMessage ?? "")
                }
        }
    }

    @ViewBuilder
    private var content: some View {
        if effectiveConfig.clientID.isEmpty {
            VStack(spacing: 14) {
                ContentUnavailableView(
                    "缺少 SonyAuthClientID",
                    systemImage: "key.slash",
                    description: Text("需要 Sound Connect 的 OAuth client_id 才能发起登录。可在此粘贴一次，或写入 project.yml 的 info.properties.SonyAuthClientID 后重新构建。")
                )
                TextField("粘贴 client_id（仅保存在当前会话内存）", text: $manualClientID)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                    .padding(.horizontal, 24)
            }
        } else if let authorizeURL = try? SonyOAuthClient(config: effectiveConfig).makeAuthorizationURL(pkce: pkce) {
            SonyLoginWebView(url: authorizeURL, redirectScheme: effectiveConfig.redirectScheme) { callbackURL in
                handleCallback(callbackURL)
            }
            .overlay {
                if isExchanging {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("正在获取 Token…").font(.footnote)
                    }
                    .padding(20)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
            }
        } else {
            ContentUnavailableView("无法生成授权地址", systemImage: "exclamationmark.triangle")
        }
    }

    @MainActor
    private func handleCallback(_ callbackURL: URL) {
        guard !isExchanging else { return }
        let items = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if let error = items.first(where: { $0.name == "error" })?.value {
            let description = items.first(where: { $0.name == "error_description" })?.value ?? error
            errorMessage = "授权失败：\(description)"
            return
        }
        guard let code = SonyOAuthClient(config: effectiveConfig).authorizationCode(from: callbackURL), !code.isEmpty else {
            errorMessage = "授权回调缺少 code 参数。"
            return
        }
        if let state = items.first(where: { $0.name == "state" })?.value, state != pkce.state {
            errorMessage = "授权回调 state 校验失败。"
            return
        }
        isExchanging = true
        Task {
            do {
                let token = try await SonyOAuthClient(config: effectiveConfig).exchange(code: code, verifier: pkce.verifier)
                onSuccess(token.accessToken)
                dismiss()
            } catch {
                isExchanging = false
                errorMessage = error.localizedDescription
            }
        }
    }
}
