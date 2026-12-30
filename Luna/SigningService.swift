import Foundation
import SideSign

/// 签名/续签流水线：证书 → App ID → 描述文件 → 重签 IPA → 设备安装。
/// 续签需要原始 IPA：Luna 安装过的 IPA 会缓存在沙盒；以前 SideStore 装的要先导入一次 IPA。
enum SigningService {

    // MARK: - 多账号隔离（3.7）
    //
    // currentAccountID 由 AppState 在登录/切换账号时设置（传邮箱即可，
    // 内部规范化：去首尾空白 + 小写，空串按 nil 处理）。
    // IPA 缓存按账号分目录，证书私钥按账号分钥匙串键，互不串扰；
    // 未登录（nil）时落在 _none，首页只显示当前账号的应用
    // （Luna 本体由 AppState 单独处理，不走这里）。
    // 签名在 detached 任务里跑、会并发读 currentAccountID，
    // 所以用锁保护存储；迁移在锁外执行（迁移自己有串行锁）。

    private static let accountLock = NSLock()
    private static var _currentAccountID: String?
    private static let migrationLock = NSLock()
    private static let legacyMigrationDoneKey = "luna.legacyAccountMigrationDone"

    static var currentAccountID: String? {
        get {
            accountLock.lock(); defer { accountLock.unlock() }
            return _currentAccountID
        }
        set {
            let normalized = newValue
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .flatMap { $0.isEmpty ? nil : $0 }
            accountLock.lock()
            _currentAccountID = normalized
            accountLock.unlock()
            // 锁外迁移；已迁移过则内部直接返回，重复 set 无副作用，
            // 上次迁移失败时同账号再 set 还能重试。
            if let normalized {
                migrateLegacyDataIfNeeded(to: normalized)
            }
        }
    }

    /// 账号目录名：规范化邮箱的 base64url（无填充），文件系统安全且可逆排查。
    private static func accountDirName(for normalized: String) -> String {
        Data(normalized.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static var ipaBaseDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("IPAs")
    }

    static var ipaCacheDir: URL { ipaCacheDir(accountID: currentAccountID) }

    /// 4.3：按显式账号取缓存目录。流水线开始时锁定账号传入，
    /// 被看门狗放弃的 detached 流水线不再读全局 currentAccountID 串写。
    static func ipaCacheDir(accountID: String?) -> URL {
        let normalized = accountID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let component = (normalized?.isEmpty == false) ? accountDirName(for: normalized!) : "_none"
        let dir = ipaBaseDir.appendingPathComponent(component)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 4.3：Luna 本身的 IPA 跨账号共享缓存。一键续签含 Luna 时，
    /// 不管当前切到哪个账号都能找到 Luna 的 IPA 续签自己。
    private static var lunaSharedCacheDir: URL {
        let dir = ipaBaseDir.appendingPathComponent("_luna")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 首次设置账号时把旧版（无账号隔离）数据迁到该账号名下，只做一次：
    /// 旧 IPAs/*.ipa 移动进账号目录（目标已存在不覆盖、旧文件留原地）；
    /// 旧钥匙串 certP12/certP12Password 复制到带账号后缀的键
    /// （带后缀的键已存在则不碰，旧键保留作备份）。
    /// 完成标记落 UserDefaults，之后切换到别的账号不会再把旧数据
    /// 迁给新账号。迁移失败不打标记，下次 set 同账号时重试。
    private static func migrateLegacyDataIfNeeded(to normalized: String) {
        migrationLock.lock(); defer { migrationLock.unlock() }
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: legacyMigrationDoneKey) else { return }
        let fm = FileManager.default
        var succeeded = true

        // 1. 旧 IPA 缓存：IPAs/ 根目录下的 .ipa 文件（子目录不算）
        let base = ipaBaseDir
        let dest = base.appendingPathComponent(accountDirName(for: normalized))
        try? fm.createDirectory(at: dest, withIntermediateDirectories: true)
        var movedIPAs = 0
        if let entries = try? fm.contentsOfDirectory(
            at: base, includingPropertiesForKeys: [.isRegularFileKey]) {
            for entry in entries where entry.pathExtension.lowercased() == "ipa" {
                guard (try? entry.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
                else { continue }
                let target = dest.appendingPathComponent(entry.lastPathComponent)
                if fm.fileExists(atPath: target.path) { continue } // 不覆盖，旧文件留原地
                do {
                    try fm.moveItem(at: entry, to: target)
                    movedIPAs += 1
                } catch {
                    succeeded = false
                    DiagLog.fail("旧 IPA 迁移", "\(entry.lastPathComponent)：\(error.localizedDescription)")
                }
            }
        }

        // 2. 旧证书私钥：成对复制，带后缀的键任一已存在就不碰，
        //    免得拼出不配套的 p12/密码；旧键保留作备份不删。
        var migratedCert = false
        if KeychainStore.load(account: "certP12.\(normalized)") == nil,
           KeychainStore.load(account: "certP12Password.\(normalized)") == nil,
           let p12 = KeychainStore.load(account: "certP12"),
           let password = KeychainStore.load(account: "certP12Password") {
            KeychainStore.save(p12, account: "certP12.\(normalized)")
            KeychainStore.save(password, account: "certP12Password.\(normalized)")
            migratedCert = KeychainStore.load(account: "certP12.\(normalized)") != nil
                && KeychainStore.load(account: "certP12Password.\(normalized)") != nil
            if !migratedCert { succeeded = false }
        }

        if succeeded {
            defaults.set(true, forKey: legacyMigrationDoneKey)
            DiagLog.ok("多账号迁移", "旧 IPA \(movedIPAs) 个、旧证书\(migratedCert ? "已复制" : "无/已有") → \(normalized)")
        } else {
            DiagLog.fail("多账号迁移未完成", "下次设置账号时重试")
        }
    }

    /// 当前账号的钥匙串键后缀：规范化邮箱，未登录为 _none。
    private static var accountKeySuffix: String {
        currentAccountID ?? "_none"
    }

    private static var certP12Account: String { "certP12.\(accountKeySuffix)" }
    private static var certP12PasswordAccount: String { "certP12Password.\(accountKeySuffix)" }

    static func cachedIPA(bundleID: String) -> URL? {
        let url = ipaCacheDir.appendingPathComponent("\(bundleID).ipa")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        // 1.1：Luna 基础包名/带后缀变体/正在运行的包名是同一个，
        // 缓存按基础包名找，共享缓存也统一存基础包名那一份。
        if LunaIdentity.isLuna(bundleID) {
            let base = ipaCacheDir.appendingPathComponent("\(LunaIdentity.baseBundleID).ipa")
            if FileManager.default.fileExists(atPath: base.path) { return base }
            for name in [LunaIdentity.baseBundleID, bundleID, LunaIdentity.runningBundleID] {
                let shared = lunaSharedCacheDir.appendingPathComponent("\(name).ipa")
                if FileManager.default.fileExists(atPath: shared.path) { return shared }
            }
        }
        return nil
    }

    /// Luna 管理过的应用 bundle id 集合（缓存 IPA 的文件名）
    static func cachedBundleIDs() -> Set<String> {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: ipaCacheDir.path)) ?? []
        return Set(files.filter { $0.hasSuffix(".ipa") }.map { String($0.dropLast(4)) })
    }

    /// 缓存 IPA 文件大小（设备没报占用时兜底显示）
    static func cachedIPASize(bundleID: String) -> Int64? {
        guard let url = cachedIPA(bundleID: bundleID),
              let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber
        else { return nil }
        return size.int64Value
    }

    // 4.4：管理登记表。是否 Luna 管理过不只看缓存文件还在不在——
    // 缓存被清/丢失时应用仍在主页显示（提示重新导入），不凭空消失。
    private static func managedKey(accountID: String?) -> String {
        let n = accountID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "luna.managedBundleIDs.\((n?.isEmpty == false) ? n! : "_none")"
    }
    static func managedBundleIDs(accountID: String? = nil) -> Set<String> {
        let saved = UserDefaults.standard.stringArray(forKey: managedKey(accountID: accountID ?? currentAccountID)) ?? []
        return Set(saved).union(cachedBundleIDs())
    }
    private static func registerManaged(_ bundleID: String, accountID: String?) {
        let key = managedKey(accountID: accountID ?? currentAccountID)
        var saved = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
        saved.insert(bundleID)
        UserDefaults.standard.set(Array(saved), forKey: key)
    }
    private static func unregisterManaged(_ bundleID: String) {
        let key = managedKey(accountID: currentAccountID)
        var saved = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
        saved.remove(bundleID)
        UserDefaults.standard.set(Array(saved), forKey: key)
    }

    static func removeCachedIPA(bundleID: String) {
        unregisterManaged(bundleID)
        try? FileManager.default.removeItem(at: ipaCacheDir.appendingPathComponent("\(bundleID).ipa"))
        for id in cachedBundleIDs() where bundleID.hasPrefix(id + ".") {
            try? FileManager.default.removeItem(at: ipaCacheDir.appendingPathComponent("\(id).ipa"))
        }
    }

    static func cacheIPA(at url: URL, bundleID: String, accountID: String? = nil) throws {
        let dest = ipaCacheDir(accountID: accountID ?? currentAccountID)
            .appendingPathComponent("\(bundleID).ipa")
        // 4.4：续签时源就是缓存文件本身，源==目标跳过删/复制，
        // 旧版先删自己再复制不存在的源，缓存自删、续签必失败。
        if url.standardizedFileURL.path != dest.standardizedFileURL.path {
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.copyItem(at: url, to: dest)
        }
        registerManaged(bundleID, accountID: accountID)
        // Luna 本身再存一份共享缓存，供任意账号一键续签含 Luna；
        // 1.1 统一按基础包名存，运行包名带后缀也找得到同一份。
        if LunaIdentity.isLuna(bundleID) {
            let shared = lunaSharedCacheDir.appendingPathComponent("\(LunaIdentity.baseBundleID).ipa")
            if url.standardizedFileURL.path != shared.standardizedFileURL.path {
                try? FileManager.default.removeItem(at: shared)
                try? FileManager.default.copyItem(at: url, to: shared)
            }
        }
    }

    /// 读 IPA 里 Payload/*.app/Info.plist 的 bundle id 和名字（只解 Info.plist，不全解包）
    static func ipaInfo(at url: URL) throws -> (bundleID: String, name: String) {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let appURL = try FileManager.default.unzipAppBundle(at: url, to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard let info = NSDictionary(contentsOf: appURL.appendingPathComponent("Info.plist")),
              let bundleID = info["CFBundleIdentifier"] as? String else {
            throw LunaError.message("读不到 IPA 的 bundle id")
        }
        let name = (info["CFBundleDisplayName"] as? String) ?? (info["CFBundleName"] as? String) ?? bundleID
        return (bundleID, name)
    }

    /// 5.2 扩展处理策略（用户选，记住选择）：保留=每个扩展单独注册
    /// App ID + 下载描述文件一起签；移除=删掉 PlugIns 再签，不占 App ID。
    enum ExtensionPolicy: String {
        case keep, remove
    }

    struct IPAExtension: Identifiable {
        var id: String { bundleID }
        let name: String
        let bundleID: String
    }

    /// 列 IPA 里的应用扩展（PlugIns/*.appex 的名字和 bundle id）。
    static func ipaExtensions(at url: URL) -> [IPAExtension] {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard let appURL = try? FileManager.default.unzipAppBundle(at: url, to: tmp) else { return [] }
        let plugIns = appURL.appendingPathComponent("PlugIns")
        let items = (try? FileManager.default.contentsOfDirectory(at: plugIns, includingPropertiesForKeys: nil)) ?? []
        return items.filter { $0.pathExtension == "appex" }.compactMap { appex in
            guard let info = NSDictionary(contentsOf: appex.appendingPathComponent("Info.plist")),
                  let bid = info["CFBundleIdentifier"] as? String else { return nil }
            let name = (info["CFBundleDisplayName"] as? String)
                ?? (info["CFBundleName"] as? String)
                ?? appex.deletingPathExtension().lastPathComponent
            return IPAExtension(name: name, bundleID: bid)
        }
    }

    /// 完整续签/安装一个 IPA。progress 回报（阶段名, 总进度 0-1）。
    static func signAndInstall(ipaURL: URL, session: Session, team: Team,
                               accountID: String? = nil,
                               pluginURLs: [URL]? = nil,
                               extensionPolicy: ExtensionPolicy = .keep,
                               isCancelled: @escaping () async -> Bool = { false },
                               progress: @escaping (String, Double) -> Void) async throws {
        func checkCancel(_ stage: String) async throws {
            DiagLog.step("▶ 阶段", stage)
            if await isCancelled() { throw LunaError.message("已取消") }
        }
        // 3.5 进度心跳：解包/重签/打包是同步重活、阶段内无进度回报，
        // 每 10 秒补报一次同阶段进度，看门狗不误杀健康流水线。
        let heartbeat = ProgressHeartbeat(progress: progress)
        defer { heartbeat.stop() }
        let portal = DeveloperPortal.shared
        heartbeat.start(stage: "读取 IPA…", fraction: 0.02)
        let info = try ipaInfo(at: ipaURL)
        try cacheIPA(at: ipaURL, bundleID: info.bundleID, accountID: accountID)

        // 1. 证书：本地有私钥就用本地的；没有就申请新的（绝不静默撤销已有证书）
        try await checkCancel("准备签名证书…")
        progress("准备签名证书…", 0.05)
        let keyStore: KeyStore
        if let saved = loadKeyStore(accountID: accountID) {
            keyStore = saved
        } else {
            let existing = try await portal.fetchCertificates(for: team, session: session)
            // 免费账号上限 2 张：只有 1 张时还能再建一张，不用撤销。
            if existing.count >= 2 {
                throw LunaError.certificatesFull(count: existing.count)
            }
            keyStore = try await portal.addCertificate(machineName: "Luna", to: team, session: session)
            saveKeyStore(keyStore, accountID: accountID)
        }

        // 2. 设备注册。UDID 缓存复用：先签名、后开设备连接（BariStore 做法），
        // 隧道不在签名期间闲置等死；只有第一次没缓存才连设备读 UDID。
        try await checkCancel("确认设备注册…")
        progress("确认设备注册…", 0.15)
        let udid: String
        if let cached = UserDefaults.standard.string(forKey: "luna.deviceUDID") {
            udid = cached
        } else {
            udid = try await DeviceService.deviceUDID()
            UserDefaults.standard.set(udid, forKey: "luna.deviceUDID")
        }
        let devices = try await portal.fetchDevices(for: team, session: session)
        if !devices.contains(where: { $0.identifier == udid }) {
            _ = try await portal.registerDevice(name: "iPhone", identifier: udid, type: .iPhone, team: team, session: session)
        }

        // 3. App ID
        try await checkCancel("确认 App ID…")
        progress("确认 App ID…", 0.25)
        let appIDs = try await portal.fetchAppIDs(for: team, session: session)
        var effectiveBundleID = info.bundleID
        let appID: AppID
        if LunaIdentity.isLuna(info.bundleID) {
            // 1.1 自签去重：签 Luna 必须覆盖正在运行的这个 Luna，
            // 包名强制等于运行包名。绝不走自动改包名——那会另装出
            // 第二个 Luna（桌面两个、主页两行，Li 18:49 遇到的错乱）。
            effectiveBundleID = LunaIdentity.runningBundleID
            if let found = appIDs.first(where: { $0.bundleIdentifier == effectiveBundleID }) {
                appID = found
            } else {
                do {
                    appID = try await portal.addAppID(withName: info.name, bundleIdentifier: effectiveBundleID, team: team, session: session)
                } catch let error where Self.isBundleIDUnavailable(error) {
                    throw LunaError.message("Luna 的包名 \(effectiveBundleID) 已被别的账号占用，覆盖续签不了自己。已停止，没有另装第二个 Luna。换一个 Apple ID 登录再续签，或用电脑重装 Luna 后再试。")
                }
            }
            DiagLog.step("Luna 自签", "覆盖运行中的 Luna：\(effectiveBundleID)")
        } else if let found = appIDs.first(where: { $0.bundleIdentifier == info.bundleID }) {
            appID = found
        } else if let rewritten = appIDs.first(where: { $0.bundleIdentifier.hasPrefix(info.bundleID + ".") }) {
            // 之前已自动改过包名，沿用
            appID = rewritten; effectiveBundleID = rewritten.bundleIdentifier
        } else {
            do {
                appID = try await portal.addAppID(withName: info.name, bundleIdentifier: info.bundleID, team: team, session: session)
            } catch let error where Self.isBundleIDUnavailable(error) {
                // 4.3：只在包名被占用（9401 / bundleIdentifierUnavailable）时
                // 自动改包名重试；网络/会话/限额等其它错误原样抛出，不乱改名。
                let suffix = team.id.lowercased()
                effectiveBundleID = "\(info.bundleID).\(suffix)"
                DiagLog.step("自动改包名", "\(info.bundleID) 被占用，改为 \(effectiveBundleID)")
                progress("包名被占用，自动改包名…", 0.28)
                appID = try await portal.addAppID(withName: info.name, bundleIdentifier: effectiveBundleID, team: team, session: session)
            }
        }

        // 4. 描述文件
        try await checkCancel("下载描述文件…")
        progress("下载描述文件…", 0.35)
        let profile = try await portal.downloadProvisioningProfile(for: appID, team: team, session: session)

        // 5.2 扩展：保留时每个扩展单独注册 App ID（主包改过名则扩展
        // 跟着改前缀保持层级）并下载各自描述文件；移除时后面删 PlugIns。
        var profiles = [profile]
        let extensions = ipaExtensions(at: ipaURL)
        if !extensions.isEmpty {
            DiagLog.step("应用扩展", "\(extensions.count) 个：\(extensions.map(\.name).joined(separator: "、"))，策略 \(extensionPolicy.rawValue)")
        }
        if extensionPolicy == .keep {
            var knownAppIDs = appIDs
            for ext in extensions {
                var extBundleID = ext.bundleID
                if effectiveBundleID != info.bundleID, extBundleID.hasPrefix(info.bundleID + ".") {
                    extBundleID = effectiveBundleID + String(extBundleID.dropFirst(info.bundleID.count))
                }
                let extAppID: AppID
                if let found = knownAppIDs.first(where: { $0.bundleIdentifier == extBundleID }) {
                    extAppID = found
                } else {
                    progress("注册扩展 \(ext.name)…", 0.38)
                    extAppID = try await portal.addAppID(withName: ext.name,
                                                         bundleIdentifier: extBundleID,
                                                         team: team, session: session)
                    knownAppIDs.append(extAppID)
                }
                profiles.append(try await portal.downloadProvisioningProfile(
                    for: extAppID, team: team, session: session))
                DiagLog.ok("扩展描述文件", "\(ext.name) \(extBundleID)")
            }
        }

        // 5. 解包重签打包
        try await checkCancel("重签 \(info.name)")
        progress("重签 \(info.name)…", 0.5)
        heartbeat.start(stage: "重签 \(info.name)…", fraction: 0.5)
        let workDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }
        let appURL = try FileManager.default.unzipAppBundle(at: ipaURL, to: workDir)
        // 4.6 插件真注入：nil=按已注入记录自动带上（续签不丢插件），
        // 显式传数组=详情页选的（空数组=移除全部注入）。
        let pluginsToInject = pluginURLs ?? PluginService.recordedPluginURLs(bundleID: info.bundleID)
        if !pluginsToInject.isEmpty {
            progress("注入插件…", 0.52)
            let injected = try PluginService.inject(plugins: pluginsToInject, into: appURL)
            PluginService.recordInjected(names: injected, bundleID: info.bundleID)
        } else if pluginURLs != nil {
            PluginService.recordInjected(names: [], bundleID: info.bundleID)
        }
        if effectiveBundleID != info.bundleID {
            try rewriteBundleID(in: appURL, from: info.bundleID, to: effectiveBundleID)
        }
        if extensionPolicy == .remove, !extensions.isEmpty {
            try? FileManager.default.removeItem(at: appURL.appendingPathComponent("PlugIns"))
            DiagLog.ok("已移除扩展", "\(extensions.count) 个，不占 App ID")
        }
        // 6.3 签名前改名/换图标：按原 bundle id 套用记住的自定义，
        // 续签也自动带上。套用失败不挡签名（原样装），日志里留痕。
        do {
            try AppCustomization.apply(to: appURL, bundleID: info.bundleID)
        } catch {
            DiagLog.fail("自定义名称/图标", error.localizedDescription)
        }
        let signer = AppBundleSigner(team: team, keyStore: keyStore)
        try await signer.signApp(at: appURL, provisioningProfiles: profiles)
        let signedIPA = try FileManager.default.zipAppBundle(at: appURL)

        // 6. 安装到本机（安装阶段进度由 DeviceService 密集回报，停心跳）
        heartbeat.stop()
        try await checkCancel("安装到本机")
        progress("安装到本机…", 0.6)
        try await DeviceService.installIPA(at: signedIPA, bundleID: effectiveBundleID) { stage, fraction in
            progress(stage, 0.6 + fraction * 0.4)
        }
        progress("完成", 1.0)
    }

    /// 1.2 只换描述文件续签（原理同 SideStore 的 Refresh，自己实现）：
    /// 到期的是描述文件不是代码签名，证书没变时向苹果拉一份新的
    /// 描述文件装进手机就续上了，不下载 IPA、不重签、不重装，
    /// Luna 续自己也不需要缓存 IPA、不会另装出第二个。
    /// 返回新描述文件到期日 = 续签成功且已回读校验；
    /// 返回 nil = 这条路走不通（当前账号下没有这个 App ID，或
    /// 证书已换/被吊销新旧对不上），调用方回退缓存 IPA 重签。
    /// 苹果返回的到期日没延长、或装完回读不到新到期日，抛错
    /// 明说未生效，绝不假报成功。网络/会话等真错误原样抛出。
    static func renewProfilesOnly(bundleID: String, session: Session, team: Team,
                                  progress: @escaping (String, Double) -> Void) async throws -> Date? {
        let portal = DeveloperPortal.shared
        progress("确认 App ID…", 0.2)
        let appIDs = try await portal.fetchAppIDs(for: team, session: session)
        // 主包 + 扩展（扩展包名在主包名后加后缀）；改过包名的应用
        // 设备上就是改后的包名，精确匹配同样成立。
        let targets = appIDs.filter {
            $0.bundleIdentifier == bundleID || $0.bundleIdentifier.hasPrefix(bundleID + ".")
        }
        guard targets.contains(where: { $0.bundleIdentifier == bundleID }) else {
            DiagLog.step("只换描述文件", "当前账号下没有 \(bundleID) 的 App ID，回退重签")
            return nil
        }
        progress("下载新描述文件…", 0.45)
        var profiles: [ProvisioningProfile] = []
        for target in targets {
            profiles.append(try await portal.downloadProvisioningProfile(
                for: target, team: team, session: session))
        }
        guard let main = profiles.first(where: { $0.bundleIdentifier == bundleID }) else {
            DiagLog.step("只换描述文件", "没下载到 \(bundleID) 的主描述文件，回退重签")
            return nil
        }
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm"
        DiagLog.step("只换描述文件", "新描述文件到期 \(fmt.string(from: main.expirationDate))")
        // 证书比对：应用是旧证书签的，新描述文件里没有那张证书，
        // 只换证装上应用也打不开，必须回退整包重签。
        // 顺带记下手机上旧证到期日，装完回读校验要比对。
        var oldExpiry: Date?
        if let oldData = try? await DeviceService.installedProfileData(bundleID: bundleID),
           let old = try? ProvisioningProfile(data: oldData) {
            oldExpiry = old.expirationDate
            DiagLog.step("只换描述文件", "手机上旧描述文件到期 \(fmt.string(from: old.expirationDate))")
            let oldSerials = Set(old.certificates.map(\.serialNumber))
            let newSerials = Set(main.certificates.map(\.serialNumber))
            if !oldSerials.isEmpty, oldSerials.isDisjoint(with: newSerials) {
                DiagLog.step("只换描述文件", "证书已换/被吊销，新旧对不上，回退重签")
                return nil
            }
        }
        // 苹果返回的到期日没有比旧证延长、且剩余不足 6 天半，
        // 说明拿到的还是旧的那份，装了也不续命。重签走的是同一
        // 份下载，回退也一样，直接明说未生效，不假报成功。
        // （刚签完当天续签时新旧到期接近但剩余接近 7 天，不误报。）
        if let oldExpiry, main.expirationDate <= oldExpiry.addingTimeInterval(60),
           main.expirationDate.timeIntervalSinceNow < 6.5 * 86400 {
            DiagLog.fail("只换描述文件续签", "苹果返回的到期日未延长（仍为 \(fmt.string(from: main.expirationDate))）")
            throw LunaError.message("续签未生效：苹果返回的描述文件到期日没有延长，仍为 \(fmt.string(from: main.expirationDate))。稍后再试，或导入 IPA 重签。")
        }
        progress("安装新描述文件…", 0.75)
        try await DeviceService.installProfiles(profiles.map(\.data))
        // 装完回读校验：手机上最晚到期日必须达到新证到期日，
        // 读不到/没延长就明说未确认，不报成功。
        progress("校验新到期日…", 0.9)
        var readbackExpiry: Date?
        if let data = try? await DeviceService.installedProfileData(bundleID: bundleID),
           let installed = try? ProvisioningProfile(data: data) {
            readbackExpiry = installed.expirationDate
        }
        guard let readbackExpiry,
              readbackExpiry >= main.expirationDate.addingTimeInterval(-120) else {
            let seen = readbackExpiry.map { fmt.string(from: $0) } ?? "读不到"
            DiagLog.fail("只换描述文件续签", "回读到期日 \(seen)，新证到期 \(fmt.string(from: main.expirationDate))，未确认生效")
            throw LunaError.message("续签未确认生效：新描述文件已安装，但回读到期日为 \(seen)，没有延长到 \(fmt.string(from: main.expirationDate))。开热点再点一次续签，或导入 IPA 重签。")
        }
        progress("完成", 1.0)
        DiagLog.ok("只换描述文件续签", "\(bundleID)，\(profiles.count) 份，未重装应用，回读到期 \(fmt.string(from: readbackExpiry))")
        return readbackExpiry
    }

    /// 包名被占用判定：SideSign 的 bundleIdentifierUnavailable，
    /// 或苹果原文带 9401 / not available。其它错误不算。
    static func isBundleIDUnavailable(_ error: Error) -> Bool {
        if case DeveloperPortalError.bundleIdentifierUnavailable = error { return true }
        let text = "\(error) \(error.localizedDescription)".lowercased()
        return text.contains("9401") || text.contains("is not available")
            || text.contains("bundle identifier unavailable")
    }

    /// 改主包和扩展的 CFBundleIdentifier（扩展在原包名后加后缀保持层级）
    static func rewriteBundleID(in appURL: URL, from old: String, to new: String) throws {
        let fm = FileManager.default
        var plists = [appURL.appendingPathComponent("Info.plist")]
        if let plugIns = try? fm.contentsOfDirectory(at: appURL.appendingPathComponent("PlugIns"), includingPropertiesForKeys: nil) {
            plists += plugIns.map { $0.appendingPathComponent("Info.plist") }
        }
        for plist in plists {
            guard var dict = NSDictionary(contentsOf: plist) as? [String: Any],
                  let bid = dict["CFBundleIdentifier"] as? String else { continue }
            if bid == old { dict["CFBundleIdentifier"] = new }
            else if bid.hasPrefix(old + ".") { dict["CFBundleIdentifier"] = new + String(bid.dropFirst(old.count)) }
            else { continue }
            let data = try PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)
            try data.write(to: plist)
        }
    }

    // MARK: - 证书持久化（整份 .p12 进钥匙串，密码随机生成也存钥匙串；键带当前账号后缀，见文件头）

    private static func certAccounts(accountID: String?) -> (p12: String, password: String) {
        let suffix = accountID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let key = (suffix?.isEmpty == false) ? suffix! : accountKeySuffix
        return ("certP12.\(key)", "certP12Password.\(key)")
    }

    static func saveKeyStore(_ keyStore: KeyStore, accountID: String? = nil) {
        let accounts = certAccounts(accountID: accountID)
        let password = UUID().uuidString
        if let p12 = try? keyStore.exportP12(password: password) {
            KeychainStore.save(p12, account: accounts.p12)
            KeychainStore.save(Data(password.utf8), account: accounts.password)
        }
    }

    static func loadKeyStore(accountID: String? = nil) -> KeyStore? {
        let accounts = certAccounts(accountID: accountID)
        guard let p12 = KeychainStore.load(account: accounts.p12),
              let pwData = KeychainStore.load(account: accounts.password),
              let password = String(data: pwData, encoding: .utf8) else { return nil }
        return try? KeyStore(p12Data: p12, password: password)
    }

    static func importP12(data: Data, password: String?) throws {
        let keyStore = try KeyStore(p12Data: data, password: password)
        saveKeyStore(keyStore)
    }

    // MARK: - 账号证书列表/撤销（工具页和证书满弹窗共用）

    static func fetchCertificates(session: Session, team: Team) async throws -> [X509Certificate] {
        let certs = try await DeveloperPortal.shared.fetchCertificates(for: team, session: session)
        return certs.sorted { $0.creationDate < $1.creationDate }
    }

    /// 撤销一张证书。若撤销的正是本机私钥对应的那张，顺手清掉本地私钥，
    /// 免得下次签名拿着已撤销证书的私钥去签。
    static func revokeCertificate(_ cert: X509Certificate, session: Session, team: Team) async throws {
        _ = try await DeveloperPortal.shared.revokeCertificate(cert, for: team, session: session)
        if let local = loadKeyStore(),
           local.certificate.serialNumber.caseInsensitiveCompare(cert.serialNumber) == .orderedSame {
            KeychainStore.delete(account: certP12Account)
            KeychainStore.delete(account: certP12PasswordAccount)
        }
    }

    /// 撤销最旧的一张（腾一个名额就够新建）。返回被撤销证书的名字。
    @discardableResult
    static func revokeOldestCertificate(session: Session, team: Team) async throws -> String {
        let certs = try await fetchCertificates(session: session, team: team)
        guard let oldest = certs.first else {
            throw LunaError.message("账号下没有可撤销的证书")
        }
        try await revokeCertificate(oldest, session: session, team: team)
        return oldest.machineName ?? oldest.name
    }

    /// 本机私钥对应证书的序列号（没有本机证书返回 nil）
    static func localCertificateSerial() -> String? {
        loadKeyStore()?.certificate.serialNumber
    }

    /// 新建一张证书并存为本机证书（私钥进钥匙串）。名额满时苹果会报错，原样抛出。
    static func createCertificate(session: Session, team: Team) async throws {
        let keyStore = try await DeveloperPortal.shared.addCertificate(machineName: "Luna", to: team, session: session)
        saveKeyStore(keyStore)
    }

    static func exportP12(password: String) throws -> Data {
        guard let keyStore = loadKeyStore() else {
            throw LunaError.message("本机还没有证书，先登录并续签一次，或导入 .p12")
        }
        return try keyStore.exportP12(password: password)
    }
}


/// 3.5：签名阶段进度心跳。start 后每 10 秒补报同阶段进度，
/// stop/换阶段即停旧的。progress 回调在 AppState 侧跳主线程，线程安全。
final class ProgressHeartbeat {
    private let progress: (String, Double) -> Void
    private let lock = NSLock()
    private var task: Task<Void, Never>?

    init(progress: @escaping (String, Double) -> Void) { self.progress = progress }

    func start(stage: String, fraction: Double) {
        stop()
        let progress = self.progress
        let task = Task.detached {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                if Task.isCancelled { return }
                progress(stage, fraction)
            }
        }
        lock.lock(); self.task = task; lock.unlock()
    }

    func stop() {
        lock.lock(); let task = self.task; self.task = nil; lock.unlock()
        task?.cancel()
    }
}
