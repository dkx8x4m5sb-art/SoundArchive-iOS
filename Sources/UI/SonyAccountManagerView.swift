import SwiftUI

/// 账号管理：查看已登录的多个 Sony 账号、切换当前账号、单独退出或全部退出。
struct SonyAccountManagerView: View {
    @State private var session = SonySessionStore.shared
    @State private var showLogin = false
    @State private var pendingRemove: SonyAccount?
    @State private var showSignOutAllConfirm = false

    var body: some View {
        List {
            Section {
                if session.accounts.isEmpty {
                    Text("尚未登录 Sony 账号。").font(.footnote).foregroundStyle(.secondary)
                } else {
                    ForEach(session.accounts) { account in
                        accountRow(account)
                    }
                }
            } header: {
                Text("已登录账号")
            } footer: {
                Text("点按账号即可切换。开启自动同步后，切换会检查该账号待上传的记录。左滑可单独退出。")
            }

            Section {
                Button {
                    showLogin = true
                } label: {
                    Label("登录 Sony 账号（手机号 / 验证码）", systemImage: "person.crop.circle.badge.plus")
                }
            } header: {
                Text("登录入口")
            } footer: {
                Text("登录其他账号会保留已有账号。再次登录同一账号会更新授权。")
            }

            if session.isSignedIn {
                Section("退出登录") {
                    Button(role: .destructive) {
                        pendingRemove = session.currentAccount
                    } label: {
                        Label("退出当前账号", systemImage: "rectangle.portrait.and.arrow.right")
                    }
                    if session.accounts.count > 1 {
                        Button(role: .destructive) {
                            showSignOutAllConfirm = true
                        } label: {
                            Label("退出全部账号", systemImage: "rectangle.portrait.and.arrow.right.fill")
                        }
                    }
                }
            }
        }
        .navigationTitle("Sony 账号")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showLogin) {
            SonyLoginSheet { response, account, clientID in
                session.signIn(response: response, account: account, clientID: clientID)
            }
        }
        .confirmationDialog(
            "退出账号",
            isPresented: Binding(
                get: { pendingRemove != nil },
                set: { if !$0 { pendingRemove = nil } }
            ),
            presenting: pendingRemove
        ) { account in
            Button("退出 \(account.label.isEmpty ? "Sony 账号" : account.label)", role: .destructive) {
                session.removeAccount(account.id)
                pendingRemove = nil
            }
            Button("取消", role: .cancel) { pendingRemove = nil }
        } message: { account in
            Text("退出后该账号的令牌会从本机钥匙串删除，其他已登录账号不受影响。")
        }
        .confirmationDialog("退出全部账号", isPresented: $showSignOutAllConfirm) {
            Button("退出全部账号", role: .destructive) {
                session.signOutAll()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("所有 Sony 账号的令牌都会从本机钥匙串删除。")
        }
    }

    private func accountRow(_ account: SonyAccount) -> some View {
        let isCurrent = account.id == session.currentAccount?.id
        return Button {
            session.switchTo(account.id)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: isCurrent ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isCurrent ? Color.green : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(account.label.isEmpty ? "Sony 账号" : account.label)
                        .font(.headline)
                        .monospacedDigit()
                    Text(isCurrent ? "当前账号" : "点击切换到此账号")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
            }
        }
        .buttonStyle(.plain)
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                pendingRemove = account
            } label: {
                Label("退出", systemImage: "trash")
            }
        }
    }
}
