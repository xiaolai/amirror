import SwiftUI

struct HelpButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("amirror Help") { openWindow(id: "help") }
    }
}

struct MirrorHelp: View {
    var body: some View {
        Form {
            Section("Connect a device") {
                Text("On Android, enable Developer options and USB debugging. Connect a data-capable USB cable, unlock the phone, and accept the authorization prompt.")
                Text("For Wi-Fi, choose Connect Device. On Android 11 or later, open Wireless debugging → Pair device with QR code and scan the Mac’s code. You can also pair with a six-digit code or retry a saved address.")
            }
            Section("Use a mirror") {
                LabeledContent("Return to the device list", value: "⌘1 in amirror")
                LabeledContent("Fullscreen", value: "Left ⌘F in a mirror")
                LabeledContent("Android Home", value: "Left ⌘H in a mirror")
                LabeledContent("Android Back", value: "Right-click")
                LabeledContent("Paste text", value: "Left ⌘V in a mirror")
                Text("Copying text on a mirrored phone updates the Mac clipboard. To paste Mac text on that phone, click its input field and press Left ⌘V. With multiple mirrors open, each phone can update the Mac clipboard.")
                Text("To send text without opening a mirror, choose Send Text… in the device menu. Assign Control–Option–Command–V to one device to copy Mac text there from any app. Each phone’s Mirror Settings controls clipboard sync.")
                Text("Mac Input is the default. Click an Android text field and type with your usual Mac input source. Committed text replaces the phone clipboard and is pasted into the mirrored display.")
                Text("Choose Android Keys for games, password fields or fields that reject paste. Use the mirror toolbar’s Keyboard menu or the title-bar picker in a separate app window. If inline composition is unavailable, focus the Android field and choose Open Typing Panel… from the Keyboard menu.")
                Text("Use Keep on Top to float this mirror. Phone Screen Off keeps mirroring while the physical display sleeps.")
                Text("In Mirror Settings, enable Keep phone screen awake while mirroring to prevent idle sleep, even on battery. It applies the next time the device mirror opens. You can still turn the screen off manually, and Android policy can limit the timeout.")
                Text("Back, Home, Recent Apps and All Apps act on the phone shown in the window. All Apps opens the launcher’s app drawer when supported. Use the buttons along the right edge for volume and power.")
                Text("Mirrors open without a frame by default. Click the phone icon to show or hide the frame for this window. To remember a style, choose it in the device’s Mirror Settings.")
                Text("Use the menu bar to switch phones. Each device has its own mirror window.")
            }
            Section("Foldable phones") {
                Text("Choose Follow active screen to mirror the outer screen of a closed Razr. On other devices the mirror follows the uniquely awake built-in display when available. Choose a specific display in Mirror Settings to pin it.")
                Text("An ongoing recording stays on its original display. Stop recording to resume automatic screen selection.")
            }
            Section("Files and apps") {
                Text("Choose Transfer Files to browse shared storage, select photos or folders, and transfer them. Open Apps on the device to search or favorite an Android app, then launch it on the phone or in a separate window.")
            }
            Section("Optional phone helpers") {
                Text("Copy Mac Image… can install an image clipboard helper on a chosen phone. Send the image, then paste into an Android app that accepts images.")
                Text("Android Notifications… can install a notification helper. Grant notification access on Android and choose the apps whose alerts this Mac may receive while the phone is connected.")
            }
            Section("If the screen is black") {
                Text("Unlock the phone and try its Home screen. Banking, streaming and other protected apps may prevent capture. For a slow connection, lower the resolution or frame rate in the device’s mirror settings.")
            }
        }
        .formStyle(.grouped)
    }
}
