import AmirrorCoreFFI
import AppKit
import CryptoKit
import Foundation
import UserNotifications

public struct NotificationCatalogSnapshot: Sendable, Equatable {
    public let instance: String
    public let access: Bool
    public let ready: Bool
    public let appNames: [String: String]
}

private struct PolledNotificationEvent: Sendable {
    let app: String
    let token: String
    let reply: Bool
    let audible: Bool
}

@MainActor
public final class NotificationBridgeClient: NSObject, @MainActor UNUserNotificationCenterDelegate {
    public static let categoryReplyable = "AMIRROR_NOTIFY_REPLY"
    public static let actionReply = "AMIRROR_INLINE_REPLY"
    public nonisolated static let maxReplyBytes = 4_096
    public nonisolated static let replyTTLSeconds: UInt64 = 120
    public nonisolated static let leaseDurationSeconds: UInt64 = 15

    public var onStatusMessage: ((String) -> Void)?

    private struct PendingTokenInfo {
        let app: String
        let title: String
        let issuedAtSecs: UInt64
        let serial: String
        let hwSerial: String?
        let instance: String
        let session: String
        let apkSha256: String
    }

    private weak var state: AppState?
    private var pollTask: Task<Void, Never>?
    private var pollGeneration: UInt64 = 0
    private var sessionId: String = UUID().uuidString.lowercased()
    private var cachedCatalog: [String: NotificationCatalogSnapshot] = [:]
    private var deliveredTokens: [String: PendingTokenInfo] = [:]
    private var leaseGrantedAtSecs: UInt64?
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

    /// Enforces 120s TTL, non-blank UTF-8 <= 4096 bytes, and rejects control/format/bidi/separator chars.
    public nonisolated static func validateReplyText(
        _ text: String,
        issuedAtSecs: UInt64,
        nowSecs: UInt64,
        repliesEnabled: Bool
    ) -> Result<String, AmirrorMessageError> {
        guard repliesEnabled else {
            return .failure(AmirrorMessageError("Inline replies are disabled in Settings."))
        }
        guard nowSecs >= issuedAtSecs, (nowSecs - issuedAtSecs) <= replyTTLSeconds else {
            return .failure(AmirrorMessageError("Notification reply token expired (120s limit)."))
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(AmirrorMessageError("Reply cannot be blank."))
        }
        guard text.utf8.count <= maxReplyBytes else {
            return .failure(AmirrorMessageError("Reply exceeds 4096 UTF-8 byte limit."))
        }
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator:
                return .failure(AmirrorMessageError("Reply contains forbidden control or bidi format characters."))
            default:
                break
            }
        }
        return .success(text)
    }

    public func syncPollingState() {
        guard let state else { return }
        if !state.notificationsEnabled {
            stopPolling(sendPause: true)
            state.notificationStatusSummary = "Off"
            return
        }
        if state.hasOpenMirrorWindow {
            stopPolling(sendPause: true)
            state.notificationStatusSummary = "Paused while mirror window is open"
            return
        }
        guard Self.bundledCompanionAPKURL() != nil else {
            stopPolling(sendPause: false)
            state.notificationStatusSummary = "Notification companion APK not bundled in this build"
            return
        }
        if let serial = state.selectedDevice?.serial,
           Self.loadAllowedApps(defaults: state.defaults, deviceKey: serial).isEmpty {
            stopPolling(sendPause: true)
            state.notificationStatusSummary = "Add allowed app package IDs in Settings before alerts flow."
            return
        }
        startPollingIfNeeded()
    }

    public func startPollingIfNeeded() {
        guard pollTask == nil else { return }
        configureUserNotificationCenterIfAvailable()
        sessionId = UUID().uuidString.lowercased()
        leaseGrantedAtSecs = Self.nowEpochSecs()
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                await self?.pollOnce()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    public nonisolated static func shouldAcceptPollResult(
        expectedGeneration: UInt64,
        currentGeneration: UInt64,
        notificationsEnabled: Bool,
        hasOpenMirror: Bool
    ) -> Bool {
        expectedGeneration == currentGeneration && notificationsEnabled && !hasOpenMirror
    }

    public func stopPolling(sendPause: Bool) {
        pollGeneration &+= 1
        pollTask?.cancel()
        pollTask = nil
        leaseGrantedAtSecs = nil
        if sendPause, let state, let client = state.coreClient,
           let dev = state.selectedDevice, dev.online,
           let adbPath = AppState.locateAdbPath(),
           let apk = Self.bundledCompanionAPKURL(),
           let digest = Self.sha256Hex(of: apk),
           let catalog = cachedCatalog[dev.serial] {
            let sid = sessionId
            let hw = AppState.resolveHardwareSerial(client: client, adbPath: adbPath, serial: dev.serial)
            Task.detached {
                _ = try? client.dispatchJSON([
                    "op": "notify_pause",
                    "adb_path": adbPath,
                    "port": 5037,
                    "serial": dev.serial,
                    "hw_serial": hw as Any,
                    "apk_sha256": digest,
                    "instance": catalog.instance,
                    "session": sid,
                ].compactMapValues { $0 is NSNull ? nil : $0 })
            }
        }
    }

    public nonisolated static let allowedAppsStoragePrefix = "amirror.notifyAllowedApps.v1."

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

    public nonisolated static func loadAllowedApps(defaults: UserDefaults, deviceKey: String) -> [String] {
        let key = allowedAppsStoragePrefix + deviceKey
        return defaults.stringArray(forKey: key) ?? []
    }

    public nonisolated static func saveAllowedApps(_ apps: [String], defaults: UserDefaults, deviceKey: String) {
        let key = allowedAppsStoragePrefix + deviceKey
        defaults.set(apps, forKey: key)
    }

    public nonisolated static func buildPollRequest(
        adbPath: String,
        serial: String,
        hwSerial: String?,
        apkSha256: String,
        instance: String,
        session: String,
        repliesEnabled: Bool,
        allowedApps: [String],
        leaseGrantedAtSecs: UInt64,
        nowSecs: UInt64
    ) -> [String: Any] {
        var req: [String: Any] = [
            "op": "notify_poll",
            "adb_path": adbPath,
            "port": 5037,
            "serial": serial,
            "apk_sha256": apkSha256,
            "instance": instance,
            "session": session,
            "enabled": true,
            "replies_enabled": repliesEnabled,
            "allowed_apps": allowedApps,
            "mirror_window_open": false,
            "adb_connected": true,
            "lease_granted_at_secs": leaseGrantedAtSecs,
            "now_secs": nowSecs,
        ]
        if let hwSerial { req["hw_serial"] = hwSerial }
        return req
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

    private func pollOnce() async {
        guard let state, state.notificationsEnabled, !state.hasOpenMirrorWindow else {
            stopPolling(sendPause: true)
            return
        }
        guard let client = state.coreClient else {
            state.notificationStatusSummary = "Core library unavailable"
            return
        }
        guard let dev = state.selectedDevice, dev.online else {
            state.notificationStatusSummary = "Waiting for online Android device"
            return
        }
        guard let adbPath = AppState.locateAdbPath() else {
            state.notificationStatusSummary = "adb unavailable"
            return
        }
        guard let apk = Self.bundledCompanionAPKURL(),
              let digest = Self.sha256Hex(of: apk) else {
            state.notificationStatusSummary = "Notification companion APK not bundled in this build"
            return
        }

        let now = Self.nowEpochSecs()
        // Renew lease cleanly on each active background poll while mirror is closed.
        let granted = leaseGrantedAtSecs ?? now
        if now >= granted && (now - granted) >= Self.leaseDurationSeconds {
            leaseGrantedAtSecs = now
        }
        let activeGranted = leaseGrantedAtSecs ?? now
        let sid = sessionId
        let repliesEnabled = state.notificationRepliesEnabled
        let existingCatalog = cachedCatalog[dev.serial]
        let savedAllowedApps = Self.loadAllowedApps(defaults: state.defaults, deviceKey: dev.serial)
        guard !savedAllowedApps.isEmpty else {
            stopPolling(sendPause: true)
            state.notificationStatusSummary = "Add allowed app package IDs in Settings before alerts flow."
            return
        }
        let expectedGen = pollGeneration

        let outcome: Result<(NotificationCatalogSnapshot, [PolledNotificationEvent]), AmirrorMessageError> = await Task.detached {
            let hw = AppState.resolveHardwareSerial(client: client, adbPath: adbPath, serial: dev.serial)
            let allowedApps = savedAllowedApps
            let catalog: NotificationCatalogSnapshot
            if let existingCatalog {
                catalog = existingCatalog
            } else {
                var req: [String: Any] = [
                    "op": "notify_catalog",
                    "adb_path": adbPath,
                    "port": 5037,
                    "serial": dev.serial,
                    "apk_sha256": digest,
                ]
                if let hw { req["hw_serial"] = hw }
                guard let data = try? client.dispatchJSON(req),
                      let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      obj["ok"] as? Bool == true,
                      let cat = obj["catalog"] as? [String: Any],
                      let inst = cat["instance"] as? String else {
                    return .failure(AmirrorMessageError("Notification companion not installed or unverified"))
                }
                var map: [String: String] = [:]
                for app in (cat["apps"] as? [[String: Any]]) ?? [] {
                    if let id = app["id"] as? String {
                        let nm = app["name"] as? String ?? ""
                        map[id] = nm.isEmpty ? id : nm
                    }
                }
                catalog = NotificationCatalogSnapshot(
                    instance: inst,
                    access: cat["access"] as? Bool ?? false,
                    ready: cat["ready"] as? Bool ?? false,
                    appNames: map
                )
            }
            guard catalog.access else {
                return .failure(AmirrorMessageError("Grant notification listener access on Android"))
            }
            let pollReq = Self.buildPollRequest(
                adbPath: adbPath,
                serial: dev.serial,
                hwSerial: hw,
                apkSha256: digest,
                instance: catalog.instance,
                session: sid,
                repliesEnabled: repliesEnabled,
                allowedApps: allowedApps,
                leaseGrantedAtSecs: activeGranted,
                nowSecs: Self.nowEpochSecs()
            )
            guard let pData = try? client.dispatchJSON(pollReq),
                  let pObj = (try? JSONSerialization.jsonObject(with: pData)) as? [String: Any],
                  pObj["ok"] as? Bool == true,
                  let poll = pObj["poll"] as? [String: Any] else {
                return .failure(AmirrorMessageError("Notification poll failed"))
            }
            let rawEvents = (poll["events"] as? [[String: Any]]) ?? []
            let events: [PolledNotificationEvent] = rawEvents.compactMap { ev in
                guard let appId = ev["app"] as? String,
                      let token = ev["token"] as? String else { return nil }
                return PolledNotificationEvent(
                    app: appId,
                    token: token,
                    reply: ev["reply"] as? Bool ?? false,
                    audible: ev["audible"] as? Bool ?? false
                )
            }
            return .success((catalog, events))
        }.value

        guard Self.shouldAcceptPollResult(
            expectedGeneration: expectedGen,
            currentGeneration: pollGeneration,
            notificationsEnabled: state.notificationsEnabled,
            hasOpenMirror: state.hasOpenMirrorWindow
        ) else {
            return
        }

        switch outcome {
        case let .success((catalog, events)):
            cachedCatalog[dev.serial] = catalog
            state.notificationStatusSummary = "Polling active (15s lease, mirror closed)"
            let hw = await Task.detached {
                AppState.resolveHardwareSerial(client: client, adbPath: adbPath, serial: dev.serial)
            }.value
            guard Self.shouldAcceptPollResult(
                expectedGeneration: expectedGen,
                currentGeneration: pollGeneration,
                notificationsEnabled: state.notificationsEnabled,
                hasOpenMirror: state.hasOpenMirrorWindow
            ) else {
                return
            }
            for ev in events {
                let canReply = ev.reply && repliesEnabled
                let issuedAt = Self.nowEpochSecs()
                deliveredTokens[ev.token] = PendingTokenInfo(
                    app: ev.app,
                    title: catalog.appNames[ev.app] ?? ev.app,
                    issuedAtSecs: issuedAt,
                    serial: dev.serial,
                    hwSerial: hw,
                    instance: catalog.instance,
                    session: sid,
                    apkSha256: digest
                )
                deliverUserNotification(
                    appId: ev.app,
                    appName: catalog.appNames[ev.app] ?? ev.app,
                    token: ev.token,
                    canReply: canReply,
                    audible: ev.audible
                )
            }
            pruneExpiredTokens()
        case let .failure(err):
            state.notificationStatusSummary = err.message
        }
    }

    private func deliverUserNotification(
        appId: String,
        appName: String,
        token: String,
        canReply: Bool,
        audible: Bool
    ) {
        guard Self.isAppBundleEnvironment() else { return }
        let content = UNMutableNotificationContent()
        content.title = appName
        // Privacy-safe generic body: never mirror raw Android notification text onto macOS Lock Screen.
        content.body = "New notification on Android"
        content.interruptionLevel = audible ? .active : .passive
        content.sound = audible ? .default : nil
        if canReply {
            content.categoryIdentifier = Self.categoryReplyable
        }
        content.userInfo = ["token": token, "app": appId]
        let req = UNNotificationRequest(identifier: "amirror-\(token)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }

    private func handleReplySubmission(token: String, text: String) {
        guard let state, let client = state.coreClient, let adbPath = AppState.locateAdbPath() else {
            onStatusMessage?("Cannot send reply: core or adb unavailable")
            return
        }
        guard let info = deliveredTokens[token] else {
            onStatusMessage?("Notification reply token no longer available")
            return
        }
        let now = Self.nowEpochSecs()
        switch Self.validateReplyText(text, issuedAtSecs: info.issuedAtSecs, nowSecs: now, repliesEnabled: state.notificationRepliesEnabled) {
        case let .failure(err):
            onStatusMessage?(err.message)
            return
        case .success:
            break
        }
        var req: [String: Any] = [
            "op": "notify_reply",
            "adb_path": adbPath,
            "port": 5037,
            "serial": info.serial,
            "apk_sha256": info.apkSha256,
            "instance": info.instance,
            "session": info.session,
            "token": token,
            "text": text,
            "replies_enabled": state.notificationRepliesEnabled,
            "app": info.app,
            "title": info.title,
            "token_issued_at_secs": info.issuedAtSecs,
            "now_secs": now,
        ]
        if let hw = info.hwSerial { req["hw_serial"] = hw }
        let payload = req
        Task.detached { [weak self] in
            let ok: Bool
            let msg: String
            if let data = try? client.dispatchJSON(payload),
               let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               obj["ok"] as? Bool == true {
                ok = true
                msg = "Sent reply to \(info.title)"
            } else {
                ok = false
                msg = "Android did not confirm notification reply"
            }
            await MainActor.run {
                if ok { self?.deliveredTokens.removeValue(forKey: token) }
                self?.onStatusMessage?(msg)
            }
        }
    }

    private func pruneExpiredTokens() {
        let now = Self.nowEpochSecs()
        deliveredTokens = deliveredTokens.filter { _, info in
            now >= info.issuedAtSecs && (now - info.issuedAtSecs) <= Self.replyTTLSeconds
        }
    }

    nonisolated static func nowEpochSecs() -> UInt64 {
        UInt64(max(0, Date().timeIntervalSince1970))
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
              let token = response.notification.request.content.userInfo["token"] as? String else {
            return
        }
        handleReplySubmission(token: token, text: textResp.userText)
    }
}
