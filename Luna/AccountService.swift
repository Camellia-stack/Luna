import Foundation
import SideSign

/// Apple ID 登录：远程 anisette + SideSign SRP 登录。
/// 2026-12 苹果三连改规则：
/// 1. 12-25 起 GrandSlam 要求应用身份头，client-info 里 <macOS; 写法回 503
///    （已在 Vendor/SideSign 本地补丁里补齐，PR #13）；
/// 2. 不带序列号新生成的 anisette 身份约 11/12 被拒（-29004 环境不匹配），
///    生成身份时带序列号 C02000000000 则基本一次过（SideInstaller 2.7.3
///    2026-12-28 实测 30/30；只在登录请求里带没用）；
/// 3. -20970 是缺应用身份头时在密码校验前就回的，不是密码错。
/// 所以登录优先带序列号生成身份，失败自动轮换服务器+新鲜身份重试。
/// 密码只存钥匙串；anisette 服务器看不到 Apple ID/密码（SRP 协议）。
enum AccountService {
    static let serverListURL = URL(string: "https://servers.sidestore.io/servers.json")!
    /// 最多尝试次数。带序列号正常第 1 次就过；后面是兜底轮换。
    static let maxAttempts = 24
    /// 生成身份用的序列号（iLoader/SideStore/SideInstaller 同款，非真机序列号）。
    static let provisioningSerial = "C02000000000"
    /// 身份生成和登录统一报当前 Mac，避免服务器默认的旧 client-info 被 503/-29004。
    static let clientInfo = "<MacBookPro18,3> <Mac OS X;26.6;25F84> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
    /// 带序列号的尝试次数，之后改不带序列号
    /// （防苹果哪天专门封这个公共序列号，SideInstaller 同策略）。
    static let serialAttempts = 8

    private struct ServerList: Decodable {
        struct Server: Decodable { let name: String; let address: String; let kind: Int? }
        let servers: [Server]
    }

    /// 5.9：用户在工具页手动选的 Anisette 服务器。
    /// 选择存 SettingsKeys.anisetteChoice（空 = 自动选择）。
    /// 只认 https 且带 host 的地址；存了坏值按自动处理，不让登录卡死。
    static func manualServer() -> URL? {
        let raw = UserDefaults.standard.string(forKey: SettingsKeys.anisetteChoice) ?? ""
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              url.scheme == "https",
              let host = url.host, !host.isEmpty else {
            return nil
        }
        return url
    }

    /// 拉服务器列表，Mac ADI（kind 2）优先、Windows（kind 1）次之。
    static func fetchServerURLs() async -> [URL] {
        let fallback = [URL(string: "https://mac-ani.jkcoxson.com")!,
                        URL(string: "https://ani.sidestore.io")!,
                        URL(string: "https://new.ani.sidestore.io")!,
                        URL(string: "https://ani.jkcoxson.com")!,
                        URL(string: "https://win.ani.sidestore.io")!]
        var listRequest = URLRequest(url: serverListURL)
        listRequest.timeoutInterval = 8
        guard let (data, _) = try? await URLSession.shared.data(for: listRequest),
              let list = try? JSONDecoder().decode(ServerList.self, from: data) else {
            return fallback
        }
        let sorted = list.servers.sorted { a, b in
            let rank: (Int?) -> Int = { $0 == 2 ? 0 : ($0 == 1 ? 1 : 2) }
            return rank(a.kind) < rank(b.kind)
        }
        let urls = sorted.compactMap { URL(string: $0.address) }
            .filter { $0.scheme == "https" }
        return urls.isEmpty ? fallback : urls
    }

    /// 只有这些错误重试没意义、立即停：密码错、限流、验证码错/取消、账号需修复。
    /// 其余全部继续轮换——包括 503、-29004、-20970、-22410、
    /// "bad response"、网络错误、anisette 服务器错误。
    /// （1.8 的 bug：白名单漏了 "bad response"，第一个服务器就停了。）
    private static func isFatal(_ error: Error) -> Bool {
        if let portalError = error as? DeveloperPortalError {
            switch portalError {
            case .incorrectCredentials, .tooManyAttempts,
                 .incorrectVerificationCode, .userCancelled,
                 .appSpecificPasswordRequired, .accountRepairRequired:
                return true
            default:
                return false
            }
        }
        let text = "\(error) \(error.localizedDescription)".lowercased()
        let markers = ["-22406", "-22411", "-21668", "-21669", "-20101", "-20102",
                       "password is incorrect", "incorrect password",
                       "too many attempts", "rate limit", "429",
                       "cancelled by the user", "canceled by the user"]
        return markers.contains { text.contains($0) }
    }

    /// 单次尝试（含生成身份+登录请求，不含等用户输验证码的宽限由调用方把握）
    /// 的整体超时：超时就换下一个服务器快速轮换，不在一个慢服务器上耗 60 秒。
    static let attemptTimeout: TimeInterval = 30

    /// 通用超时竞速（3.5 公开给 AppState 包 fetchTeams 等无超时调用）。
    static func withTimeout<T>(seconds: TimeInterval,
                               _ work: @escaping () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await work() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw LunaError.message("操作超时（\(Int(seconds)) 秒）")
            }
            guard let result = try await group.next() else {
                throw LunaError.message("登录尝试无结果")
            }
            group.cancelAll()
            return result
        }
    }

    private static func withAttemptTimeout<T>(_ work: @escaping () async throws -> T) async throws -> T {
        try await withTimeout(seconds: attemptTimeout, work)
    }

    static func login(appleID: String, password: String,
                      onProgress: @escaping (String) -> Void,
                      onAnisetteServer: @escaping (URL) -> Void,
                      verificationHandler: @escaping DeveloperPortal.VerificationHandler) async throws -> AuthSession {
        // 5.9：手动选了服务器就固定用那一台登录，不拉列表、不偷偷轮换
        // 到别的服务器（旧版选择只存不用，登录永远自动轮换）。
        // 每次尝试仍换新鲜身份、带序列号优先，和自动模式同一套重试；
        // 那台一直失败就如实报错，引导去工具页改自动选择或换一台。
        // 自动选择时保持原行为：拉列表 Mac 优先、失败轮换下一个。
        let manual = manualServer()
        let servers: [URL]
        if let manual {
            servers = [manual]
            DiagLog.step("Anisette 服务器", "手动选择 \(manual.host ?? manual.absoluteString)，本次登录固定用它")
        } else {
            servers = await fetchServerURLs()
            DiagLog.step("Anisette 服务器", "自动选择，失败轮换（共 \(servers.count) 台候选）")
        }
        var lastError: Error?
        // App 内绕不过系统 VPN：代理开着时 anisette/苹果请求都走代理出口，
        // 代理节点慢或被苹果风控就会一直超时。提前把话说清。
        let vpnHint = NetworkState.current().hasVPN
            ? "检测到代理/VPN 开着，登录一直超时请先关掉小火箭/WireGuard 再试。"
            : ""

        for attempt in 1...maxAttempts {
            let server = servers[(attempt - 1) % servers.count]
            let useSerial = attempt <= serialAttempts
            onProgress(manual != nil
                ? "正在用手动选择的服务器（\(server.host ?? "")）尝试第 \(attempt)/\(maxAttempts) 次…\(vpnHint)"
                : "正在尝试第 \(attempt)/\(maxAttempts) 个服务器（\(server.host ?? "")）…\(vpnHint)")
            let identifier = UUID()
            do {
                // 每次换新鲜身份，不复用旧 adiBlob：被拒的身份重试多少次都还是被拒。
                AnisetteDataManager.shared.clearCache()
                let result = try await withAttemptTimeout {
                    try await AnisetteDataManager.shared.fetchAnisetteDataWithFailover(
                    servers: [server],
                    identifier: identifier,
                    existingAdiBlob: nil,
                    serialNumber: useSerial ? provisioningSerial : nil,
                    clientInfoOverride: clientInfo,
                    onSuccess: { url in onAnisetteServer(url) }
                    )
                }
                var anisetteData = result.data
                // 登录必须用生成身份时的同一个序列号，服务器回的别的就覆盖掉。
                if useSerial { anisetteData.serialNumber = provisioningSerial }
                // 3.5：authenticate 整体 180 秒超时（含等输验证码的宽限，
                // 验证码弹窗自身另有 120 秒自动取消）。旧版无超时，SRP
                // 卡住登录永久挂起只能强退。
                let auth = try await withTimeout(seconds: 180) {
                    try await DeveloperPortal.shared.authenticate(
                        appleID: appleID,
                        password: password,
                        anisetteData: anisetteData,
                        xcodeVersion: "26.0",
                        verificationHandler: verificationHandler
                    )
                }
                // 3.7 多账号：身份上下文按账号键（去空格小写邮箱）分开存，
                // 只写这个账号的键，绝不覆盖旧版无后缀键（那是旧账号的备份）
                // 和其它账号的上下文。登录失败走不到这里，旧上下文不动。
                let key = AccountKey.normalize(appleID)
                if let blob = result.newAdiBlob {
                    KeychainStore.save(blob, account: "adiBlob.\(key)")
                }
                // 保存登录身份上下文：后续开发者 API 请求前要用同一服务器、
                // 同一 identifier、同一 adiBlob、同一序列号刷新 anisette 数据。
                // anisette 的 oneTimePassword/clientTime 有时间窗（几分钟），
                // 登录时那份静态复用会被苹果判 session expired (-1)。
                UserDefaults.standard.set(identifier.uuidString, forKey: "anisetteIdentifier.\(key)")
                UserDefaults.standard.set(server.absoluteString, forKey: "anisetteServerURL.\(key)")
                UserDefaults.standard.set(useSerial, forKey: "anisetteUsedSerial.\(key)")
                DiagLog.ok("Anisette 服务器",
                           "\(manual != nil ? "手动" : "自动") \(server.host ?? server.absoluteString) 登录成功，后续刷新沿用这台")
                return auth
            } catch {
                lastError = error
                if isFatal(error) { throw error }
                // 身份被拒/服务器错误：换下一个服务器+新鲜身份继续
            }
        }
        let lastText = lastError?.localizedDescription ?? "未知"
        let timedOut = lastText.lowercased().contains("timed out") || lastText.contains("超时")
        if let manual {
            // 手动固定一台失败：说清是这台的问题，给出改自动/换一台的路，
            // 不再笼统说「再点一次继续尝试」（再点还是同一台）。
            DiagLog.fail("Anisette 服务器", "手动选择的 \(manual.host ?? "") 试了 \(maxAttempts) 次仍失败")
            throw LunaError.message(timedOut
                ? "手动选择的服务器（\(manual.host ?? "")）一直超时，多半是这台连不上。去工具页「Anisette 服务器」改回自动选择或换一台再登录。\(vpnHint)（最后错误：\(lastText)）"
                : "手动选择的服务器（\(manual.host ?? "")）试了 \(maxAttempts) 次都被拒绝。去工具页「Anisette 服务器」改回自动选择或换一台再登录。\(vpnHint)（最后错误：\(lastText)）")
        }
        throw LunaError.message(timedOut
            ? "登录一直超时，多半是网络到 anisette/苹果服务器不通。\(vpnHint.isEmpty ? "关掉代理、换 Wi-Fi/蜂窝再试。" : vpnHint)（最后错误：\(lastText)）"
            : "试了 \(maxAttempts) 次都被苹果或 anisette 服务器拒绝，再点一次登录继续尝试。\(vpnHint)（最后错误：\(lastText)）")
    }

    /// 旧版（3.6 及以前）无后缀身份上下文迁移到指定账号的键下：
    /// adiBlob / anisetteIdentifier / anisetteServerURL / anisetteUsedSerial
    /// 只在目标键缺失时复制，旧键保留作备份不删。幂等，可重复调用。
    /// 只能传旧账号的键——传错会把旧身份复制给别的账号。
    static func migrateLegacyContext(to accountID: String) {
        let key = AccountKey.normalize(accountID)
        guard !key.isEmpty else { return }
        if KeychainStore.load(account: "adiBlob.\(key)") == nil,
           let legacyBlob = KeychainStore.load(account: "adiBlob") {
            KeychainStore.save(legacyBlob, account: "adiBlob.\(key)")
        }
        let defaults = UserDefaults.standard
        for base in ["anisetteIdentifier", "anisetteServerURL", "anisetteUsedSerial"] {
            let keyed = "\(base).\(key)"
            if defaults.object(forKey: keyed) == nil,
               let legacy = defaults.object(forKey: base) {
                defaults.set(legacy, forKey: keyed)
            }
        }
    }

    /// 删除某账号的身份上下文（退出该账号时用）。只删带后缀的键，
    /// 旧版无后缀备份不动。
    static func removeContext(for accountID: String) {
        let key = AccountKey.normalize(accountID)
        guard !key.isEmpty else { return }
        KeychainStore.delete(account: "adiBlob.\(key)")
        let defaults = UserDefaults.standard
        for base in ["anisetteIdentifier", "anisetteServerURL", "anisetteUsedSerial"] {
            defaults.removeObject(forKey: "\(base).\(key)")
        }
    }

    /// 开发者 API 操作前刷新 anisette 数据：同一服务器、同一 identifier、
    /// 同一 adiBlob、同一序列号，只换新鲜的 oneTimePassword/clientTime，
    /// dsid/authToken 不动。SideStore 同做法（缓存 adiBlob 复用、每次现取 OTP）。
    /// 3.7：上下文按 accountID（账号键）取，只认该账号自己的键，
    /// 不回退旧版无后缀键，避免拿别的账号身份刷新。没有上下文就原样
    /// 返回，靠上层报错提示重新登录。
    static func refreshAnisette(in session: Session, accountID: String) async -> Session {
        let key = AccountKey.normalize(accountID)
        guard !key.isEmpty else { return session }
        let defaults = UserDefaults.standard
        guard let idText = defaults.string(forKey: "anisetteIdentifier.\(key)"),
              let identifier = UUID(uuidString: idText),
              let serverText = defaults.string(forKey: "anisetteServerURL.\(key)"),
              let server = URL(string: serverText) else {
            return session
        }
        let useSerial = defaults.bool(forKey: "anisetteUsedSerial.\(key)")
        let blob = KeychainStore.load(account: "adiBlob.\(key)")
        // 绕开 30 秒远程缓存，确保拿到新鲜 OTP。
        AnisetteDataManager.shared.clearCache()
        guard let result = try? await withAttemptTimeout({
            try await AnisetteDataManager.shared.fetchAnisetteDataWithFailover(
                servers: [server],
                identifier: identifier,
                existingAdiBlob: blob,
                serialNumber: useSerial ? provisioningSerial : nil,
                clientInfoOverride: clientInfo
            )
        }) else {
            return session
        }
        if let newBlob = result.newAdiBlob {
            KeychainStore.save(newBlob, account: "adiBlob.\(key)")
        }
        var refreshed = session
        var data = result.data
        if useSerial { data.serialNumber = provisioningSerial }
        refreshed.anisetteData = data
        return refreshed
    }

    /// 苹果回的会话失效（多半是 anisette OTP 过期，刷新后重试一次即可）。
    static func isSessionExpired(_ error: Error) -> Bool {
        let text = error.localizedDescription.lowercased()
        return text.contains("session has expired") || text.contains("session expired")
    }
}
