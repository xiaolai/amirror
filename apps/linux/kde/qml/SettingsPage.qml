import QtQuick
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
            text: "Stereo 48 kHz PCM via PipeWire RT callback"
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
            text: "Uses UHID 6KRO keyboard with SDK fallback"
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
                text: "Uses UploadProvider when adb and ImageClipboardHelper.apk are installed."
            }
        }

        Controls.Label {
            Layout.fillWidth: true
            Layout.maximumWidth: Kirigami.Units.gridUnit * 28
            wrapMode: Text.WordWrap
            color: amirrorBackend.darkScheme ? SpinaTokens.darkForegroundSecondary : SpinaTokens.lightForegroundSecondary
            text: "Syncs while aMirror is focused; automatic background sync requires ClipboardAgent on Android. Settings persist per device hardware serial."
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
            Kirigami.FormData.label: "Notifications and Updates"
        }

        Controls.Switch {
            Kirigami.FormData.label: "Show alerts while closed:"
            text: "PHASE-2: BridgeProvider v2 bridge not yet wired on Linux"
            enabled: false
            checked: false
        }

        Controls.Switch {
            Kirigami.FormData.label: "Allow inline replies:"
            text: "PHASE-2: Requires notification bridge"
            enabled: false
            checked: false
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
            Kirigami.FormData.label: "Spina contract keys:"
            color: amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground
            text: amirrorBackend.i18nKeyCount + " i18n keys • Core ABI v" + amirrorBackend.kernelAbiVersion
        }
    }
}
