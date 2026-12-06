import AppKit
import CoreServices

enum AppTerminationPreferences {
    static let keepRunningInMenuBarKey = "keepRunningInMenuBarWhenWindowsClose"

    static func keepRunningInMenuBarWhenWindowsClose(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: keepRunningInMenuBarKey)
    }

    static func setKeepRunningInMenuBarWhenWindowsClose(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: keepRunningInMenuBarKey)
    }
}

enum AppTerminationPolicy {
    enum ConfirmReason: Equatable {
        case recordingAndTransfer
        case recording
        case fileTransfer
        case homebrewUpdate
        case sparkleUpdate

        var title: String {
            switch self {
            case .recordingAndTransfer: "Quit amirror?"
            case .recording: "Quit amirror while recording?"
            case .fileTransfer: "Quit amirror?"
            case .homebrewUpdate: "Quit amirror during update?"
            case .sparkleUpdate: "Quit amirror?"
            }
        }

        var message: String {
            switch self {
            case .recordingAndTransfer:
                "Quitting stops and finalizes your active recording and interrupts queued or active file transfers."
            case .recording:
                "Quitting stops and finalizes your active screen recording."
            case .fileTransfer:
                "Quitting interrupts queued or active file transfers."
            case .homebrewUpdate:
                "An update is being installed. Quitting now interrupts the installation."
            case .sparkleUpdate:
                "Quitting closes the updater."
            }
        }
    }

    enum Decision: Equatable {
        case terminateNow
        case terminateNowForUpdate
        case terminateNowForPowerOff
        case confirmLater(ConfirmReason)
        case alreadyConfirming
    }

    struct Context: Equatable {
        var stoppingForQuit = false
        var confirmingQuit = false
        var isSystemPoweringOff = false
        var isSystemLogoutEvent = false
        var requestedUpdateQuit = false
        var homebrewBusy = false
        var sparkleSession = false
        var hasRecordingActivity = false
        var hasFileTransferActivity = false
    }

    static func evaluate(_ context: Context) -> Decision {
        if context.stoppingForQuit { return .terminateNow }
        if context.isSystemPoweringOff || context.isSystemLogoutEvent {
            return .terminateNowForPowerOff
        }
        if context.requestedUpdateQuit {
            return .terminateNowForUpdate
        }
        if context.confirmingQuit {
            return .alreadyConfirming
        }
        if context.hasRecordingActivity && context.hasFileTransferActivity {
            return .confirmLater(.recordingAndTransfer)
        }
        if context.hasRecordingActivity {
            return .confirmLater(.recording)
        }
        if context.hasFileTransferActivity {
            return .confirmLater(.fileTransfer)
        }
        if context.homebrewBusy {
            return .confirmLater(.homebrewUpdate)
        }
        if context.sparkleSession {
            return .confirmLater(.sparkleUpdate)
        }
        return .terminateNow
    }

    static func shouldTerminateAfterLastWindowClosed(keepRunningInMenuBar: Bool,
                                                     hasActiveSessionOrWork: Bool) -> Bool {
        !keepRunningInMenuBar && !hasActiveSessionOrWork
    }

    static func isSystemLogoutOrShutdownEvent(_ event: NSAppleEventDescriptor?) -> Bool {
        guard let event, event.eventID == AEEventID(kAEQuitApplication) else { return false }
        let reason = event.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason))?.typeCodeValue
            ?? event.paramDescriptor(forKeyword: AEKeyword(kAEQuitReason))?.typeCodeValue
        guard let reason else { return false }
        let systemReasons: Set<OSType> = [
            OSType(kAELogOut),
            OSType(kAEReallyLogOut),
            OSType(kAERestart),
            OSType(kAEShutDown),
        ]
        return systemReasons.contains(reason)
    }
}
