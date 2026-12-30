import SwiftUI

/// 应用源（3.6 定稿两层结构）：
/// 外层只列源（卡片行：叠层图标 / 名称 / 域名·应用数 / 标签 / 箭头），
/// 点进源详情才列源内应用（安装 / 更新 / 已安装三态）。
struct SourcesView: View {
    @Environment(AppState.self) private var state
    @State private var sources: [AppSource] = []
    @State private var appsBySource: [String: [SourceApp]] = [:]
    /// 成功拉取过的源（区分「0 个应用」和「还没拉到」）
    @State private var loadedSourceIDs: Set<String> = []
    @State private var failedSourceIDs: Set<String> = []
    @State private var refreshingIDs: Set<String> = []
    @State private var lastRefreshed: [String: Date] = [:]
    @State private var searchText = ""
    @State private var path: [String] = []
    @State private var showAddSheet = false
    @State private var didLoad = false

    /// 只内置 Luna 自有源一个（更新新版本用，续签不靠源），
    /// 其余源全由用户自己添加。旧版种入的三个预置源地址，
    /// 升级时一次性清掉（用户自己加的同址源也会被清，属已知取舍）。
    private static let legacyPresetURLs: Set<String> = [
        "https://raw.githubusercontent.com/Camellia-stack/CamelliaReleases/main/source.json",
        "https://apps.sidestore.io/",
        "https://apps.altstore.io",
    ]

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(spacing: 12) {
                    searchField
                    if filteredSources.isEmpty {
                        Text(sources.isEmpty ? "暂无应用源，点下方添加" : "没有匹配的源或应用")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .padding(.top, 32)
                    }
                    ForEach(filteredSources) { source in
                        NavigationLink(value: source.id) {
                            sourceRow(source)
                        }
                        .buttonStyle(.plain)
                    }
                    addSourceButton
                    Text("支持 AltStore / SideStore 格式的 source.json，只添加你信任的源。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.top, 2)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 100)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("应用源")
            // 6.4：去掉右上角重复的添加按钮，只留列表下方「添加应用源」一个入口。
            .navigationDestination(for: String.self) { sourceID in
                if let source = sources.first(where: { $0.id == sourceID }) {
                    SourceDetailView(
                        source: source,
                        apps: appsBySource[source.id] ?? [],
                        isRefreshing: refreshingIDs.contains(source.id),
                        lastRefreshed: lastRefreshed[source.id],
                        onBack: { path.removeAll() },
                        onRefresh: { Task { await fetch(source) } },
                        onRemove: { removeSource(source) },
                        onInstall: { app in await install(app) }
                    )
                }
            }
            .sheet(isPresented: $showAddSheet) {
                AddSourceSheet { url in addSource(url: url) }
            }
            .refreshable { await fetchAll() }
            .task {
                guard !didLoad else { return }
                didLoad = true
                loadSources()
                await fetchAll()
            }
        }
    }

    // MARK: - 外层列表

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("搜索源或应用", text: $searchText)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    /// 搜源名/域名/标签，或源内应用名/副标题/bundleID，命中任一就保留该源行
    private var filteredSources: [AppSource] {
        let query = searchText.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return sources }
        return sources.filter { source in
            if source.name.localizedCaseInsensitiveContains(query)
                || source.domain.localizedCaseInsensitiveContains(query)
                || (source.badge?.localizedCaseInsensitiveContains(query) ?? false) {
                return true
            }
            return (appsBySource[source.id] ?? []).contains { app in
                app.name.localizedCaseInsensitiveContains(query)
                    || (app.subtitle?.localizedCaseInsensitiveContains(query) ?? false)
                    || app.bundleID.localizedCaseInsensitiveContains(query)
            }
        }
    }

    private func sourceRow(_ source: AppSource) -> some View {
        HStack(spacing: 12) {
            SourceIconView(size: 46)
            VStack(alignment: .leading, spacing: 3) {
                Text(source.name)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                Text("\(source.domain) · \(countText(source))")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if let badge = source.badge {
                Text(badge)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(badge == "自有源" ? Color.blue : Color.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background((badge == "自有源" ? Color.blue : Color.secondary).opacity(0.12),
                                in: Capsule())
            }
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func countText(_ source: AppSource) -> String {
        if loadedSourceIDs.contains(source.id) {
            return "\(appsBySource[source.id]?.count ?? 0)个应用"
        }
        if refreshingIDs.contains(source.id) { return "拉取中…" }
        if failedSourceIDs.contains(source.id) { return "拉取失败" }
        return "拉取中…"
    }

    private var addSourceButton: some View {
        Button {
            showAddSheet = true
        } label: {
            Label("添加应用源", systemImage: "plus")
                .font(.body.weight(.medium))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 13)
        }
        .foregroundStyle(.blue)
        .background(Color.blue.opacity(0.12),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(.top, 4)
    }

    // MARK: - 数据

    private func loadSources() {
        var saved: [AppSource] = []
        if let data = UserDefaults.standard.data(forKey: "appSources"),
           let decoded = try? JSONDecoder().decode([AppSource].self, from: data) {
            saved = decoded
        }
        if !UserDefaults.standard.bool(forKey: "appSourcesNoPresetsV3") {
            // 4.8：清掉旧版预置的三个源，用户自己加的保留；之后不再种入。
            saved = saved.filter { !Self.legacyPresetURLs.contains($0.url.absoluteString) }
            UserDefaults.standard.set(true, forKey: "appSourcesNoPresetsV3")
            UserDefaults.standard.set(true, forKey: "appSourcesSeededV2")
        }
        // 1.1 去重合并：用户手动加过的 Luna 源与内置源是同一个，只留内置的；
        // 其余源按归一化地址去重（大小写/尾斜杠差异不算两个源）。
        var seen: Set<String> = [AppSource.normalizedKey(AppSource.lunaBuiltInURL)]
        var userSources: [AppSource] = []
        for source in saved {
            let key = AppSource.normalizedKey(source.url)
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            userSources.append(source)
        }
        sources = [AppSource.lunaBuiltIn] + userSources
        saveSources()
    }

    private func saveSources() {
        // 内置源不落盘：每次打开现拼在最前面，删不掉也不会存出两份。
        let userSources = sources.filter { !$0.isBuiltIn }
        if let data = try? JSONEncoder().encode(userSources) {
            UserDefaults.standard.set(data, forKey: "appSources")
        }
    }

    /// 返回 false 表示已存在同地址源（sheet 里提示；含内置 Luna 源）
    private func addSource(url: URL) -> Bool {
        let key = AppSource.normalizedKey(url)
        guard !sources.contains(where: { AppSource.normalizedKey($0.url) == key }) else { return false }
        let source = AppSource(name: url.host ?? "应用源", url: url)
        sources.append(source)
        saveSources()
        Task { await fetch(source) }
        return true
    }

    private func removeSource(_ source: AppSource) {
        // 1.1：内置 Luna 自有源不可移除
        guard !source.isBuiltIn else { return }
        path.removeAll()
        sources.removeAll { $0.id == source.id }
        appsBySource[source.id] = nil
        loadedSourceIDs.remove(source.id)
        failedSourceIDs.remove(source.id)
        lastRefreshed[source.id] = nil
        saveSources()
    }

    private func fetchAll() async {
        for source in sources {
            await fetch(source)
        }
    }

    private func fetch(_ source: AppSource) async {
        guard !refreshingIDs.contains(source.id) else { return }
        refreshingIDs.insert(source.id)
        defer { refreshingIDs.remove(source.id) }
        do {
            let result = try await SourceService.fetch(url: source.url)
            appsBySource[source.id] = result.apps
            loadedSourceIDs.insert(source.id)
            failedSourceIDs.remove(source.id)
            lastRefreshed[source.id] = Date()
            // 内置源保留定稿名称；用户源用 source.json 里的名称
            if source.badge == nil,
               let idx = sources.firstIndex(where: { $0.id == source.id }),
               sources[idx].name != result.name {
                sources[idx] = AppSource(name: result.name, url: source.url)
                saveSources()
            }
        } catch {
            failedSourceIDs.insert(source.id)
            state.errorMessage = "拉取 \(source.name) 失败：\(error.localizedDescription)"
        }
    }

    private func install(_ app: SourceApp) async {
        // 5.8：下载进度行内显示（按钮百分比 + 进度条 + 已下/总大小），
        // 不再用 busyMessage 弹窗挡住源详情页（预览定稿）。
        state.sourceDownloadPercent[app.id] = 0
        state.sourceDownloadDetail[app.id] = "准备下载…"
        defer {
            state.sourceDownloadPercent[app.id] = nil
            state.sourceDownloadDetail[app.id] = nil
        }
        do {
            let ipa = try await SourceService.downloadIPA(app) { written, total in
                let percent = total.map { $0 > 0 ? min(100, Int(written * 100 / $0)) : 0 }
                let done = ByteCountFormatter.string(fromByteCount: written, countStyle: .file)
                let detail: String
                if let total, total > 0 {
                    let all = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
                    detail = "已下 \(done) / \(all)"
                } else {
                    detail = "已下 \(done)"
                }
                Task { @MainActor in
                    if let percent, state.sourceDownloadPercent[app.id] != percent {
                        state.sourceDownloadPercent[app.id] = percent
                    }
                    if state.sourceDownloadDetail[app.id] != detail {
                        state.sourceDownloadDetail[app.id] = detail
                    }
                }
            }
            // 下载完成清进度，签名阶段按钮显示「处理中」，主页有安装中行
            state.sourceDownloadPercent[app.id] = nil
            state.sourceDownloadDetail[app.id] = nil
            await state.signAndInstall(ipaURL: ipa)
        } catch {
            state.errorMessage = error.localizedDescription
        }
    }
}

/// 蓝色叠层图标（源的统一图标）
private struct SourceIconView: View {
    var size: CGFloat = 46

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
            .fill(Color.blue.opacity(0.14))
            .frame(width: size, height: size)
            .overlay {
                Image(systemName: "square.stack.3d.up")
                    .font(.system(size: size * 0.46))
                    .foregroundStyle(.blue)
            }
    }
}

// MARK: - 源详情

private struct SourceDetailView: View {
    @Environment(AppState.self) private var state
    let source: AppSource
    let apps: [SourceApp]
    let isRefreshing: Bool
    let lastRefreshed: Date?
    let onBack: () -> Void
    let onRefresh: () -> Void
    let onRemove: () -> Void
    let onInstall: (SourceApp) async -> Void

    @State private var showRemoveConfirm = false
    @State private var installingID: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                headerCard
                Text("源内应用")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.top, 6)
                if apps.isEmpty {
                    Text(isRefreshing ? "拉取中…" : "暂无应用，点下方「刷新源」重试")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                }
                ForEach(apps) { app in
                    appRow(app)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .background(Color(.systemGroupedBackground))
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    onBack()
                } label: {
                    Label("返回", systemImage: "chevron.left")
                }
            }
            ToolbarItem(placement: .principal) {
                Text(source.name)
                    .font(.headline)
                    .lineLimit(1)
            }
        }
        .safeAreaInset(edge: .bottom) {
            // 1.1：内置 Luna 自有源没有「移除此源」，只留刷新 + 说明
            if source.isBuiltIn {
                VStack(spacing: 8) {
                    refreshButton
                    Text("Luna 自有源已内置，有新版时在这里更新，不能移除。续签在主页点续签即可，不用下载。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 12)
                .background(Color(.systemGroupedBackground).opacity(0.9))
            } else {
            HStack(spacing: 12) {
                refreshButton

                Button {
                    showRemoveConfirm = true
                } label: {
                    Label("移除此源", systemImage: "trash")
                        .font(.body.weight(.medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                }
                .foregroundStyle(.red)
                .background(Color.red.opacity(0.1),
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 12)
            .background(Color(.systemGroupedBackground).opacity(0.9))
            }
        }
        .alert("删除该应用源？", isPresented: $showRemoveConfirm) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) { onRemove() }
        } message: {
            Text("已安装的应用不受影响。")
        }
    }

    private var refreshButton: some View {
        Button {
            onRefresh()
        } label: {
            if isRefreshing {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
            } else {
                Label("刷新源", systemImage: "arrow.clockwise")
                    .font(.body.weight(.medium))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
            }
        }
        .foregroundStyle(.primary)
        .background(Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .disabled(isRefreshing)
    }

    private var headerCard: some View {
        HStack(spacing: 14) {
            SourceIconView(size: 56)
            VStack(alignment: .leading, spacing: 3) {
                Text(source.name)
                    .font(.title3.weight(.semibold))
                Text(source.domain)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text("共\(apps.count)个应用 · 上次刷新：\(lastRefreshedText)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var lastRefreshedText: String {
        if isRefreshing { return "刷新中…" }
        guard let lastRefreshed else { return "未刷新" }
        let seconds = Int(Date().timeIntervalSince(lastRefreshed))
        if seconds < 60 { return "刚刚" }
        if seconds < 3600 { return "\(seconds / 60)分钟前" }
        return lastRefreshed.formatted(date: .omitted, time: .shortened)
    }

    private func appRow(_ app: SourceApp) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                appIcon(app)
                VStack(alignment: .leading, spacing: 3) {
                    Text(app.name)
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
                    if let subtitle = app.subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Text(versionSizeLine(app))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                installButton(app)
            }
            // 5.8 预览定稿：下载中行内进度条 + 已下/总大小
            if let percent = state.sourceDownloadPercent[app.id] {
                ProgressView(value: Double(percent), total: 100)
                    .progressViewStyle(.linear)
                    .animation(.easeInOut(duration: 0.25), value: percent)
                if let detail = state.sourceDownloadDetail[app.id] {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    @ViewBuilder
    private func appIcon(_ app: SourceApp) -> some View {
        AsyncImage(url: app.iconURL) { image in
            image.resizable().scaledToFill()
        } placeholder: {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(.quaternary)
                .overlay {
                    Image(systemName: "app.dashed").foregroundStyle(.secondary)
                }
        }
        .frame(width: 48, height: 48)
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
    }

    private func versionSizeLine(_ app: SourceApp) -> String {
        var parts: [String] = []
        if !app.version.isEmpty { parts.append("版本 \(app.version)") }
        if let size = app.sizeBytes {
            parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
        }
        return parts.isEmpty ? "版本未知" : parts.joined(separator: " · ")
    }

    private enum InstallState {
        case install, update, installed
    }

    /// 已装判定：bundleID 相同，或带团队后缀（别人/自己签的都算装了）；
    /// 已装版本比源里旧 → 更新，一样或更新 → 已安装。
    /// 1.2：源只管更新新版本，续签走主页只换描述文件，不在源里
    /// 下载重签。Luna 同版本显示已安装，有新版显示更新覆盖自己。
    private func installState(_ app: SourceApp) -> InstallState {
        if LunaIdentity.isLuna(app.bundleID) {
            let running = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
            if !app.version.isEmpty, !running.isEmpty,
               running.compare(app.version, options: .numeric) == .orderedAscending {
                return .update
            }
            return .installed
        }
        let installed = state.installedApps.first(where: { $0.bundleID == app.bundleID })
            ?? state.installedApps.first(where: { $0.bundleID.hasPrefix(app.bundleID + ".") })
        guard let installed else { return .install }
        if !app.version.isEmpty, !installed.version.isEmpty,
           installed.version.compare(app.version, options: .numeric) == .orderedAscending {
            return .update
        }
        return .installed
    }

    @ViewBuilder
    private func installButton(_ app: SourceApp) -> some View {
        let status = installState(app)
        let isInstalling = installingID == app.id
        Button {
            installingID = app.id
            Task {
                await onInstall(app)
                installingID = nil
            }
        } label: {
            Text(isInstalling
                 ? state.sourceDownloadPercent[app.id].map { "下载 \($0)%" } ?? "处理中"
                 : buttonTitle(status))
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 16)
                .padding(.vertical, 7)
        }
        .foregroundStyle(buttonForeground(status))
        .background(buttonBackground(status), in: Capsule())
        .disabled(status == .installed || installingID != nil || !state.isLoggedIn)
        .opacity(!state.isLoggedIn && status != .installed ? 0.5 : 1)
    }

    private func buttonTitle(_ status: InstallState) -> String {
        switch status {
        case .install: return "安装"
        case .update: return "更新"
        case .installed: return "已安装"
        }
    }

    private func buttonForeground(_ status: InstallState) -> Color {
        switch status {
        case .install: return .blue
        case .update: return .white
        case .installed: return .secondary
        }
    }

    private func buttonBackground(_ status: InstallState) -> Color {
        switch status {
        case .install: return Color.blue.opacity(0.12)
        case .update: return .blue
        case .installed: return Color.secondary.opacity(0.15)
        }
    }
}

// MARK: - 添加应用源

private struct AddSourceSheet: View {
    @Environment(\.dismiss) private var dismiss
    /// 返回 false 表示该地址的源已存在
    let onAdd: (URL) -> Bool
    @State private var urlText = ""
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                TextField("source.json 地址", text: $urlText)
                    .keyboardType(.URL)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 11)
                    .background(Color(.secondarySystemGroupedBackground),
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                if let errorText {
                    Text(errorText)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                Text("支持 AltStore / SideStore 格式的 source.json，只添加你信任的源。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(16)
            .background(Color(.systemGroupedBackground))
            .navigationTitle("添加应用源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("添加") { submit() }
                        .disabled(urlText.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func submit() {
        var text = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.hasPrefix("http://"), !text.hasPrefix("https://") {
            text = "https://" + text
        }
        guard let url = URL(string: text), url.host != nil else {
            errorText = "地址不对，检查一下再添加"
            return
        }
        guard onAdd(url) else {
            errorText = "这个源已经添加过了"
            return
        }
        dismiss()
    }
}
