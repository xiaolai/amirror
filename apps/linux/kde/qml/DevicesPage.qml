import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as Controls
import org.kde.kirigami as Kirigami
import app.amirror.tokens
import app.amirror.ui

Kirigami.ScrollablePage {
    id: devicesPage
    objectName: "devicesPage"
    title: amirrorBackend.selectedName.length > 0 ? amirrorBackend.selectedName : "Devices"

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
                text: devicesPage.title
                color: amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground
                Layout.fillWidth: true
            }

            Controls.ToolButton {
                icon.name: "view-refresh"
                Accessible.name: "Refresh Android devices"
                onClicked: amirrorBackend.refreshDevices()
                background: Rectangle { color: "transparent" }
                contentItem: RowLayout {
                    spacing: Kirigami.Units.smallSpacing
                    Kirigami.Icon {
                        source: "view-refresh"
                        implicitWidth: Kirigami.Units.iconSizes.small
                        implicitHeight: Kirigami.Units.iconSizes.small
                        color: amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground
                    }
                    Controls.Label {
                        text: "Refresh"
                        color: amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground
                    }
                }
            }

            Controls.ToolButton {
                icon.name: "configure"
                Accessible.name: "Open Settings"
                onClicked: applicationWindow().pageStack.replace(Qt.resolvedUrl("SettingsPage.qml"))
                background: Rectangle { color: "transparent" }
                contentItem: RowLayout {
                    spacing: Kirigami.Units.smallSpacing
                    Kirigami.Icon {
                        source: "configure"
                        implicitWidth: Kirigami.Units.iconSizes.small
                        implicitHeight: Kirigami.Units.iconSizes.small
                        color: amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground
                    }
                    Controls.Label {
                        text: "Settings"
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

    ColumnLayout {
        width: devicesPage.availableWidth
        spacing: Kirigami.Units.largeSpacing

        Kirigami.InlineMessage {
            Layout.fillWidth: true
            visible: true
            type: Kirigami.MessageType.Information
            text: amirrorBackend.waylandClipboardNotice
        }

        GridLayout {
            readonly property bool isNarrow: devicesPage.availableWidth < Kirigami.Units.gridUnit * 32
            Layout.fillWidth: true
            columns: isNarrow ? 1 : 2
            columnSpacing: Kirigami.Units.largeSpacing
            rowSpacing: Kirigami.Units.largeSpacing

            // Device list column
            Rectangle {
                Layout.fillWidth: parent.isNarrow
                Layout.preferredWidth: parent.isNarrow ? -1 : Kirigami.Units.gridUnit * 15
                Layout.minimumWidth: parent.isNarrow ? 0 : Kirigami.Units.gridUnit * 12
                Layout.fillHeight: !parent.isNarrow
                Layout.alignment: Qt.AlignTop
                implicitHeight: parent.isNarrow ? Kirigami.Units.gridUnit * 12 : Kirigami.Units.gridUnit * 30
                radius: Kirigami.Units.cornerRadius
                color: amirrorBackend.darkScheme ? SpinaTokens.darkSurface : SpinaTokens.lightBackground
                border.color: amirrorBackend.darkScheme ? SpinaTokens.darkBorder : SpinaTokens.lightBorder
                border.width: 1

                ColumnLayout {
                    anchors.fill: parent
                    anchors.margins: Kirigami.Units.smallSpacing
                    spacing: Kirigami.Units.smallSpacing

                    Controls.Label {
                        text: "Android Devices"
                        font.bold: true
                        color: amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground
                        Layout.leftMargin: Kirigami.Units.smallSpacing
                        Layout.topMargin: Kirigami.Units.smallSpacing
                    }

                    ListView {
                        id: deviceList
                        Layout.fillWidth: true
                        Layout.fillHeight: true
                        clip: true
                        model: amirrorBackend.deviceModel
                        currentIndex: amirrorBackend.selectedIndex

                        delegate: Controls.ItemDelegate {
                            required property int index
                            required property string displayName
                            required property string transportLabel
                            required property string resolution
                            required property bool online

                            width: deviceList.width
                            highlighted: index === amirrorBackend.selectedIndex
                            text: displayName
                            icon.name: online ? "smartphone" : "network-disconnect"
                            Accessible.name: displayName + " " + transportLabel
                            onClicked: amirrorBackend.selectedIndex = index

                            background: Rectangle {
                                radius: Kirigami.Units.cornerRadius
                                color: highlighted
                                    ? (amirrorBackend.darkScheme ? SpinaTokens.darkAccent : SpinaTokens.lightAccent)
                                    : "transparent"
                            }

                            contentItem: RowLayout {
                                spacing: Kirigami.Units.mediumSpacing

                                Kirigami.Icon {
                                    source: online ? "smartphone" : "network-disconnect"
                                    implicitWidth: Kirigami.Units.iconSizes.smallMedium
                                    implicitHeight: Kirigami.Units.iconSizes.smallMedium
                                    color: highlighted
                                        ? (amirrorBackend.darkScheme ? SpinaTokens.darkOnAccent : SpinaTokens.lightOnAccent)
                                        : (online
                                            ? (amirrorBackend.darkScheme ? SpinaTokens.darkSuccess : SpinaTokens.lightSuccess)
                                            : (amirrorBackend.darkScheme ? SpinaTokens.darkForegroundSecondary : SpinaTokens.lightForegroundSecondary))
                                }

                                ColumnLayout {
                                    Layout.fillWidth: true
                                    spacing: Kirigami.Units.smallSpacing / 2

                                    Controls.Label {
                                        text: displayName
                                        font.bold: true
                                        color: highlighted
                                            ? (amirrorBackend.darkScheme ? SpinaTokens.darkOnAccent : SpinaTokens.lightOnAccent)
                                            : (amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground)
                                        elide: Text.ElideRight
                                        Layout.fillWidth: true
                                    }

                                    Controls.Label {
                                        text: transportLabel + " • " + resolution
                                        color: highlighted
                                            ? (amirrorBackend.darkScheme ? SpinaTokens.darkOnAccent : SpinaTokens.lightOnAccent)
                                            : (amirrorBackend.darkScheme ? SpinaTokens.darkForegroundSecondary : SpinaTokens.lightForegroundSecondary)
                                        opacity: highlighted ? 0.85 : 1.0
                                        elide: Text.ElideRight
                                        Layout.fillWidth: true
                                    }
                                }
                            }
                        }

                        Kirigami.PlaceholderMessage {
                            anchors.centerIn: parent
                            width: parent.width - Kirigami.Units.largeSpacing * 2
                            visible: deviceList.count === 0
                            icon.name: "smartphone"
                            text: "No Android devices"
                            explanation: amirrorBackend.statusText
                        }
                    }
                }
            }

            // Video stage column
            Rectangle {
                Layout.fillWidth: true
                Layout.fillHeight: true
                implicitHeight: Kirigami.Units.gridUnit * 30
                radius: Kirigami.Units.cornerRadius
                color: amirrorBackend.darkScheme ? SpinaTokens.darkSurface : SpinaTokens.lightBackground
                border.color: amirrorBackend.darkScheme ? SpinaTokens.darkBorder : SpinaTokens.lightBorder
                border.width: 1

                ColumnLayout {
                    anchors.fill: parent
                    anchors.margins: Kirigami.Units.largeSpacing
                    spacing: Kirigami.Units.mediumSpacing

                    RowLayout {
                        Layout.fillWidth: true
                        spacing: Kirigami.Units.smallSpacing

                        Kirigami.Heading {
                            level: 2
                            text: amirrorBackend.selectedName.length > 0 ? amirrorBackend.selectedName : "No Device Selected"
                            color: amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground
                            Layout.fillWidth: true
                        }

                        Controls.Label {
                            visible: amirrorBackend.selectedOnline
                            text: amirrorBackend.targetFps + " fps • " + amirrorBackend.videoQuality
                            color: amirrorBackend.darkScheme ? SpinaTokens.darkForegroundSecondary : SpinaTokens.lightForegroundSecondary
                        }
                    }

                    Rectangle {
                        Layout.alignment: Qt.AlignHCenter
                        Layout.preferredWidth: Kirigami.Units.gridUnit * 16
                        Layout.preferredHeight: Kirigami.Units.gridUnit * 21
                        radius: Kirigami.Units.cornerRadius
                        color: amirrorBackend.darkScheme ? SpinaTokens.darkSurfaceElevated : SpinaTokens.lightSurface
                        border.color: amirrorBackend.darkScheme ? SpinaTokens.darkBorder : SpinaTokens.lightBorder
                        border.width: 1

                        VideoRhiItem {
                            anchors.fill: parent
                            anchors.margins: Kirigami.Units.smallSpacing
                            backdropColor: amirrorBackend.darkScheme ? SpinaTokens.darkBackground : SpinaTokens.lightSurface
                            streamActive: false
                        }

                        ColumnLayout {
                            anchors.centerIn: parent
                            spacing: Kirigami.Units.mediumSpacing
                            width: parent.width - Kirigami.Units.largeSpacing * 2

                            Kirigami.Icon {
                                Layout.alignment: Qt.AlignHCenter
                                source: amirrorBackend.selectedOnline ? "smartphone" : "network-disconnect"
                                implicitWidth: Kirigami.Units.iconSizes.huge
                                implicitHeight: Kirigami.Units.iconSizes.huge
                                color: amirrorBackend.darkScheme ? SpinaTokens.darkForegroundSecondary : SpinaTokens.lightForegroundSecondary
                            }

                            Controls.Label {
                                Layout.alignment: Qt.AlignHCenter
                                text: {
                                    if (amirrorBackend.selectedSerial.length === 0) {
                                        return "No Android device connected";
                                    }
                                    if (amirrorBackend.selectedOnline) {
                                        return "PHASE-2: Video Decoder Unprobed";
                                    }
                                    const st = amirrorBackend.selectedResolution.toLowerCase();
                                    if (st === "unauthorized") {
                                        return "Device Unauthorized";
                                    }
                                    if (st === "no permissions") {
                                        return "No Permissions (udev rules)";
                                    }
                                    return "Device Offline";
                                }
                                font.bold: true
                                color: amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground
                                horizontalAlignment: Text.AlignHCenter
                            }

                            Controls.Label {
                                Layout.fillWidth: true
                                wrapMode: Text.WordWrap
                                horizontalAlignment: Text.AlignHCenter
                                color: amirrorBackend.darkScheme ? SpinaTokens.darkForegroundSecondary : SpinaTokens.lightForegroundSecondary
                                text: {
                                    if (amirrorBackend.selectedSerial.length === 0) {
                                        return amirrorBackend.statusText;
                                    }
                                    if (amirrorBackend.selectedOnline) {
                                        return amirrorBackend.selectedResolution + " • " + (
                                            !amirrorBackend.audioEnabled
                                                ? "Audio off"
                                                : (amirrorBackend.pipeWireRunning
                                                    ? "PipeWire RT running"
                                                    : "Audio enabled (standby)")
                                        );
                                    }
                                    const st = amirrorBackend.selectedResolution.toLowerCase();
                                    if (st === "unauthorized") {
                                        return "Accept the USB debugging prompt on the handset.";
                                    }
                                    if (st === "no permissions") {
                                        return "Install Android udev rules or reconnect with ADB permissions.";
                                    }
                                    return "Reconnect USB or Wi-Fi ADB to resume.";
                                }
                            }
                        }
                    }

                    RowLayout {
                        Layout.alignment: Qt.AlignHCenter
                        spacing: Kirigami.Units.mediumSpacing

                        Controls.Button {
                            text: "Start Mirroring"
                            icon.name: "media-playback-start"
                            enabled: false
                            Controls.ToolTip.visible: hovered
                            Controls.ToolTip.text: "PHASE-2: live scrcpy-server streaming is not yet wired on Linux"
                            Accessible.name: "Start Mirroring (PHASE-2 unavailable)"
                        }

                        Controls.Button {
                            text: "Send Text"
                            icon.name: "edit-paste"
                            enabled: false
                            Controls.ToolTip.visible: hovered
                            Controls.ToolTip.text: "PHASE-2: live control-socket text injection is not yet wired on Linux"
                            Accessible.name: "Send Text (PHASE-2 unavailable)"
                        }
                    }

                    Controls.Label {
                        Layout.fillWidth: true
                        horizontalAlignment: Text.AlignHCenter
                        wrapMode: Text.WordWrap
                        color: amirrorBackend.darkScheme ? SpinaTokens.darkForegroundSecondary : SpinaTokens.lightForegroundSecondary
                        text: amirrorBackend.statusText + (amirrorBackend.selectedSerial.length > 0 ? " • Serial " + amirrorBackend.selectedSerial : "")
                    }
                }
            }
        }
    }
}
