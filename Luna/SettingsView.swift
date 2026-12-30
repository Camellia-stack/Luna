import SwiftUI
import UIKit
import UniformTypeIdentifiers
import UserNotifications
import SideSign

/// 设置页 v16：账号 / 配对文件 / Anisette 服务器 / 通知 / 存储清理 /
/// 日志诊断 / 关于，顺序固定。每组小灰字标签在卡片外左上，
/// 除账号头像（和配对文件的蓝勾）外，行首不放图标。
///
/// 持久化键：
/// - luna.settings.anisetteServerChoice：手动选的服务器 URL，空 = 自动选择。
///   5.9 起登录真读这个键：手动选了就固定用那台，自动才轮换。
///   注意不要复用 AccountService 的 anisetteServerURL——那是登录身份上下文，
///   改了会让 refreshAnisette 用错服务器刷新、会话失效。
/// - luna.settings.notifyRenewalResult / notifyExpiryReminder：通知开关
/// 版本号只读工程设置（MARKETING_VERSION / CURRENT_PROJECT_VERSION），
/// 设置行与关于页共用，避免写死后与实际包对不上。
private enum LunaVersion {
    static var marketing: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
    }
    static var build: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
    }
}

enum SettingsKeys {
    static let anisetteChoice = "luna.settings.anisetteServerChoice"
    /// 6.3 用户自己添加的 Anisette 服务器地址列表（[String]）
    static let anisetteCustom = "luna.settings.anisetteCustomServers"
    static let notifyRenewal = "luna.settings.notifyRenewalResult"
    static let notifyExpiry = "luna.settings.notifyExpiryReminder"
}

struct SettingsView: View {
    @Environment(AppState.self) private var state
    @State private var password = ""
    @State private var storageBytes: Int64?
    @AppStorage(SettingsKeys.notifyRenewal) private var notifyRenewal = true
    @AppStorage(SettingsKeys.notifyExpiry) private var notifyExpiry = true

    var body: some View {
        @Bindable var state = state
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    accountSection(appleID: $state.appleID)
                    shortcutsSection
                    notificationSection
                    storageSection
                    logSection
                    aboutSection
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 96)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("设置")
            .task { await refreshStorageTotal() }
        }
    }

    // MARK: - 账号

    @ViewBuilder
    private func accountSection(appleID: Binding<String>) -> some View {
        if state.isLoggedIn {
            SettingsSection(title: "账号") {
                NavigationLink {
                    AccountDetailView()
                } label: {
                    HStack(spacing: 14) {
                        AccountAvatar(email: state.appleID, size: 56)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(AccountDisplay.maskedEmail(state.appleID))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(accountSubtitle)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        chevron
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        } else {
            SettingsSection(
                title: "账号",
                footer: "密码只存本机钥匙串，登录走 SRP 协议，明文不发送。建议用小号，别用主账号。登录前关掉代理/VPN，代理出口慢或被苹果风控会一直超时。"
            ) {
                TextField("Apple ID 邮箱", text: appleID)
                    .keyboardType(.emailAddress)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .settingsRow()
                rowDivider
                SecureField("密码", text: $password)
                    .settingsRow()
                rowDivider
                Button {
                    Task {
                        await state.login(appleID: state.appleID, password: password)
                        password = ""
                    }
                } label: {
                    Text(state.loginProgress ?? (state.isLoggingIn ? "登录中…" : "登录"))
                        .fontWeight(.semibold)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .settingsRow()
                }
                .buttonStyle(.plain)
                .foregroundStyle(loginDisabled ? Color.secondary : Color.blue)
                .disabled(loginDisabled)
            }
        }
    }

    private var loginDisabled: Bool {
        state.appleID.isEmpty || password.isEmpty || state.isLoggingIn
    }

    private var accountSubtitle: String {
        switch state.team?.type {
        case .free: return "免费开发者账号 · 已登录"
        case .individual: return "个人开发者账号 · 已登录"
        case .organization: return "组织开发者账号 · 已登录"
        case .unknown, nil: return "开发者账号 · 已登录"
        }
    }

    // MARK: - 快捷指令（5.5：通知上面）

    private var shortcutsSection: some View {
        SettingsSection(title: "快捷指令") {
            HStack {
                rowLabel("一键续签", "bolt.circle")
                Spacer()
                Text("已登记")
                    .foregroundStyle(.secondary)
            }
            .settingsRow()
            rowDivider
            NavigationLink {
                ShortcutGuideView()
            } label: {
                HStack {
                    rowLabel("自动化设置说明", "clock.badge")
                    Spacer()
                    chevron
                }
                .settingsRow()
            }
            .buttonStyle(.plain)
            rowDivider
            smallPrint("在系统「快捷指令」自动化里设定时运行，选 Luna 的「一键续签」。")
        }
    }

    // MARK: - 通知

    private var notificationSection: some View {
        SettingsSection(title: "通知") {
            Toggle(isOn: $notifyRenewal) { rowLabel("续签结果通知", "bell") }
                .settingsRow()
            rowDivider
            Toggle(isOn: $notifyExpiry) { rowLabel("到期前提醒", "calendar.badge.clock") }
                .settingsRow()
        }
        .onChange(of: notifyRenewal) { _, on in
            if on { requestNotificationPermission { if notifyRenewal != $0 { notifyRenewal = $0 } } }
        }
        .onChange(of: notifyExpiry) { _, on in
            if on { requestNotificationPermission { if notifyExpiry != $0 { notifyExpiry = $0 } } }
        }
    }

    /// 打开开关时申请系统通知权限；被拒就把开关拨回去，不留假开状态。
    private func requestNotificationPermission(apply: @escaping (Bool) -> Void) {
        UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
                DispatchQueue.main.async { apply(granted) }
            }
    }

    // MARK: - 存储清理

    private var storageSection: some View {
        SettingsSection(title: "存储清理") {
            NavigationLink {
                StorageCleanupView(totalBytes: $storageBytes)
            } label: {
                HStack {
                    rowLabel("当前占用", "internaldrive")
                    Spacer()
                    Text(storageBytes.map { StorageCleanup.formatMB($0) } ?? "计算中")
                        .foregroundStyle(.secondary)
                    chevron
                }
                .settingsRow()
            }
            .buttonStyle(.plain)
            rowDivider
            smallPrint("统计缓存、残留安装包与日志占用，可分别清理，不影响已签应用。")
        }
    }

    private func refreshStorageTotal() async {
        let breakdown = await Task.detached(priority: .utility) {
            StorageCleanup.breakdown()
        }.value
        storageBytes = breakdown.total
    }

    // MARK: - 日志诊断

    private var logSection: some View {
        SettingsSection(title: "日志诊断") {
            NavigationLink {
                SettingsLogView()
            } label: {
                HStack {
                    rowLabel("查看日志", "doc.text")
                    Spacer()
                    chevron
                }
                .settingsRow()
            }
            .buttonStyle(.plain)
            rowDivider
            smallPrint("每次操作自动记一个日志文件，点开查看，可导出用于问题排查。")
        }
    }

    // MARK: - 关于

    private var aboutSection: some View {
        SettingsSection(title: "关于") {
            NavigationLink {
                AboutDetailView()
            } label: {
                HStack {
                    rowLabel("当前版本", "info.circle")
                    Spacer()
                    Text("Luna 版本 \(LunaVersion.marketing)")
                        .foregroundStyle(.secondary)
                    chevron
                }
                .settingsRow()
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - 共用小件

    private func smallPrint(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
    }

    private func rowLabel(_ title: String, _ symbol: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).foregroundStyle(.blue).frame(width: 24)
            Text(title).foregroundStyle(.primary)
        }
    }

    private var chevron: some View {
        Image(systemName: "chevron.right")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.tertiary)
    }

    private var rowDivider: some View {
        Divider().padding(.leading, 16)
    }

    private func actionRow(_ title: String, color: Color,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .frame(maxWidth: .infinity, alignment: .leading)
                .settingsRow()
        }
        .buttonStyle(.plain)
        .foregroundStyle(color)
    }
}

// MARK: - 账号详情

/// 账号展示共用：脱敏邮箱 li••••@icloud.com（前两位 + •••• + @域名）、
/// 头像首字母/数字大写、紫色圆角方形头像（详情大图与切换列表小图同款）。
private enum AccountDisplay {
    static func maskedEmail(_ email: String) -> String {
        let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "—" }
        let parts = trimmed.split(separator: "@", maxSplits: 1)
        guard parts.count == 2 else { return "\(trimmed.prefix(2))••••" }
        return "\(parts[0].prefix(2))••••@\(parts[1])"
    }

    static func avatarLetter(_ email: String) -> String {
        email.first(where: { $0.isLetter || $0.isNumber })
            .map { String($0).uppercased() } ?? "L"
    }
}

private struct AccountAvatar: View {
    let email: String
    var size: CGFloat = 112

    var body: some View {
        Text(AccountDisplay.avatarLetter(email))
            .font(.system(size: size * 0.42, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(
                LinearGradient(
                    colors: [Color(red: 0.38, green: 0.30, blue: 0.98),
                             Color(red: 0.29, green: 0.19, blue: 0.90)],
                    startPoint: .topLeading, endPoint: .bottomTrailing),
                in: RoundedRectangle(cornerRadius: size * 0.25, style: .continuous))
    }
}

/// 账号详情（定版 v7）：大头像 + 脱敏邮箱 + 账号类型副标题，
/// 「账号状态」小灰字在白卡外，退出登录单独一张白卡，说明在卡下，
/// 其下是切换账号列表与添加账号入口。
private struct AccountDetailView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header
                statusSection
                logoutCard
                explanation
                switchSection
            }
            .padding(.horizontal, 16)
            .padding(.top, 36)
            .padding(.bottom, 96)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Apple ID")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(false)
        .background(InteractivePopEnabler())
        .task {
            await state.checkLoginStatus()
            await state.refreshDeviceName()
            // 签名名额靠已读应用列表算，没读过才补读一次
            if !state.hasLoadedApps {
                await state.refreshApps()
            }
        }
    }

    // MARK: 头部

    private var header: some View {
        VStack(spacing: 0) {
            AccountAvatar(email: state.appleID)
            Text(AccountDisplay.maskedEmail(state.appleID))
                .font(.system(size: 28, weight: .bold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .padding(.top, 22)
            Text(subtitleText)
                .font(.system(size: 16))
                .foregroundStyle(.secondary)
                .padding(.top, 6)
        }
        .frame(maxWidth: .infinity)
    }

    private var subtitleText: String {
        switch state.team?.type {
        case .free: return "免费开发者账号"
        case .individual: return "个人开发者账号"
        case .organization: return "组织开发者账号"
        case .unknown, nil: return "开发者账号"
        }
    }

    // MARK: 账号状态

    private var statusSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel("账号状态")
            VStack(spacing: 0) {
                valueRow("登录时间", loginTimeText)
                rowDivider()
                valueRow("账号类型", accountTypeText)
                rowDivider()
                valueRow("签名名额", quotaText)
                rowDivider()
                valueRow("设备名", state.deviceName.isEmpty ? "—" : state.deviceName)
                rowDivider()
                Button {
                    Task { await state.checkLoginStatus() }
                } label: {
                    valueRow("登录状态", loginStatusText, valueColor: loginStatusColor)
                }
                .buttonStyle(.plain)
            }
            .settingsCard()
        }
        .padding(.top, 34)
    }

    /// 6.6：登录状态真检测结果文案，点这一行可重新检测。
    private var loginStatusText: String {
        switch state.loginStatus {
        case .unknown: return "点此检测"
        case .checking: return "检测中…"
        case .valid: return "正常"
        case .expired: return "已失效，请重新登录"
        case .unreachable: return "无法确认（网络不通）"
        }
    }

    private var loginStatusColor: Color {
        switch state.loginStatus {
        case .valid: return .green
        case .expired: return .red
        case .unknown, .checking, .unreachable: return .secondary
        }
    }

    private var loginTimeText: String {
        guard let loginDate = state.loginDate else { return "—" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日 HH:mm"
        return formatter.string(from: loginDate)
    }

    private var accountTypeText: String {
        switch state.team?.type {
        case .free: return "免费（7 天签名）"
        case .individual: return "个人"
        case .organization: return "组织"
        case .unknown, nil: return "—"
        }
    }

    private var quotaText: String {
        switch state.team?.type {
        case .free: return "\(state.signingSlotsUsed) / 3 已用"
        case .individual, .organization: return "不限"
        case .unknown, nil: return "—"
        }
    }

    // MARK: 退出登录与说明

    private var logoutCard: some View {
        Button {
            state.logout()
            dismiss()
        } label: {
            Text("退出登录")
                .font(.headline)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 56)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.red)
        .settingsCard()
        .padding(.top, 18)
    }

    private var explanation: some View {
        Text("密码只用于向 Apple 申请签名证书，保存在本机钥匙串，不会上传到任何服务器。建议使用专用 Apple ID，并开启双重认证（需使用 App 专用密码）。")
            .font(.system(size: 14))
            .foregroundStyle(.secondary)
            .lineSpacing(6)
            .padding(.horizontal, 4)
            .padding(.top, 14)
    }

    // MARK: 切换账号

    private var switchSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel("切换账号")
            VStack(spacing: 0) {
                ForEach(state.accounts, id: \.self) { email in
                    accountRow(email)
                    rowDivider(paddingLeading: 66)
                }
                NavigationLink {
                    AddAccountView()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "plus.circle")
                            .font(.title3)
                            .foregroundStyle(.blue)
                            .frame(width: 38, height: 38)
                        Text("添加账号")
                            .foregroundStyle(.primary)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .settingsRow()
                }
                .buttonStyle(.plain)
            }
            .settingsCard()
        }
        .padding(.top, 28)
    }

    private func accountRow(_ email: String) -> some View {
        let isCurrent = email == state.currentAccountID
        return Button {
            let wasCurrent = isCurrent
            if state.switchAccount(email), !wasCurrent {
                Task { await state.refreshApps() }
            }
        } label: {
            HStack(spacing: 12) {
                AccountAvatar(email: email, size: 38)
                Text(AccountDisplay.maskedEmail(email))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer()
                if isCurrent {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.blue)
                }
            }
            .settingsRow()
        }
        .buttonStyle(.plain)
    }

    // MARK: 共用小件

    private func sectionLabel(_ title: String) -> some View {
        Text(title)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .padding(.leading, 16)
    }

    private func valueRow(_ title: String, _ value: String,
                          valueColor: Color = .primary) -> some View {
        HStack {
            Text(title)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .foregroundStyle(valueColor)
                .multilineTextAlignment(.trailing)
        }
        .settingsRow()
    }

    private func rowDivider(paddingLeading: CGFloat = 16) -> some View {
        Divider().padding(.leading, paddingLeading)
    }
}

// MARK: - 添加账号

/// 添加账号：邮箱 + 密码登录，成功（当前账号变成输入的那个）自动返回详情页。
private struct AddAccountView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @State private var email = ""
    @State private var password = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                SettingsSection(
                    title: "Apple ID",
                    footer: "登录成功后会切换到这个账号。建议使用专用 Apple ID，并开启双重认证（需使用 App 专用密码）。"
                ) {
                    TextField("Apple ID 邮箱", text: $email)
                        .keyboardType(.emailAddress)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .settingsRow()
                    Divider().padding(.leading, 16)
                    SecureField("密码", text: $password)
                        .settingsRow()
                }

                VStack(alignment: .leading, spacing: 12) {
                    Button {
                        Task { await addAccount() }
                    } label: {
                        Text("登录")
                            .fontWeight(.semibold)
                            .frame(maxWidth: .infinity)
                            .settingsRow()
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(loginDisabled ? Color.secondary : Color.blue)
                    .disabled(loginDisabled)
                    .settingsCard()

                    if state.isLoggingIn {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text(state.loginProgress ?? "登录中…")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        .padding(.horizontal, 16)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 96)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("添加账号")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var normalizedEmail: String {
        email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var loginDisabled: Bool {
        normalizedEmail.isEmpty || password.isEmpty || state.isLoggingIn
    }

    private func addAccount() async {
        let entered = normalizedEmail
        await state.login(appleID: entered, password: password)
        password = ""
        if state.currentAccountID == entered {
            dismiss()
        }
    }
}

// MARK: - Anisette 服务器详情

struct AnisetteServerView: View {
    @AppStorage(SettingsKeys.anisetteChoice) private var choice = ""
    @State private var servers: [ServerItem] = []
    @State private var customServers: [ServerItem] = []
    @State private var newServerText = ""
    @State private var addError: String?
    @State private var isLoading = true

    private struct ServerItem: Identifiable {
        let url: URL
        var latencyMs: Int?
        var measured = false
        var id: String { url.absoluteString }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                // 自动选择固定在最上面，单独一张卡
                VStack(spacing: 0) {
                    selectRow(title: "自动选择", selected: choice.isEmpty) {
                        choice = ""
                    }
                }
                .settingsCard()

                // 6.3 自定义服务器：自己填地址添加，选中后登录固定用它，
                // 和公共列表手动选择同一条登录路径（AccountService.manualServer）
                VStack(alignment: .leading, spacing: 8) {
                    Text("自定义服务器")
                        .font(.footnote).foregroundStyle(.secondary)
                        .padding(.leading, 16)
                    VStack(spacing: 0) {
                        ForEach(customServers) { server in
                            if server.id != customServers.first?.id { rowDivider }
                            HStack(spacing: 8) {
                                Button {
                                    choice = server.url.absoluteString
                                } label: {
                                    HStack(spacing: 10) {
                                        Text(server.url.host ?? server.url.absoluteString)
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Spacer()
                                        Text(latencyText(server))
                                            .foregroundStyle(.secondary)
                                        Image(systemName: "checkmark")
                                            .font(.body.weight(.semibold))
                                            .foregroundStyle(.blue)
                                            .opacity(choice == server.url.absoluteString ? 1 : 0)
                                            .frame(width: 20)
                                    }
                                }
                                .buttonStyle(.plain)
                                .frame(maxWidth: .infinity)
                                // 6.5 删除入口做显眼：红色「删除」文字按钮固定宽度，
                                // 旧版只有小垃圾桶图标且会被左侧按钮挤出卡片，看不见
                                Button(role: .destructive) {
                                    removeCustomServer(server)
                                } label: {
                                    Text("删除")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.red)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
                                        .background(Color.red.opacity(0.1), in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .fixedSize()
                                .accessibilityLabel("删除自定义服务器")
                            }
                            .settingsRow()
                        }
                        if !customServers.isEmpty { rowDivider }
                        HStack(spacing: 10) {
                            Image(systemName: "plus.circle")
                                .foregroundStyle(.blue)
                            TextField("填服务器地址，如 ani.example.com", text: $newServerText)
                                .keyboardType(.URL)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .onSubmit { addCustomServer() }
                            Button("添加") { addCustomServer() }
                                .disabled(newServerText.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                        .settingsRow()
                    }
                    .settingsCard()

                    if let addError {
                        Text(addError)
                            .font(.caption).foregroundStyle(.red)
                            .padding(.horizontal, 16)
                    }
                    Text("自己添加的服务器，添加后自动选中，点行尾「删除」可移除。地址不对或服务器不可用时登录会失败，改回自动选择即可。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("公共服务器")
                        .font(.footnote).foregroundStyle(.secondary)
                        .padding(.leading, 16)
                    VStack(spacing: 0) {
                        if isLoading && servers.isEmpty {
                            HStack(spacing: 10) {
                                ProgressView()
                                Text("正在拉取服务器列表…")
                                    .foregroundStyle(.secondary)
                                Spacer()
                            }
                            .settingsRow()
                        } else if servers.isEmpty {
                            Text("没拉到服务器列表，检查网络后返回重试。")
                                .foregroundStyle(.secondary)
                                .settingsRow()
                        }
                        ForEach(servers) { server in
                            if server.id != servers.first?.id { rowDivider }
                            selectRow(
                                title: server.url.host ?? server.url.absoluteString,
                                trailing: latencyText(server),
                                selected: choice == server.url.absoluteString
                            ) {
                                choice = server.url.absoluteString
                            }
                        }
                    }
                    .settingsCard()

                    Text("手动选了登录就固定用那台，不自动换；已登录账号的续签刷新沿用登录时那台，重新登录后生效。服务器看不到你的 Apple ID 和密码。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 96)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Anisette 服务器")
        .navigationBarTitleDisplayMode(.inline)
        .task { await loadAndMeasure() }
    }

    private func latencyText(_ server: ServerItem) -> String {
        if let ms = server.latencyMs { return "\(ms) ms" }
        return server.measured ? "不可达" : "测速中…"
    }

    private func selectRow(title: String, trailing: String? = nil,
                           selected: Bool,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Text(title)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer()
                if let trailing {
                    Text(trailing)
                        .foregroundStyle(.secondary)
                }
                // 勾位固定宽度，选中/未选中行高和右边缘不跳
                Image(systemName: "checkmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.blue)
                    .opacity(selected ? 1 : 0)
                    .frame(width: 20)
            }
            .settingsRow()
        }
        .buttonStyle(.plain)
    }

    private var rowDivider: some View {
        Divider().padding(.leading, 16)
    }

    /// 6.3 添加自定义服务器：没写协议自动补 https，只认 https+域名，
    /// 添加后自动选中（登录固定用它）并测速；重复添加只选中已有那条。
    private func addCustomServer() {
        var text = newServerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if !text.lowercased().hasPrefix("http://"), !text.lowercased().hasPrefix("https://") {
            text = "https://" + text
        }
        while text.hasSuffix("/") { text.removeLast() }
        guard let url = URL(string: text), url.scheme == "https",
              let host = url.host, host.contains(".") else {
            addError = "地址不对，要填 https 服务器地址，如 https://ani.example.com"
            return
        }
        addError = nil
        newServerText = ""
        if let existing = customServers.first(where: { $0.url.absoluteString == url.absoluteString }) {
            choice = existing.url.absoluteString
            return
        }
        customServers.append(ServerItem(url: url))
        persistCustomServers()
        choice = url.absoluteString
        Task {
            let ms = await Self.measureLatency(url)
            if let index = customServers.firstIndex(where: { $0.url == url }) {
                customServers[index].latencyMs = ms
                customServers[index].measured = true
            }
        }
    }

    private func removeCustomServer(_ server: ServerItem) {
        customServers.removeAll { $0.id == server.id }
        persistCustomServers()
        // 删掉的正是当前选择：回自动选择，别留一个不存在的固定服务器
        if choice == server.url.absoluteString { choice = "" }
    }

    private func persistCustomServers() {
        UserDefaults.standard.set(customServers.map(\.url.absoluteString),
                                  forKey: SettingsKeys.anisetteCustom)
    }

    private func loadAndMeasure() async {
        let savedCustom = UserDefaults.standard.stringArray(forKey: SettingsKeys.anisetteCustom) ?? []
        customServers = savedCustom.compactMap { URL(string: $0) }.map { ServerItem(url: $0) }
        for server in customServers {
            Task {
                let ms = await Self.measureLatency(server.url)
                if let index = customServers.firstIndex(where: { $0.id == server.id }) {
                    customServers[index].latencyMs = ms
                    customServers[index].measured = true
                }
            }
        }
        let urls = await AccountService.fetchServerURLs()
        var seen = Set<String>()
        servers = urls.filter { seen.insert($0.absoluteString).inserted }
            .map { ServerItem(url: $0) }
        isLoading = false
        // 并发测速，结果回来一个更新一个
        await withTaskGroup(of: (String, Int?).self) { group in
            for server in servers {
                group.addTask {
                    (server.id, await Self.measureLatency(server.url))
                }
            }
            for await (id, ms) in group {
                if let index = servers.firstIndex(where: { $0.id == id }) {
                    servers[index].latencyMs = ms
                    servers[index].measured = true
                }
            }
        }
    }

    /// HEAD 请求计时；任何 HTTP 应答都算通，传输错误/超时算不可达。
    private static func measureLatency(_ url: URL) async -> Int? {
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 5
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let started = Date()
        do {
            _ = try await URLSession.shared.data(for: request)
            return Int(Date().timeIntervalSince(started) * 1000)
        } catch {
            return nil
        }
    }
}

// MARK: - 存储清理

/// 三类可清理占用。续签用的缓存 IPA 在 Application Support/IPAs，
/// 绝不在清理范围内——删了就续不了签；这里只碰 Caches、临时目录
/// 里的残留 .ipa 和诊断日志文件。
private enum StorageCleanup {
    struct Breakdown: Sendable {
        var cache: Int64 = 0
        var residualIPA: Int64 = 0
        var logs: Int64 = 0
        var total: Int64 { cache + residualIPA + logs }
    }

    static func formatMB(_ bytes: Int64) -> String {
        String(format: "%.1f MB", Double(bytes) / 1_000_000)
    }

    static func breakdown() -> Breakdown {
        Breakdown(cache: size(of: cacheURLs()),
                  residualIPA: size(of: residualIPAURLs()),
                  logs: DiagLog.totalBytes)
    }

    static func clearCache() { remove(cacheURLs()) }
    static func clearResidualIPA() { remove(residualIPAURLs()) }
    static func clearLogs() { DiagLog.clear() }

    // MARK: 路径

    private static var cachesDir: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    }

    /// 临时目录顶层的 .ipa：导入/下载/签名留下的残留安装包
    private static func residualIPAURLs() -> [URL] {
        let tmp = FileManager.default.temporaryDirectory
        let items = (try? FileManager.default.contentsOfDirectory(
            at: tmp, includingPropertiesForKeys: nil)) ?? []
        return items.filter { $0.pathExtension.lowercased() == "ipa" }
    }

    /// Caches 全部内容 + 临时目录里非 .ipa 的顶层项（解包工作目录等）
    private static func cacheURLs() -> [URL] {
        let fm = FileManager.default
        let caches = (try? fm.contentsOfDirectory(
            at: cachesDir, includingPropertiesForKeys: nil)) ?? []
        let tmpItems = (try? fm.contentsOfDirectory(
            at: fm.temporaryDirectory, includingPropertiesForKeys: nil)) ?? []
        return caches + tmpItems.filter { $0.pathExtension.lowercased() != "ipa" }
    }

    // MARK: 统计与删除

    private static func size(of urls: [URL]) -> Int64 {
        urls.reduce(0) { $0 + size(of: $1) }
    }

    private static func size(of url: URL) -> Int64 {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return 0 }
        if !isDirectory.boolValue { return fileSize(url) }
        var total: Int64 = 0
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .fileSizeKey, .isRegularFileKey]
        if let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: keys) {
            for case let file as URL in enumerator {
                total += fileSize(file)
            }
        }
        return total
    }

    private static func fileSize(_ url: URL) -> Int64 {
        let values = try? url.resourceValues(
            forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey])
        if let allocated = values?.totalFileAllocatedSize { return Int64(allocated) }
        return Int64(values?.fileSize ?? 0)
    }

    private static func remove(_ urls: [URL]) {
        for url in urls {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

private struct StorageCleanupView: View {
    @Environment(AppState.self) private var state
    @Binding var totalBytes: Int64?
    @State private var breakdown: StorageCleanup.Breakdown?
    @State private var isClearing = false

    /// 签名/安装进行中临时目录在用，不许清
    private var busy: Bool {
        state.busyProgress != nil || state.busyMessage != nil || isClearing
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                VStack(spacing: 0) {
                    clearRow("缓存", bytes: breakdown?.cache) {
                        await clear { StorageCleanup.clearCache() }
                    }
                    rowDivider
                    clearRow("残留安装包", bytes: breakdown?.residualIPA) {
                        await clear { StorageCleanup.clearResidualIPA() }
                    }
                    rowDivider
                    clearRow("日志", bytes: breakdown?.logs) {
                        await clear { StorageCleanup.clearLogs() }
                    }
                }
                .settingsCard()

                Text("清理不影响已签应用，也不删除续签所需的安装包。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 96)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("存储清理")
        .navigationBarTitleDisplayMode(.inline)
        .task { await refresh() }
    }

    private func clearRow(_ title: String, bytes: Int64?,
                          action: @escaping () async -> Void) -> some View {
        HStack(spacing: 12) {
            Text(title)
            Spacer()
            Text(bytes.map { StorageCleanup.formatMB($0) } ?? "计算中")
                .foregroundStyle(.secondary)
            Button("清理") { Task { await action() } }
                .buttonStyle(.plain)
                .foregroundStyle(clearDisabled(bytes) ? Color.secondary : Color.blue)
                .disabled(clearDisabled(bytes))
        }
        .settingsRow()
    }

    private func clearDisabled(_ bytes: Int64?) -> Bool {
        busy || (bytes ?? 0) == 0
    }

    private func clear(_ work: @escaping () -> Void) async {
        isClearing = true
        await Task.detached(priority: .utility) { work() }.value
        isClearing = false
        await refresh()
    }

    private func refresh() async {
        let result = await Task.detached(priority: .utility) {
            StorageCleanup.breakdown()
        }.value
        breakdown = result
        totalBytes = result.total
    }

    private var rowDivider: some View {
        Divider().padding(.leading, 16)
    }
}

// MARK: - 日志诊断详情

/// 日志文件列表（5.1）：每次操作自动记一个文件，这里只列元数据，
/// 进页面不读内容、不卡。点开看单个文件，可导出分享；左滑删单个。
private struct SettingsLogView: View {
    @State private var files: [DiagLog.LogFile] = []
    @State private var loaded = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                if loaded && files.isEmpty {
                    Text("暂无日志。导入或续签一次后，这里会有记录。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .settingsRow()
                        .settingsCard()
                } else {
                    VStack(spacing: 0) {
                        ForEach(files) { file in
                            NavigationLink {
                                LogFileDetailView(file: file)
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "doc.text")
                                        .foregroundStyle(.blue)
                                        .frame(width: 24)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(file.title)
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Text("\(dateText(file.date)) · \(sizeText(file.bytes))")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                                .settingsRow()
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                ShareLink(item: file.url) {
                                    Label("导出日志", systemImage: "square.and.arrow.up")
                                }
                                Button(role: .destructive) {
                                    DiagLog.delete(file)
                                    files.removeAll { $0.id == file.id }
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                            if file.id != files.last?.id {
                                Divider().padding(.leading, 52)
                            }
                        }
                    }
                    .settingsCard()

                    Button(role: .destructive) {
                        DiagLog.clear()
                        files = []
                    } label: {
                        Text("清空全部日志")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .settingsRow()
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.red)
                    .settingsCard()
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 96)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("日志诊断")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            files = await Task.detached(priority: .utility) { DiagLog.files() }.value
            loaded = true
        }
    }

    private func dateText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日 HH:mm"
        return formatter.string(from: date)
    }

    private func sizeText(_ bytes: Int64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return String(format: "%.1f KB", Double(bytes) / 1024) }
        return String(format: "%.1f MB", Double(bytes) / 1_048_576)
    }
}

/// 单个日志文件：按行懒加载列表（大文件也不整块排版卡死），右上导出分享。
private struct LogFileDetailView: View {
    let file: DiagLog.LogFile
    @State private var lines: [String] = []

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(line.isEmpty ? " " : line)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(file.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                ShareLink(item: file.url) {
                    Image(systemName: "square.and.arrow.up")
                }
            }
        }
        .task {
            let content = await Task.detached(priority: .utility) { DiagLog.read(file) }.value
            lines = content.components(separatedBy: "\n")
        }
    }
}

/// 恢复系统右滑返回：自定义返回按钮会关掉 interactivePopGesture，
/// 这里显式重新打开并清掉 delegate（账号页 5.1）。
private struct InteractivePopEnabler: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UIViewController {
        EnablerController()
    }
    func updateUIViewController(_ controller: UIViewController, context: Context) {}

    private final class EnablerController: UIViewController {
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            navigationController?.interactivePopGestureRecognizer?.isEnabled = true
            navigationController?.interactivePopGestureRecognizer?.delegate = nil
        }
    }
}

/// 自动化引导：系统不让 App 直接建个人自动化（触发器必须用户手动建），
/// 这里把步骤写全，自动化里搜 Luna 选已登记的「一键续签」。
private struct ShortcutGuideView: View {
    @Environment(\.openURL) private var openURL

    private let steps: [(String, String)] = [
        ("打开自动化", "打开系统「快捷指令」，切到「自动化」，点右上角 +。"),
        ("选触发时间", "选「特定时间」，设一个每天的时间（比如早上 9 点），重复选「每天」，选「立即运行」，关掉「运行时通知」。"),
        ("选要运行的指令", "点「新建空白自动化」→「添加操作」，搜 Luna 选「一键续签」。"),
        ("完成", "点右上角完成。以后每天到点自动续签，锁屏也能跑；结果看 Luna 的续签通知。"),
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                SettingsSection(title: "定时自动续签") {
                    ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                        HStack(alignment: .top, spacing: 12) {
                            Text("\(index + 1)")
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(.blue)
                                .frame(width: 24, height: 24)
                                .background(Color.blue.opacity(0.12), in: Circle())
                            VStack(alignment: .leading, spacing: 4) {
                                Text(step.0).foregroundStyle(.primary)
                                Text(step.1)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        if index < steps.count - 1 {
                            Divider().padding(.leading, 52)
                        }
                    }
                }
                Button {
                    if let url = URL(string: "shortcuts://") { openURL(url) }
                } label: {
                    Text("打开快捷指令")
                        .font(.body.weight(.medium))
                        .foregroundStyle(.blue)
                        .frame(maxWidth: .infinity)
                        .frame(height: 56)
                        .background(Color.blue.opacity(0.12),
                                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
                Text("系统不让 App 直接创建自动化，触发时间只能手动建这一次；建好后不用再管。续签时会打开 Luna 走一键续签；需要个人热点时按 Luna 提示开。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 96)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("自动化设置说明")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 关于页（Li 定版截图）：居中图标 + Luna + 版本，下接介绍卡与检查更新。
/// Luna 无公开在线更新源，检查更新不做假联网/假进度，直接如实提示已是最新。
private struct AboutDetailView: View {
    @State private var showLatest = false

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                Image("LunaIcon")
                    .resizable()
                    .frame(width: 96, height: 96)
                    .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                    .padding(.top, 48)

                Text("Luna")
                    .font(.title.weight(.bold))
                    .padding(.top, 20)

                Text("版本 \(LunaVersion.marketing) (\(LunaVersion.build))")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.top, 8)

                Text("为自己做的 iOS 签名 / 续签工具：直连免 Wi-Fi 续签、导入 IPA、应用源、证书互通、JIT 与插件注入。")
                    .font(.body)
                    .lineSpacing(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
                    .background(Color(.systemBackground),
                                in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .padding(.top, 36)

                Button {
                    showLatest = true
                } label: {
                    Text("检查更新")
                        .font(.body.weight(.medium))
                        .foregroundStyle(.blue)
                        .frame(maxWidth: .infinity)
                        .frame(height: 56)
                        .background(Color.blue.opacity(0.12),
                                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
                .padding(.top, 20)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 96)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("关于")
        .navigationBarTitleDisplayMode(.inline)
        .alert("已是最新版本", isPresented: $showLatest) {
            Button("好", role: .cancel) {}
        } message: {
            Text("Luna 版本 \(LunaVersion.marketing) (\(LunaVersion.build))")
        }
    }
}

// MARK: - 卡片组件

/// 一组设置：小灰字标签在卡片外左上，白卡在下，可选小字说明在卡外下方。
private struct SettingsSection<Content: View>: View {
    let title: String
    var footer: String?
    var footerOneLine = false
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.leading, 16)
            VStack(spacing: 0) { content() }
                .settingsCard()
            if let footer {
                Text(footer)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(footerOneLine ? 1 : nil)
                    .minimumScaleFactor(footerOneLine ? 0.75 : 1)
                    .padding(.horizontal, 16)
            }
        }
    }
}

private extension View {
    /// 白卡：浅色模式纯白，深色模式跟随系统二级背景
    func settingsCard() -> some View {
        background(Color(.systemBackground),
                   in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    /// 卡内一行：左右 16、最小高 52，整行可点
    func settingsRow() -> some View {
        padding(.horizontal, 16)
            .frame(minHeight: 52)
            .contentShape(Rectangle())
    }
}
