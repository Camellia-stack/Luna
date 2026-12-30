import Foundation

/// 诊断日志（5.1 重做）：每次操作自动记一个文件。
///
/// 旧版所有操作追加进同一个 diag-log.txt，日志页进来要把整份大文本
/// 塞进一个 Text 排版，越用越卡、进来就假死。
/// 5.1：reset(title) = 开始一次操作，新建一个日志文件，后续 step/ok/fail
/// 都写进这个文件；没开操作时的零散记录进「运行日志」文件（每次启动一个）。
/// 日志页只列文件（标题/时间/大小），点开才读单个文件，可导出分享。
/// 最多保留 60 个文件，超了删最旧的（当前正在写的除外）。
/// UDID 全文打码后再写，不落盘原文。
enum DiagLog {
    struct LogFile: Identifiable, Sendable {
        let url: URL
        let title: String
        let date: Date
        let bytes: Int64
        var id: URL { url }
    }

    private static let lock = NSLock()
    private static let maxFiles = 60
    private static var currentURL: URL?
    private static var migratedLegacy = false

    private static var logsDir: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("Logs", isDirectory: true)
    }

    private static var legacyURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("diag-log.txt")
    }

    // MARK: - 写入

    /// 开始一次操作：新建一个日志文件（旧名 reset 保留，调用点不用改）。
    static func reset(_ title: String) {
        lock.lock(); defer { lock.unlock() }
        ensureDirLocked()
        let url = makeFileURLLocked(title: title)
        currentURL = url
        appendLocked("=== \(title) \(ISO8601DateFormatter().string(from: Date())) ===", to: url)
        pruneLocked()
    }

    static func step(_ name: String, _ detail: String = "") {
        append(detail.isEmpty ? "· \(name)" : "· \(name)：\(detail)")
    }

    static func ok(_ name: String, _ detail: String = "") {
        append(detail.isEmpty ? "✓ \(name)" : "✓ \(name)：\(detail)")
    }

    static func fail(_ name: String, _ detail: String) {
        append("✗ \(name)：\(detail)")
    }

    private static func append(_ rawLine: String) {
        lock.lock(); defer { lock.unlock() }
        ensureDirLocked()
        if currentURL == nil {
            currentURL = makeFileURLLocked(title: "运行日志")
            pruneLocked()
        }
        guard let url = currentURL else { return }
        appendLocked(rawLine, to: url)
    }

    private static func appendLocked(_ rawLine: String, to url: URL) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let line = "[\(formatter.string(from: Date()))] \(scrub(rawLine))\n"
        if !FileManager.default.fileExists(atPath: url.path) {
            try? line.write(to: url, atomically: true, encoding: .utf8)
            return
        }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data(line.utf8))
        try? handle.synchronize()
    }

    // MARK: - 读取 / 列表

    /// 当前操作（或最近一个）日志全文。工具页复制、诊断返回用。
    static var text: String {
        lock.lock(); defer { lock.unlock() }
        ensureDirLocked()
        let url = currentURL ?? filesLocked().first?.url
        guard let url,
              let content = try? String(contentsOf: url, encoding: .utf8),
              !content.isEmpty else {
            return "暂无日志。导入或续签一次后，这里会有完整记录。"
        }
        return content
    }

    /// 全部日志文件，新到旧。只读元数据，不读内容，进页面不卡。
    static func files() -> [LogFile] {
        lock.lock(); defer { lock.unlock() }
        ensureDirLocked()
        return filesLocked()
    }

    static func read(_ file: LogFile) -> String {
        (try? String(contentsOf: file.url, encoding: .utf8)) ?? "（读取失败）"
    }

    static func delete(_ file: LogFile) {
        lock.lock(); defer { lock.unlock() }
        try? FileManager.default.removeItem(at: file.url)
        if currentURL == file.url { currentURL = nil }
    }

    static func clear() {
        lock.lock(); defer { lock.unlock() }
        try? FileManager.default.removeItem(at: logsDir)
        try? FileManager.default.removeItem(at: legacyURL)
        currentURL = nil
        migratedLegacy = true
    }

    static var totalBytes: Int64 {
        lock.lock(); defer { lock.unlock() }
        ensureDirLocked()
        return filesLocked().reduce(0) { $0 + $1.bytes }
    }

    // MARK: - 内部

    private static func ensureDirLocked() {
        try? FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        if !migratedLegacy {
            migratedLegacy = true
            if FileManager.default.fileExists(atPath: legacyURL.path) {
                let dest = makeFileURLLocked(title: "历史日志")
                try? FileManager.default.moveItem(at: legacyURL, to: dest)
            }
        }
    }

    private static func makeFileURLLocked(title: String) -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date())
        let safe = title
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        var url = logsDir.appendingPathComponent("\(stamp)-\(safe).log")
        var suffix = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = logsDir.appendingPathComponent("\(stamp)-\(safe)-\(suffix).log")
            suffix += 1
        }
        return url
    }

    private static func filesLocked() -> [LogFile] {
        let keys: [URLResourceKey] = [.creationDateKey, .contentModificationDateKey, .fileSizeKey]
        let items = (try? FileManager.default.contentsOfDirectory(
            at: logsDir, includingPropertiesForKeys: keys)) ?? []
        return items
            .filter { $0.pathExtension == "log" }
            .map { url in
                let values = try? url.resourceValues(forKeys: Set(keys))
                let name = url.deletingPathExtension().lastPathComponent
                let title = name.count > 16 ? String(name.dropFirst(16)) : name
                return LogFile(
                    url: url,
                    title: title,
                    date: values?.creationDate ?? values?.contentModificationDate ?? .distantPast,
                    bytes: Int64(values?.fileSize ?? 0))
            }
            .sorted { $0.date > $1.date }
    }

    private static func pruneLocked() {
        let all = filesLocked()
        guard all.count > maxFiles else { return }
        for file in all.dropFirst(maxFiles) where file.url != currentURL {
            try? FileManager.default.removeItem(at: file.url)
        }
    }

    private static func scrub(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(
            pattern: "[0-9A-Fa-f]{8}-[0-9A-Fa-f]{16}") else { return text }
        var result = text
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        for match in matches.reversed() {
            guard let range = Range(match.range, in: result) else { continue }
            let udid = String(result[range])
            result.replaceSubrange(range, with: "\(udid.prefix(4))…\(udid.suffix(4))")
        }
        return result
    }
}
