import SwiftUI

struct HelpButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("amirror Help") { openWindow(id: "help") }
    }
}

struct MirrorHelp: View {
    @State private var query = ""

    private struct Entry: Identifiable {
        let text: String
        let shortcut: String?
        var id: String { text }

        init(_ text: String, shortcut: String? = nil) {
            self.text = text
            self.shortcut = shortcut
        }

        func matches(_ query: String) -> Bool {
            text.localizedStandardContains(query) || shortcut?.localizedStandardContains(query) == true
        }
    }

    private struct Topic: Identifiable {
        let title: String
        let entries: [Entry]
        var id: String { title }
    }

    private static let topics = [
        Topic(title: "Connect a device", entries: [
            .init("On Android, enable Developer options and USB debugging. Connect a data-capable USB cable, unlock the phone, and accept the authorization prompt."),
            .init("For Wi-Fi, choose Connect Device. On Android 11 or later, open Wireless debugging → Pair device with QR code and scan the Mac’s code. You can also pair with a six-digit code or retry a saved address.")
        ]),
        Topic(title: "Mirror with Android Helper", entries: [
            .init("Choose Connect with Android Helper, scan the Mac’s pairing code with amirror Helper, and approve screen sharing on Android."),
            .init("Enable amirror remote controls in Android Accessibility settings and allow controls for the session to use clicks, drags, Back, Home, and Recent Apps. If rotation or folding pauses controls, pair again."),
            .init("Use the mirror toolbar to show the phone frame or keep the window on top. Open Mac Controls with ⇧⌘K, or close the mirror window to stop sharing.")
        ]),
        Topic(title: "Use a mirror", entries: [
            .init("Return to the device list", shortcut: "⌘1 in amirror"),
            .init("Mac Controls and keyboard focus", shortcut: "⇧⌘K in a mirror"),
            .init("Fullscreen", shortcut: "Left ⌘F in a mirror"),
            .init("Android Home", shortcut: "Left ⌘H in a mirror"),
            .init("Android Back", shortcut: "Right-click"),
            .init("Paste text", shortcut: "Left ⌘V in a mirror"),
            .init("Copying text on a mirrored phone updates the Mac clipboard. To paste Mac text on that phone, click its input field and press Left ⌘V. With multiple mirrors open, each phone can update the Mac clipboard."),
            .init("To send text without opening a mirror, choose Send Text… in the device menu. Assign Control–Option–Command–V to one device to copy Mac text there from any app. Each phone’s Mirror Settings controls clipboard sync."),
            .init("Mac Input is the default. Click an Android text field and type with your usual Mac input source. Committed text replaces the phone clipboard and is pasted into the mirrored display."),
            .init("Choose Android Keys for games, password fields or fields that reject paste. Use the mirror toolbar’s Keyboard menu or the title-bar picker in a separate app window. If inline composition is unavailable, focus the Android field and choose Open Typing Panel… from the Keyboard menu."),
            .init("Use Keep on Top to float this mirror. Phone Screen Off keeps mirroring while the physical display sleeps."),
            .init("In Mirror Settings, enable Keep phone screen awake while mirroring to prevent idle sleep, even on battery. It applies the next time the device mirror opens. You can still turn the screen off manually, and Android policy can limit the timeout."),
            .init("Back, Home, Recent Apps and All Apps act on the phone shown in the window. All Apps opens the launcher’s app drawer when supported. Use the buttons along the right edge for volume and power."),
            .init("Mirrors open without a frame by default. Click the phone icon to show or hide the frame for this window. To remember a style, choose it in the device’s Mirror Settings."),
            .init("Use the menu bar to switch phones. Each device has its own mirror window."),
            .init("Choose Keyboard → Focus Android Display to return keyboard input to the phone. Mac Controls includes volume and power when the phone frame is hidden.")
        ]),
        Topic(title: "Foldable phones", entries: [
            .init("Choose Follow active screen to mirror the outer screen of a closed Razr. On other devices the mirror follows the uniquely awake built-in display when available. Choose a specific display in Mirror Settings to pin it."),
            .init("An ongoing recording stays on its original display. Stop recording to resume automatic screen selection.")
        ]),
        Topic(title: "Files and apps", entries: [
            .init("Choose Transfer Files to browse shared storage, select photos or folders, and transfer them. Open Apps on the device to search or favorite an Android app, then launch it on the phone or in a separate window.")
        ]),
        Topic(title: "Optional phone helpers", entries: [
            .init("Copy Mac Image… can install an image clipboard helper on a chosen phone. Send the image, then paste into an Android app that accepts images."),
            .init("Android Notifications… can install a notification helper. Grant notification access on Android and choose the apps whose alerts this Mac may receive while the phone is connected.")
        ]),
        Topic(title: "If the screen is black", entries: [
            .init("Unlock the phone and try its Home screen. Banking, streaming and other protected apps may prevent capture. For a slow connection, lower the resolution or frame rate in the device’s mirror settings.")
        ])
    ]

    var body: some View {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let topics = Self.topics.compactMap { topic -> Topic? in
            if search.isEmpty || topic.title.localizedStandardContains(search) { return topic }
            let entries = topic.entries.filter { $0.matches(search) }
            return entries.isEmpty ? nil : Topic(title: topic.title, entries: entries)
        }
        Group {
            if topics.isEmpty {
                ContentUnavailableView.search(text: search)
            } else {
                Form {
                    ForEach(topics) { topic in
                        Section(topic.title) {
                            ForEach(topic.entries) { entry in
                                if let shortcut = entry.shortcut {
                                    LabeledContent(entry.text, value: shortcut)
                                } else {
                                    Text(entry.text)
                                }
                            }
                        }
                    }
                }
                .formStyle(.grouped)
            }
        }
        .searchable(text: $query, prompt: "Search amirror Help")
    }
}
