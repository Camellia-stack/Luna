import AppIntents
import Foundation

/// 5.2 快捷指令：一键续签。原理上借鉴同类工具暴露 AppIntent 的做法，
/// 实现为 Luna 自己的：打开 Luna 后走同一条 refreshAll 流水线，
/// 热点提示、失败弹窗、通知都和手动点一键续签完全一致，不做假后台。
/// 用户可在快捷指令里建自动化定时触发；触发时会打开 Luna，这是如实行为。
struct RefreshAllIntent: AppIntent {
    static var title: LocalizedStringResource = "一键续签"
    static var description = IntentDescription("打开 Luna，续签全部已签应用。")
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let state = AppState.shared
        state.bootstrap()
        guard state.isLoggedIn else {
            return .result(dialog: "还没登录 Apple ID，先打开 Luna 登录。")
        }
        await state.refreshApps()
        // 结果对话就是兜底，不再叠弹窗（5.6）
        if let problem = await state.refreshAll(presentFailureFallback: false) {
            return .result(dialog: "续签完成，有问题：\(problem)")
        }
        return .result(dialog: "全部续签完成。")
    }
}

struct LunaShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: RefreshAllIntent(),
                    phrases: ["用 \(.applicationName) 一键续签",
                              "\(.applicationName) 续签全部应用"],
                    shortTitle: "一键续签",
                    systemImageName: "arrow.clockwise")
    }
}
