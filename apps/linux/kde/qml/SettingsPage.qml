import QtQuick
import QtQuick.Dialogs
import QtQuick.Layouts
import QtQuick.Controls as Controls
import org.kde.kirigami as Kirigami
import app.amirror.tokens

Kirigami.ScrollablePage {
    id: settingsPage
    objectName: "settingsPage"
    title: "Settings"

    Kirigami.Theme.inherit: false
    Kirigami.Theme.colorSet: Kirigami.Theme.Window
    Kirigami.Theme.backgroundColor: amirrorBackend.darkScheme ? SpinaTokens.darkBackground : SpinaTokens.lightSurface
    Kirigami.Theme.alternateBackgroundColor: amirrorBackend.darkScheme ? SpinaTokens.darkSurface : SpinaTokens.lightBackground
    Kirigami.Theme.textColor: amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground
    Kirigami.Theme.disabledTextColor: amirrorBackend.darkScheme ? SpinaTokens.darkForegroundSecondary : SpinaTokens.lightForegroundSecondary
    Kirigami.Theme.highlightColor: amirrorBackend.darkScheme ? SpinaTokens.darkAccent : SpinaTokens.lightAccent
    Kirigami.Theme.highlightedTextColor: amirrorBackend.darkScheme ? SpinaTokens.darkOnAccent : SpinaTokens.lightOnAccent

    background: Rectangle {
        color: amirrorBackend.darkScheme ? SpinaTokens.darkBackground : SpinaTokens.lightSurface
    }

    header: Rectangle {
        implicitHeight: Kirigami.Units.gridUnit * 2.5
        color: amirrorBackend.darkScheme ? SpinaTokens.darkSurface : SpinaTokens.lightSurface

        RowLayout {
            anchors.fill: parent
            anchors.leftMargin: Kirigami.Units.largeSpacing
            anchors.rightMargin: Kirigami.Units.largeSpacing
            spacing: Kirigami.Units.mediumSpacing

            Kirigami.Heading {
                level: 2
                text: "Settings"
                color: amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground
                Layout.fillWidth: true
            }

            Controls.ToolButton {
                icon.name: "smartphone"
                Accessible.name: "Back to Devices"
                onClicked: applicationWindow().pageStack.replace(Qt.resolvedUrl("DevicesPage.qml"))
                background: Rectangle { color: "transparent" }
                contentItem: RowLayout {
                    spacing: Kirigami.Units.smallSpacing
                    Kirigami.Icon {
                        source: "smartphone"
                        implicitWidth: Kirigami.Units.iconSizes.small
                        implicitHeight: Kirigami.Units.iconSizes.small
                        color: amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground
                    }
                    Controls.Label {
                        text: "Devices"
                        color: amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground
                    }
                }
            }
        }

        Rectangle {
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.bottom: parent.bottom
            height: 1
            color: amirrorBackend.darkScheme ? SpinaTokens.darkBorder : SpinaTokens.lightBorder
        }
    }

    Kirigami.FormLayout {
        width: settingsPage.availableWidth

        Kirigami.Separator {
            Kirigami.FormData.isSection: true
            Kirigami.FormData.label: "Mirroring"
        }

        Controls.ComboBox {
            readonly property var values: ["Low bandwidth", "Balanced", "High quality", "Native resolution"]
            Kirigami.FormData.label: "Video quality:"
            model: values
            currentIndex: Math.max(0, values.indexOf(amirrorBackend.videoQuality))
            onActivated: amirrorBackend.videoQuality = values[currentIndex]
        }

        Controls.ComboBox {
            readonly property var values: [30, 60, 120]
            Kirigami.FormData.label: "Frame rate limit:"
            model: ["30 fps", "60 fps", "120 fps"]
            currentIndex: Math.max(0, values.indexOf(amirrorBackend.targetFps))
            onActivated: amirrorBackend.targetFps = values[currentIndex]
        }

        Controls.Switch {
            Kirigami.FormData.label: "Forward device audio:"
            text: "Stereo 48 kHz device audio"
            checked: amirrorBackend.audioEnabled
            onToggled: amirrorBackend.audioEnabled = checked
        }

        Controls.Switch {
            Kirigami.FormData.label: "Auto-reconnect:"
            text: "Reconnect automatically after connection loss"
            checked: amirrorBackend.autoReconnect
            onToggled: amirrorBackend.autoReconnect = checked
        }

        Controls.Switch {
            Kirigami.FormData.label: "Keep phone screen awake:"
            text: "Prevents handset sleep during active USB sessions"
            checked: amirrorBackend.keepPhoneScreenAwake
            onToggled: amirrorBackend.keepPhoneScreenAwake = checked
        }

        Controls.Switch {
            Kirigami.FormData.label: "Direct HID key mode:"
            text: "Low-latency hardware keyboard input for games"
            checked: amirrorBackend.directHidMode
            onToggled: amirrorBackend.directHidMode = checked
        }

        Kirigami.Separator {
            Kirigami.FormData.isSection: true
            Kirigami.FormData.label: "Clipboard and Wayland Privacy"
        }

        Controls.ComboBox {
            readonly property var values: ["off", "textOnly", "textAndImages"]
            Kirigami.FormData.label: "Focused sync mode:"
            model: ["Off", "Text Only", "Text & Images"]
            currentIndex: Math.max(0, values.indexOf(amirrorBackend.clipboardSyncMode))
            onActivated: amirrorBackend.clipboardSyncMode = values[currentIndex]
        }

        RowLayout {
            Kirigami.FormData.label: "Image clipboard:"
            spacing: Kirigami.Units.mediumSpacing

            Controls.Button {
                text: "Send Image"
                icon.name: "image-x-generic"
                enabled: amirrorBackend.selectedOnline
                Accessible.name: "Send clipboard image to Android"
                onClicked: amirrorBackend.sendClipboardImage()
            }

            Controls.Label {
                Layout.fillWidth: true
                Layout.maximumWidth: Kirigami.Units.gridUnit * 20
                wrapMode: Text.WordWrap
                color: amirrorBackend.darkScheme ? SpinaTokens.darkForegroundSecondary : SpinaTokens.lightForegroundSecondary
                text: "Requires adb and the aMirror Android app."
            }
        }

        Controls.Label {
            Layout.fillWidth: true
            Layout.maximumWidth: Kirigami.Units.gridUnit * 28
            wrapMode: Text.WordWrap
            color: amirrorBackend.darkScheme ? SpinaTokens.darkForegroundSecondary : SpinaTokens.lightForegroundSecondary
            text: "Syncs while aMirror is focused; automatic background sync uses Android clipboard privacy filtering. Settings persist per device hardware serial."
        }

        Controls.Label {
            Layout.fillWidth: true
            Layout.maximumWidth: Kirigami.Units.gridUnit * 28
            wrapMode: Text.WordWrap
            color: amirrorBackend.darkScheme ? SpinaTokens.darkForegroundSecondary : SpinaTokens.lightForegroundSecondary
            text: amirrorBackend.clipboardPrivacyNote
        }

        Kirigami.InlineMessage {
            Layout.fillWidth: true
            visible: true
            type: Kirigami.MessageType.Warning
            text: amirrorBackend.waylandClipboardNotice
        }

        Kirigami.InlineMessage {
            Layout.fillWidth: true
            visible: true
            type: Kirigami.MessageType.Information
            text: amirrorBackend.waylandShortcutsNotice
        }

        Kirigami.Separator {
            Kirigami.FormData.isSection: true
            Kirigami.FormData.label: "General & Support"
        }

        Controls.Switch {
            Kirigami.FormData.label: "Keep running in background:"
            text: amirrorBackend.trayAvailable
                ? "Hide window to the system tray on close instead of quitting"
                : "System tray unavailable on this session; closing quits normally"
            enabled: true
            checked: amirrorBackend.keepRunningInTray
            Accessible.name: "Keep running in background"
            onToggled: amirrorBackend.keepRunningInTray = checked
        }

        Controls.Label {
            Kirigami.FormData.label: "Updates:"
            Layout.fillWidth: true
            wrapMode: Text.WordWrap
            color: amirrorBackend.darkScheme ? SpinaTokens.darkForegroundSecondary : SpinaTokens.lightForegroundSecondary
            text: amirrorBackend.updatesManagedNotice
        }

        Controls.Label {
            Kirigami.FormData.label: "Version:"
            color: amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground
            text: amirrorBackend.appVersion
        }

        RowLayout {
            Kirigami.FormData.label: "Support:"
            spacing: Kirigami.Units.mediumSpacing

            Controls.Button {
                text: "Help…"
                onClicked: helpDialog.open()
            }

            Controls.Button {
                text: "Export Diagnostics…"
                onClicked: diagDialog.open()
            }

            Controls.Button {
                text: "Reset Settings…"
                onClicked: resetDialog.open()
            }
        }
    }

    Controls.Dialog {
        id: helpDialog
        title: "Help & Troubleshooting"
        modal: true
        anchors.centerIn: Controls.Overlay.overlay
        standardButtons: Controls.Dialog.Close

        Controls.Label {
            text: "• USB not detected: Use a data-capable USB cable and enable USB debugging.\n• Unauthorized: Unlock the phone, tap Allow USB debugging, then refresh.\n• Wi-Fi / Tailscale: Keep both devices on the same private network or Tailscale.\n• Android 13+: For Helper controls, open App Info → ⋮ → Allow restricted settings."
            wrapMode: Text.WordWrap
        }
    }

    FileDialog {
        id: diagDialog
        title: "Export Redacted Diagnostics"
        fileMode: FileDialog.SaveFile
        defaultSuffix: "txt"
        onAccepted: amirrorBackend.exportDiagnosticsToFile(selectedFile)
    }

    Controls.Dialog {
        id: resetDialog
        title: "Reset all settings?"
        modal: true
        anchors.centerIn: Controls.Overlay.overlay
        standardButtons: Controls.Dialog.Cancel | Controls.Dialog.Ok
        onAccepted: amirrorBackend.resetAllSettings()

        Controls.Label {
            text: "Resets video, audio, keyboard, and clipboard preferences plus per-device overrides to defaults."
            wrapMode: Text.WordWrap
        }
    }
}
