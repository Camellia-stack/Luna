import Foundation
import UserNotifications

/// 真通知：续签结果即时通知 + 到期前 1 天提醒。
/// 5.2 修「续签完没弹」：旧版没设 UNUserNotificationCenter delegate，
/// App 在前台时系统默认不展示横幅，续签当场完成正好撞上；
/// 且开关默认开、用户没拨过开关就从没申请过权限。
/// 现在启动时 setup()：设 delegate 前台也弹，权限未定且任一开关开着就申请。
enum NotificationService {
    private static var notifyRenewal: Bool {
        UserDefaults.standard.object(forKey: "luna.settings.notifyRenewalResult") as? Bool ?? true
    }
    private static var notifyExpiry: Bool {
        UserDefaults.standard.object(forKey: "luna.settings.notifyExpiryReminder") as? Bool ?? true
    }

    private final class ForegroundDelegate: NSObject, UNUserNotificationCenterDelegate {
        func userNotificationCenter(_ center: UNUserNotificationCenter,
                                    willPresent notification: UNNotification,
                                    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
            completionHandler([.banner, .list, .sound])
        }
    }
    private static let foregroundDelegate = ForegroundDelegate()

    static func setup() {
        let center = UNUserNotificationCenter.current()
        center.delegate = foregroundDelegate
        guard notifyRenewal || notifyExpiry else { return }
        center.getNotificationSettings { settings in
            DiagLog.step("通知权限状态", "\(settings.authorizationStatus.rawValue)")
            guard settings.authorizationStatus == .notDetermined else { return }
            center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
                DiagLog.step("通知权限申请", granted ? "已授予" : "未授予 \(error?.localizedDescription ?? "")")
            }
        }
    }

    /// 单个应用续签结果（主页单点续签用；一键续签走 renewalSummary 只发一条汇总）。
    static func renewalResult(appName: String, success: Bool, detail: String?, expiry: Date? = nil) {
        let title = success ? "续签成功" : "续签失败"
        // 成功文案带回读校验过的真实到期日，不再写死「7 天」
        let expiryText: String = {
            guard let expiry else { return "" }
            let fmt = DateFormatter()
            fmt.dateFormat = "M月d日 HH:mm"
            return "，到期 \(fmt.string(from: expiry))"
        }()
        let body = success ? "\(appName) 已续签\(expiryText)。"
                           : "\(appName)：\(detail ?? "续签失败")"
        Task { _ = await sendRenewal(title: title, body: body) }
    }

    /// 一键续签汇总通知。返回 false = 没发出去（开关关了/没权限/发送失败），
    /// 调用方必须兜底弹窗，不能让失败无声（5.6）。
    static func renewalSummary(title: String, body: String) async -> Bool {
        await sendRenewal(title: title, body: body)
    }

    private static func sendRenewal(title: String, body: String) async -> Bool {
        guard notifyRenewal else {
            DiagLog.step("续签通知未发", "续签结果通知开关已关")
            return false
        }
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .authorized
                || settings.authorizationStatus == .provisional else {
            DiagLog.fail("续签通知未发", "权限状态 \(settings.authorizationStatus.rawValue)，去系统设置允许 Luna 通知")
            if settings.authorizationStatus == .notDetermined { setup() }
            return false
        }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let req = UNNotificationRequest(identifier: "luna.renewal.\(UUID().uuidString)",
                                        content: content, trigger: nil)
        do {
            try await center.add(req)
            DiagLog.ok("续签通知已发", title)
            return true
        } catch {
            DiagLog.fail("续签通知发送", error.localizedDescription)
            return false
        }
    }

    /// 每次刷新应用列表后重排：清掉旧的到期提醒，按当前到期时间
    /// 给每个 Luna 管理的应用排到期前 1 天提醒（已过期/不足 1 天不排）。
    static func scheduleExpiryReminders(apps: [InstalledApp]) {
        let center = UNUserNotificationCenter.current()
        center.getPendingNotificationRequests { pending in
            let old = pending.map(\.identifier).filter { $0.hasPrefix("luna.expiry.") }
            center.removePendingNotificationRequests(withIdentifiers: old)
            guard notifyExpiry else { return }
            for app in apps where app.isManagedByLuna {
                guard let expiry = app.profileExpiration else { continue }
                let fire = expiry.addingTimeInterval(-86400)
                guard fire > Date() else { continue }
                let content = UNMutableNotificationContent()
                content.title = "应用即将到期"
                content.body = "\(app.name) 明天到期，打开 Luna 续签。"
                content.sound = .default
                let comps = Calendar.current.dateComponents(
                    [.year, .month, .day, .hour, .minute], from: fire)
                let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
                let req = UNNotificationRequest(identifier: "luna.expiry.\(app.bundleID)",
                                                content: content, trigger: trigger)
                center.add(req)
            }
        }
    }
}
