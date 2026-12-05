import AppKit
import CryptoKit
import Observation
import SwiftUI
import UserNotifications

@MainActor @Observable
final class NotificationBridge: NSObject, UNUserNotificationCenterDelegate, NSWindowDelegate {
    struct Policy: Codable, Equatable {
        var instance: UUID?
        var enabled = false
        // Prior reply consent did not include sharing the conversation title.
        var sharesConversationTitle: Bool?
        var replies: Bool { sharesConversationTitle == true }
        var apps: Set<String> = []
    }

    enum Status: String {
        case waitingForAccess = "Allow notification access in Android Settings."
        case waitingForListener = "Waiting for Android to connect the notification listener."
        case listening = "Listening while the mirror is closed."
        case unavailable = "The notification companion is unavailable."
        case installRequired = "Install the bundled Android notification companion."
    }

    private struct Worker {
        let device: MirrorDevice
        let instance: UUID
        let session: UUID
        let task: Task<Void, Never>
    }

    private struct Alert {
        let deviceKey: String
        let session: UUID
        let token: UUID
        let app: String
        let canReply: Bool
        let expires: ContinuousClock.Instant
    }

    private struct ReplyWindow {
        let window: NSWindow
        let draft: NotificationReplyDraft
        let recipient: NotificationReplyRecipient
    }

    private static let preferenceKey = "notificationBridge.devicePolicies.v1"
    nonisolated private static let prefix = "android-bridge."
    private static let replyCategory = "android-bridge.reply"
    nonisolated private static let replyAction = "android-bridge.send"
    private static let alertLifetime: Duration = .seconds(110)
    private static let alertLimit = 64

    @ObservationIgnored var openApp: (@MainActor (NotificationAndroidApp, MirrorDevice) async throws -> Void)?
    private let defaults: UserDefaults
    private var policies: [String: Policy]
    private(set) var status: [String: Status] = [:]
    private(set) var replyFailed: Set<String> = []
    private var devices: [String: MirrorDevice] = [:]
    @ObservationIgnored private var workers: [String: Worker] = [:]
    @ObservationIgnored private var alerts: [String: Alert] = [:]
    @ObservationIgnored private var replyWindows: [String: ReplyWindow] = [:]
    @ObservationIgnored private var sourceApps: [String: [NotificationAndroidApp]] = [:]
    @ObservationIgnored private var center: UNUserNotificationCenter?
    @ObservationIgnored private weak var sessions: MirrorSessions?
    @ObservationIgnored private var refreshDevices: (@MainActor () async -> [MirrorDevice])?
    @ObservationIgnored private var attached = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        policies = defaults.data(forKey: Self.preferenceKey)
            .flatMap { try? JSONDecoder().decode([String: Policy].self, from: $0) } ?? [:]
        super.init()
    }

    // The app delegate owns this object and calls attach before launch completes.
    func attach(sessions: MirrorSessions, refreshDevices: @escaping @MainActor () async -> [MirrorDevice]) {
        guard !attached else { return }
        attached = true
        self.sessions = sessions
        self.refreshDevices = refreshDevices
        let center = UNUserNotificationCenter.current()
        self.center = center
        center.delegate = self
        observeMirrors(sessions)
        Task { @MainActor [weak self] in
            let action = UNNotificationAction(identifier: Self.replyAction, title: "Reply…",
                options: [.authenticationRequired, .foreground])
            let category = UNNotificationCategory(identifier: Self.replyCategory, actions: [action],
                intentIdentifiers: [], options: [])
            center.setNotificationCategories(await center.notificationCategories().union([category]))
            let delivered = await center.deliveredNotifications()
            guard let self else { return }
            center.removeDeliveredNotifications(withIdentifiers: delivered.map(\.request.identifier)
                .filter { $0.hasPrefix(Self.prefix) && self.alerts[$0] == nil })
        }
    }

    private func observeMirrors(_ sessions: MirrorSessions) {
        withObservationTracking {
            _ = sessions.active
        } onChange: { [weak self, weak sessions] in
            Task { @MainActor in
                guard let self, let sessions, self.attached else { return }
                self.observeMirrors(sessions)
                self.reconcile()
            }
        }
    }

    func updateDevices(_ snapshot: [MirrorDevice]) {
        devices = [:]
        for device in snapshot where device.online { devices[Self.key(device)] = device }
        reconcile()
    }

    func shutdown() {
        attached = false
        for key in Array(workers.keys) { stop(key) }
        clear(Array(alerts.keys))
    }

    func policy(for device: MirrorDevice) -> Policy { policies[Self.key(device)] ?? Policy() }
    func status(for device: MirrorDevice) -> Status? { status[Self.key(device)] }
    func replyDidFail(for device: MirrorDevice) -> Bool { replyFailed.contains(Self.key(device)) }

    func retry(for device: MirrorDevice, catalog: NotificationCatalog) {
        let key = Self.key(device)
        guard policies[key]?.instance == catalog.instance, eligible(key) == device else { return }
        sourceApps[key] = catalog.apps
        reconcile()
    }

    func setEnabled(_ enabled: Bool, for device: MirrorDevice, catalog: NotificationCatalog?) async -> Bool {
        var policy = policy(for: device)
        if enabled {
            guard let catalog, let center,
                  (try? await center.requestAuthorization(options: [.alert, .sound])) == true,
                  let current = devices[Self.key(device)],
                  let installed = try? await NotificationTransport.catalog(current),
                  installed.instance == catalog.instance,
                  devices[Self.key(device)] == current, attached else { return false }
            if policy.instance != catalog.instance { policy = Policy(instance: catalog.instance) }
        }
        policy.enabled = enabled
        save(policy, device: device)
        return true
    }

    func setReplies(_ enabled: Bool, for device: MirrorDevice, catalog: NotificationCatalog) {
        var policy = policy(for: device)
        guard policy.instance == catalog.instance else { return }
        policy.sharesConversationTitle = enabled
        save(policy, device: device)
    }

    func setAllowed(_ allowed: Bool, app: NotificationAndroidApp, for device: MirrorDevice,
                    catalog: NotificationCatalog) {
        var policy = policy(for: device)
        guard policy.instance == catalog.instance, catalog.apps.contains(where: { $0.id == app.id }) else { return }
        if allowed {
            let updated = policy.apps.union([app.id])
            guard NotificationTransport.fitsSourceLimit(updated) else { return }
            policy.apps = updated
        } else {
            policy.apps.remove(app.id)
        }
        save(policy, device: device)
    }

    private func save(_ policy: Policy, device: MirrorDevice) {
        let key = Self.key(device)
        guard policies[key] != policy else { return }
        policies[key] = policy
        defaults.set(try? JSONEncoder().encode(policies), forKey: Self.preferenceKey)
        stop(key)
        reconcile()
    }

    private func reconcile() {
        guard attached, center != nil else { return }
        pruneAlerts()
        for (key, worker) in workers {
            if eligible(key) != worker.device { stop(key) }
        }
        for (key, policy) in policies where workers[key] == nil {
            guard let instance = policy.instance, let device = eligible(key) else { continue }
            let session = UUID()
            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.listen(device: device, key: key, instance: instance, session: session, policy: policy)
            }
            workers[key] = Worker(device: device, instance: instance, session: session, task: task)
        }
    }

    private func eligible(_ key: String) -> MirrorDevice? {
        guard let device = devices[key], let policy = policies[key], policy.enabled, !policy.apps.isEmpty,
              sessions?.active.contains(device.id) == false else { return nil }
        return device
    }

    private func stop(_ key: String) {
        if let worker = workers.removeValue(forKey: key) {
            worker.task.cancel()
            Task {
                await worker.task.value
                await NotificationTransport.pause(worker.device, instance: worker.instance, session: worker.session)
            }
        }
        sourceApps[key] = nil
        status[key] = nil
        clear(alerts.keys.filter { alerts[$0]?.deviceKey == key })
    }

    private func listen(device: MirrorDevice, key: String, instance: UUID, session: UUID, policy: Policy) async {
        if let catalog = try? await NotificationTransport.catalog(device), catalog.instance == instance,
           isCurrent(key, session) {
            sourceApps[key] = catalog.apps
        }
        while isCurrent(key, session) {
            do {
                let poll = try await NotificationTransport.poll(device, instance: instance, session: session,
                    apps: policy.apps, replies: policy.replies)
                guard isCurrent(key, session) else { break }
                status[key] = poll.ready ? .listening : poll.access ? .waitingForListener : .waitingForAccess
                if !poll.ready { clear(alerts.keys.filter { alerts[$0]?.deviceKey == key }) }
                for event in poll.events where policy.apps.contains(event.app) && poll.ready {
                    guard isCurrent(key, session) else { break }
                    await present(event, key: key, instance: instance, session: session, replies: policy.replies)
                }
            } catch {
                guard isCurrent(key, session) else { break }
                // A fresh Android lease prevents replay after a failed transport.
                stop(key)
                if case NotificationTransport.Failure.installRequired = error {
                    status[key] = .installRequired
                } else {
                    status[key] = .unavailable
                }
                break
            }
            pruneAlerts()
            do { try await Task.sleep(for: .seconds(2)) } catch { break }
        }
    }

    private func isCurrent(_ key: String, _ session: UUID) -> Bool {
        guard !Task.isCancelled, let worker = workers[key], worker.session == session else { return false }
        return eligible(key) == worker.device
    }

    private func present(_ event: NotificationPoll.Event, key: String, instance: UUID,
                         session: UUID, replies: Bool) async {
        guard let center else { return }
        let id = Self.prefix + UUID().uuidString
        let canReply = replies && event.reply
        let content = UNMutableNotificationContent()
        content.title = devices[key]?.name ?? "Android"
        content.subtitle = sourceName(event.app, deviceKey: key)
        content.body = "Open the device to view it."
        event.configureDelivery(content)
        content.userInfo = ["route": Self.route(key, instance)]
        if canReply { content.categoryIdentifier = Self.replyCategory }
        if alerts.count >= Self.alertLimit,
           let oldest = alerts.min(by: { $0.value.expires < $1.value.expires })?.key {
            clear([oldest])
        }
        alerts[id] = Alert(deviceKey: key, session: session, token: event.token, app: event.app,
                           canReply: canReply, expires: .now.advanced(by: Self.alertLifetime))
        do {
            try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
        } catch {
            clear([id])
        }
        if !isCurrent(key, session) { clear([id]) }
    }

    private func pruneAlerts() {
        clear(alerts.compactMap { $0.value.expires <= .now ? $0.key : nil })
    }

    private func clear(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        for id in ids {
            alerts[id] = nil
            if let draft = replyWindows[id]?.draft, draft.phase == .editing {
                draft.phase = .expired
            }
        }
        center?.removePendingNotificationRequests(withIdentifiers: ids)
        center?.removeDeliveredNotifications(withIdentifiers: ids)
    }

    private func sourceName(_ appID: String, deviceKey: String) -> String {
        sourceApps[deviceKey]?.first(where: { $0.id == appID })?.displayName ?? appID
    }

    private static func key(_ device: MirrorDevice) -> String { digest(device.id) }
    private static func route(_ key: String, _ instance: UUID) -> String { digest(key + instance.uuidString) }
    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
        willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        let id = notification.request.identifier
        guard id.hasPrefix(Self.prefix), await canPresent(id) else { return [] }
        return NotificationPoll.foregroundOptions(for: notification.request.content)
    }

    private func canPresent(_ id: String) -> Bool {
        guard let alert = alerts[id] else { return false }
        return isCurrent(alert.deviceKey, alert.session)
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse) async {
        let id = response.notification.request.identifier
        let route = response.notification.request.content.userInfo["route"] as? String
        let action = response.actionIdentifier
        guard id.hasPrefix(Self.prefix) else { return }
        if action == Self.replyAction {
            await composeReply(id: id)
        } else if action == UNNotificationDefaultActionIdentifier, let route {
            await openDevice(route, alertID: id)
        }
    }

    private func composeReply(id: String) async {
        if let replyWindow = replyWindows[id] {
            replyWindow.window.makeKeyAndOrderFront(nil)
            return
        }
        guard let (alert, worker) = replyTarget(id) else { return }
        guard let recipient = try? await NotificationTransport.recipient(worker.device, instance: worker.instance,
            session: alert.session, token: alert.token), recipient.app == alert.app else {
            clear([id])
            replyFailed.insert(alert.deviceKey)
            return
        }
        guard replyTarget(id) != nil else { return }
        if let previous = replyWindows[id] {
            previous.window.makeKeyAndOrderFront(nil)
            return
        }
        let draft = NotificationReplyDraft()
        let view = NotificationReplyView(deviceName: worker.device.name,
            appName: sourceName(alert.app, deviceKey: alert.deviceKey), recipient: recipient, draft: draft,
            close: { [weak self] in self?.replyWindows[id]?.window.performClose(nil) },
            send: { [weak self] in Task { await self?.sendReply(id: id) } })
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.title = "Reply on Android"
        window.isRestorable = false
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        replyWindows[id] = ReplyWindow(window: window, draft: draft, recipient: recipient)
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let id = replyWindows.first(where: { $0.value.window === window })?.key else { return }
        replyWindows[id] = nil
        clear([id])
    }

    private func replyTarget(_ id: String) -> (Alert, Worker)? {
        guard let alert = alerts[id], alert.canReply, alert.expires > .now,
              isCurrent(alert.deviceKey, alert.session), let worker = workers[alert.deviceKey] else { return nil }
        return (alert, worker)
    }

    private func sendReply(id: String) async {
        guard let replyWindow = replyWindows[id], case .editing = replyWindow.draft.phase,
              NotificationReplyLimits.accepts(replyWindow.draft.text) else { return }
        let draft = replyWindow.draft
        guard let (alert, worker) = replyTarget(id) else {
            draft.phase = .expired
            return
        }
        let text = draft.text
        draft.validationError = nil
        draft.phase = .sending
        do {
            let recipient = try await NotificationTransport.recipient(worker.device, instance: worker.instance,
                session: alert.session, token: alert.token)
            guard recipient == replyWindow.recipient, replyTarget(id) != nil else {
                draft.phase = .expired
                clear([id])
                return
            }
        } catch is DecodingError {
            draft.phase = .expired
            clear([id])
            return
        } catch {
            if replyTarget(id) == nil {
                draft.phase = .expired
            } else {
                draft.phase = .editing
                draft.validationError = "Couldn’t verify the conversation on Android. Check the device connection and try again."
            }
            return
        }

        do {
            try await NotificationTransport.reply(text, device: worker.device, instance: worker.instance,
                session: alert.session, token: alert.token)
            replyFailed.remove(alert.deviceKey)
            replyWindows[id] = nil
            clear([id])
            replyWindow.window.close()
        } catch {
            replyFailed.insert(alert.deviceKey)
            draft.phase = .unconfirmed
            clear([id])
        }
    }

    private func openDevice(_ route: String, alertID: String) async {
        let sourceApp = alerts[alertID]?.app
        clear([alertID])
        guard let refreshDevices, let sessions else { return }
        let snapshot = await refreshDevices()
        for device in snapshot where device.online {
            let key = Self.key(device)
            guard let policy = policies[key], policy.enabled, let instance = policy.instance,
                  Self.route(key, instance) == route else { continue }
            guard let catalog = try? await NotificationTransport.catalog(device), catalog.instance == instance,
                  policies[key] == policy else { return }
            if let sourceApp, policy.apps.contains(sourceApp), let openApp,
               let app = catalog.apps.first(where: { $0.id == sourceApp }) {
                do { try await openApp(app, device); return } catch { /* Show the device if the app has no launchable activity. */ }
            }
            if sessions.active.contains(device.id) { sessions.focus(device.id) }
            else { sessions.start(device) }
            return
        }
    }
}
