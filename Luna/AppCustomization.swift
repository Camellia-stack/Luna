import Foundation

/// 6.3 签名前改名/换图标：按原 bundle id 记住，之后每次签名/续签
/// 自动套用（导入弹窗和详情页都能改，恢复默认即清除）。
/// 名字存 UserDefaults，图标 PNG 存 Application Support/CustomIcons。
/// 套用时机在 SigningService 解包后、重签前：改 Info.plist 的
/// 显示名，并把图标文件写进 .app、让 CFBundleIcons 指向它
/// （去掉 CFBundleIconName，免得系统还去 Assets.car 里找原图标）。
enum AppCustomization {

    private static func nameKey(_ bundleID: String) -> String {
        "luna.customName.\(bundleID)"
    }

    private static var iconsDirectory: URL {
        let dir = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CustomIcons", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func iconURL(_ bundleID: String) -> URL {
        iconsDirectory.appendingPathComponent("\(bundleID).png")
    }

    static func customName(bundleID: String) -> String? {
        let saved = UserDefaults.standard.string(forKey: nameKey(bundleID))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (saved?.isEmpty == false) ? saved : nil
    }

    /// 传 nil/空串 = 恢复原名。
    static func setCustomName(_ name: String?, bundleID: String) {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmed, !trimmed.isEmpty {
            UserDefaults.standard.set(trimmed, forKey: nameKey(bundleID))
        } else {
            UserDefaults.standard.removeObject(forKey: nameKey(bundleID))
        }
    }

    static func customIconData(bundleID: String) -> Data? {
        try? Data(contentsOf: iconURL(bundleID))
    }

    /// 传 nil = 恢复原图标。
    static func setCustomIcon(_ pngData: Data?, bundleID: String) {
        if let pngData {
            try? pngData.write(to: iconURL(bundleID), options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: iconURL(bundleID))
        }
    }

    static func clear(bundleID: String) {
        setCustomName(nil, bundleID: bundleID)
        setCustomIcon(nil, bundleID: bundleID)
    }

    static func hasCustomization(bundleID: String) -> Bool {
        customName(bundleID: bundleID) != nil || customIconData(bundleID: bundleID) != nil
    }

    /// 把记住的名字/图标套到已解包的 .app 上。没自定义直接返回。
    static func apply(to appURL: URL, bundleID: String) throws {
        let name = customName(bundleID: bundleID)
        let iconData = customIconData(bundleID: bundleID)
        guard name != nil || iconData != nil else { return }

        let plistURL = appURL.appendingPathComponent("Info.plist")
        guard var dict = NSDictionary(contentsOf: plistURL) as? [String: Any] else {
            throw LunaError.message("读不到应用的 Info.plist，自定义没套上")
        }

        if let name {
            dict["CFBundleDisplayName"] = name
            dict["CFBundleName"] = name
            // 本地化 InfoPlist.strings 里的显示名会盖过 Info.plist，
            // 逐个语言包一起改（读不懂的跳过，不硬改）。
            patchLocalizedNames(in: appURL, name: name)
        }

        if let iconData {
            // 同一份 180px PNG 写三个文件名，系统按需缩放取用
            for file in ["LunaCustomIcon.png", "LunaCustomIcon@2x.png", "LunaCustomIcon@3x.png"] {
                try iconData.write(to: appURL.appendingPathComponent(file), options: .atomic)
            }
            dict["CFBundleIconFiles"] = ["LunaCustomIcon"]
            for key in ["CFBundleIcons", "CFBundleIcons~ipad"] {
                var icons = dict[key] as? [String: Any] ?? [:]
                var primary = icons["CFBundlePrimaryIcon"] as? [String: Any] ?? [:]
                primary["CFBundleIconFiles"] = ["LunaCustomIcon"]
                // 去掉资源目录图标名，否则系统优先用 Assets.car 里的原图标
                primary.removeValue(forKey: "CFBundleIconName")
                icons["CFBundlePrimaryIcon"] = primary
                dict[key] = icons
            }
        }

        let data = try PropertyListSerialization.data(
            fromPropertyList: dict, format: .binary, options: 0)
        try data.write(to: plistURL, options: .atomic)
        DiagLog.ok("自定义名称/图标",
                   "\(bundleID)\(name.map { " 名=\($0)" } ?? "")\(iconData != nil ? " 图标已换" : "")")
    }

    private static func patchLocalizedNames(in appURL: URL, name: String) {
        let fm = FileManager.default
        let entries = (try? fm.contentsOfDirectory(at: appURL, includingPropertiesForKeys: nil)) ?? []
        for entry in entries where entry.pathExtension == "lproj" {
            let strings = entry.appendingPathComponent("InfoPlist.strings")
            guard var dict = NSDictionary(contentsOf: strings) as? [String: Any],
                  dict["CFBundleDisplayName"] != nil || dict["CFBundleName"] != nil
            else { continue }
            dict["CFBundleDisplayName"] = name
            dict["CFBundleName"] = name
            if let data = try? PropertyListSerialization.data(
                fromPropertyList: dict, format: .binary, options: 0) {
                try? data.write(to: strings, options: .atomic)
            }
        }
    }
}
