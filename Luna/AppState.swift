import Foundation
import Observation
import SideSign
import UIKit

@MainActor
@Observable
final class AppState {
    /// 5.2：快捷指令与界面共用同一实例，避免两份状态各跑各的。
    static let shared = AppState()
    // 账号（3.7 多账号：账号键 = 去空格小写邮箱，见 AccountKey）
    /// 当前账号邮箱（登录表单绑定它；登录/切换成功后同步为当前账号键）
    var appleID: String = UserDefaults.standard.string(forKey: "appleID") ?? ""
    /// 已保存账号键列表（添加顺序），持久化 luna.accounts
    var accounts: [String] = UserDefaults.standard.stringArray(forKey: "luna.accounts") ?? [] {
        didSet { UserDefaults.standard.set(accounts, forKey: "luna.accounts") }
    }
    /// 当前账号键，持久化 luna.currentAccount；无账号时 nil
    var currentAccountID: String? = UserDefaults.standard.string(forKey: "luna.currentAccount") {
        didSet {
            if let currentAccountID {
                UserDefaults.standard.set(currentAccountID, forKey: "luna.currentAccount")
            } else {
                UserDefaults.standard.removeObject(forKey: "luna.currentAccount")
            }
        }
    }
    var accountName: String?
    var team: Team? { didSet { persistLogin() } }
    var session: Session? { didSet { persistLogin() } }
    private var account: Account?
    /// 恢复/切换/登录提交期间禁止 persistLogin 落盘：
    /// 那时 session/team 与 currentAccountID 可能暂时不属于同一账号，
    /// 写下去就会把 A 的会话存到 B 的键下（串账号）。
    @ObservationIgnored private var suppressPersist = false
    var anisetteServer: String?
    var isLoggingIn = false
    var loginProgress: String?

    /// 设备名：缓存 luna.deviceName，refreshDeviceName() 从设备读到真名后更新；
    /// 没缓存时用 UIDevice.current.name 兜底（iOS 16+ 多半只是「iPhone」）。
    var deviceName: String = {
        let cached = UserDefaults.standard.string(forKey: "luna.deviceName") ?? ""
        return cached.isEmpty ? UIDevice.current.name : cached
    }()

    /// 从设备读真名并缓存。没导入配对文件不连设备，直接返回。
    func refreshDeviceName() async {
        guard PairingStore.isImported else { return }
        guard let name = try? await DeviceService.deviceName() else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        deviceName = trimmed
        UserDefaults.standard.set(trimmed, forKey: "luna.deviceName")
    }

    // 设备/应用
    var pairingDescription: String?
    var installedApps: [InstalledApp] = []
    var isLoadingApps = false
    /// 列表成功读过一次后，tab 切回来不自动重读
    var hasLoadedApps = false
    private var isRefreshingAll = false
    var busyMessage: String?
    /// 可视化进度浮层（签名/续签流水线用）：阶段+进度条+百分比+已耗时
    var busyProgress: BusyProgress?
    /// 3.6 方形环进度：正在续签的应用 / 结果（true 绿 false 红）
    var renewingBundleID: String?
    var renewFraction: Double = 0
    var renewResult: [String: Bool] = [:]
    /// 4.6 失败先弹弹窗、关弹窗后再走红环（Li 定）：失败的应用先记这里，
    /// RootView 弹窗点「好/复制详情」时 applyPendingFailureRings() 落红环。
    var pendingFailureRings: Set<String> = []
    /// 4.6 JIT 真启用状态（本会话，关应用失效不落盘）
    var jitEnabledIDs: Set<String> = []
    /// 4.8 主页安装中临时行：新导入/源安装（非续签）时显示名称+阶段+进度，装完消失。
    /// 5.8：应用源下载进度百分比（SourceApp.id → 0...100），源详情按钮显示
    var sourceDownloadPercent: [String: Int] = [:]
    /// 5.8：应用源下载已下/总大小文案（SourceApp.id → 文案），源详情行内显示
    var sourceDownloadDetail: [String: String] = [:]
    var installingName: String?
    var installingStage: String = ""
    var installingFraction: Double = 0
    var jitBusyID: String?
    /// 5.2 扩展选择弹窗（RootView 呈现）：带扩展的 IPA 首次签名时问，
    /// 选完记住，下次同应用不再问。
    var extensionPrompt: ExtensionPrompt?
    private var extensionContinuation: CheckedContinuation<SigningService.ExtensionPolicy?, Never>?
    struct ExtensionPrompt {
        let appName: String
        let extensionNames: [String]
        var appIDCount: Int { extensionNames.count + 1 }
    }
    func submitExtensionChoice(_ policy: SigningService.ExtensionPolicy?) {
        extensionPrompt = nil
        extensionContinuation?.resume(returning: policy)
        extensionContinuation = nil
    }
    /// 已停用应用（5.2 停用保数据）
    var deactivatedApps: [DeactivatedApp] = []
    /// 6.3 待签名的导入（主页 + 导入 / 文件 App 分享进来共用）：
    /// 先弹改名/换图标确认页，点开始签名才进流水线。
    var pendingImport: PendingImport?
    struct PendingImport: Identifiable {
        let id = UUID()
        let url: URL
        let bundleID: String
        let name: String
    }
    /// 6.3 非错误提示（如分享导入插件成功），RootView 弹窗呈现。
    var noticeMessage: String?

    /// 6.3 分享导入：文件 App 里把 .ipa/.dylib 分享/打开到 Luna。
    /// IPA 进改名确认页再签名；dylib 直接进插件库。
    func handleIncomingFile(_ url: URL) {
        let ext = url.pathExtension.lowercased()
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        // 分享进来的文件在 Inbox，系统可能清理，先复制到临时目录再用
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent(url.lastPathComponent)
        try? FileManager.default.removeItem(at: dest)
        do {
            try FileManager.default.copyItem(at: url, to: dest)
        } catch {
            present(error: LunaError.message("读不到分享进来的文件：\(error.localizedDescription)"))
            return
        }
        switch ext {
        case "ipa":
            do {
                let info = try SigningService.ipaInfo(at: dest)
                pendingImport = PendingImport(url: dest, bundleID: info.bundleID, name: info.name)
            } catch {
                present(error: error)
            }
        case "dylib":
            do {
                try PluginService.importPlugin(from: dest)
                noticeMessage = "插件 \(dest.lastPathComponent) 已导入插件库，去应用详情页注入。"
            } catch {
                present(error: error)
            }
        default:
            present(error: LunaError.message("Luna 只接收 .ipa 应用包和 .dylib 插件，\(url.lastPathComponent) 不是。"))
        }
    }

    func applyPendingFailureRings() {
        for id in pendingFailureRings { renewResult[id] = false }
        pendingFailureRings = []
    }

    /// 4.6 工具页 JIT 真启用：设备隧道 debugserver attach。
    func enableJIT(app: InstalledApp) async {
        guard jitBusyID == nil else { return }
        jitBusyID = app.bundleID
        defer { jitBusyID = nil }
        do {
            try await DeviceService.enableJIT(bundleID: app.bundleID)
            jitEnabledIDs.insert(app.bundleID)
        } catch { present(error: error) }
    }

    func launchApp(_ app: InstalledApp) async {
        do { try await DeviceService.launchApp(bundleID: app.bundleID) }
        catch { present(error: error) }
    }
    /// 签名名额占用（免费账号上限 3）：优先数设备上 Luna 管理的应用，
    /// 列表还没读到时用本地缓存 IPA 数兜底，最多报 3。
    var signingSlotsUsed: Int {
        let count = hasLoadedApps
            ? installedApps.filter { $0.isManagedByLuna }.count
            : SigningService.cachedBundleIDs().count
        return min(count, 3)
    }
    /// 当前账号登录时间：每账号 luna.loginDate.<key>。
    /// 旧版 luna.loginDate（Date）/ luna.settings.loginDate（时间戳）只在
    /// 当前账号就是迁移过来的旧账号时作兜底，并已在迁移时复制到新键。
    var loginDate: Date? {
        get {
            let defaults = UserDefaults.standard
            guard let key = currentAccountID else { return nil }
            if let date = defaults.object(forKey: "luna.loginDate.\(key)") as? Date {
                return date
            }
            guard defaults.string(forKey: "luna.legacyAccountID") == key else { return nil }
            if let date = defaults.object(forKey: "luna.loginDate") as? Date {
                return date
            }
            let stamp = defaults.double(forKey: "luna.settings.loginDate")
            return stamp > 0 ? Date(timeIntervalSince1970: stamp) : nil
        }
        set {
            guard let key = currentAccountID else { return }
            if let newValue {
                UserDefaults.standard.set(newValue, forKey: "luna.loginDate.\(key)")
            } else {
                UserDefaults.standard.removeObject(forKey: "luna.loginDate.\(key)")
            }
        }
    }
    /// 3.0 取消/看门狗：代次 token 丢弃迟到结果；进度遮罩「取消」置位。
    @ObservationIgnored private var busyGeneration = 0
    @ObservationIgnored private var cancelRequested = false
    /// 3.5 重入守卫：签名流水线同一时刻只跑一条。
    @ObservationIgnored private var isSigning = false
    /// 4.3：被看门狗放弃的 detached 流水线计数。>0 时禁止切账号/登录，
    /// 防放弃的流水线按新账号全局状态写缓存/证书（串账号）。
    @ObservationIgnored private var activePipelines = 0
    /// 3.5 启动兜底：首帧先出启动画面，bootstrap 完成才进主页。
    var isReady = false
    @ObservationIgnored private var lastProgressAt = Date()
    @ObservationIgnored private var lastStage = ""

    func cancelBusy() {
        cancelRequested = true
        DiagLog.step("用户点取消", "当前阶段：\(lastStage)")
        DeviceService.cancelCurrentInstall()
    }
    /// 连接方式（设置页选择，持久化；换了下次连接自动重建隧道）
    var connectionMethod: ConnectionMethod = .current {
        didSet { ConnectionMethod.current = connectionMethod }
    }
    /// 3.1 热点提示：直连且无 Wi-Fi/热点时安装前弹出，轮询到热点地址自动继续。
    var hotspotPrompt = false
    @ObservationIgnored private var hotspotWaitCancelled = false

    func cancelHotspotWait() {
        hotspotWaitCancelled = true
        hotspotPrompt = false
        DiagLog.step("用户取消等待热点")
    }

    /// 安装/续签前检测（3.1）：直连方式下无 Wi-Fi 且无热点地址时，
    /// ff00led 纯蜂窝传大文件必卡，提示开个人热点并轮询 bridge100，
    /// 出现（或 Wi-Fi 出现）自动继续。回环方式不提示。返回 false=用户取消。
    private func waitForHotspotIfNeeded() async -> Bool {
        guard connectionMethod == .direct else { return true }
        let state = NetworkState.current()
        if state.wifiAddress != nil || state.hotspotAddress != nil {
            DiagLog.step("安装前网络检测",
                         "Wi-Fi \(state.wifiAddress ?? "无")，热点 \(state.hotspotAddress ?? "无")，走路线A")
            return true
        }
        DiagLog.step("安装前网络检测", "无 Wi-Fi 无热点，提示开个人热点并轮询")
        hotspotWaitCancelled = false
        hotspotPrompt = true
        defer { hotspotPrompt = false }
        // 最多等 10 分钟；去设置开热点时 App 进后台被挂起，
        // 回到 Luna 后轮询自动恢复检测，不用再点任何按钮。
        for _ in 0..<600 {
            if hotspotWaitCancelled { return false }
            let now = NetworkState.current()
            if let hotspot = now.hotspotAddress {
                DiagLog.ok("检测到个人热点", "\(hotspot)，自动继续")
                return true
            }
            if let wifi = now.wifiAddress {
                DiagLog.ok("检测到 Wi-Fi", "\(wifi)，自动继续")
                return true
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        DiagLog.fail("等待热点超时", "10 分钟没检测到热点/Wi-Fi")
        errorMessage = "等了 10 分钟没检测到个人热点或 Wi-Fi，已取消。开好热点再点一次。"
        return false
    }

    var errorMessage: String?
    /// 原始错误详情（英文原文），弹窗里可复制
    var errorDetail: String?
    /// 证书满弹窗是否带「撤销旧证书并重试」按钮
    var certRevokeRetryAvailable = false
    @ObservationIgnored private var pendingCertRetry: (() async -> Void)?

    // 账号证书（证书管理页列表）
    var certificates: [X509Certificate] = []
    var isLoadingCertificates = false

    func present(error: Error) {
        let raw = error.localizedDescription
        if raw.contains("503") || raw.contains("unparseable") || raw.contains("-29004")
            || raw.lowercased().contains("bad response")
            || raw.lowercased().contains("environment mismatch") {
            errorMessage = "苹果拒绝了这次 anisette 身份（环境不匹配），不是账号问题。再点一次登录会自动换身份重试。"
            errorDetail = raw
            return
        }
        if raw.lowercased().contains("session has expired") {
            errorMessage = "苹果判定会话失效，多半是登录身份的一次性密码过期。重新登录一次再导入。"
            errorDetail = raw
            return
        }
        if raw.contains("-20970") {
            errorMessage = "苹果拒绝了登录请求（-20970），这是在密码校验前回的，不一定是密码错。再点一次登录重试，还不行把详情发回来。"
            errorDetail = raw
            return
        }
        errorMessage = raw
        if let luna = error as? LunaError, luna.fullDetail != errorMessage {
            errorDetail = luna.fullDetail
        } else {
            errorDetail = raw
        }
    }

    // 双重验证弹窗桥接
    var twoFactorPrompt: String?
    private var twoFactorContinuation: CheckedContinuation<String?, Never>?

    var isLoggedIn: Bool { session != nil && team != nil }

    /// 6.6：登录状态真检测结果。旧版账号页写死「正常」，
    /// 会话在苹果那边断了也一直显示正常，误导人。
    /// 现在进账号页真查：刷新 anisette 后向苹果查团队，
    /// 查通才算正常；会话失效显示已失效；网络不通显示无法确认，
    /// 绝不拿「没查」冒充「正常」。
    enum LoginStatus: Equatable {
        case unknown        // 还没查
        case checking       // 正在查
        case valid          // 苹果那边确认会话有效
        case expired        // 会话已失效，需重新登录
        case unreachable    // 网络/服务器不通，无法确认
    }
    var loginStatus: LoginStatus = .unknown
    @ObservationIgnored private var isCheckingLogin = false

    /// 真查当前账号登录状态。签名/登录进行中不查（防和流水线抢会话）；
    /// 查的过程中切了账号，结果作废不写回。
    func checkLoginStatus() async {
        guard !isCheckingLogin, !isSigning, !isLoggingIn, activePipelines == 0 else { return }
        guard let session, let account, let key = currentAccountID else {
            loginStatus = .unknown
            return
        }
        if let expiry = session.expirationDate, expiry < Date() {
            loginStatus = .expired
            DiagLog.fail("登录状态", "会话已过有效期（\(expiry)）")
            return
        }
        isCheckingLogin = true
        loginStatus = .checking
        defer { isCheckingLogin = false }
        // 先刷新 anisette 一次性密码再查：静态复用登录时那份会被
        // 苹果判 session expired，那是 OTP 过期不是真断登录，
        // 刷新后还失效才是真失效。
        let current = await AccountService.refreshAnisette(in: session, accountID: key)
        guard currentAccountID == key else { return }
        if currentAccountID == key { self.session = current }
        do {
            _ = try await AccountService.withTimeout(seconds: 20) {
                try await DeveloperPortal.shared.fetchTeams(for: account, session: current)
            }
            guard currentAccountID == key else { return }
            loginStatus = .valid
            DiagLog.ok("登录状态", "苹果确认会话有效")
        } catch {
            guard currentAccountID == key else { return }
            if AccountService.isSessionExpired(error) {
                loginStatus = .expired
                DiagLog.fail("登录状态", "刷新 anisette 后苹果仍判会话失效，需重新登录")
            } else {
                loginStatus = .unreachable
                DiagLog.fail("登录状态", "无法确认（\(error.localizedDescription)）")
            }
        }
    }

    /// 上次退出时安装未完成（卡死强退）：本次启动清状态并跳过自动读列表。
    var recoveredFromInterruptedInstall = false

    init() {
        // 3.5：init 只做内存赋值，不读文件/钥匙串、不写日志。
        // 真机白屏停住不闪退，启动路径不能有任何同步阻塞嫌疑；
        // 重活全挪到首帧后的 bootstrap()，卡也卡在启动画面上看得见。
        busyProgress = nil
        busyMessage = nil
        hotspotPrompt = false
    }

    /// 首帧出现后调用（RootView .task）：清残留、读配对文件、恢复登录。
    /// 每步落盘日志，白屏/卡启动时日志最后一行就是卡点；
    /// 日志全空则说明进程根本没跑到 Swift 代码（库 ABI/签名 team 问题）。
    func bootstrap() {
        guard !isReady else { return }
        DiagLog.step("启动", "Luna 1.0 首帧已出，开始 bootstrap")
        NotificationService.setup()
        deactivatedApps = DeactivatedApps.list()
        if UserDefaults.standard.bool(forKey: "luna.installInProgress") {
            UserDefaults.standard.set(false, forKey: "luna.installInProgress")
            recoveredFromInterruptedInstall = true
            DiagLog.step("启动恢复", "上次安装未完成已中断，状态已清，跳过自动读列表")
        }
        if PairingStore.isImported, let data = PairingStore.loadData() {
            pairingDescription = PairingStore.describe(data: data)
            DiagLog.ok("启动", "配对文件已加载")
        } else {
            DiagLog.step("启动", "无配对文件")
        }
        restoreLogin()
        DiagLog.ok("启动", isLoggedIn ? "登录态已恢复" : "未登录")
        isReady = true
        DiagLog.ok("启动", "bootstrap 完成，进主页")
    }

    /// 登录持久化（2.4，3.7 改每账号键）：AuthSession（dsid/authToken/
    /// anisette）+ Team 整份 Codable 存钥匙串 authSession.<key> / team.<key>，
    /// 重启自动恢复；身份上下文（服务器/identifier/adiBlob/序列号）登录时
    /// 已按账号存，refreshAnisette 沿用。只写当前账号的键，恢复/切换/
    /// 登录提交期间 suppressPersist 置位，绝不串写到别的账号键下。
    /// 旧版无后缀 authSession/team 不再写入，保留作迁移备份。
    private func persistLogin() {
        guard !suppressPersist, let key = currentAccountID,
              let session, let account else { return }
        let auth = AuthSession(account: account, session: session)
        if let data = try? JSONEncoder().encode(auth) {
            KeychainStore.save(data, account: "authSession.\(key)")
        }
        if let team, let data = try? JSONEncoder().encode(team) {
            KeychainStore.save(data, account: "team.\(key)")
        }
    }

    /// 只删某账号的会话/团队钥匙串（过期清理用；密码和身份上下文保留，
    /// 重新添加该账号时覆盖）。旧版无后缀键永不删除。
    private func clearPersistedLogin(for key: String) {
        KeychainStore.delete(account: "authSession.\(key)")
        KeychainStore.delete(account: "team.\(key)")
    }

    /// 账号列表/当前账号归一化去重（防旧数据或手改 defaults 串键）。
    private func sanitizeAccounts() {
        var seen = Set<String>()
        var cleaned: [String] = []
        for raw in accounts {
            let key = AccountKey.normalize(raw)
            if !key.isEmpty, seen.insert(key).inserted { cleaned.append(key) }
        }
        if cleaned != accounts { accounts = cleaned }
        guard let current = currentAccountID else { return }
        let key = AccountKey.normalize(current)
        if key.isEmpty {
            currentAccountID = nil
        } else {
            if key != current { currentAccountID = key }
            if !accounts.contains(key) { accounts.insert(key, at: 0) }
        }
    }

    /// 旧版登录时间迁移到 luna.loginDate.<key>（仅旧账号、仅目标缺失时）：
    /// 先认 luna.loginDate（Date），再认 luna.settings.loginDate（时间戳）。
    private func migrateLoginDateIfNeeded(for key: String) {
        let defaults = UserDefaults.standard
        guard defaults.string(forKey: "luna.legacyAccountID") == key,
              defaults.object(forKey: "luna.loginDate.\(key)") == nil else { return }
        if let date = defaults.object(forKey: "luna.loginDate") as? Date {
            defaults.set(date, forKey: "luna.loginDate.\(key)")
        } else {
            let stamp = defaults.double(forKey: "luna.settings.loginDate")
            if stamp > 0 {
                defaults.set(Date(timeIntervalSince1970: stamp),
                             forKey: "luna.loginDate.\(key)")
            }
        }
    }

    /// 3.7 旧账号迁移：3.6 及以前的无后缀 authSession/team/appleIDPassword
    /// 和 anisette 上下文，归到旧 appleID 那个账号名下，复制到带后缀键。
    /// 旧键全部保留作备份不删；靠 luna.legacyMigrated 标记只迁一次，
    /// 防止退出旧账号后下次启动被备份「复活」。
    private func migrateLegacyAccountIfNeeded() {
        let defaults = UserDefaults.standard
        if !accounts.isEmpty || defaults.bool(forKey: "luna.legacyMigrated") {
            // 已是 3.7 状态：旧账号还在列表里时补齐可能缺失的上下文/登录时间
            if let legacyKey = defaults.string(forKey: "luna.legacyAccountID"),
               accounts.contains(legacyKey) {
                AccountService.migrateLegacyContext(to: legacyKey)
                migrateLoginDateIfNeeded(for: legacyKey)
            }
            return
        }
        guard let legacyAuthData = KeychainStore.load(account: "authSession") else { return }
        var key = AccountKey.normalize(defaults.string(forKey: "appleID") ?? "")
        if key.isEmpty,
           let auth = try? JSONDecoder().decode(AuthSession.self, from: legacyAuthData) {
            key = AccountKey.normalize(auth.account.appleID)
        }
        guard !key.isEmpty else {
            DiagLog.fail("多账号迁移", "旧登录存在但认不出是哪个邮箱，跳过迁移")
            return
        }
        if KeychainStore.load(account: "authSession.\(key)") == nil {
            KeychainStore.save(legacyAuthData, account: "authSession.\(key)")
        }
        if let teamData = KeychainStore.load(account: "team"),
           KeychainStore.load(account: "team.\(key)") == nil {
            KeychainStore.save(teamData, account: "team.\(key)")
        }
        if let passwordData = KeychainStore.load(account: "appleIDPassword"),
           KeychainStore.load(account: "appleIDPassword.\(key)") == nil {
            KeychainStore.save(passwordData, account: "appleIDPassword.\(key)")
        }
        AccountService.migrateLegacyContext(to: key)
        defaults.set(key, forKey: "luna.legacyAccountID")
        migrateLoginDateIfNeeded(for: key)
        accounts = [key]
        currentAccountID = key
        defaults.set(true, forKey: "luna.legacyMigrated")
        DiagLog.ok("多账号迁移", "旧登录已迁移为账号 \(key)，旧钥匙串保留作备份")
    }

    /// 启动恢复：先迁移旧账号，再按「当前账号优先、其余按添加顺序」
    /// 找第一个会话未过期的账号恢复。过期的账号清掉其会话并移出列表
    /// （密码/上下文保留，可重新添加）；一个都恢复不了就停在未登录，
    /// 当前账号指向列表第一个（方便重新登录），列表为空则 nil。
    private func restoreLogin() {
        sanitizeAccounts()
        migrateLegacyAccountIfNeeded()
        certificates = []
        renewResult = [:]
        var candidates: [String] = []
        if let currentAccountID { candidates.append(currentAccountID) }
        for key in accounts where !candidates.contains(key) { candidates.append(key) }
        suppressPersist = true
        defer { suppressPersist = false }
        for key in candidates {
            guard let data = KeychainStore.load(account: "authSession.\(key)"),
                  let auth = try? JSONDecoder().decode(AuthSession.self, from: data)
            else { continue }
            if let expiry = auth.session.expirationDate, expiry < Date() {
                clearPersistedLogin(for: key)
                accounts.removeAll { $0 == key }
                DiagLog.step("恢复登录", "\(key) 会话已过期，已移出账号列表")
                continue
            }
            account = auth.account
            accountName = auth.account.name
            session = auth.session
            team = KeychainStore.load(account: "team.\(key)")
                .flatMap { try? JSONDecoder().decode(Team.self, from: $0) }
            currentAccountID = key
            appleID = key
            UserDefaults.standard.set(key, forKey: "appleID")
            SigningService.currentAccountID = key
            migrateLoginDateIfNeeded(for: key)
            if key != candidates.first {
                DiagLog.step("恢复登录", "原当前账号不可用，已切到 \(key)")
            }
            return
        }
        account = nil
        session = nil
        team = nil
        accountName = nil
        currentAccountID = accounts.first
        if let currentAccountID {
            appleID = currentAccountID
            UserDefaults.standard.set(currentAccountID, forKey: "appleID")
        }
        SigningService.currentAccountID = currentAccountID
    }

    /// 切换到已保存账号。成功返回 true 并刷新应用列表；
    /// 账号不存在/会话缺失/已过期返回 false，当前账号原样不动
    /// （过期目标会被移出列表）。签名或登录进行中不切换，防串写。
    @discardableResult
    func switchAccount(_ email: String) -> Bool {
        let key = AccountKey.normalize(email)
        guard !key.isEmpty, accounts.contains(key) else { return false }
        if key == currentAccountID, isLoggedIn { return true }
        guard !isSigning, !isLoggingIn, activePipelines == 0 else {
            DiagLog.fail("切换账号", "签名/登录进行中，拒绝切换到 \(key)")
            return false
        }
        guard let data = KeychainStore.load(account: "authSession.\(key)"),
              let auth = try? JSONDecoder().decode(AuthSession.self, from: data)
        else {
            DiagLog.fail("切换账号", "\(key) 没有保存的会话")
            return false
        }
        if let expiry = auth.session.expirationDate, expiry < Date() {
            clearPersistedLogin(for: key)
            accounts.removeAll { $0 == key }
            if key == currentAccountID {
                currentAccountID = accounts.first
                SigningService.currentAccountID = currentAccountID
                if let currentAccountID {
                    appleID = currentAccountID
                    UserDefaults.standard.set(currentAccountID, forKey: "appleID")
                }
            }
            DiagLog.fail("切换账号", "\(key) 会话已过期，已移出账号列表")
            return false
        }
        suppressPersist = true
        account = auth.account
        accountName = auth.account.name
        session = auth.session
        team = KeychainStore.load(account: "team.\(key)")
            .flatMap { try? JSONDecoder().decode(Team.self, from: $0) }
        suppressPersist = false
        currentAccountID = key
        appleID = key
        UserDefaults.standard.set(key, forKey: "appleID")
        SigningService.currentAccountID = key
        certificates = []
        renewResult = [:]
        migrateLoginDateIfNeeded(for: key)
        loginStatus = .unknown
        DiagLog.ok("切换账号", "已切到 \(key)")
        Task { await refreshApps() }
        return true
    }

    /// 旧入口：用表单里填的 appleID 登录。
    func login(password: String) async {
        await login(appleID: appleID, password: password)
    }

    /// 登录（可添加新账号）：全部成功（拿到会话+团队）后才提交为当前账号。
    /// 中途失败绝不触碰现有 session/team/appleID/当前账号，
    /// 添加账号失败时原来那个账号照常可用。
    func login(appleID newAppleID: String, password: String) async {
        guard !isLoggingIn, !isSigning, activePipelines == 0 else { return }
        let trimmed = newAppleID.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = AccountKey.normalize(trimmed)
        guard !key.isEmpty else {
            errorMessage = "先填 Apple ID 邮箱"
            return
        }
        isLoggingIn = true
        loginProgress = "正在准备登录…"
        defer { isLoggingIn = false; loginProgress = nil }
        do {
            let auth = try await AccountService.login(
                appleID: trimmed, password: password,
                onProgress: { [weak self] text in
                    Task { @MainActor in self?.loginProgress = text }
                },
                onAnisetteServer: { [weak self] url in
                    Task { @MainActor in self?.anisetteServer = url.host }
                },
                verificationHandler: { [weak self] request in
                    guard let self else { return .cancel }
                    if case .selectDeliveryMethod = request {
                        return .requestTrustedDevice
                    }
                    let code = await self.askTwoFactorCode()
                    guard let code, !code.isEmpty else { return .cancel }
                    return .verificationCode(code)
                })
            let teams = try await AccountService.withTimeout(seconds: 30) {
                try await DeveloperPortal.shared.fetchTeams(for: auth.account, session: auth.session)
            }
            guard let newTeam = teams.first else {
                errorMessage = "账号下没有可用团队"
                return
            }
            // 提交：先在 suppressPersist 下换内存状态，再切当前账号，
            // 最后手动 persistLogin 写新账号自己的键，全程不串写旧账号。
            suppressPersist = true
            account = auth.account
            session = auth.session
            team = newTeam
            accountName = auth.account.name
            suppressPersist = false
            if !accounts.contains(key) { accounts.append(key) }
            currentAccountID = key
            appleID = key
            UserDefaults.standard.set(key, forKey: "appleID")
            // 已建立 3.7 账号状态，旧备份不再参与迁移（防退出后复活）
            UserDefaults.standard.set(true, forKey: "luna.legacyMigrated")
            SigningService.currentAccountID = key
            certificates = []
            renewResult = [:]
            loginDate = Date()
            KeychainStore.save(Data(password.utf8), account: "appleIDPassword.\(key)")
            persistLogin()
            loginStatus = .valid
            DiagLog.ok("登录", "已登录并切到 \(key)")
            Task { await refreshApps() }
        } catch {
            present(error: error)
        }
    }

    func askTwoFactorCode() async -> String? {
        // 3.5：已有验证码弹窗在等时，第二次调用直接取消返回，
        // 绝不覆盖 continuation（旧的永远等不到 resume，登录永久挂起）。
        guard twoFactorContinuation == nil else {
            DiagLog.fail("双重验证", "已有验证码弹窗在等，重复请求已拒绝")
            return nil
        }
        twoFactorPrompt = "输入 Apple ID 双重验证码"
        // 3.5：120 秒不输入自动取消，登录不无限挂起。
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 120_000_000_000)
            if twoFactorContinuation != nil {
                DiagLog.fail("双重验证", "120 秒未输入，自动取消")
                submitTwoFactorCode(nil)
            }
        }
        return await withCheckedContinuation { cont in
            twoFactorContinuation = cont
        }
    }

    func submitTwoFactorCode(_ code: String?) {
        twoFactorPrompt = nil
        twoFactorContinuation?.resume(returning: code)
        twoFactorContinuation = nil
    }

    /// 退出当前账号：删它自己的会话/团队/密码/身份上下文/登录时间并移出
    /// 列表，然后切到下一个剩余账号；没有剩余（或都切不过去）就未登录。
    /// 旧版无后缀备份永不删除，但置迁移标记防止它把退出的账号复活。
    /// 签名/登录进行中不退出，防流水线把会话写回已删账号。
    func logout() {
        guard !isSigning, !isLoggingIn else {
            DiagLog.fail("退出账号", "签名/登录进行中，拒绝退出")
            return
        }
        certificates = []
        renewResult = [:]
        guard let key = currentAccountID else {
            suppressPersist = true
            account = nil
            session = nil
            team = nil
            accountName = nil
            suppressPersist = false
            currentAccountID = accounts.first
            if let currentAccountID {
                appleID = currentAccountID
                UserDefaults.standard.set(currentAccountID, forKey: "appleID")
            }
            SigningService.currentAccountID = currentAccountID
            return
        }
        clearPersistedLogin(for: key)
        KeychainStore.delete(account: "appleIDPassword.\(key)")
        AccountService.removeContext(for: key)
        UserDefaults.standard.removeObject(forKey: "luna.loginDate.\(key)")
        accounts.removeAll { $0 == key }
        UserDefaults.standard.set(true, forKey: "luna.legacyMigrated")
        loginStatus = .unknown
        DiagLog.ok("退出账号", "已移除 \(key)")
        // 切到下一个剩余账号（switchAccount 内部刷新应用列表）
        for candidate in Array(accounts) {
            if switchAccount(candidate) { return }
        }
        suppressPersist = true
        account = nil
        session = nil
        team = nil
        accountName = nil
        suppressPersist = false
        currentAccountID = accounts.first
        if let currentAccountID {
            appleID = currentAccountID
            UserDefaults.standard.set(currentAccountID, forKey: "appleID")
        }
        SigningService.currentAccountID = currentAccountID
    }

    func refreshApps() async {
        guard !isLoadingApps else { return }
        // 3.5：没配对文件不连设备（启动自动刷新不再一进门就报错/卡连接）。
        guard PairingStore.isImported else { return }
        isLoadingApps = true
        defer { isLoadingApps = false }
        do {
            var apps = try await DeviceService.listInstalledApps()
            let managed = SigningService.managedBundleIDs()
            let cached = SigningService.cachedBundleIDs()
            let previouslyManaged = Set(installedApps.filter(\.isManagedByLuna).map(\.bundleID))
            for i in apps.indices {
                // Luna 签名不改 bundle id；别人签的可能带团队后缀，前缀匹配也算管理过
                let hit = cached.first { apps[i].bundleID == $0 || apps[i].bundleID.hasPrefix($0 + ".") }
                let managedHit = managed.first { apps[i].bundleID == $0 || apps[i].bundleID.hasPrefix($0 + ".") }
                apps[i].hasCachedIPA = hit != nil
                    || (apps[i].bundleID == Bundle.main.bundleIdentifier
                        && SigningService.cachedIPA(bundleID: apps[i].bundleID) != nil)
                apps[i].isManagedByLuna = managedHit != nil || previouslyManaged.contains(apps[i].bundleID) || apps[i].bundleID == Bundle.main.bundleIdentifier
                if apps[i].sizeBytes == nil, let hit {
                    apps[i].sizeBytes = SigningService.cachedIPASize(bundleID: hit)
                }
            }
            // 1.1 主页去重：手机上若已有两个 Luna（旧版自签另装出的），
            // 主页只留正在运行的这个，另一个不显示、不参与一键续签；
            // 不自动卸载它，用户可在桌面长按删掉多余的那个。
            var seenBundleIDs: Set<String> = []
            apps = apps.filter { app in
                guard seenBundleIDs.insert(app.bundleID).inserted else { return false }
                return true
            }
            for i in apps.indices where LunaIdentity.isLuna(apps[i].bundleID)
                && !LunaIdentity.isRunningLuna(apps[i].bundleID) {
                if apps[i].isManagedByLuna {
                    DiagLog.step("主页去重", "多余的 Luna 副本 \(apps[i].bundleID) 不在主页显示，可在桌面长按删除")
                }
                apps[i].isManagedByLuna = false
            }
            // 4.3 列表消失补全：本次读到的列表缺了旧列表里的管理应用
            // （部分读取失败），把缺的旧条目合并保留，不让它凭空消失。
            // 真卸载走 deleteApp 会先从旧列表移除，不会被合并回来。
            let newIDs = Set(apps.map(\.bundleID))
            let missing = installedApps.filter {
                $0.isManagedByLuna && !newIDs.contains($0.bundleID)
                    && !(LunaIdentity.isLuna($0.bundleID) && !LunaIdentity.isRunningLuna($0.bundleID))
            }
            if !missing.isEmpty {
                DiagLog.fail("读应用列表", "本次缺 \(missing.count) 个管理应用，保留旧条目：\(missing.map(\.name).joined(separator: "、"))")
                apps.append(contentsOf: missing)
            }
            if apps.isEmpty, !installedApps.isEmpty {
                DiagLog.fail("读应用列表", "本次读到空列表，保留旧列表")
            } else {
                // Luna 本身补大小：设备没报时用缓存/包大小兜底
                for i in apps.indices where apps[i].bundleID == Bundle.main.bundleIdentifier && apps[i].sizeBytes == nil {
                    apps[i].sizeBytes = SigningService.cachedIPASize(bundleID: apps[i].bundleID)
                }
                installedApps = apps
                NotificationService.scheduleExpiryReminders(apps: apps)
            }
            hasLoadedApps = true
        } catch {
            present(error: error)
        }
    }

    /// 续签一个应用。1.2 起先走只换描述文件（不下载 IPA、不重签、
    /// 不重装，Luna 续自己也不用先导入）；走不通（别的账号签的、
    /// 证书已换）才回退缓存 IPA 整包重签。插件注入/移除必须重签，
    /// 传了 pluginURLs 直接走重签。
    /// notifyResult=false 时不发单条通知（一键续签逐个调用时用，
    /// 最后只发一条汇总，避免 N 个应用 N+1 条通知，5.6）。
    @discardableResult
    func refresh(app: InstalledApp, pluginURLs: [URL]? = nil, notifyResult: Bool = true) async -> Bool {
        guard let session, let team else { errorMessage = "先登录 Apple ID"; return false }
        // 4.3 环判定：开始前清旧错误，结果只看流水线返回值，
        // 不再靠 errorMessage==nil 猜（旧错误残留会误红、取消会误绿）。
        errorMessage = nil; errorDetail = nil
        renewingBundleID = app.bundleID; renewFraction = 0; renewResult[app.bundleID] = nil
        defer { renewingBundleID = nil }

        func finish(_ ok: Bool, expiry: Date? = nil) -> Bool {
            if ok {
                renewResult[app.bundleID] = true
                if notifyResult {
                    NotificationService.renewalResult(appName: app.name, success: true, detail: nil, expiry: expiry)
                }
            } else if errorMessage != nil {
                if notifyResult {
                    NotificationService.renewalResult(appName: app.name, success: false, detail: errorMessage)
                }
                // 失败弹窗还在/将弹：先弹窗，关了再红环
                pendingFailureRings.insert(app.bundleID)
            } else {
                // 用户取消：不标红
                renewResult[app.bundleID] = nil
            }
            return ok
        }

        if pluginURLs == nil {
            // anisette 一次性密码会过期，先刷新同一身份再向苹果拉描述文件
            let accountKeyAtStart = currentAccountID
            var current = await AccountService.refreshAnisette(
                in: session, accountID: currentAccountID ?? appleID)
            if currentAccountID == accountKeyAtStart { self.session = current }
            for attempt in 1...2 {
                do {
                    let expiry = try await SigningService.renewProfilesOnly(
                        bundleID: app.bundleID, session: current, team: team
                    ) { [weak self] _, fraction in
                        Task { @MainActor in self?.renewFraction = fraction }
                    }
                    if let expiry {
                        await refreshApps()
                        return finish(true, expiry: expiry)
                    }
                    break // 走不通，回退重签
                } catch {
                    // 会话失效刷新身份重试一次，其余错误直接报，不假装回退
                    if attempt == 1, AccountService.isSessionExpired(error) {
                        current = await AccountService.refreshAnisette(
                            in: current, accountID: currentAccountID ?? appleID)
                        if currentAccountID == accountKeyAtStart { self.session = current }
                        continue
                    }
                    present(error: error)
                    return finish(false)
                }
            }
        }

        // 回退：缓存 IPA 整包重签（改过包名的缓存按原包名前缀找回）
        let ipa = SigningService.cachedIPA(bundleID: app.bundleID)
            ?? SigningService.cachedBundleIDs().first { app.bundleID.hasPrefix($0 + ".") }
                .flatMap { SigningService.cachedIPA(bundleID: $0) }
        guard let ipa else {
            errorMessage = "\(app.name) 不是当前账号签的（或证书已换），只换描述文件续不了，先导入一次它的 IPA 重签才能续"
            return finish(false)
        }
        let ok = await signAndInstall(ipaURL: ipa, session: session, team: team, pluginURLs: pluginURLs)
        return finish(ok)
    }

    /// 主页左滑删除：卸载 + 清缓存 IPA 一起做
    func deleteApp(_ app: InstalledApp) async {
        // 4.3：Luna 本身绝不删除（删了配对/登录/缓存全没）
        guard app.bundleID != Bundle.main.bundleIdentifier else {
            errorMessage = "Luna 本身不能在这里删除"
            return
        }
        busyMessage = "删除 \(app.name)…"
        defer { busyMessage = nil }
        do {
            try await DeviceService.uninstallApp(bundleID: app.bundleID)
            SigningService.removeCachedIPA(bundleID: app.bundleID)
            installedApps.removeAll { $0.bundleID == app.bundleID }
        } catch { present(error: error) }
    }

    /// 5.2 停用保数据（自研实现，原理借鉴同类工具）：先把应用容器
    /// 数据备份进 Luna 沙盒，备份成功才卸载腾名额；缓存 IPA 保留，
    /// 激活时重签装回再恢复数据。备份失败绝不卸载。
    func deactivate(app: InstalledApp) async {
        guard app.bundleID != Bundle.main.bundleIdentifier else {
            errorMessage = "Luna 本身不能停用"
            return
        }
        guard SigningService.cachedIPA(bundleID: app.bundleID) != nil
                || SigningService.cachedBundleIDs().contains(where: { app.bundleID.hasPrefix($0 + ".") }) else {
            errorMessage = "\(app.name) 还没有缓存 IPA，先导入一次才能停用（激活时要靠它装回）"
            return
        }
        busyMessage = "备份 \(app.name) 数据…"
        defer { busyMessage = nil }
        let dataDir = DeactivatedApps.dataDir(bundleID: app.bundleID)
        var uninstallStarted = false
        do {
            try? FileManager.default.removeItem(at: dataDir)
            try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
            let result = try await DeviceService.backupAppData(bundleID: app.bundleID, to: dataDir)
            busyMessage = "卸载 \(app.name) 腾名额…"
            uninstallStarted = true
            try await DeviceService.uninstallApp(bundleID: app.bundleID)
            DeactivatedApps.save(DeactivatedApp(
                bundleID: app.bundleID, name: app.name, version: app.version,
                deactivatedAt: Date(), bytes: result.bytes, fileCount: result.files))
            deactivatedApps = DeactivatedApps.list()
            installedApps.removeAll { $0.bundleID == app.bundleID }
            DiagLog.ok("停用完成", "\(app.name) 备份 \(result.files) 个文件")
        } catch {
            // 5.8：备份阶段失败清掉半成品不占存储；卸载阶段失败绝不删
            // 备份——极端情况应用可能其实已删掉只是回复丢失，删了备份
            // 数据就真没了。保留备份，用户重试停用会重新备份覆盖。
            if !uninstallStarted {
                try? FileManager.default.removeItem(at: dataDir)
            }
            present(error: error)
        }
    }

    /// 激活：用缓存 IPA 重签装回，再把备份数据写回容器；
    /// 恢复成功才删备份，失败保留备份可重试。
    func activate(record: DeactivatedApp) async {
        let ipa = SigningService.cachedIPA(bundleID: record.bundleID)
            ?? SigningService.cachedBundleIDs().first { record.bundleID.hasPrefix($0 + ".") }
                .flatMap { SigningService.cachedIPA(bundleID: $0) }
        guard let ipa else {
            errorMessage = "\(record.name) 的缓存 IPA 没了，重新导入一次 IPA 再激活"
            return
        }
        guard await signAndInstall(ipaURL: ipa) else { return }
        busyMessage = "恢复 \(record.name) 数据…"
        defer { busyMessage = nil }
        do {
            try await DeviceService.restoreAppData(
                bundleID: record.bundleID,
                from: DeactivatedApps.dataDir(bundleID: record.bundleID))
            DeactivatedApps.remove(bundleID: record.bundleID)
            deactivatedApps = DeactivatedApps.list()
            await refreshApps()
            DiagLog.ok("激活完成", record.name)
        } catch {
            errorMessage = "\(record.name) 已装回，但数据恢复失败，备份还在，可再点激活重试。\(error.localizedDescription)"
        }
    }

    func deleteDeactivatedBackup(_ record: DeactivatedApp) {
        DeactivatedApps.remove(bundleID: record.bundleID)
        deactivatedApps = DeactivatedApps.list()
    }

    /// 一键续签。返回问题汇总（失败+跳过），全成功返回 nil，
    /// 快捷指令拿它做结果对话（5.6：旧版靠 errorMessage 判断，
    /// 5.5 改走通知后 errorMessage 被清，快捷指令误报全部完成）。
    /// presentFailureFallback=false 时失败不弹窗兜底（快捷指令已有结果对话）。
    @discardableResult
    func refreshAll(presentFailureFallback: Bool = true) async -> String? {
        guard !isRefreshingAll else { return nil }
        isRefreshingAll = true
        defer { isRefreshingAll = false }
        // 3.6：先快照再逐个续签。旧版边迭代边被 refreshApps 替换列表，
        // 后面的应用被跳过/列表读失败覆盖，表现为一键后应用消失。
        // 4.3：一键含 Luna 本身（Luna 的 IPA 签名时已缓存、且跨账号共享，
        // 见 SigningService 共享缓存）；无缓存时 refresh 会标红环并提示导入。
        // 1.1 去重：多余 Luna 副本不参与一键续签，只签运行中的这个；
        // 同一应用只出现一次。Luna 无缓存也进快照，续签时从内置源下载。
        var seenKeys: Set<String> = []
        let snapshot = installedApps.filter { app in
            guard app.isManagedByLuna,
                  app.hasCachedIPA || LunaIdentity.isRunningLuna(app.bundleID),
                  !(LunaIdentity.isLuna(app.bundleID) && !LunaIdentity.isRunningLuna(app.bundleID))
            else { return false }
            let key = LunaIdentity.isLuna(app.bundleID) ? LunaIdentity.baseBundleID : app.bundleID
            return seenKeys.insert(key).inserted
        }
        // 4.4：逐个收集失败，Luna 无缓存跳过单独提示，
        // 不让最后一个错误覆盖前面应用的失败原因。
        // 5.6：逐个续签不发单条通知，最后只发一条汇总；
        // 跳过不是失败，单独成行、标题不写失败。
        var failures: [String] = []
        let notices: [String] = [] // 只换描述文件续签，无跳过提示
        var succeeded = 0
        for app in snapshot {
            // 1.2：Luna 续签只换描述文件，无缓存也不跳过
            let ok = await refresh(app: app, notifyResult: false)
            if ok {
                succeeded += 1
            } else if let message = errorMessage {
                failures.append("\(app.name)：\(message)")
                errorMessage = nil; errorDetail = nil
            }
            // errorMessage 为空 = 用户取消，不算失败
        }
        await refreshApps()
        if failures.isEmpty && notices.isEmpty {
            if succeeded > 0 {
                _ = await NotificationService.renewalSummary(
                    title: "续签成功",
                    body: "一键续签完成，\(succeeded) 个应用已续签。")
            }
            return nil
        }
        let summary = (failures + notices).joined(separator: "\n")
        let title = failures.isEmpty ? "一键续签完成" : "一键续签有失败"
        let body = succeeded > 0 ? "成功 \(succeeded) 个。\n\(summary)" : summary
        errorMessage = nil; errorDetail = nil
        let sent = await NotificationService.renewalSummary(title: title, body: body)
        if !sent && presentFailureFallback {
            // 通知开关关了/没权限：弹窗兜底，失败不能无声（5.6）
            errorMessage = body
        }
        return summary
    }

    @discardableResult
    func signAndInstall(ipaURL: URL, pluginURLs: [URL]? = nil) async -> Bool {
        guard let session, let team else { errorMessage = "先登录 Apple ID"; return false }
        // 4.8：新安装在主页出临时进度行（续签走 refresh 的环，不走这里）
        // 1.1：签 Luna 自己不出临时行，免得主页看起来两个 Luna
        let isSelf = (try? SigningService.ipaInfo(at: ipaURL))
            .map { LunaIdentity.isLuna($0.bundleID) } ?? false
        installingName = isSelf ? nil : ipaURL.deletingPathExtension().lastPathComponent
        installingStage = "准备中…"; installingFraction = 0
        defer { installingName = nil }
        return await signAndInstall(ipaURL: ipaURL, session: session, team: team, pluginURLs: pluginURLs)
    }

    // MARK: - 证书列表/撤销

    func loadCertificates() async {
        guard let session, let team, !isLoadingCertificates else { return }
        isLoadingCertificates = true
        defer { isLoadingCertificates = false }
        let accountKeyAtStart = currentAccountID
        let current = await AccountService.refreshAnisette(in: session, accountID: currentAccountID ?? appleID)
        // 刷新期间切了账号：这份会话/证书属于旧账号，丢弃不回写不展示
        guard currentAccountID == accountKeyAtStart else { return }
        self.session = current
        do {
            certificates = try await SigningService.fetchCertificates(session: current, team: team)
        } catch {
            present(error: error)
        }
    }

    func revokeCertificate(_ cert: X509Certificate) async {
        guard let session, let team else { errorMessage = "先登录 Apple ID"; return }
        busyMessage = "撤销证书中…"
        defer { busyMessage = nil }
        let accountKeyAtStart = currentAccountID
        let current = await AccountService.refreshAnisette(in: session, accountID: currentAccountID ?? appleID)
        guard currentAccountID == accountKeyAtStart else { return }
        self.session = current
        do {
            try await SigningService.revokeCertificate(cert, session: current, team: team)
            certificates.removeAll { $0.serialNumber == cert.serialNumber }
        } catch {
            present(error: error)
        }
    }

    /// 证书管理页「新建证书」：建好后刷新列表，新证书即本机证书。
    func createCertificate() async {
        guard let session, let team else { errorMessage = "先登录 Apple ID"; return }
        busyMessage = "新建证书中…"
        defer { busyMessage = nil }
        let accountKeyAtStart = currentAccountID
        let current = await AccountService.refreshAnisette(in: session, accountID: currentAccountID ?? appleID)
        guard currentAccountID == accountKeyAtStart else { return }
        self.session = current
        do {
            try await SigningService.createCertificate(session: current, team: team)
            certificates = try await SigningService.fetchCertificates(session: current, team: team)
        } catch {
            present(error: error)
        }
    }

    /// 证书满弹窗点「撤销旧证书并重试」：撤销最旧一张，自动继续原操作。
    func revokeOldestAndRetry() async {
        guard let session, let team, let retry = pendingCertRetry else { return }
        pendingCertRetry = nil
        certRevokeRetryAvailable = false
        errorMessage = nil
        errorDetail = nil
        busyMessage = "撤销旧证书中…"
        let accountKeyAtStart = currentAccountID
        let current = await AccountService.refreshAnisette(in: session, accountID: currentAccountID ?? appleID)
        guard currentAccountID == accountKeyAtStart else {
            busyMessage = nil
            return
        }
        self.session = current
        do {
            _ = try await SigningService.revokeOldestCertificate(session: current, team: team)
        } catch {
            busyMessage = nil
            present(error: error)
            return
        }
        busyMessage = nil
        await retry()
    }

    @discardableResult
    private func signAndInstall(ipaURL: URL, session: Session, team: Team, pluginURLs: [URL]? = nil) async -> Bool {
        // 3.5 重入守卫：已有流水线在跑直接拒绝，不并发、不覆盖进度状态。
        guard !isSigning else {
            errorMessage = "已有签名/安装在进行，等它结束或取消后再试"
            return false
        }
        isSigning = true
        defer { isSigning = false }
        // 5.2 扩展选择：带扩展且没记住选择时先问用户（保留占几个
        // App ID 写明），取消则不签。问在热点检测前，不占流水线。
        let extensionPolicy: SigningService.ExtensionPolicy
        let ipaBundleID = (try? SigningService.ipaInfo(at: ipaURL))?.bundleID
            ?? ipaURL.deletingPathExtension().lastPathComponent
        if let saved = UserDefaults.standard.string(
            forKey: "luna.extensionPolicy.\(ipaBundleID)") {
            extensionPolicy = SigningService.ExtensionPolicy(rawValue: saved) ?? .keep
        } else {
            let exts = await Task.detached { SigningService.ipaExtensions(at: ipaURL) }.value
            if exts.isEmpty {
                extensionPolicy = .keep
            } else {
                let info = try? SigningService.ipaInfo(at: ipaURL)
                let choice = await withCheckedContinuation { (cont: CheckedContinuation<SigningService.ExtensionPolicy?, Never>) in
                    extensionContinuation = cont
                    extensionPrompt = ExtensionPrompt(
                        appName: info?.name ?? ipaURL.deletingPathExtension().lastPathComponent,
                        extensionNames: exts.map(\.name))
                }
                guard let choice else { return false }
                extensionPolicy = choice
                UserDefaults.standard.set(choice.rawValue,
                    forKey: "luna.extensionPolicy.\(ipaBundleID)")
            }
        }
        // 3.1：先过热点检测再起进度/看门狗，等待时间不算卡死。
        guard await waitForHotspotIfNeeded() else { return false }
        let startedAt = Date()
        busyGeneration += 1
        let generation = busyGeneration
        cancelRequested = false
        lastProgressAt = Date()
        lastStage = "准备中…"
        busyProgress = BusyProgress(stage: "准备中…", fraction: 0, startedAt: startedAt)
        defer { if generation == busyGeneration { busyProgress = nil } }
        DiagLog.reset("签名流水线")
        // anisette 一次性密码几分钟就过期，操作前用同一身份刷新一份新的，
        // 不然苹果回 session expired (-1)。刷新后的 session 回写保存。
        let accountKeyAtStart = currentAccountID
        var current = await AccountService.refreshAnisette(in: session, accountID: currentAccountID ?? appleID)
        if currentAccountID == accountKeyAtStart { self.session = current }
        // 3.5：看门狗时钟在 anisette 刷新后重置。旧版刷新前置位，
        // 刷新最长 30 秒 + 解包签名无进度回报，健康流水线被误杀。
        lastProgressAt = Date()
        do {
            try await signWithWatchdog(ipaURL: ipaURL, session: current, team: team, generation: generation, pluginURLs: pluginURLs, extensionPolicy: extensionPolicy) { [weak self] stage, fraction in
                Task { @MainActor in
                    guard let self, generation == self.busyGeneration else { return }
                    self.lastProgressAt = Date()
                    self.lastStage = stage
                    self.busyProgress = BusyProgress(stage: stage, fraction: fraction, startedAt: startedAt)
                    self.renewFraction = fraction
                    self.installingStage = stage; self.installingFraction = fraction
                    self.installingStage = stage; self.installingFraction = fraction
                }
            }
            await refreshApps()
            return true
        } catch {
            if case LunaError.certificatesFull = error {
                presentCertificatesFull(error: error, ipaURL: ipaURL, team: team)
                return false
            }
            if cancelRequested { return false }
            guard AccountService.isSessionExpired(error) else {
                present(error: error)
                return false
            }
            // 会话失效：再刷新一次 anisette 重试整条流水线，只重试一次。
            busyProgress = BusyProgress(stage: "会话过期，刷新身份重试…", fraction: 0, startedAt: startedAt)
            current = await AccountService.refreshAnisette(in: current, accountID: currentAccountID ?? appleID)
            if currentAccountID == accountKeyAtStart { self.session = current }
            lastProgressAt = Date()
            do {
                try await signWithWatchdog(ipaURL: ipaURL, session: current, team: team, generation: generation, pluginURLs: pluginURLs, extensionPolicy: extensionPolicy) { [weak self] stage, fraction in
                    Task { @MainActor in
                        guard let self, generation == self.busyGeneration else { return }
                        self.lastProgressAt = Date()
                        self.lastStage = stage
                        self.busyProgress = BusyProgress(stage: stage, fraction: fraction, startedAt: startedAt)
                    self.renewFraction = fraction
                    self.installingStage = stage; self.installingFraction = fraction
                    self.installingStage = stage; self.installingFraction = fraction
                    }
                }
                await refreshApps()
                return true
            } catch {
                if cancelRequested { return false }
                if case LunaError.certificatesFull = error {
                    presentCertificatesFull(error: error, ipaURL: ipaURL, team: team)
                } else {
                    present(error: error)
                }
                return false
            }
        }
    }

    /// 全流水线看门狗（3.0）：60 秒无进展或用户取消，立即报错释放遮罩。
    /// 用 continuation 竞速而非 TaskGroup——TaskGroup 退出要等所有子任务，
    /// 底层同步 FFI 卡死时子任务永远不回，遮罩照样收不掉（2.9 的坑）。
    /// 被放弃的流水线靠代次 token 丢弃结果；安装阶段另有 DeviceService
    /// 自己的看门狗和取消检查，签名阶段在每步前查取消（SigningService）。
    private func signWithWatchdog(ipaURL: URL, session: Session, team: Team, generation: Int, pluginURLs: [URL]? = nil,
                                  extensionPolicy: SigningService.ExtensionPolicy = .keep,
                                  progress: @escaping (String, Double) -> Void) async throws {
        let resumeLock = NSLock()
        var resumed = false
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            func resumeOnce(_ result: Result<Void, Error>) {
                resumeLock.lock()
                if resumed { resumeLock.unlock(); return }
                resumed = true
                resumeLock.unlock()
                cont.resume(with: result)
            }
            // 3.4：detached 跑流水线。原 Task 继承 MainActor，解包/重签/
            // 打包的同步重活全压主线程，点导入像整机卡死。
            // 4.3：流水线开始时锁定账号，detached 全程按这个账号写缓存/证书，
            // 中途切账号（已被 activePipelines 守卫拒绝）也不会串写。
            let pipelineAccountID = currentAccountID
            activePipelines += 1
            Task.detached(priority: .userInitiated) { [weak self] in
                defer { Task { @MainActor in self?.activePipelines -= 1 } }
                do {
                    try await SigningService.signAndInstall(
                        ipaURL: ipaURL, session: session, team: team,
                        accountID: pipelineAccountID, pluginURLs: pluginURLs,
                        extensionPolicy: extensionPolicy,
                        isCancelled: { [weak self] in
                            await MainActor.run { self?.cancelRequested ?? true }
                        },
                        progress: progress)
                    resumeOnce(.success(()))
                } catch {
                    resumeOnce(.failure(error))
                }
            }
            Task { @MainActor in
                while true {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    resumeLock.lock(); let done = resumed; resumeLock.unlock()
                    if done || generation != busyGeneration { return }
                    if cancelRequested {
                        // 3.5：放弃必须 bump 代次，被放弃流水线的进度回调
                        // 从此被丢弃，遮罩不会复活（旧版复活后无看门狗守）。
                        busyGeneration += 1
                        busyProgress = nil
                        DiagLog.fail("流水线已取消", "阶段：\(lastStage)")
                        resumeOnce(.failure(LunaError.message("已取消")))
                        return
                    }
                    // 3.5 阶段感知阈值：签名阶段有心跳回报（SigningService），
                    // 安装阶段进度回调密集，60 秒足够；其余阶段给 180 秒，
                    // 不误杀大 IPA 解包/重签的健康流水线。
                    let threshold: TimeInterval = lastStage.contains("安装") || lastStage.contains("上传") ? 60 : 180
                    if Date().timeIntervalSince(lastProgressAt) > threshold {
                        cancelRequested = true
                        busyGeneration += 1
                        busyProgress = nil
                        DeviceService.cancelCurrentInstall()
                        DiagLog.fail("流水线硬超时", "\(Int(threshold)) 秒无进展，阶段：\(lastStage)")
                        resumeOnce(.failure(LunaError.message("卡住了：\(Int(threshold)) 秒无进展，卡在「\(lastStage)」。已自动退出。换连接方式（设置页）或开 Wi-Fi 再试，完整日志在工具页可复制。")))
                        return
                    }
                }
            }
        }
    }

    private func presentCertificatesFull(error: Error, ipaURL: URL, team: Team) {
        present(error: error)
        certRevokeRetryAvailable = true
        pendingCertRetry = { [weak self] in
            guard let self, let session = self.session else { return }
            await self.signAndInstall(ipaURL: ipaURL, session: session, team: team)
        }
    }
}
