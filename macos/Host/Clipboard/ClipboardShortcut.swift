import AppKit
import Carbon
import Observation

/// The shortcut reads the pasteboard only when its registered key is pressed.
@MainActor @Observable
final class ClipboardShortcut {
    static let shared = ClipboardShortcut()
    private let preference = "mirror.clipboardShortcutDevice"
    private(set) var deviceID: String?
    @ObservationIgnored private var key: EventHotKeyRef?
    @ObservationIgnored private var handler: EventHandlerRef?
    @ObservationIgnored private var sending = false
    @ObservationIgnored var devices: () -> [MirrorDevice] = { [] }
    @ObservationIgnored var report: (String) -> Void = { _ in }

    func restore() {
        guard let id = UserDefaults.standard.string(forKey: preference) else { return }
        choose(id)
    }

    func choose(_ id: String?) {
        if let id {
            if key == nil {
                guard register() else {
                    report("The clipboard shortcut is in use or unavailable. Release Control–Option–Command–V in the other app and try again.")
                    return
                }
            }
            deviceID = id
            UserDefaults.standard.set(id, forKey: preference)
        } else {
            if let key { UnregisterEventHotKey(key) }
            key = nil
            deviceID = nil
            UserDefaults.standard.removeObject(forKey: preference)
        }
    }

    private func register() -> Bool {
        if handler == nil {
            var kind = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            let installed = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
                guard let event else { return OSStatus(eventNotHandledErr) }
                var identifier = EventHotKeyID()
                let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                               nil, MemoryLayout<EventHotKeyID>.size, nil, &identifier)
                guard status == noErr, identifier.signature == 0x4144424D, identifier.id == 1 else {
                    return OSStatus(eventNotHandledErr)
                }
                Task { @MainActor in ClipboardShortcut.shared.send() }
                return noErr
            }, 1, &kind, nil, &handler)
            guard installed == noErr else { return false }
        }
        let id = EventHotKeyID(signature: 0x4144424D, id: 1)
        return RegisterEventHotKey(UInt32(kVK_ANSI_V), UInt32(controlKey | optionKey | cmdKey),
                                   id, GetApplicationEventTarget(), 0, &key) == noErr
    }

    private func send() {
        guard !sending, let deviceID else { return }
        guard let device = devices().first(where: { $0.id == deviceID && $0.online }) else {
            report("The phone selected for the clipboard shortcut is offline. Reconnect it or choose another phone in its actions menu.")
            return
        }
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else {
            report("Copy some text on the Mac before using the clipboard shortcut.")
            return
        }
        sending = true
        Task {
            defer { sending = false }
            do { try await PhoneClipboard.send(text, to: device, paste: false) }
            catch { report(error.localizedDescription) }
        }
    }
}
