import Foundation

/// 配对文件存储。配对文件是设备凭证：只存 App 沙盒，绝不上传、绝不外发。
enum PairingStore {
    static var fileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("pairingFile.plist")
    }

    static var isImported: Bool {
        FileManager.default.fileExists(atPath: fileURL.path)
    }

    static var importedDate: Date? {
        (try? FileManager.default.attributesOfItem(atPath: fileURL.path))?[.modificationDate] as? Date
    }

    /// 校验是 composite（lockdown + RPPairing）还是单格式，返回描述。
    static func describe(data: Data) -> String {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let dict = plist as? [String: Any] else {
            return "无法解析的配对文件"
        }
        let hasLockdown = dict["HostID"] != nil || dict["SystemBUID"] != nil || dict["HostPrivateKey"] != nil
        let hasRP = dict["public_key"] != nil && dict["private_key"] != nil && dict["identifier"] != nil
        if hasLockdown && hasRP { return "复合配对文件（lockdown + RPPairing）" }
        if hasLockdown { return "lockdown 配对文件" }
        if hasRP { return "RPPairing 配对文件" }
        return "已导入（格式未识别，连接时再验证）"
    }

    static func importFile(from url: URL) throws -> String {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try data.write(to: fileURL, options: .completeFileProtection)
        return describe(data: data)
    }

    static func loadData() -> Data? {
        try? Data(contentsOf: fileURL)
    }

    static func remove() {
        try? FileManager.default.removeItem(at: fileURL)
        let rp = fileURL.deletingLastPathComponent().appendingPathComponent("pairingFile-rp.plist")
        try? FileManager.default.removeItem(at: rp)
    }
}
