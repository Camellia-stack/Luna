import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

struct MyAppsView: View {
    @Environment(AppState.self) private var state
    @State private var importingIPA = false
    @State private var pendingDelete: InstalledApp?

    var body: some View {
        NavigationStack {
            List {
                if !PairingStore.isImported {
                    Section {
                        Label("还没导入配对文件，去设置页导入后才能连本机", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    }
                }
                if !state.isLoggedIn {
                    Section {
                        Label("还没登录 Apple ID，去设置页登录后才能续签", systemImage: "person.crop.circle.badge.exclamationmark")
                            .foregroundStyle(.orange)
                    }
                }

                Section {
                    // 只列 Luna 导入签名/管理过的应用（+ Luna 本身方便续签自己），
                    // 别人签的（SideStore 等）和商店/系统应用完全不显示。
                    let managed = state.installedApps.filter(\.isManagedByLuna)
                    if let installing = state.installingName {
                        installingRow(name: installing)
                    }
                    if managed.isEmpty, state.installingName == nil {
                        Text(state.isLoadingApps ? "读取中…" : "暂无，点右下角 + 导入 IPA 添加第一个应用")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(managed) { app in
                        // 4.3：Luna 本身不可左滑删除；其余左滑只出按钮（不全滑触发），点后二次确认
                        if app.bundleID == Bundle.main.bundleIdentifier {
                            appRow(app)
                        } else {
                            appRow(app)
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    Button(role: .destructive) {
                                        pendingDelete = app
                                    } label: { Label("删除", systemImage: "trash") }
                                    Button {
                                        Task { await state.deactivate(app: app) }
                                    } label: { Label("停用", systemImage: "pause.circle") }
                                    .tint(.orange)
                                }
                        }
                    }
                } header: {
                    // 4.5 定版：已签应用小灰标签左上，一键续签蓝字右上（无图标），框外
                    HStack {
                        Text("已签应用").foregroundStyle(.secondary)
                        Spacer()
                        Button { Task { await state.refreshAll() } } label: { Text("一键续签") }
                    }
                    .font(.subheadline)
                    .textCase(nil)
                }
                if !state.deactivatedApps.isEmpty {
                    Section {
                        ForEach(state.deactivatedApps) { record in
                            HStack(spacing: 12) {
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .fill(.quaternary).frame(width: 48, height: 48)
                                    .overlay { Image(systemName: "pause.circle").foregroundStyle(.secondary) }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(record.name).font(.headline)
                                    Text("已停用 · 数据备份 \(ByteCountFormatter.string(fromByteCount: record.bytes, countStyle: .file))")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("激活") { Task { await state.activate(record: record) } }
                                    .buttonStyle(.glass)
                                    .disabled(!state.isLoggedIn)
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) {
                                    state.deleteDeactivatedBackup(record)
                                } label: { Label("删备份", systemImage: "trash") }
                            }
                        }
                    } header: {
                        Text("已停用（不占名额，数据已备份）")
                            .font(.subheadline).textCase(nil)
                    }
                }
            }
            .listStyle(.insetGrouped)
            // 4.9：confirmationDialog 在 iOS 26 锚到底部成气泡，改居中 alert
            .alert("删除 \(pendingDelete?.name ?? "")？",
                   isPresented: Binding(get: { pendingDelete != nil },
                                        set: { if !$0 { pendingDelete = nil } })) {
                Button("删除应用并清缓存", role: .destructive) {
                    if let app = pendingDelete { Task { await state.deleteApp(app) } }
                    pendingDelete = nil
                }
                Button("取消", role: .cancel) { pendingDelete = nil }
            } message: {
                Text("会卸载应用并删除 Luna 里缓存的 IPA，之后要重新导入才能再装。")
            }
            .contentMargins(.bottom, 84, for: .scrollContent)
            // 3.6 定版：删大标题、删右上刷新图标、删底部一键按钮
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            // 4.5 定版：去掉左上导入圆圈，右下悬浮圆形 +（导航栏上方），滑到哪都在
            // 6.2：毛玻璃（regular 磨砂 + 白色 tint），一眼能看出是玻璃；
            // 6.1 的 clear 太透、浅底上看不出来。加描边+阴影托出轮廓。
            .overlay(alignment: .bottomTrailing) {
                Button {
                    guard state.errorMessage == nil, state.busyProgress == nil,
                          !state.hotspotPrompt else { return }
                    importingIPA = true
                } label: {
                    Image(systemName: "plus")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(.blue)
                        .frame(width: 56, height: 56)
                        .glassEffect(.regular.tint(.white.opacity(0.45)).interactive(), in: Circle())
                        .overlay(Circle().strokeBorder(.white.opacity(0.7), lineWidth: 1))
                        .shadow(color: .black.opacity(0.25), radius: 10, y: 4)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("导入 IPA")
                .padding(.trailing, 20)
                .padding(.bottom, 96)
            }
            .fileImporter(isPresented: $importingIPA,
                          allowedContentTypes: [UTType(filenameExtension: "ipa") ?? .data]) { result in
                if case .success(let url) = result {
                    let scoped = url.startAccessingSecurityScopedResource()
                    // 3.4：复制在后台做，不占主线程。
                    Task.detached(priority: .userInitiated) {
                        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                        let dest = FileManager.default.temporaryDirectory.appendingPathComponent(url.lastPathComponent)
                        try? FileManager.default.removeItem(at: dest)
                        try? FileManager.default.copyItem(at: url, to: dest)
                        // 6.3：先弹改名/换图标确认页，点开始签名才进流水线
                        if let info = try? SigningService.ipaInfo(at: dest) {
                            await MainActor.run {
                                state.pendingImport = AppState.PendingImport(
                                    url: dest, bundleID: info.bundleID, name: info.name)
                            }
                        } else {
                            await state.signAndInstall(ipaURL: dest)
                        }
                    }
                }
            }
            .task {
                // 3.4：上次安装中断恢复时不自动读列表，用户手动刷新再连。
                // 3.5：设备连接延后 1 秒，界面先稳住再连。
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if !state.hasLoadedApps, !state.recoveredFromInterruptedInstall {
                    await state.refreshApps()
                }
            }
        }
    }

    /// 4.8 安装中临时行：方形环进度 + 阶段百分比 + 取消，装完自动变正常行
    private func installingRow(name: String) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(.quaternary).frame(width: 48, height: 48)
                    .overlay { Image(systemName: "app.dashed").foregroundStyle(.secondary) }
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .trim(from: 0, to: max(0.02, state.installingFraction))
                    .stroke(Color.blue, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .frame(width: 54, height: 54)
                    .animation(.easeInOut(duration: 0.3), value: state.installingFraction)
            }
            .frame(width: 56, height: 56)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.headline).lineLimit(1)
                Text("正在安装 \(Int(state.installingFraction * 100))% · \(state.installingStage)")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button("取消", role: .destructive) { state.cancelBusy() }
                .buttonStyle(.glass)
        }
        .padding(.vertical, 2)
    }

    private func appRow(_ app: InstalledApp) -> some View {
        ZStack {
            NavigationLink {
                AppDetailView(app: app)
            } label: { EmptyView() }
            .opacity(0)
            HStack(spacing: 12) {
                iconView(app)
                VStack(alignment: .leading, spacing: 2) {
                    Text(app.name).font(.headline)
                    Text(versionSizeLine(app)).font(.caption).foregroundStyle(.secondary)
                    Text(expiryLine(app)).font(.caption).foregroundStyle(expiryColor(app))
                }
                Spacer()
                // 4.6 进度弹窗去掉：续签中行内按钮变取消
                if state.renewingBundleID == app.bundleID {
                    Button("取消", role: .destructive) { state.cancelBusy() }
                        .buttonStyle(.glass)
                } else {
                    Button("续签") {
                        Task { await state.refresh(app: app) }
                    }
                    .buttonStyle(.glass)
                    .disabled(!state.isLoggedIn)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func iconView(_ app: InstalledApp) -> some View {
        AppIconRingView(app: app)
    }

    /// 「Version v1.0 - 33.2 MB」（定版连字符，Luna 行也带大小）
    private func versionSizeLine(_ app: InstalledApp) -> String {
        var parts: [String] = []
        if !app.version.isEmpty { parts.append("Version v\(app.version)") }
        if let size = app.sizeBytes {
            parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
        }
        return parts.isEmpty ? "—" : parts.joined(separator: " - ")
    }

    /// 「12月30日 16:34 到期 · 剩 1 天」
    private func expiryLine(_ app: InstalledApp) -> String {
        guard let exp = app.profileExpiration, let days = app.remainingDays else {
            return app.hasCachedIPA ? "到期时间未知" : (LunaIdentity.isRunningLuna(app.bundleID) ? "点续签从内置源下载" : "未缓存 IPA，导入一次后可续签")
        }
        let f = DateFormatter(); f.locale = Locale(identifier: "zh_CN"); f.dateFormat = "M月d日 HH:mm"
        let when = f.string(from: exp)
        if days < 0 { return "\(when) 已过期" }
        return "\(when) 到期 · 剩 \(days) 天"
    }

    private func expiryColor(_ app: InstalledApp) -> Color {
        guard let days = app.remainingDays else { return .secondary }
        return days > 2 ? .green : (days >= 0 ? .orange : .red)
    }
}

/// 4.6 方形环 + 完成弹一下：蓝进度 → 绿环图标放大 spring 回弹 → 环淡出消失；
/// 红环（弹窗关后才出现）停留后淡出。
struct AppIconRingView: View {
    @Environment(AppState.self) private var state
    let app: InstalledApp
    var size: CGFloat = 48
    @State private var scale: CGFloat = 1

    var body: some View {
        ZStack {
            baseIcon
            if state.renewingBundleID == app.bundleID {
                RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
                    .trim(from: 0, to: max(0.02, state.renewFraction))
                    .stroke(Color.blue, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .frame(width: size + 6, height: size + 6)
                    .animation(.easeInOut(duration: 0.3), value: state.renewFraction)
            } else if let ok = state.renewResult[app.bundleID] {
                RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
                    .stroke(ok ? Color.green : Color.red, lineWidth: 3)
                    .frame(width: size + 6, height: size + 6)
                    .transition(.opacity)
            }
        }
        .frame(width: size + 8, height: size + 8)
        .scaleEffect(scale)
        .onChange(of: state.renewResult[app.bundleID]) { _, result in
            guard let result else { return }
            if result {
                // 放大弹一下再 spring 回原样，过渡自然
                withAnimation(.spring(response: 0.22, dampingFraction: 0.5)) { scale = 1.18 }
                Task {
                    try? await Task.sleep(nanoseconds: 180_000_000)
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.45)) { scale = 1 }
                    try? await Task.sleep(nanoseconds: 800_000_000)
                    withAnimation(.easeOut(duration: 0.4)) {
                        if state.renewResult[app.bundleID] == true {
                            state.renewResult[app.bundleID] = nil
                        }
                    }
                }
            } else {
                Task {
                    try? await Task.sleep(nanoseconds: 2_500_000_000)
                    withAnimation(.easeOut(duration: 0.4)) {
                        if state.renewResult[app.bundleID] == false {
                            state.renewResult[app.bundleID] = nil
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var baseIcon: some View {
        if let data = app.iconData, let image = UIImage(data: data) {
            Image(uiImage: image)
                .resizable()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.23, style: .continuous))
        } else {
            RoundedRectangle(cornerRadius: size * 0.23, style: .continuous)
                .fill(.quaternary)
                .frame(width: size, height: size)
                .overlay {
                    Image(systemName: "app.dashed").foregroundStyle(.secondary)
                }
        }
    }
}

/// 4.6 应用详情页（Li 图定版）：图标/名/Version-大小，立即续签+打开应用，
/// 签名状态卡，应用信息卡（含已注入插件），注入插件入口真接线。
struct AppDetailView: View {
    @Environment(AppState.self) private var state
    let app: InstalledApp
    @State private var showPluginPicker = false
    @State private var showCustomize = false
    @State private var showDeactivateConfirm = false
    @Environment(\.dismiss) private var dismiss
    @State private var selectedPlugins: Set<String> = []

    private var current: InstalledApp {
        state.installedApps.first { $0.bundleID == app.bundleID } ?? app
    }
    private var injectedNames: [String] {
        PluginService.injectedPluginNames(bundleID: app.bundleID)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                VStack(spacing: 8) {
                    AppIconRingView(app: current, size: 84)
                    Text(current.name).font(.title2.weight(.bold))
                    Text(versionSizeLine).font(.subheadline).foregroundStyle(.secondary)
                }
                .padding(.top, 12)

                HStack(spacing: 12) {
                    if state.renewingBundleID == app.bundleID {
                        Button(role: .destructive) { state.cancelBusy() } label: {
                            Label("取消", systemImage: "xmark")
                                .frame(maxWidth: .infinity).padding(.vertical, 6)
                        }
                        .buttonStyle(.borderedProminent).tint(.red)
                    } else {
                        Button {
                            Task { await state.refresh(app: current) }
                        } label: {
                            Label("立即续签", systemImage: "arrow.clockwise")
                                .frame(maxWidth: .infinity).padding(.vertical, 6)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!state.isLoggedIn)
                    }
                    Button {
                        Task { await state.launchApp(current) }
                    } label: {
                        Label("打开应用", systemImage: "arrow.up.forward.app")
                            .frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    .buttonStyle(.bordered)
                    .tint(.blue)
                }

                detailSection("签名状态") {
                    detailRow("到期时间", expiryText)
                    Divider().padding(.leading, 16)
                    HStack {
                        Text("剩余天数")
                        Spacer()
                        Text(remainingText).foregroundStyle(remainingColor)
                    }
                    .padding(.vertical, 12)
                    Divider().padding(.leading, 16)
                    detailRow("签名方式", "Apple ID（免费账号）")
                }

                detailSection("应用信息") {
                    detailRow("版本", current.version.isEmpty ? "—" : current.version)
                    Divider().padding(.leading, 16)
                    detailRow("大小", sizeText)
                    Divider().padding(.leading, 16)
                    NavigationLink {
                        InjectedPluginsView(app: current)
                    } label: {
                        HStack {
                            Text("已注入插件").foregroundStyle(.primary)
                            Spacer()
                            Text(injectedNames.isEmpty ? "无" : injectedNames.joined(separator: "、"))
                                .foregroundStyle(.secondary).lineLimit(1)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 12)
                    }
                }

                if current.bundleID != Bundle.main.bundleIdentifier {
                    Button(role: .destructive) {
                        showDeactivateConfirm = true
                    } label: {
                        Label("停用保数据（腾名额）", systemImage: "pause.circle")
                            .frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    .buttonStyle(.bordered)
                    .tint(.orange)
                }

                // 6.3 改名/换图标：保存后下次续签/重装生效，之后自动带上
                Button {
                    showCustomize = true
                } label: {
                    Label("自定义名称/图标", systemImage: "pencil.and.outline")
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.bordered)
                .tint(.blue)

                Button {
                    selectedPlugins = Set(injectedNames)
                    showPluginPicker = true
                } label: {
                    Label("注入插件", systemImage: "puzzlepiece.extension")
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.bordered)
                .tint(.blue)
                .disabled(!state.isLoggedIn || state.renewingBundleID != nil)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 32)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .alert("停用 \(current.name)？", isPresented: $showDeactivateConfirm) {
            Button("备份数据并停用", role: .destructive) {
                Task {
                    await state.deactivate(app: current)
                    dismiss()
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("先把应用数据备份到 Luna，再卸载腾出名额。之后在主页「已停用」里点激活，装回并恢复数据。")
        }
        .sheet(isPresented: $showCustomize) {
            CustomizeAppView(bundleID: current.bundleID,
                             originalName: current.name,
                             confirmTitle: "保存") {
                showCustomize = false
            }
        }
        .sheet(isPresented: $showPluginPicker) {
            PluginPickerView(selected: $selectedPlugins) {
                let urls = PluginService.listPlugins()
                    .filter { selectedPlugins.contains($0.name) }
                    .map(\.url)
                showPluginPicker = false
                Task { await state.refresh(app: current, pluginURLs: urls) }
            }
        }
    }

    private var versionSizeLine: String {
        var parts: [String] = []
        if !current.version.isEmpty { parts.append("Version \(current.version)") }
        if current.sizeBytes != nil { parts.append(sizeText) }
        return parts.joined(separator: " - ")
    }
    private var sizeText: String {
        guard let size = current.sizeBytes else { return "—" }
        return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }
    private var expiryText: String {
        guard let exp = current.profileExpiration else { return "未知" }
        let f = DateFormatter(); f.locale = Locale(identifier: "zh_CN"); f.dateFormat = "M月d日 HH:mm"
        return f.string(from: exp)
    }
    private var remainingText: String {
        guard let days = current.remainingDays else { return "未知" }
        return days < 0 ? "已过期" : "剩 \(days) 天"
    }
    private var remainingColor: Color {
        guard let days = current.remainingDays else { return .secondary }
        return days > 2 ? .green : (days >= 0 ? .orange : .red)
    }

    @ViewBuilder
    private func detailSection<Content: View>(_ title: String,
                                              @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.footnote).foregroundStyle(.secondary).padding(.leading, 4)
            VStack(alignment: .leading, spacing: 0) { content() }
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    private func detailRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value).foregroundStyle(.primary)
        }
        .padding(.vertical, 12)
    }
}

/// 详情页选插件：勾选插件库里的 dylib，确认后注入并重新签名安装。
struct PluginPickerView: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var selected: Set<String>
    let onConfirm: () -> Void

    var body: some View {
        NavigationStack {
            List {
                let plugins = PluginService.listPlugins()
                if plugins.isEmpty {
                    Text("插件库为空，先去工具页「插件注入」导入 .dylib")
                        .foregroundStyle(.secondary)
                }
                ForEach(plugins) { plugin in
                    Button {
                        if selected.contains(plugin.name) {
                            selected.remove(plugin.name)
                        } else {
                            selected.insert(plugin.name)
                        }
                    } label: {
                        HStack {
                            Image(systemName: "puzzlepiece.extension").foregroundStyle(.blue)
                            Text(plugin.name).foregroundStyle(.primary)
                            Spacer()
                            if selected.contains(plugin.name) {
                                Image(systemName: "checkmark").foregroundStyle(.blue)
                            }
                        }
                    }
                }
            }
            .navigationTitle("选择插件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("注入并重新签名") { onConfirm() }
                }
            }
        }
    }
}

/// 4.8 已注入插件页：逐个移除，移除一个重签时只去掉那个、其余保留（Li 定）。
struct InjectedPluginsView: View {
    @Environment(AppState.self) private var state
    let app: InstalledApp
    @State private var removing: String?

    private var names: [String] { PluginService.injectedPluginNames(bundleID: app.bundleID) }

    var body: some View {
        List {
            Section {
                if names.isEmpty {
                    Text("没有已注入的插件").foregroundStyle(.secondary)
                }
                ForEach(names, id: \.self) { name in
                    HStack(spacing: 12) {
                        Image(systemName: "puzzlepiece.extension").foregroundStyle(.blue)
                        Text(name).lineLimit(1)
                        Spacer()
                        if removing == name || state.renewingBundleID == app.bundleID {
                            ProgressView()
                        } else {
                            Button("移除", role: .destructive) { remove(name) }
                                .buttonStyle(.glass)
                                .disabled(!state.isLoggedIn)
                        }
                    }
                }
            } footer: {
                Text("移除后将重新签名安装，只去掉这一个，其他插件保留，应用数据保留。")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("已注入插件")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func remove(_ name: String) {
        removing = name
        let remaining = names.filter { $0 != name }
        let urls = PluginService.listPlugins()
            .filter { remaining.contains($0.name) }
            .map(\.url)
        Task {
            // 传剩余插件列表重签：记录随之更新为剩余集合
            await state.refresh(app: app, pluginURLs: urls)
            removing = nil
        }
    }
}

/// 6.3 签名前改名/换图标确认页：导入时点「开始签名」、详情页点「保存」，
/// 两处共用。改动按 bundle id 记住，之后每次续签自动套用；
/// 名字留空 = 用原名，恢复默认 = 名字和图标都清掉。
struct CustomizeAppView: View {
    @Environment(\.dismiss) private var dismiss
    let bundleID: String
    let originalName: String
    let confirmTitle: String
    let onConfirm: () -> Void

    @State private var nameText = ""
    @State private var pickedItem: PhotosPickerItem?
    @State private var pickedIconPNG: Data?
    @State private var clearIcon = false
    @State private var loaded = false

    private var savedIconData: Data? { AppCustomization.customIconData(bundleID: bundleID) }
    private var previewIconData: Data? {
        if clearIcon { return nil }
        return pickedIconPNG ?? savedIconData
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 22) {
                    VStack(spacing: 10) {
                        if let data = previewIconData, let image = UIImage(data: data) {
                            Image(uiImage: image)
                                .resizable()
                                .frame(width: 84, height: 84)
                                .clipShape(RoundedRectangle(cornerRadius: 19, style: .continuous))
                        } else {
                            RoundedRectangle(cornerRadius: 19, style: .continuous)
                                .fill(.quaternary)
                                .frame(width: 84, height: 84)
                                .overlay {
                                    Image(systemName: "app.dashed")
                                        .font(.title2).foregroundStyle(.secondary)
                                }
                        }
                        HStack(spacing: 16) {
                            PhotosPicker(selection: $pickedItem, matching: .images) {
                                Label("选择图标", systemImage: "photo")
                            }
                            if previewIconData != nil {
                                Button("恢复原图标", role: .destructive) {
                                    pickedIconPNG = nil
                                    pickedItem = nil
                                    clearIcon = true
                                }
                            }
                        }
                        .font(.subheadline)
                    }
                    .padding(.top, 16)

                    VStack(alignment: .leading, spacing: 8) {
                        Text("显示名称").font(.footnote).foregroundStyle(.secondary).padding(.leading, 4)
                        TextField(originalName, text: $nameText)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                            .background(Color(.secondarySystemGroupedBackground),
                                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        Text("留空就用原名「\(originalName)」。改名和换图标会记住，之后每次续签自动带上；桌面上要重装/续签一次才变。")
                            .font(.caption).foregroundStyle(.secondary)
                            .padding(.horizontal, 4)
                    }

                    if AppCustomization.hasCustomization(bundleID: bundleID) {
                        Button(role: .destructive) {
                            AppCustomization.clear(bundleID: bundleID)
                            nameText = ""
                            pickedIconPNG = nil
                            pickedItem = nil
                            clearIcon = true
                        } label: {
                            Label("恢复默认名称和图标", systemImage: "arrow.uturn.backward")
                                .frame(maxWidth: .infinity).padding(.vertical, 6)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 32)
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("自定义名称/图标")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(confirmTitle) {
                        save()
                        onConfirm()
                    }
                    .fontWeight(.semibold)
                }
            }
            .onAppear {
                guard !loaded else { return }
                loaded = true
                nameText = AppCustomization.customName(bundleID: bundleID) ?? ""
            }
            .onChange(of: pickedItem) { _, item in
                guard let item else { return }
                Task {
                    if let data = try? await item.loadTransferable(type: Data.self),
                       let png = Self.squareIconPNG(from: data) {
                        pickedIconPNG = png
                        clearIcon = false
                    }
                }
            }
        }
    }

    private func save() {
        AppCustomization.setCustomName(nameText, bundleID: bundleID)
        if clearIcon {
            AppCustomization.setCustomIcon(nil, bundleID: bundleID)
        } else if let pickedIconPNG {
            AppCustomization.setCustomIcon(pickedIconPNG, bundleID: bundleID)
        }
    }

    /// 选的图居中裁成正方形、缩到 180px 存 PNG（桌面图标 @3x 尺寸）。
    private static func squareIconPNG(from data: Data) -> Data? {
        guard let image = UIImage(data: data) else { return nil }
        let side: CGFloat = 180
        let scale = max(side / image.size.width, side / image.size.height)
        let drawSize = CGSize(width: image.size.width * scale,
                              height: image.size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: side, height: side))
        let squared = renderer.image { _ in
            image.draw(in: CGRect(x: (side - drawSize.width) / 2,
                                  y: (side - drawSize.height) / 2,
                                  width: drawSize.width, height: drawSize.height))
        }
        return squared.pngData()
    }
}
