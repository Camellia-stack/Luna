import SwiftUI
import UIKit

enum LunaTab: Int, CaseIterable {
    case apps, sources, tools, settings
    var title: String {
        switch self {
        case .apps: return "我的应用"
        case .sources: return "应用源"
        case .tools: return "工具"
        case .settings: return "设置"
        }
    }
    var icon: String {
        switch self {
        case .apps: return "square.grid.2x2"
        case .sources: return "tray.and.arrow.down"
        case .tools: return "wrench.and.screwdriver"
        case .settings: return "gearshape"
        }
    }
}

struct RootView: View {
    @Environment(AppState.self) private var state
    @State private var tab: LunaTab = .apps
    @State private var twoFactorCode = ""

    var body: some View {
        // 3.5 启动兜底：首帧先出启动画面，bootstrap 完成才进主页。
        // 白屏问题下至少看得见画面、日志能定位卡在哪一步。
        if !state.isReady {
            VStack(spacing: 16) {
                Text("Luna").font(.largeTitle).fontWeight(.semibold)
                ProgressView()
                Text("启动中…").foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .task { state.bootstrap() }
        } else {
            mainTabs
        }
    }

    private var mainTabs: some View {
        // iOS 26 原生 TabView：系统自动呈现 Liquid Glass 悬浮胶囊导航，
        // 带原生折射、滑动形变和滚动收缩，不要再自绘仿玻璃条。
        TabView(selection: $tab) {
            Tab(LunaTab.apps.title, systemImage: LunaTab.apps.icon, value: LunaTab.apps) {
                MyAppsView()
            }
            Tab(LunaTab.sources.title, systemImage: LunaTab.sources.icon, value: LunaTab.sources) {
                SourcesView()
            }
            Tab(LunaTab.tools.title, systemImage: LunaTab.tools.icon, value: LunaTab.tools) {
                ToolsView()
            }
            Tab(LunaTab.settings.title, systemImage: LunaTab.settings.icon, value: LunaTab.settings) {
                SettingsView()
            }
        }
        .alert("出错了", isPresented: Binding(
            get: { state.errorMessage != nil },
            set: { if !$0 { state.errorMessage = nil } }
        )) {
            if state.certRevokeRetryAvailable {
                Button("撤销旧证书并重试", role: .destructive) {
                    state.pendingFailureRings = []
                    Task { await state.revokeOldestAndRetry() }
                }
            }
            if let detail = state.errorDetail {
                Button("复制详情") {
                    UIPasteboard.general.string = detail
                    state.errorMessage = nil
                    state.errorDetail = nil
                    state.certRevokeRetryAvailable = false
                    state.applyPendingFailureRings()
                }
            }
            Button("好", role: .cancel) {
                state.errorMessage = nil
                state.errorDetail = nil
                state.certRevokeRetryAvailable = false
                // 4.6 失败先弹窗，关弹窗后再走红环
                state.applyPendingFailureRings()
            }
        } message: {
            Text(state.errorMessage ?? "")
        }
        // 6.3 导入确认：签名前改名/换图标（主页导入和分享导入共用）
        .sheet(item: Binding(get: { state.pendingImport },
                             set: { state.pendingImport = $0 })) { pending in
            CustomizeAppView(bundleID: pending.bundleID,
                             originalName: pending.name,
                             confirmTitle: "开始签名") {
                state.pendingImport = nil
                Task { await state.signAndInstall(ipaURL: pending.url) }
            }
        }
        .alert("提示", isPresented: Binding(
            get: { state.noticeMessage != nil },
            set: { if !$0 { state.noticeMessage = nil } }
        )) {
            Button("好", role: .cancel) { state.noticeMessage = nil }
        } message: {
            Text(state.noticeMessage ?? "")
        }
        .alert(state.twoFactorPrompt ?? "", isPresented: Binding(
            get: { state.twoFactorPrompt != nil },
            set: { if !$0 { state.submitTwoFactorCode(nil) } }
        )) {
            TextField("6 位验证码", text: $twoFactorCode)
                .keyboardType(.numberPad)
            Button("取消", role: .cancel) { state.submitTwoFactorCode(nil) }
            Button("确定") {
                state.submitTwoFactorCode(twoFactorCode)
                twoFactorCode = ""
            }
        }
        .alert("这个应用带扩展", isPresented: Binding(
            get: { state.extensionPrompt != nil },
            set: { if !$0 { state.submitExtensionChoice(nil) } }
        )) {
            if let prompt = state.extensionPrompt {
                Button("保留扩展（占 \(prompt.appIDCount) 个 App ID）") {
                    state.submitExtensionChoice(.keep)
                }
                Button("移除扩展（只占 1 个）") {
                    state.submitExtensionChoice(.remove)
                }
            }
            Button("取消", role: .cancel) { state.submitExtensionChoice(nil) }
        } message: {
            if let prompt = state.extensionPrompt {
                Text("\(prompt.appName) 带 \(prompt.extensionNames.count) 个扩展（\(prompt.extensionNames.joined(separator: "、"))）。保留的话每个扩展单独占一个 App ID，一共 \(prompt.appIDCount) 个；移除的话小组件/分享等扩展功能没有，只占 1 个。选择会记住，下次不再问。")
            }
        }
        .overlay {
            // 4.6：签名进度弹窗去掉（环已显示进度，弹窗重复挡页），
            // 取消在主页行内/详情页；热点提示与短忙碌提示保留遮罩。
            if state.hotspotPrompt || state.busyMessage != nil {
                Color.black.opacity(0.15)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
            }
            if state.hotspotPrompt {
                // 3.1 热点提示：开好热点回 Luna 自动继续，轮询在 AppState。
                VStack(spacing: 12) {
                    Text("请打开个人热点").font(.headline)
                    Text("没 Wi-Fi 时纯蜂窝传不了安装包。请打开个人热点（设置 → 个人热点 → 允许其他人加入），打开后回到 Luna 自动继续，不用再点。")
                        .font(.subheadline)
                        .multilineTextAlignment(.center)
                        .frame(width: 260)
                    HStack(spacing: 16) {
                        Button("取消", role: .destructive) { state.cancelHotspotWait() }
                        Button("去设置") { openHotspotSettings() }
                            .fontWeight(.semibold)
                    }
                    .font(.subheadline)
                }
                .padding(24)
                .glassEffect(.regular, in: .rect(cornerRadius: 20))
            } else if let busy = state.busyMessage {
                VStack(spacing: 12) {
                    ProgressView()
                    Text(busy).font(.subheadline)
                }
                .padding(24)
                .glassEffect(.regular, in: .rect(cornerRadius: 20))
            }
        }
    }

    /// 跳系统设置个人热点页：App-prefs 深链能跳多深跳多深，
    /// 新系统若不认（打开失败）回退到本 App 设置页，用户手动进个人热点。
    private func openHotspotSettings() {
        if let url = URL(string: "App-prefs:root=INTERNET_TETHERING") {
            UIApplication.shared.open(url, options: [:]) { success in
                if !success, let fallback = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(fallback)
                }
            }
        }
    }
}
