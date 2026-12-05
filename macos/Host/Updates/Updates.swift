import AppKit
import Observation
import Sparkle
import SwiftUI

@MainActor
@Observable
final class AppUpdates: NSObject, SPUUpdaterDelegate {
    private static let automaticChecksKey = "amirror.automaticallyChecksForUpdates"
    private static let lastCheckKey = "amirror.lastVersionCheck"
    private static let checkInterval: TimeInterval = 24 * 60 * 60
    private static let brewCommand = "brew upgrade --cask xiaolai/tap/amirror"

    private enum Relaunch {
        case idle
        case deferred(() -> Void)
        case requested
        case ready
    }

    private let homebrew = UpdateSource.isHomebrewInstall(bundleURL: Bundle.main.bundleURL)
    private let installedVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    private let canRelaunch: () -> Bool
    private let terminateForUpdate: () -> Bool

    private(set) var release: UpdateRelease?
    private(set) var checking = false
    private(set) var sparkleSession = false
    private var updateMayInstallOnQuit = false
    private var relaunch = Relaunch.idle
    private var presentingAlert = false
    private var pendingCheckResult: (() -> Void)?
    private var automaticTask: Task<Void, Never>?
    private var updater: SPUUpdater?

    private(set) var automaticChecks = UserDefaults.standard.bool(forKey: automaticChecksKey) {
        didSet {
            UserDefaults.standard.set(automaticChecks, forKey: Self.automaticChecksKey)
            scheduleAutomaticChecks()
        }
    }

    init(canRelaunch: @escaping () -> Bool, terminateForUpdate: @escaping () -> Bool) {
        self.canRelaunch = canRelaunch
        self.terminateForUpdate = terminateForUpdate
    }

    func start() {
        scheduleAutomaticChecks()
    }

    func stop() {
        automaticTask?.cancel()
    }

    func setAutomaticChecks(_ enabled: Bool) {
        automaticChecks = enabled
    }

    var updateWaitingForRelaunch: Bool {
        switch relaunch {
        case .deferred, .ready: true
        case .idle, .requested: false
        }
    }

    func checkManually() {
        Task { await check(manual: true) }
    }

    private func scheduleAutomaticChecks() {
        automaticTask?.cancel()
        automaticTask = nil
        guard automaticChecks, installedVersion != nil else { return }
        automaticTask = Task { [weak self] in
            while !Task.isCancelled {
                let lastCheck = UserDefaults.standard.object(forKey: Self.lastCheckKey) as? Date
                let elapsed = Date().timeIntervalSince(lastCheck ?? .distantPast)
                let delay = (0..<Self.checkInterval).contains(elapsed) ? Self.checkInterval - elapsed : 0
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard let self else { return }
                await self.check(manual: false)
                // If a manual check was in progress, its timestamp determines the next check.
            }
        }
    }

    private func check(manual: Bool) async {
        guard !Task.isCancelled else { return }
        guard !checking else {
            if manual { showAlert("Checking for updates…", "An update check is already in progress.") }
            return
        }
        guard let installedVersion else {
            if manual { showAlert("Couldn’t check for updates", "The installed version could not be read.") }
            return
        }

        checking = true
        UserDefaults.standard.set(Date(), forKey: Self.lastCheckKey)
        do {
            let latest = try await UpdateSource.latest(homebrew: homebrew)
            try Task.checkCancellation()
            checking = false
            release = latest.isNewer(than: installedVersion) ? latest : nil
            if manual {
                let result = release
                reportCheckResult { [weak self] in
                    if let result { self?.showRelease(result) }
                    else { self?.showAlert("amirror is up to date", "You’re running amirror \(installedVersion).") }
                }
            }
        } catch {
            checking = false
            if manual && !Task.isCancelled {
                reportCheckResult { [weak self] in
                    self?.showAlert("Couldn’t check for updates", error.localizedDescription)
                }
            }
        }
    }

    private func reportCheckResult(_ present: @escaping () -> Void) {
        if presentingAlert { pendingCheckResult = present }
        else { present() }
    }

    func showAvailableRelease() {
        Task {
            if let release { showRelease(release) }
        }
    }

    private func showRelease(_ release: UpdateRelease) {
        let message = "amirror \(release.version) is available"
        if homebrew {
            let action = showAlert(message, "To update, run this command in Terminal:\n\n\(Self.brewCommand)",
                                   buttons: ["Copy Upgrade Command", "Release Notes", "Later"])
            if action == .alertFirstButtonReturn {
                NSPasteboard.general.clearContents()
                if !NSPasteboard.general.setString(Self.brewCommand, forType: .string) {
                    showAlert("Couldn’t copy the upgrade command", Self.brewCommand)
                }
            } else if action == .alertSecondButtonReturn {
                NSWorkspace.shared.open(release.notesURL)
            }
        } else {
            let action = showAlert(message, "Installed version \(installedVersion ?? "Unknown").",
                                   buttons: [updateWaitingForRelaunch ? "Resume Update" : "Open Updater…", "Release Notes", "Later"])
            if action == .alertFirstButtonReturn {
                openSparkle()
            } else if action == .alertSecondButtonReturn {
                NSWorkspace.shared.open(release.notesURL)
            }
        }
    }

    func resumeUpdate() {
        Task { openSparkle() }
    }

    private func openSparkle() {
        guard !homebrew else { return }
        switch relaunch {
        case .deferred(let resume):
            guard canRelaunch() else { showActivityAlert(); return }
            relaunch = .idle
            resume()
            return
        case .ready:
            finishRelaunch()
            return
        case .idle, .requested:
            break
        }

        do {
            let updater = try getUpdater()
            guard updater.canCheckForUpdates else {
                showAlert("Update in progress", "Wait for the updater to finish, then check again.")
                return
            }
            sparkleSession = true
            updater.checkForUpdates()
        } catch {
            showAlert("Couldn’t open the updater", error.localizedDescription)
        }
    }

    private func getUpdater() throws -> SPUUpdater {
        if let updater { return updater }
        let driver = AmirrorSparkleDriver(hostBundle: .main, delegate: nil)
        driver.notePendingInstallation = { [weak self] in self?.updateMayInstallOnQuit = true }
        driver.readyToTerminate = { [weak self] in self?.sparkleReadyToTerminate() }
        let updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: self)
        updater.automaticallyChecksForUpdates = false
        updater.automaticallyDownloadsUpdates = false
        try updater.start()
        self.updater = updater
        return updater
    }

    func updaterShouldPromptForPermissionToCheck(forUpdates updater: SPUUpdater) -> Bool {
        false
    }

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        guard updateCheck == .updates, sparkleSession else {
            throw NSError(domain: "amirror.Updates", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Open the updater from the amirror menu to install an update."])
        }
    }

    func updaterShouldRelaunchApplication(_ updater: SPUUpdater) -> Bool {
        sparkleSession
    }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        guard !canRelaunch() else { return false }
        relaunch = .deferred(installHandler)
        Task { showActivityAlert() }
        return true
    }

    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        if sparkleSession { relaunch = .requested }
    }

    private func sparkleReadyToTerminate() {
        // The standard driver reaches this callback once the installer acknowledges stage 2.
        // Keep the helper's own quit event subject to the same policy as every external quit.
        guard sparkleSession, case .requested = relaunch else { return }
        relaunch = .ready
        finishRelaunch()
    }

    private func finishRelaunch() {
        guard sparkleSession, case .ready = relaunch else { return }
        guard canRelaunch(), terminateForUpdate() else {
            Task { showActivityAlert() }
            return
        }
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        sparkleSession = false
        updateMayInstallOnQuit = false
        relaunch = .idle
    }

    func confirmQuitDuringUpdate() -> Bool {
        var mayInstall: Bool
        repeat {
            mayInstall = updateMayInstallOnQuit
            let updateMessage = mayInstall
                ? "An update you already accepted may install when amirror quits, and amirror may reopen."
                : "Quitting closes the updater."
            let activityMessage = "Quitting ends mirroring, finalizes active recordings, and interrupts queued or active file transfers."
            guard showAlert("Quit amirror?", "\(updateMessage)\n\n\(activityMessage)",
                            buttons: ["Cancel", "Quit amirror"]) == .alertSecondButtonReturn else { return false }
            // Sparkle callbacks can arrive while the alert is open. Confirm any newly added consequence.
        } while !mayInstall && updateMayInstallOnQuit
        return true
    }

    private func showActivityAlert() {
        showAlert("Update waiting to relaunch",
                  "Finish recording and queued or active file transfers, then choose Resume Update in the amirror menu.")
    }

    @discardableResult
    private func showAlert(_ title: String, _ message: String,
                           buttons: [String] = ["OK"]) -> NSApplication.ModalResponse? {
        guard !presentingAlert else { return nil }
        presentingAlert = true
        defer {
            presentingAlert = false
            if let pendingCheckResult {
                self.pendingCheckResult = nil
                Task { pendingCheckResult() }
            }
        }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        for button in buttons { alert.addButton(withTitle: button) }
        NSApp.activate()
        return alert.runModal()
    }
}

@MainActor
private final class AmirrorSparkleDriver: SPUStandardUserDriver {
    var notePendingInstallation: (() -> Void)?
    var readyToTerminate: (() -> Void)?

    override func showUpdateFound(with appcastItem: SUAppcastItem, state: SPUUserUpdateState,
                                  reply: @escaping (SPUUserUpdateChoice) -> Void) {
        if state.stage == .installing {
            // Sparkle can finish an already staged installation after the host exits.
            notePendingInstallation?()
            // A recovered installer needs fresh consent. Its usual alert offers Install on Quit.
            dismissUpdateInstallation()
            Task {
                let alert = NSAlert()
                alert.messageText = "amirror \(appcastItem.displayVersionString) is ready to install"
                alert.informativeText = "amirror will relaunch to finish the update."
                alert.addButton(withTitle: "Install and Relaunch")
                alert.addButton(withTitle: "Cancel Update").keyEquivalent = "\u{1b}"
                NSApp.activate()
                reply(alert.runModal() == .alertFirstButtonReturn ? .install : .skip)
            }
        } else {
            super.showUpdateFound(with: appcastItem, state: state) { [weak self] choice in
                if choice == .install && !appcastItem.isInformationOnlyUpdate { self?.notePendingInstallation?() }
                reply(choice)
            }
        }
    }

    override func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool,
                                       retryTerminatingApplication: @escaping () -> Void) {
        super.showInstallingUpdate(withApplicationTerminated: applicationTerminated,
                                   retryTerminatingApplication: retryTerminatingApplication)
        if !applicationTerminated { readyToTerminate?() }
    }
}

@MainActor
struct UpdateMenu: View {
    let updates: AppUpdates

    var body: some View {
        Button("Check for Updates…", action: updates.checkManually)
        if updates.checking {
            Text("Checking for updates…")
        }
        if let release = updates.release {
            Button("Version \(release.version) Available…", action: updates.showAvailableRelease)
        }
        if updates.updateWaitingForRelaunch {
            Button("Resume Update…", action: updates.resumeUpdate)
        }
        Toggle("Check for Updates Daily", isOn: Binding(
            get: { updates.automaticChecks },
            set: updates.setAutomaticChecks
        ))
    }
}
