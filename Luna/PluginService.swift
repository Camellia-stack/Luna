import Foundation

/// 4.6 插件库 + 真注入。
/// 注入原理：把 .dylib 复制进 .app/Frameworks/，给主可执行文件 Mach-O
/// 加一条 LC_LOAD_DYLIB（@executable_path/Frameworks/xxx.dylib），
/// 之后走原有重签流程，签名覆盖新 dylib 与改过的 load commands。
/// Mach-O 头部没有空位（load commands 后紧跟段数据）时诚实报错，
/// 不做会破坏文件的硬塞。未真机验证。
enum PluginService {

    struct Plugin: Identifiable, Hashable {
        var id: String { url.path }
        let name: String
        let url: URL
        let sizeBytes: Int64
    }

    static var pluginsDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Plugins", isDirectory: true)
    }

    static func listPlugins() -> [Plugin] {
        let fm = FileManager.default
        try? fm.createDirectory(at: pluginsDirectory, withIntermediateDirectories: true)
        let urls = (try? fm.contentsOfDirectory(at: pluginsDirectory,
                                                includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return urls
            .filter { $0.pathExtension.lowercased() == "dylib" }
            .map { url in
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                return Plugin(name: url.lastPathComponent, url: url, sizeBytes: Int64(size))
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func importPlugin(from url: URL) throws {
        guard url.pathExtension.lowercased() == "dylib" else {
            throw LunaError.message("只能导入 .dylib 插件文件")
        }
        // 先验 Mach-O，垃圾文件不进库
        let data = try Data(contentsOf: url)
        guard isMachO(data) else {
            throw LunaError.message("\(url.lastPathComponent) 不是有效的 Mach-O dylib")
        }
        let fm = FileManager.default
        try fm.createDirectory(at: pluginsDirectory, withIntermediateDirectories: true)
        let dest = pluginsDirectory.appendingPathComponent(url.lastPathComponent)
        try? fm.removeItem(at: dest)
        try fm.copyItem(at: url, to: dest)
        DiagLog.ok("导入插件", url.lastPathComponent)
    }

    static func deletePlugin(_ plugin: Plugin) {
        try? FileManager.default.removeItem(at: plugin.url)
    }

    // MARK: - 已注入记录（按原 bundleID，续签时自动带上）

    private static func recordKey(_ bundleID: String) -> String {
        "luna.injectedPlugins.\(bundleID)"
    }

    static func injectedPluginNames(bundleID: String) -> [String] {
        // 改包名应用设备上是 原包名.团队号，记录按原包名存，前缀回退查找
        if let names = UserDefaults.standard.stringArray(forKey: recordKey(bundleID)) {
            return names
        }
        for (key, _) in UserDefaults.standard.dictionaryRepresentation()
        where key.hasPrefix("luna.injectedPlugins.") {
            let original = String(key.dropFirst("luna.injectedPlugins.".count))
            if bundleID.hasPrefix(original + ".") {
                return UserDefaults.standard.stringArray(forKey: key) ?? []
            }
        }
        return []
    }

    static func recordInjected(names: [String], bundleID: String) {
        if names.isEmpty {
            UserDefaults.standard.removeObject(forKey: recordKey(bundleID))
        } else {
            UserDefaults.standard.set(names, forKey: recordKey(bundleID))
        }
    }

    /// 记录里还存在于插件库的插件 URL（库里删了的跳过并记日志）
    static func recordedPluginURLs(bundleID: String) -> [URL] {
        injectedPluginNames(bundleID: bundleID).compactMap { name in
            let url = pluginsDirectory.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) { return url }
            DiagLog.fail("已注入插件缺失", "\(name) 已不在插件库，本次续签不注入它")
            return nil
        }
    }

    // MARK: - 注入

    /// 把插件注入解包后的 .app（重签前调用）。返回实际注入的插件名。
    @discardableResult
    static func inject(plugins: [URL], into appURL: URL) throws -> [String] {
        guard !plugins.isEmpty else { return [] }
        let fm = FileManager.default
        guard let info = NSDictionary(contentsOf: appURL.appendingPathComponent("Info.plist")),
              let executable = info["CFBundleExecutable"] as? String else {
            throw LunaError.message("读不到应用可执行文件名，无法注入插件")
        }
        let frameworks = appURL.appendingPathComponent("Frameworks", isDirectory: true)
        try fm.createDirectory(at: frameworks, withIntermediateDirectories: true)
        var names: [String] = []
        for plugin in plugins {
            let dest = frameworks.appendingPathComponent(plugin.lastPathComponent)
            try? fm.removeItem(at: dest)
            try fm.copyItem(at: plugin, to: dest)
            names.append(plugin.lastPathComponent)
        }
        let exeURL = appURL.appendingPathComponent(executable)
        var data = try Data(contentsOf: exeURL)
        for name in names {
            try addLoadDylib(to: &data, installName: "@executable_path/Frameworks/\(name)")
        }
        try data.write(to: exeURL)
        DiagLog.ok("插件注入", names.joined(separator: "、"))
        return names
    }

    static func isMachO(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        let magic = data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        // MH_MAGIC_64 / MH_CIGAM_64 / FAT_MAGIC / FAT_CIGAM
        return [0xfeedfacf, 0xcffaedfe, 0xcafebabe, 0xbebafeca].contains(magic)
    }

    /// 给 Mach-O（thin 64 或 fat 里每个 64 位切片）追加 LC_LOAD_DYLIB。
    /// 已有同名 load command 跳过；头部无空位抛错。
    static func addLoadDylib(to data: inout Data, installName: String) throws {
        let magic = data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        if magic == 0xcafebabe || magic == 0xbebafeca {
            // fat：大端头，逐切片处理
            let nfat = Int(readBE32(data, at: 4))
            for i in 0..<nfat {
                let archOff = 8 + i * 20
                let offset = Int(readBE32(data, at: archOff + 8))
                var slice = data.subdata(in: offset..<data.count)
                try addLoadDylibThin(to: &slice, installName: installName)
                data.replaceSubrange(offset..<(offset + slice.count), with: slice)
            }
            return
        }
        try addLoadDylibThin(to: &data, installName: installName)
    }

    private static func addLoadDylibThin(to data: inout Data, installName: String) throws {
        // mach_header_64: magic,cputype,cpusubtype,filetype,ncmds,sizeofcmds,flags,reserved
        guard data.count >= 32 else { throw LunaError.message("可执行文件太小，不是有效 Mach-O") }
        let magic = readLE32(data, at: 0)
        guard magic == 0xfeedfacf else {
            throw LunaError.message("可执行文件不是 64 位 Mach-O，无法注入插件")
        }
        let ncmds = Int(readLE32(data, at: 16))
        let sizeofcmds = Int(readLE32(data, at: 20))
        let cmdsStart = 32
        let cmdsEnd = cmdsStart + sizeofcmds

        // 扫已有 load commands：查重复 + 算头部空位（第一个段文件偏移）
        var firstDataOffset = Int.max
        var cursor = cmdsStart
        for _ in 0..<ncmds {
            guard cursor + 8 <= data.count else { break }
            let cmd = readLE32(data, at: cursor)
            let cmdsize = Int(readLE32(data, at: cursor + 4))
            guard cmdsize >= 8 else { break }
            if cmd == 0xc || cmd == 0x80000018 { // LC_LOAD_DYLIB / LC_LOAD_WEAK_DYLIB
                let nameOff = Int(readLE32(data, at: cursor + 8))
                if nameOff > 0, cursor + nameOff < data.count {
                    let existing = readCString(data, at: cursor + nameOff)
                    if existing == installName { return } // 已注入，跳过
                }
            }
            if cmd == 0x19 { // LC_SEGMENT_64: fileoff 在 +40
                let fileoff = Int(readLE64(data, at: cursor + 40))
                let filesize = Int(readLE64(data, at: cursor + 48))
                if filesize > 0, fileoff > 0 { firstDataOffset = min(firstDataOffset, fileoff) }
            }
            cursor += cmdsize
        }

        // dylib_command: cmd,cmdsize,name.offset,timestamp,current_version,compatibility_version + 路径
        let nameBytes = Array(installName.utf8) + [0]
        let cmdsize = (24 + nameBytes.count + 7) & ~7
        guard cmdsEnd + cmdsize <= min(firstDataOffset, data.count) else {
            throw LunaError.message("应用可执行文件头部没有空位加插件（\(installName)），这个应用注入不了")
        }
        var command = Data(count: cmdsize)
        writeLE32(&command, at: 0, 0xc) // LC_LOAD_DYLIB
        writeLE32(&command, at: 4, UInt32(cmdsize))
        writeLE32(&command, at: 8, 24) // name offset
        writeLE32(&command, at: 12, 2) // timestamp
        writeLE32(&command, at: 16, 0) // current_version
        writeLE32(&command, at: 20, 0) // compatibility_version
        command.replaceSubrange(24..<(24 + nameBytes.count), with: nameBytes)
        data.replaceSubrange(cmdsEnd..<(cmdsEnd + cmdsize), with: command)
        writeLE32(&data, at: 16, UInt32(ncmds + 1))
        writeLE32(&data, at: 20, UInt32(sizeofcmds + cmdsize))
    }

    // MARK: - 字节读写

    private static func readLE32(_ data: Data, at offset: Int) -> UInt32 {
        data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
    }
    private static func readLE64(_ data: Data, at offset: Int) -> UInt64 {
        data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self) }
    }
    private static func readBE32(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(bigEndian: readLE32(data, at: offset))
    }
    private static func writeLE32(_ data: inout Data, at offset: Int, _ value: UInt32) {
        data.withUnsafeMutableBytes { $0.storeBytes(of: value, toByteOffset: offset, as: UInt32.self) }
    }
    private static func readCString(_ data: Data, at offset: Int) -> String {
        var end = offset
        while end < data.count, data[end] != 0 { end += 1 }
        return String(decoding: data[offset..<end], as: UTF8.self)
    }
}
