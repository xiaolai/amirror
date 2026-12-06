import AppKit
import CoreServices
import Foundation

@main
struct Phase0PolicySmoke {
    static func main() {
        // 1. Persisted preference defaults to false and toggles cleanly.
        let suiteName = "amirror.phase0.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        precondition(!AppTerminationPreferences.keepRunningInMenuBarWhenWindowsClose(defaults: defaults))
        AppTerminationPreferences.setKeepRunningInMenuBarWhenWindowsClose(true, defaults: defaults)
        precondition(AppTerminationPreferences.keepRunningInMenuBarWhenWindowsClose(defaults: defaults))
        AppTerminationPreferences.setKeepRunningInMenuBarWhenWindowsClose(false, defaults: defaults)
        precondition(!AppTerminationPreferences.keepRunningInMenuBarWhenWindowsClose(defaults: defaults))

        // 2. Last-window-closed policy honors preference without killing active work.
        precondition(AppTerminationPolicy.shouldTerminateAfterLastWindowClosed(
            keepRunningInMenuBar: false, hasActiveSessionOrWork: false))
        precondition(!AppTerminationPolicy.shouldTerminateAfterLastWindowClosed(
            keepRunningInMenuBar: true, hasActiveSessionOrWork: false))
        precondition(!AppTerminationPolicy.shouldTerminateAfterLastWindowClosed(
            keepRunningInMenuBar: false, hasActiveSessionOrWork: true))

        // 3. Standard Cmd+Q / Dock Quit / Menu Bar Quit NEVER cancels when idle.
        precondition(AppTerminationPolicy.evaluate(.init()) == .terminateNow)

        // 4. Busy recording/transfer/update uses .terminateLater confirmation.
        precondition(AppTerminationPolicy.evaluate(.init(hasRecordingActivity: true)) == .confirmLater(.recording))
        precondition(AppTerminationPolicy.evaluate(.init(hasFileTransferActivity: true)) == .confirmLater(.fileTransfer))
        precondition(AppTerminationPolicy.evaluate(.init(hasRecordingActivity: true, hasFileTransferActivity: true))
            == .confirmLater(.recordingAndTransfer))
        precondition(AppTerminationPolicy.evaluate(.init(homebrewBusy: true)) == .confirmLater(.homebrewUpdate))
        precondition(AppTerminationPolicy.evaluate(.init(sparkleSession: true)) == .confirmLater(.sparkleUpdate))
        precondition(AppTerminationPolicy.evaluate(.init(confirmingQuit: true)) == .alreadyConfirming)
        precondition(AppTerminationPolicy.evaluate(.init(requestedUpdateQuit: true)) == .terminateNowForUpdate)
        precondition(AppTerminationPolicy.evaluate(.init(stoppingForQuit: true)) == .terminateNow)

        // 5. System logout/restart/shutdown NEVER blocks, even with active recording/transfers/updates.
        let busyPowerOff = AppTerminationPolicy.Context(
            isSystemPoweringOff: true,
            homebrewBusy: true,
            sparkleSession: true,
            hasRecordingActivity: true,
            hasFileTransferActivity: true
        )
        precondition(AppTerminationPolicy.evaluate(busyPowerOff) == .terminateNowForPowerOff)

        let busyLogoutEvent = AppTerminationPolicy.Context(
            isSystemLogoutEvent: true,
            hasRecordingActivity: true,
            hasFileTransferActivity: true
        )
        precondition(AppTerminationPolicy.evaluate(busyLogoutEvent) == .terminateNowForPowerOff)

        // 6. AppleEvent quit-reason detection distinguishes OS logout/restart/shutdown from normal quit.
        let target = NSAppleEventDescriptor.null()
        for reason in [OSType(kAELogOut), OSType(kAEReallyLogOut), OSType(kAERestart), OSType(kAEShutDown)] {
            let event = NSAppleEventDescriptor(
                eventClass: AEEventClass(kCoreEventClass),
                eventID: AEEventID(kAEQuitApplication),
                targetDescriptor: target,
                returnID: AEReturnID(kAutoGenerateReturnID),
                transactionID: AETransactionID(kAnyTransactionID)
            )
            event.setParam(NSAppleEventDescriptor(typeCode: reason), forKeyword: AEKeyword(kAEQuitReason))
            precondition(AppTerminationPolicy.isSystemLogoutOrShutdownEvent(event))
        }
        let normalQuit = NSAppleEventDescriptor(
            eventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEQuitApplication),
            targetDescriptor: target,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        precondition(!AppTerminationPolicy.isSystemLogoutOrShutdownEvent(normalQuit))
        precondition(!AppTerminationPolicy.isSystemLogoutOrShutdownEvent(nil))

        // 7. Transition HUD model presets expose crisp labels and Retry/Cancel actions.
        var retried = false
        var canceled = false
        let reconnect = MirrorTransition.reconnecting(
            onRetry: { retried = true },
            onCancel: { canceled = true }
        )
        precondition(reconnect.title == "Reconnecting")
        precondition(reconnect.message == "Reconnecting…")
        precondition(reconnect.showProgress)
        precondition(reconnect.retryTitle == "Retry")
        precondition(reconnect.cancelTitle == "Cancel")
        reconnect.onRetry?()
        reconnect.onCancel?()
        precondition(retried && canceled)

        let locked = MirrorTransition.phoneLocked()
        precondition(locked.message == "Phone locked — unlock to resume")
        let switching = MirrorTransition.switchingConnection()
        precondition(switching.message == "Switching connection…")
        let helper = MirrorTransition.waitingForHelper()
        precondition(helper.title == "Waiting for Android Helper")

        print("Phase 0 termination policy, AppleEvent logout detection, and transition HUD model passed.")
    }
}
