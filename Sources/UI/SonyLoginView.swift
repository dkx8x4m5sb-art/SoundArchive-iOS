import SwiftUI
import WebKit

/// 内嵌 WKWebView 打开 Sony 授权页；登录页（login.sonystyle.com.cn）由官方页面自行渲染。
/// 授权完成后页面会跳转到 `headphonesconnect://signin?code=…`，由 Coordinator 拦截并回传。
/// 同时从登录页 DOM 里读取用户输入的手机号（只在本机使用，用于脱敏展示账号名），读不到时回退到 Token 内的账号标识。
struct SonyLoginWebView: UIViewRepresentable {
    let url: URL
    let redirectScheme: String
    let onRedirect: @MainActor (URL, String?) -> Void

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
        private let onRedirect: @MainActor (URL, String?) -> Void
        private var capturedAccount: String?

        init(redirectScheme: String, onRedirect: @escaping @MainActor (URL, String?) -> Void) {
            self.redirectScheme = redirectScheme
            self.onRedirect = onRedirect
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction
        ) async -> WKNavigationActionPolicy {
            guard let url = navigationAction.request.url else { return .allow }
            if url.scheme?.lowercased() == redirectScheme.lowercased() {
                let live = await Self.captureAccount(from: webView)
                let account = live.isEmpty ? capturedAccount : live
                onRedirect(url, account)
                return .cancel
            }
            if let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
                let live = await Self.captureAccount(from: webView)
                if !live.isEmpty { capturedAccount = live }
            }
            return .allow
        }

        /// 在登录页 DOM 中寻找手机号（明文 11 位或已脱敏形式），找不到返回空字符串。
        private static let captureScript = """
        (function() {
          function pick(text) {
            if (!text) return '';
            var masked = String(text).match(/1[3-9]\\d\\*{2,8}\\d{4}/);
            if (masked) return masked[0];
            var plain = String(text).match(/1[3-9]\\d{9}/);
            return plain ? plain[0] : '';
          }
          var inputs = document.querySelectorAll('input');
          for (var i = 0; i < inputs.length; i++) {
            var v = pick(inputs[i].value);
            if (v) return v;
          }
          try {
            for (var k in localStorage) {
              var lv = pick(localStorage[k]);
              if (lv) return lv;
            }
            for (var k2 in sessionStorage) {
              var sv = pick(sessionStorage[k2]);
              if (sv) return sv;
            }
          } catch (e) {}
          var body = document.body ? document.body.innerText : '';
          return pick(body);
        })();
        """

        private static func captureAccount(from webView: WKWebView) async -> String {
            await withCheckedContinuation { continuation in
                webView.evaluateJavaScript(captureScript) { result, _ in
                    let value = (result as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    continuation.resume(returning: value)
                }
            }
        }
    }
}

/// Sony 账号登录面板：走 Sound Connect 同款 OAuth2 授权码 + PKCE 流程。
struct SonyLoginSheet: View {
    let onSuccess: (SonyTokenResponse, String?, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var pkce = SonyPKCE()
    @State private var manualClientID = ""
    @State private var enteredClientID = ""
    @State private var isExchanging = false
    @State private var errorMessage: String?
    @State private var capturedAccount: String?

    private let config = SonyAuthConfig.cn()

    /// 完成登录后，授权客户端标识随该账号保存在本机钥匙串，以便重启后续期。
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
            Form {
                Section {
                    TextField("OAuth 客户端标识", text: $enteredClientID)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.continue)
                        .onSubmit { useClientID() }
                } header: {
                    Text("Sony 授权配置")
                } footer: {
                    Text("此版本未预置客户端标识。请输入已获授权的 client_id。登录成功后，标识会随此账号保存在本机钥匙串，用于自动续期。")
                }
                Section {
                    Button("继续登录") { useClientID() }
                        .disabled(enteredClientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        } else if let authorizeURL = try? SonyOAuthClient(config: effectiveConfig).makeAuthorizationURL(pkce: pkce) {
            SonyLoginWebView(url: authorizeURL, redirectScheme: effectiveConfig.redirectScheme) { callbackURL, account in
                if let account, !account.isEmpty { capturedAccount = account }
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

    private func useClientID() {
        let value = enteredClientID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.isEmpty { manualClientID = value }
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
                onSuccess(token, capturedAccount, effectiveConfig.clientID)
                dismiss()
            } catch {
                isExchanging = false
                errorMessage = error.localizedDescription
            }
        }
    }
}
