import Foundation

/// 5.2 已停用应用记录（自研）：数据备份在 Luna 沙盒
/// Application Support/Deactivated/<bundleID>/data，记录 meta.json 同目录。
struct DeactivatedApp: Identifiable, Codable {
    var id: String { bundleID }
    let bundleID: String
    let name: String
    let version: String
    let deactivatedAt: Date
    let bytes: Int64
    let fileCount: Int
}

enum DeactivatedApps {
    private static var baseDir: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory,
                                           in: .userDomainMask)[0]
            .appendingPathComponent("Deactivated", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func recordDir(bundleID: String) -> URL {
        baseDir.appendingPathComponent(
            bundleID.replacingOccurrences(of: "/", with: "_"), isDirectory: true)
    }

    static func dataDir(bundleID: String) -> URL {
        recordDir(bundleID: bundleID).appendingPathComponent("data", isDirectory: true)
    }

    static func list() -> [DeactivatedApp] {
        let dirs = (try? FileManager.default.contentsOfDirectory(
            at: baseDir, includingPropertiesForKeys: nil)) ?? []
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return dirs.compactMap { dir in
            guard let data = try? Data(contentsOf: dir.appendingPathComponent("meta.json"))
            else { return nil }
            return try? decoder.decode(DeactivatedApp.self, from: data)
        }
        .sorted { $0.deactivatedAt > $1.deactivatedAt }
    }

    static func save(_ record: DeactivatedApp) {
        let dir = recordDir(bundleID: record.bundleID)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(record) {
            try? data.write(to: dir.appendingPathComponent("meta.json"))
        }
    }

    static func remove(bundleID: String) {
        try? FileManager.default.removeItem(at: recordDir(bundleID: bundleID))
    }
}
