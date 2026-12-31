import AmirrorCoreFFI
import AppKit
import CryptoKit
import Foundation
import UserNotifications

/// Thin `UNUserNotificationCenter` rendering/reply adapter delegating policy, 15s lease renewal,
/// 2s poll loop, `cachedCatalog`, `deliveredTokens` 120s TTL map, and reply validation strictly
/// to Rust `NotifyCoordinator`.
@MainActor
public final class NotificationBridgeClient: NSObject, @MainActor UNUserNotificationCenterDelegate {
    public static let categoryReplyable = "AMIRROR_NOTIFY_REPLY"
    public static let actionReply = "AMIRROR_INLINE_REPLY"
    public nonisolated static let allowedAppsStoragePrefix = "amirror.notifyAllowedApps.v1."

    public var onStatusMessage: ((String) -> Void)?

    private weak var state: AppState?
    private var authorizedCenter = false

    public init(state: AppState) {
        self.state = state
        super.init()
    }

    public static func bundledCompanionAPKURL() -> URL? {
        Bundle.main.url(forResource: "notification-companion", withExtension: "apk")
    }

    public static func sha256Hex(of fileURL: URL) -> String? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func isAppBundleEnvironment() -> Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    public nonisolated static func parseAllowedPackages(_ raw: String) -> [String] {
        var out: [String] = []
        for token in raw.split(whereSeparator: { $0 == "," || $0.isWhitespace || $0.isNewline }) {
            let pkg = String(token).trimmingCharacters(in: .whitespacesAndNewlines)
            guard pkg.contains("."),
                  pkg.split(separator: ".").allSatisfy({ !$0.isEmpty && $0.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }) }),
                  !out.contains(pkg) else { continue }
            out.append(pkg)
        }
        return out
    }

    /// Read-only legacy loader kept solely for one-time migration into ProfileStore v2.
    public nonisolated static func loadLegacyAllowedApps(defaults: UserDefaults) -> [String: [String]] {
        var out: [String: [String]] = [:]
        for (key, value) in defaults.dictionaryRepresentation() where key.hasPrefix(allowedAppsStoragePrefix) {
            let devKey = String(key.dropFirst(allowedAppsStoragePrefix.count))
            if !devKey.isEmpty, let list = value as? [String] {
                out[devKey] = list
            }
        }
        return out
    }

    public nonisolated static func displayStatus(forKey key: String) -> String {
        switch key {
        case "notify.status.off": return "Off"
        case "notify.status.active": return "Active"
        case "notify.status.paused_mirror_open": return "Paused while mirror window is open"
        case "notify.status.no_companion": return "Notification companion APK not ready on device"
        case "notify.status.allowlist_empty": return "Add allowed app package IDs in Settings before alerts flow."
        case "notify.status.listener_denied": return "Enable Android Notification Access for aMirror Helper."
        case "notify.status.not_ready": return "Waiting for Android notification listener to become ready."
        case "notify.status.poll_failed": return "Notification poll failed — retrying."
        case "notify.status.error": return "Notification bridge error"
        case "notify.reply.sent": return "Reply sent"
        case "notify.reply.failed": return "Reply failed"
        default: return key
        }
    }

    public func syncPollingState() {
        guard let state, let client = state.coreClient else { return }
        if !state.notificationsEnabled || state.hasOpenMirrorWindow {
            stopPolling(sendPause: true)
            state.notificationStatusSummary = state.notificationsEnabled ? Self.displayStatus(forKey: "notify.status.paused_mirror_open") : "Off"
            return
        }
        guard let apk = Self.bundledCompanionAPKURL(),
              let digest = Self.sha256Hex(of: apk),
              let adbPath = AppState.locateAdbPath(),
              let dev = state.selectedDevice, dev.online else {
            stopPolling(sendPause: false)
            state.notificationStatusSummary = Self.bundledCompanionAPKURL() == nil
                ? "Notification companion APK not bundled in this build"
                : "Waiting for online Android device"
            return
        }
        let allowedApps = state.allowedNotificationApps(forDeviceKey: dev.serial)
        guard !allowedApps.isEmpty else {
            stopPolling(sendPause: true)
            state.notificationStatusSummary = "Add allowed app package IDs in Settings before alerts flow."
            return
        }
        configureUserNotificationCenterIfAvailable()
        var req: [String: Any] = [
            "op": AmirrorDispatchOp.notifyStartPolling,
            "adb_path": adbPath,
            "port": 5037,
            "serial": dev.serial,
            "apk_sha256": digest,
            "enabled": true,
            "replies_enabled": state.notificationRepliesEnabled,
            "mirror_window_open": false,
            "allowed_apps": allowedApps,
        ]
        if let hw = state.resolvedHardwareSerials[dev.serial] { req["hw_serial"] = hw }
        if let data = try? client.dispatchJSON(req),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let key = obj["status_i18n_key"] as? String {
            state.notificationStatusSummary = Self.displayStatus(forKey: key)
        }
    }

    public func stopPolling(sendPause: Bool) {
        guard let state, let client = state.coreClient else { return }
        var req: [String: Any] = [
            "op": AmirrorDispatchOp.notifyStopPolling,
            "send_pause": sendPause,
            "mirror_window_open": state.hasOpenMirrorWindow,
            "enabled": state.notificationsEnabled,
        ]
        if sendPause,
           let dev = state.selectedDevice, dev.online,
           let adbPath = AppState.locateAdbPath(),
           let apk = Self.bundledCompanionAPKURL(),
           let digest = Self.sha256Hex(of: apk) {
            req["adb_path"] = adbPath
            req["port"] = 5037
            req["serial"] = dev.serial
            req["apk_sha256"] = digest
            if let hw = state.resolvedHardwareSerials[dev.serial] { req["hw_serial"] = hw }
        }
        _ = try? client.dispatchJSON(req)
    }

    func handleShowOsNotificationEffect(_ effect: [String: Any]) {
        guard Self.isAppBundleEnvironment(),
              let state, state.notificationsEnabled, !state.hasOpenMirrorWindow,
              let dev = state.selectedDevice, dev.online,
              let effectSerial = effect["serial"] as? String, effectSerial == dev.serial,
              let id = effect["id"] as? String,
              let appId = effect["app_id"] as? String,
              state.allowedNotificationApps(forDeviceKey: dev.serial).contains(appId),
              let appName = effect["app_name"] as? String,
              let token = effect["token"] as? String else { return }
        let canReply = effect["can_reply"] as? Bool ?? false
        let audible = effect["audible"] as? Bool ?? false
        let content = UNMutableNotificationContent()
        content.title = appName
        // Privacy-safe generic body: never mirror raw Android notification text onto Lock Screen.
        content.body = "New notification on Android"
        content.interruptionLevel = audible ? .active : .passive
        content.sound = audible ? .default : nil
        if canReply { content.categoryIdentifier = Self.categoryReplyable }
        content.userInfo = ["token": token, "app": appId]
        let req = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }

    func handleDismissOsNotificationEffect(_ effect: [String: Any]) {
        guard Self.isAppBundleEnvironment(), let id = effect["id"] as? String else { return }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id])
    }

    private func configureUserNotificationCenterIfAvailable() {
        guard Self.isAppBundleEnvironment(), !authorizedCenter else { return }
        authorizedCenter = true
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let replyAction = UNTextInputNotificationAction(
            identifier: Self.actionReply,
            title: "Reply",
            options: [],
            textInputButtonTitle: "Send",
            textInputPlaceholder: "Reply on Android"
        )
        let cat = UNNotificationCategory(
            identifier: Self.categoryReplyable,
            actions: [replyAction],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([cat])
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func handleReplySubmission(token: String, text: String) {
        guard let state, let client = state.coreClient, let adbPath = AppState.locateAdbPath() else {
            onStatusMessage?("Cannot send reply: core or adb unavailable")
            return
        }
        let repliesEnabled = state.notificationRepliesEnabled
        let nowSecs = UInt64(max(0, Date().timeIntervalSince1970))
        Task.detached { [weak self] in
            let data = try? client.dispatchJSON([
                "op": AmirrorDispatchOp.notifyReply,
                "adb_path": adbPath,
                "port": 5037,
                "token": token,
                "text": text,
                "replies_enabled": repliesEnabled,
                "now_secs": nowSecs,
            ])
            let obj = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let ok = obj?["ok"] as? Bool ?? false
            let msg = ok ? Self.displayStatus(forKey: "notify.reply.sent") : (obj?["error"] as? String ?? Self.displayStatus(forKey: "notify.reply.failed"))
            await MainActor.run { self?.onStatusMessage?(msg) }
        }
    }

    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let content = notification.request.content
        return (content.interruptionLevel == .active && content.sound != nil)
            ? [.banner, .list, .sound]
            : [.list]
    }

    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        guard response.actionIdentifier == Self.actionReply,
              let textResp = response as? UNTextInputNotificationResponse,
              let token = response.notification.request.content.userInfo["token"] as? String else { return }
        handleReplySubmission(token: token, text: textResp.userText)
    }
}
