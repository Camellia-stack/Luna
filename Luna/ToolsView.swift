import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ToolsView: View {
    @Environment(AppState.self) private var state
    @AppStorage(SettingsKeys.anisetteChoice) private var anisetteChoice = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    // 5.5 顺序：证书 / 配置文件 / 回环 / 服务器 / 插件注入 / JIT
                    toolsSection("证书") {
                        entryLink("证书管理", symbol: "rosette",
                                  desc: "查看账号下全部证书，随意删除、新建，导入 / 导出 .p12。") {
                            CertificatesView()
                        }
                    }
                    toolsSection("配置文件") {
                        entryLink("配对文件", symbol: "checkmark.seal",
                                  desc: PairingStore.isImported
                                    ? "复合配对文件已导入，点开查看或重新导入。"
                                    : "导入电脑导出的复合配对文件，续签连接本机要用。") {
                            PairingDetailView()
                        }
                    }
                    toolsSection("回环") {
                        entryLink("连接方式", symbol: "arrow.triangle.2.circlepath",
                                  value: state.connectionMethod.toolsTitle,
                                  desc: "续签时连接本机的方式，可切换回环。") {
                            LoopbackView()
                        }
                    }
                    toolsSection("服务器") {
                        entryLink("Anisette 服务器", symbol: "server.rack",
                                  value: anisetteChoice.isEmpty ? "自动选择"
                                    : (URL(string: anisetteChoice)?.host ?? anisetteChoice),
                                  desc: "登录身份服务器，手动选了就固定用那台；自动选择失败换下一个。") {
                            AnisetteServerView()
                        }
                    }
                    toolsSection("插件注入") {
                        entryLink("注入插件", symbol: "puzzlepiece.extension",
                                  desc: "签名前向 IPA 注入 .dylib 插件。") {
                            PluginLibraryView()
                        }
                    }
                    toolsSection("JIT") {
                        entryLink("启用 JIT", symbol: "bolt",
                                  desc: "为模拟器类应用开启加速，普通应用无需开启。") {
                            JITView()
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 32)
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("工具")
        }
    }

    @ViewBuilder
    private func entryLink<Dest: View>(_ title: String, symbol: String,
                                       value: String? = nil, desc: String,
                                       @ViewBuilder dest: () -> Dest) -> some View {
        NavigationLink { dest() } label: {
            HStack(spacing: 12) {
                entryLabel(title, symbol: symbol, color: .blue)
                Spacer()
                if let value {
                    Text(value).foregroundStyle(.secondary).lineLimit(1)
                }
                chevron
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        cardDivider
        Text(desc)
            .font(.caption).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var chevron: some View {
        Image(systemName: "chevron.right")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.tertiary)
    }

    private var cardDivider: some View {
        Divider().padding(.leading, 16).padding(.vertical, 12)
    }

    /// 入口行图标：彩色符号 + 标题（证书 rosette 保持原来的系统蓝）。
    private func entryLabel(_ title: String, symbol: String, color: Color) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .foregroundStyle(color)
                .frame(width: 24)
            Text(title)
        }
    }

    private func logRow(_ title: String, destructive: Bool = false,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(destructive ? Color.red : Color.primary)
    }

    private func runDiagnostics() async {
        state.busyMessage = "连接诊断中…"
        defer { state.busyMessage = nil }
        _ = await DeviceService.runDiagnostics()
    }
}

/// 小灰字标签在卡片外左上，内容进白色圆角卡。
@ViewBuilder
private func toolsSection<Content: View>(_ title: String,
                                         @ViewBuilder content: () -> Content) -> some View {
    VStack(alignment: .leading, spacing: 6) {
        Text(title)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .padding(.leading, 4)
        VStack(alignment: .leading, spacing: 0) {
            content()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

// MARK: - 回环（连接方式单选）

private struct LoopbackView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                toolsSection("连接方式") {
                    ForEach(Array(ConnectionMethod.allCases.enumerated()), id: \.element.id) { index, method in
                        if index > 0 {
                            Divider().padding(.leading, 52)
                        }
                        Button {
                            withAnimation(.snappy) {
                                // AppState.didSet 同步持久化到 ConnectionMethod.current。
                                state.connectionMethod = method
                            }
                        } label: {
                            HStack(spacing: 12) {
                                methodIcon(method)
                                Text(method.toolsTitle)
                                Spacer()
                                if state.connectionMethod == method {
                                    Image(systemName: "checkmark")
                                        .font(.body.weight(.semibold))
                                        .foregroundStyle(.blue)
                                        .transition(.opacity)
                                }
                            }
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.primary)
                    }
                }

                toolsSection("说明") {
                    Text(state.connectionMethod.usage)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .id(state.connectionMethod)
                        .transition(.opacity)
                }
                .animation(.snappy, value: state.connectionMethod)
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 32)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("连接方式")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// 真 App 图标（官方图）；直连为蓝色线条蜂窝 SF Symbol。
    @ViewBuilder
    private func methodIcon(_ method: ConnectionMethod) -> some View {
        if let name = method.toolsIconAsset {
            Image(name)
                .resizable()
                .scaledToFill()
                .frame(width: 36, height: 36)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        } else {
            Image(systemName: "antenna.radiowaves.left.and.right")
                .font(.system(size: 20, weight: .regular))
                .foregroundStyle(.blue)
                .frame(width: 36, height: 36)
        }
    }
}

private extension ConnectionMethod {
    /// 工具页定稿文案（Models.title 带括号/空格，这里用紧凑写法）。
    var toolsTitle: String {
        switch self {
        case .direct: return "直连免 Wi-Fi"
        case .wireGuard: return "WireGuard回环"
        case .shadowrocket: return "小火箭回环"
        case .clashMi: return "ClashMi回环"
        case .localDevVPN: return "LocalDevVPN回环"
        }
    }

    var toolsIconAsset: String? {
        switch self {
        case .direct: return nil
        case .wireGuard: return "IconWireGuard"
        case .shadowrocket: return "IconShadowrocket"
        case .clashMi: return "IconClashMi"
        case .localDevVPN: return "IconLocalDevVPN"
        }
    }
}

// MARK: - JIT

private struct JITView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                toolsSection("选择应用") {
                    // 4.9：JIT 只列自动识别的模拟器类应用，普通应用不出现（Li 定）
                    let managed = state.installedApps.filter { $0.isManagedByLuna && JITSupport.isEmulatorLike($0) }
                    if managed.isEmpty {
                        Text(state.isLoadingApps ? "读取中…" : "暂无模拟器类应用，导入 Delta、UTM 等模拟器后这里会自动出现")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    ForEach(Array(managed.enumerated()), id: \.element.id) { index, app in
                        if index > 0 {
                            Divider().padding(.leading, 56)
                        }
                        HStack(spacing: 12) {
                            appIcon(app)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(app.name).font(.headline)
                                Text(app.bundleID)
                                    .font(.caption).foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            enableButton(app)
                        }
                        .padding(.vertical, 6)
                    }
                }

                toolsSection("说明") {
                    Text("JIT 用于提升模拟器类应用的运行性能，普通应用无需启用。启用后保持应用前台运行，关闭应用后失效。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 32)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("JIT")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if !state.hasLoadedApps, !state.recoveredFromInterruptedInstall {
                await state.refreshApps()
            }
        }
    }

    private func enableButton(_ app: InstalledApp) -> some View {
        let enabled = state.jitEnabledIDs.contains(app.bundleID)
        let busy = state.jitBusyID == app.bundleID
        return Button {
            // 4.6 真启用：隧道 debugserver attach+detach，失败弹真实错误
            if !enabled { Task { await state.enableJIT(app: app) } }
        } label: {
            Text(busy ? "启用中…" : (enabled ? "已启用" : "启用"))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(enabled ? Color.green : Color.blue)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(Capsule().fill((enabled ? Color.green : Color.blue).opacity(0.12)))
        }
        .buttonStyle(.plain)
        .disabled(busy || enabled)
    }

    @ViewBuilder
    private func appIcon(_ app: InstalledApp) -> some View {
        if let data = app.iconData, let image = UIImage(data: data) {
            Image(uiImage: image)
                .resizable()
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        } else {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(.quaternary)
                .frame(width: 44, height: 44)
                .overlay {
                    Image(systemName: "app.dashed").foregroundStyle(.secondary)
                }
        }
    }
}


// MARK: - JIT 自动识别（4.9）

/// 只认模拟器/虚拟机类应用：已知 bundle id 前缀（续签会改包名加后缀，
/// 如 com.rileytestut.Delta.yncf3sddcl，所以按前缀匹配）+ 名称关键词。
/// get-task-allow 免费签名应用都有，不能拿它区分，故不用。
enum JITSupport {
    private static let knownPrefixes = [
        "com.rileytestut.Delta", "com.utmapp.UTM", "org.ppsspp.ppsspp",
        "com.libretro.RetroArch", "org.dolphin-emu.dolphin", "com.flycast",
        "org.citra", "io.github.emuplace", "com.provenance", "org.provenance",
        "com.ignited", "app.emu", "com.mame", "org.mame",
        "com.scummvm", "org.scummvm", "com.emu", "net.kuribo64.melonDS",
        "com.henrikrydgard.ppsspp", "org.ppsspp", "com.dolphin",
        "io.mgba", "com.mgba", "org.duckstation", "com.duckstation",
        "app.flycast", "com.yuzu", "org.yuzu", "com.ryujinx",
    ]
    private static let nameKeywords = [
        "delta", "utm", "ppsspp", "retroarch", "dolphin", "flycast",
        "citra", "provenance", "模拟器", "emulator", "melonds", "mgba",
        "duckstation", "scummvm", "mame", "virtual machine", "虚拟机",
    ]
    static func isEmulatorLike(_ app: InstalledApp) -> Bool {
        if app.bundleID == Bundle.main.bundleIdentifier { return false }
        let bid = app.bundleID.lowercased()
        if knownPrefixes.contains(where: { bid.hasPrefix($0.lowercased()) }) { return true }
        let name = app.name.lowercased()
        return nameKeywords.contains { name.contains($0) }
    }
}

// MARK: - 插件注入（插件库）

private struct PluginLibraryView: View {
    @State private var plugins: [PluginService.Plugin] = []
    @State private var importing = false
    @State private var importError: String?
    @State private var pluginToDelete: PluginService.Plugin?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                toolsSection("已导入插件") {
                    if plugins.isEmpty {
                        Text("暂无插件，点下方「导入插件」添加 .dylib")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    ForEach(Array(plugins.enumerated()), id: \.element.id) { index, plugin in
                        if index > 0 {
                            Divider().padding(.leading, 52)
                        }
                        HStack(spacing: 12) {
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(Color.orange.opacity(0.15))
                                .frame(width: 36, height: 36)
                                .overlay {
                                    Image(systemName: "puzzlepiece.extension")
                                        .foregroundStyle(.blue)
                                }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(plugin.name)
                                    .lineLimit(1)
                                Text(ByteCountFormatter.string(fromByteCount: plugin.sizeBytes,
                                                               countStyle: .file))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("删除", role: .destructive) {
                                pluginToDelete = plugin
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.red)
                        }
                        .padding(.vertical, 6)
                    }

                    Divider().padding(.leading, 16).padding(.top, 12)
                    Button {
                        importing = true
                    } label: {
                        Label("导入插件", systemImage: "plus")
                            .font(.body.weight(.semibold))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.blue)
                    .padding(.top, 12)
                }

                toolsSection("说明") {
                    Text("插件将在签名时注入所选应用，请确认插件来源可信。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 32)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("插件注入")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { reloadPlugins() }
        .fileImporter(isPresented: $importing,
                      allowedContentTypes: [UTType(filenameExtension: "dylib") ?? .data]) { result in
            switch result {
            case .success(let url):
                importPlugin(from: url)
            case .failure(let error):
                importError = error.localizedDescription
            }
        }
        .alert("导入失败",
               isPresented: Binding(get: { importError != nil },
                                    set: { if !$0 { importError = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(importError ?? "")
        }
        .confirmationDialog("删除插件？",
                            isPresented: Binding(get: { pluginToDelete != nil },
                                                 set: { if !$0 { pluginToDelete = nil } }),
                            titleVisibility: .visible,
                            presenting: pluginToDelete) { plugin in
            Button("删除 \(plugin.name)", role: .destructive) {
                deletePlugin(plugin)
            }
            Button("取消", role: .cancel) {}
        }
    }

    private func reloadPlugins() {
        plugins = PluginService.listPlugins()
    }

    private func importPlugin(from url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            try PluginService.importPlugin(from: url)
            reloadPlugins()
        } catch {
            importError = error.localizedDescription
        }
    }

    private func deletePlugin(_ plugin: PluginService.Plugin) {
        PluginService.deletePlugin(plugin)
        pluginToDelete = nil
        reloadPlugins()
    }
}

/// 日志二级页：正文只在这里显示，后台加载不占主线程。
struct LogView: View {
    @State private var text = "加载中…"

    var body: some View {
        ScrollView {
            Text(text)
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
        }
        .navigationTitle("完整日志")
        .toolbar {
            Button("复制") { UIPasteboard.general.string = DiagLog.text }
            Button("刷新") { Task { await load() } }
        }
        .task { await load() }
    }

    private func load() async {
        text = await Task.detached(priority: .utility) { DiagLog.text }.value
    }
}

// MARK: - 配对文件详情（5.5：设置页移入工具，点开式）

private struct PairingDetailView: View {
    @Environment(AppState.self) private var state
    @State private var importing = false
    @State private var refresh = 0

    var body: some View {
        _ = refresh
        return ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                toolsSection("配对文件") {
                    if PairingStore.isImported {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.seal").foregroundStyle(.blue)
                            Text("复合配对文件 (lockdown + RPPairing)")
                                .lineLimit(1).minimumScaleFactor(0.8)
                            Spacer()
                        }
                        Divider().padding(.vertical, 12)
                        HStack {
                            Text("导入时间")
                            Spacer()
                            Text(PairingStore.importedDate.map { date in
                                let f = DateFormatter()
                                f.locale = Locale(identifier: "zh_CN")
                                f.dateFormat = "M月d日 HH:mm"
                                return f.string(from: date)
                            } ?? "—").foregroundStyle(.secondary)
                        }
                        Divider().padding(.vertical, 12)
                        Button("重新导入") { importing = true }
                            .foregroundStyle(.blue)
                        Divider().padding(.vertical, 12)
                        Button("删除配对文件", role: .destructive) {
                            PairingStore.remove()
                            state.pairingDescription = nil
                            refresh += 1
                        }
                    } else {
                        Button("导入配对文件（pairingFile.plist）") { importing = true }
                            .foregroundStyle(.blue)
                        Divider().padding(.vertical, 12)
                        Text("用电脑 iLoader 导出复合配对文件，再传到手机导入。配对文件是设备钥匙，只存本机沙盒，绝不上传。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 32)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("配对文件")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
            if case .success(let url) = result {
                do {
                    state.pairingDescription = try PairingStore.importFile(from: url)
                    refresh += 1
                    Task { await state.refreshApps() }
                } catch {
                    state.errorMessage = "导入失败：\(error.localizedDescription)"
                }
            }
        }
    }
}
