import Foundation

struct InstalledApp: Identifiable, Hashable {
    var id: String { bundleID }
    let bundleID: String
    let name: String
    let version: String
    /// 描述文件到期时间（来自 misagent），nil 表示没查到（多半是 App Store 应用）
    var profileExpiration: Date?
    /// 描述文件签发时间，用总有效期区分免费 7 天 / 企业签
    var profileCreation: Date?
    /// 本地缓存了 IPA 才能续签
    var hasCachedIPA: Bool = false
    /// 设备渲染的应用图标 PNG（icon service），nil 用占位
    var iconData: Data?
    /// 应用占用大小（字节，installation_proxy 的磁盘用量），nil 不显示
    var sizeBytes: Int64?
    /// Luna 导入签名/管理过的应用（有缓存 IPA），或 Luna 本身
    var isManagedByLuna: Bool = false

    var remainingDays: Int? {
        guard let exp = profileExpiration else { return nil }
        return Calendar.current.dateComponents([.day], from: Date(), to: exp).day
    }

    /// 免费账号自签：描述文件总有效期约 7 天。企业签（89 天等）不算自签，
    /// Luna 续不了它，混在自签列表里只会误导。
    var isSideloaded: Bool {
        guard let exp = profileExpiration else { return false }
        if let creation = profileCreation {
            return exp.timeIntervalSince(creation) <= 10 * 86400
        }
        // 没签发时间时退化看剩余天数
        return (remainingDays ?? 999) <= 10
    }
}

struct SourceApp: Identifiable, Hashable {
    var id: String { bundleID + version }
    let name: String
    let bundleID: String
    let version: String
    let downloadURL: URL
    let iconURL: URL?
    let subtitle: String?
    /// IPA 大小（字节，source.json 的 size），nil 不显示
    var sizeBytes: Int64? = nil
}

/// Luna 自身身份：源里/ IPA 里是基础包名 com.luna.signer，
/// 实际装到手机上可能带团队后缀。凡是基础包名或其后缀变体，
/// 都认作同一个 Luna——自签必须覆盖正在运行的这个，绝不生成第二个。
enum LunaIdentity {
    static let baseBundleID = "com.luna.signer"
    static var runningBundleID: String { Bundle.main.bundleIdentifier ?? baseBundleID }
    static func isLuna(_ bundleID: String) -> Bool {
        bundleID == baseBundleID || bundleID.hasPrefix(baseBundleID + ".")
    }
    static func isRunningLuna(_ bundleID: String) -> Bool {
        bundleID == runningBundleID
    }
}

struct AppSource: Identifiable, Codable, Hashable {
    var id: String { url.absoluteString }
    let name: String
    let url: URL
    /// 行尾小标签（「自有源」/「官方」），用户自己添加的源为 nil 不显示。
    /// 可选字段：旧版存档没有这个键也能解码。
    var badge: String? = nil
    /// 界面显示的域名，和实际拉取地址不一致时用（如山茶花源拉 GitHub、
    /// 显示 camelliamusic.cc.cd），nil 时显示 url 的 host。
    var displayDomain: String? = nil

    var domain: String { displayDomain ?? url.host ?? url.absoluteString }

    /// 1.1：Luna 自有源内置（像 SideStore 那样打开就有），
    /// 置顶、不可移除；用户手动加的同址源与它合并成一个，不重复出现。
    static let lunaBuiltInURL = URL(string: "https://raw.githubusercontent.com/Camellia-stack/Luna/main/source.json")!
    static var lunaBuiltIn: AppSource {
        AppSource(name: "Luna", url: lunaBuiltInURL, badge: "自有源",
                  displayDomain: "github.com/Camellia-stack/Luna")
    }
    var isBuiltIn: Bool { Self.normalizedKey(url) == Self.normalizedKey(Self.lunaBuiltInURL) }

    /// 地址归一化键：大小写/尾斜杠/http 与 https 差异都算同一个源，去重用。
    static func normalizedKey(_ url: URL) -> String {
        var text = url.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if text.hasPrefix("http://") { text = "https://" + String(text.dropFirst(7)) }
        while text.hasSuffix("/") { text.removeLast() }
        return text
    }
}

enum LunaError: LocalizedError {
    case message(String)
    /// idevice 原始错误：界面只显示中文人话，原始详情留给复制排查
    case device(code: Int, detail: String)
    /// 账号证书已满且本机没有私钥：界面给「撤销旧证书并重试」按钮
    case certificatesFull(count: Int)

    var errorDescription: String? {
        switch self {
        case .message(let m): return m
        case .device(_, let detail): return Self.humanMessage(detail: detail)
        case .certificatesFull(let count):
            return "账号下已有 \(count) 张证书但本机没有私钥，签不了。撤销一张旧证书后 Luna 能新建（被撤销证书签的应用会失效，之后用 Luna 重新签回来），或去工具页「证书管理」导入 .p12 / 删除旧证书。"
        }
    }

    /// 给排查用的完整原文
    var fullDetail: String {
        switch self {
        case .message(let m): return m
        case .device(let code, let detail): return "设备连接错误（\(code)）：\(detail)"
        case .certificatesFull(let count): return "certificatesFull(count: \(count))"
        }
    }

    private static func humanMessage(detail: String) -> String {
        let d = detail.lowercased()
        if d.contains("adapter closed") || d.contains("networkunreachable") {
            return "和手机的连接中途断了，Luna 已自动重连重试过还是不行。开着个人热点再试一次，还不行就重启 Luna"
        }
        if d.contains("unexpected eof") || d.contains("close_notify") {
            return "连上手机后被系统断开了。关掉小火箭/WireGuard、确认没开飞行模式，再试一次；还不行就重新导入配对文件"
        }
        if d.contains("connection refused") || d.contains("os error 61") {
            return "手机拒绝了连接。确认没开飞行模式，关掉小火箭/WireGuard 再试"
        }
        if d.contains("timed out") || d.contains("timeout") {
            return "连接超时。确认网络正常、没开飞行模式，再试一次"
        }
        if d.contains("pairing") || d.contains("certificate") || d.contains("tls") || d.contains("ssl") {
            return "配对文件可能失效了。用 iLoader 重新导出配对文件，再到设置页重新导入"
        }
        if d.contains("invalid") && d.contains("arg") {
            return "内部参数错误，把详情复制发回来排查"
        }
        return "设备连接失败，把详情复制发回来排查"
    }
}

/// 连接方式（设置页可选，持久化）。
/// 直连 = classic lockdownd 免 Wi-Fi 路线（默认）；
/// 其余四种都是回环反射：对应 VPN 把 10.7.0.1 流量在手机内部绕回来，
/// Luna 走 10.7.0.1:49152 RPPairing 隧道（SideStore 同款），区别只是谁来绕。
enum ConnectionMethod: String, CaseIterable, Identifiable {
    case direct
    case wireGuard
    case shadowrocket
    case clashMi
    case localDevVPN

    var id: String { rawValue }

    var title: String {
        switch self {
        case .direct: return "直连（免 Wi-Fi）"
        case .wireGuard: return "WireGuard 回环"
        case .shadowrocket: return "小火箭回环"
        case .clashMi: return "ClashMi 回环"
        case .localDevVPN: return "LocalDevVPN 回环"
        }
    }

    var usage: String {
        switch self {
        case .direct:
            return "不用开任何 VPN。连着 Wi-Fi 直接续签；没 Wi-Fi 时会提示打开个人热点，打开后自动继续（纯蜂窝传不了大文件）。"
        case .wireGuard:
            return "先在 WireGuard 里打开 SideStore 回环隧道（10.7.0.1），再回来续签。回环开着时小火箭等代理会被顶掉。"
        case .shadowrocket:
            return "小火箭开着，且配置里有 10.7.0.1 回环规则时选这个，代理和续签能同时用。没有回环规则连不上。"
        case .clashMi:
            return "ClashMi 开着，且配置里有 10.7.0.1 回环（TUN/规则）时选这个，代理和续签能同时用。没有回环连不上。"
        case .localDevVPN:
            return "先打开 LocalDevVPN 并连接，再回来续签。专用回环最稳，但会顶掉小火箭等代理。"
        }
    }

    var isLoopback: Bool { self != .direct }

    static var current: ConnectionMethod {
        get {
            let raw = UserDefaults.standard.string(forKey: "connectionMethod") ?? ""
            return ConnectionMethod(rawValue: raw) ?? .direct
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "connectionMethod") }
    }
}

/// 可视化进度浮层状态：阶段名 + 进度（nil 表示还没百分比）+ 开始时间（算已耗时）。
struct BusyProgress {
    var stage: String
    var fraction: Double?
    var startedAt: Date
}

/// 3.7 多账号：账号键 = 去首尾空格、小写的邮箱。
/// 钥匙串 / UserDefaults 的每账号键都以它为后缀
/// （如 authSession.<key>、anisetteIdentifier.<key>），全 App 只此一处归一化，
/// 避免各层拼键规则不一致导致串账号。
enum AccountKey {
    static func normalize(_ email: String) -> String {
        email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
