import QtQuick
import QtQuick.Dialogs
import QtQuick.Layouts
import QtQuick.Controls as Controls
import org.kde.kirigami as Kirigami
import app.amirror.tokens

Kirigami.ScrollablePage {
    id: settingsPage
    objectName: "settingsPage"
    title: amirrorBackend.trKey("nav_settings")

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
                text: amirrorBackend.trKey("nav_settings")
                color: amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground
                Layout.fillWidth: true
            }

            Controls.ToolButton {
                icon.name: "smartphone"
                Accessible.name: amirrorBackend.trKey("menu_back_to_devices")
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
                        text: amirrorBackend.trKey("nav_devices")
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
            Kirigami.FormData.label: amirrorBackend.trKey("settings_section_mirroring")
        }

        Controls.ComboBox {
            readonly property var values: ["Low bandwidth", "Balanced", "High quality", "Native resolution"]
            Kirigami.FormData.label: amirrorBackend.trKey("settings_video_quality")
            model: [
                amirrorBackend.trKey("settings_quality_low_bw"),
                amirrorBackend.trKey("settings_quality_balanced"),
                amirrorBackend.trKey("settings_quality_high_q"),
                amirrorBackend.trKey("settings_quality_native")
            ]
            currentIndex: Math.max(0, values.indexOf(amirrorBackend.videoQuality))
            onActivated: amirrorBackend.videoQuality = values[currentIndex]
        }

        Controls.ComboBox {
            readonly property var values: [30, 60, 120]
            Kirigami.FormData.label: amirrorBackend.trKey("settings_fps")
            model: ["30 fps", "60 fps", "120 fps"]
            currentIndex: Math.max(0, values.indexOf(amirrorBackend.targetFps))
            onActivated: amirrorBackend.targetFps = values[currentIndex]
        }

        Controls.Switch {
            Kirigami.FormData.label: amirrorBackend.trKey("settings_audio")
            text: amirrorBackend.trKey("settings_audio_subtitle")
            checked: amirrorBackend.audioEnabled
            onToggled: amirrorBackend.audioEnabled = checked
        }

        Controls.Switch {
            Kirigami.FormData.label: amirrorBackend.trKey("settings_auto_reconnect_short")
            text: amirrorBackend.trKey("settings_auto_reconnect")
            checked: amirrorBackend.autoReconnect
            onToggled: amirrorBackend.autoReconnect = checked
        }

        Controls.Switch {
            Kirigami.FormData.label: amirrorBackend.trKey("settings_keep_awake")
            text: amirrorBackend.trKey("settings_keep_awake_desc")
            checked: amirrorBackend.keepPhoneScreenAwake
            onToggled: amirrorBackend.keepPhoneScreenAwake = checked
        }

        Controls.Switch {
            Kirigami.FormData.label: amirrorBackend.trKey("settings_direct_hid_label")
            text: amirrorBackend.trKey("settings_direct_hid_desc")
            checked: amirrorBackend.directHidMode
            onToggled: amirrorBackend.directHidMode = checked
        }

        Kirigami.Separator {
            Kirigami.FormData.isSection: true
            Kirigami.FormData.label: amirrorBackend.trKey("settings_section_clipboard_privacy")
        }

        Controls.ComboBox {
            readonly property var values: ["off", "textOnly", "textAndImages"]
            Kirigami.FormData.label: amirrorBackend.trKey("settings_clipboard_focused_mode")
            model: [
                amirrorBackend.trKey("settings_clipboard_off"),
                amirrorBackend.trKey("settings_clipboard_text_only"),
                amirrorBackend.trKey("settings_clipboard_text_images")
            ]
            currentIndex: Math.max(0, values.indexOf(amirrorBackend.clipboardSyncMode))
            onActivated: amirrorBackend.clipboardSyncMode = values[currentIndex]
        }

        RowLayout {
            Kirigami.FormData.label: amirrorBackend.trKey("settings_clipboard_image_title")
            spacing: Kirigami.Units.mediumSpacing

            Controls.Button {
                text: amirrorBackend.trKey("mirror_send_image")
                icon.name: "image-x-generic"
                enabled: amirrorBackend.selectedOnline
                Accessible.name: amirrorBackend.trKey("mirror_send_image_clipboard")
                onClicked: amirrorBackend.sendClipboardImage()
            }

            Controls.Label {
                Layout.fillWidth: true
                Layout.maximumWidth: Kirigami.Units.gridUnit * 20
                wrapMode: Text.WordWrap
                color: amirrorBackend.darkScheme ? SpinaTokens.darkForegroundSecondary : SpinaTokens.lightForegroundSecondary
                text: amirrorBackend.trKey("settings_clipboard_image_hint")
            }
        }

        Controls.Label {
            Layout.fillWidth: true
            Layout.maximumWidth: Kirigami.Units.gridUnit * 28
            wrapMode: Text.WordWrap
            color: amirrorBackend.darkScheme ? SpinaTokens.darkForegroundSecondary : SpinaTokens.lightForegroundSecondary
            text: amirrorBackend.trKey("settings_clipboard_kde_desc")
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
            Kirigami.FormData.label: amirrorBackend.trKey("settings_section_general_support")
        }

        Controls.Switch {
            Kirigami.FormData.label: amirrorBackend.trKey("settings_keep_in_tray")
            text: amirrorBackend.trayAvailable
                ? amirrorBackend.trKey("settings_keep_in_tray_desc")
                : amirrorBackend.trKey("settings_tray_unavailable")
            enabled: true
            checked: amirrorBackend.keepRunningInTray
            Accessible.name: amirrorBackend.trKey("settings_keep_in_tray")
            onToggled: amirrorBackend.keepRunningInTray = checked
        }

        Controls.Label {
            Kirigami.FormData.label: amirrorBackend.trKey("inspector_updates")
            Layout.fillWidth: true
            wrapMode: Text.WordWrap
            color: amirrorBackend.darkScheme ? SpinaTokens.darkForegroundSecondary : SpinaTokens.lightForegroundSecondary
            text: amirrorBackend.updatesManagedNotice
        }

        Controls.Label {
            Kirigami.FormData.label: amirrorBackend.trKey("settings_version")
            color: amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground
            text: amirrorBackend.appVersion
        }

        RowLayout {
            Kirigami.FormData.label: amirrorBackend.trKey("settings_support")
            spacing: Kirigami.Units.mediumSpacing

            Controls.Button {
                text: amirrorBackend.trKey("nav_help")
                onClicked: helpDialog.open()
            }

            Controls.Button {
                text: amirrorBackend.trKey("menu_export_diagnostics")
                onClicked: diagDialog.open()
            }

            Controls.Button {
                text: amirrorBackend.trKey("menu_reset_all_settings")
                onClicked: resetDialog.open()
            }
        }
    }

    Controls.Dialog {
        id: helpDialog
        title: amirrorBackend.trKey("nav_help_troubleshooting")
        modal: true
        anchors.centerIn: Controls.Overlay.overlay
        standardButtons: Controls.Dialog.Close

        Controls.Label {
            text: amirrorBackend.trKey("help_body_summary")
            wrapMode: Text.WordWrap
        }
    }

    FileDialog {
        id: diagDialog
        title: amirrorBackend.trKey("help_export_dialog_title")
        fileMode: FileDialog.SaveFile
        defaultSuffix: "txt"
        onAccepted: amirrorBackend.exportDiagnosticsToFile(selectedFile)
    }

    Controls.Dialog {
        id: resetDialog
        title: amirrorBackend.trKey("settings_reset_title")
        modal: true
        anchors.centerIn: Controls.Overlay.overlay
        standardButtons: Controls.Dialog.Cancel | Controls.Dialog.Ok
        onAccepted: amirrorBackend.resetAllSettings()

        Controls.Label {
            text: amirrorBackend.trKey("settings_reset_body")
            wrapMode: Text.WordWrap
        }
    }
}
