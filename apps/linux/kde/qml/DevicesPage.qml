import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as Controls
import QtQuick.Dialogs
import org.kde.kirigami as Kirigami
import app.amirror.tokens
import app.amirror.ui

Kirigami.ScrollablePage {
    id: devicesPage
    objectName: "devicesPage"
    title: amirrorBackend.selectedName.length > 0 ? amirrorBackend.selectedName : amirrorBackend.trKey("nav_devices")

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

    FileDialog {
        id: fileTransferDialog
        title: amirrorBackend.trKey("files_select_title")
        fileMode: FileDialog.OpenFile
        onAccepted: amirrorBackend.transferFile(selectedFile)
    }

    Kirigami.PromptDialog {
        id: sendTextDialog
        title: amirrorBackend.trKey("mirror_send_text_title")
        subtitle: amirrorBackend.trKey("mirror_send_text_subtitle")
        standardButtons: Kirigami.Dialog.Ok | Kirigami.Dialog.Cancel

        onAccepted: {
            if (sendTextField.text.length > 0) {
                amirrorBackend.sendText(sendTextField.text)
            }
        }

        Controls.TextField {
            id: sendTextField
            Layout.fillWidth: true
            placeholderText: amirrorBackend.trKey("mirror_send_text_placeholder")
            Accessible.name: amirrorBackend.trKey("action_send_text")
        }
    }

    Connections {
        target: amirrorBackend
        function onSendTextSucceeded() {
            sendTextField.text = ""
        }
        function onWifiAdbConnected() {
            wifiAdbDialog.close()
        }
    }

    Kirigami.Dialog {
        id: wifiAdbDialog
        property bool pairExpanded: false
        title: amirrorBackend.trKey("wifi_title")
        preferredWidth: Kirigami.Units.gridUnit * 24
        padding: Kirigami.Units.largeSpacing
        standardButtons: Kirigami.Dialog.Close

        onOpened: {
            if (amirrorBackend.lastWifiAdbEndpoint.length > 0) {
                wifiEndpointField.text = amirrorBackend.lastWifiAdbEndpoint
            }
            amirrorBackend.clearWifiAdbStatus()
        }

        ColumnLayout {
            width: parent.width
            spacing: Kirigami.Units.mediumSpacing

            Controls.Label {
                Layout.fillWidth: true
                wrapMode: Text.WordWrap
                color: amirrorBackend.darkScheme ? SpinaTokens.darkForegroundSecondary : SpinaTokens.lightForegroundSecondary
                text: amirrorBackend.trKey("wifi_subtitle")
            }

            Controls.Label {
                text: amirrorBackend.trKey("wifi_host_port")
                font.bold: true
                color: amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground
            }

            RowLayout {
                Layout.fillWidth: true
                spacing: Kirigami.Units.smallSpacing

                Controls.TextField {
                    id: wifiEndpointField
                    Layout.fillWidth: true
                    enabled: !amirrorBackend.wifiAdbBusy
                    placeholderText: amirrorBackend.trKey("wifi_endpoint_placeholder")
                    Accessible.name: amirrorBackend.trKey("wifi_host_port")
                    onTextEdited: amirrorBackend.clearWifiAdbStatus()
                }

                Controls.Button {
                    text: amirrorBackend.trKey("common_connect")
                    enabled: !amirrorBackend.wifiAdbBusy
                    Accessible.name: amirrorBackend.trKey("wifi_title")
                    onClicked: amirrorBackend.connectWirelessAdb(wifiEndpointField.text)
                }

                Controls.BusyIndicator {
                    running: amirrorBackend.wifiAdbBusy
                    visible: amirrorBackend.wifiAdbBusy
                    implicitWidth: Kirigami.Units.iconSizes.smallMedium
                    implicitHeight: Kirigami.Units.iconSizes.smallMedium
                }
            }

            Controls.ToolButton {
                Layout.fillWidth: true
                icon.name: wifiAdbDialog.pairExpanded ? "arrow-down" : "arrow-right"
                text: amirrorBackend.trKey("wifi_pair_title")
                Accessible.name: amirrorBackend.trKey("wifi_pair_title")
                onClicked: wifiAdbDialog.pairExpanded = !wifiAdbDialog.pairExpanded
            }

            ColumnLayout {
                Layout.fillWidth: true
                visible: wifiAdbDialog.pairExpanded
                spacing: Kirigami.Units.smallSpacing

                Controls.Label {
                    Layout.fillWidth: true
                    wrapMode: Text.WordWrap
                    color: amirrorBackend.darkScheme ? SpinaTokens.darkForegroundSecondary : SpinaTokens.lightForegroundSecondary
                    text: amirrorBackend.trKey("wifi_pair_instructions")
                }

                Controls.Label {
                    text: amirrorBackend.trKey("wifi_pairing_host_port")
                    color: amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground
                }

                Controls.TextField {
                    id: wifiPairEndpointField
                    Layout.fillWidth: true
                    enabled: !amirrorBackend.wifiAdbBusy
                    placeholderText: amirrorBackend.trKey("wifi_pair_port_placeholder")
                    Accessible.name: amirrorBackend.trKey("wifi_pairing_host_port")
                    onTextEdited: amirrorBackend.clearWifiAdbStatus()
                }

                Controls.Label {
                    text: amirrorBackend.trKey("wifi_six_digit_code")
                    color: amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground
                }

                Controls.TextField {
                    id: wifiPairCodeField
                    Layout.fillWidth: true
                    enabled: !amirrorBackend.wifiAdbBusy
                    placeholderText: amirrorBackend.trKey("wifi_code_placeholder")
                    Accessible.name: amirrorBackend.trKey("wifi_six_digit_code")
                    onTextEdited: amirrorBackend.clearWifiAdbStatus()
                }

                Controls.Button {
                    text: amirrorBackend.trKey("wifi_pair_device")
                    enabled: !amirrorBackend.wifiAdbBusy
                    Accessible.name: amirrorBackend.trKey("wifi_pair_device")
                    onClicked: amirrorBackend.pairWirelessAdb(wifiPairEndpointField.text, wifiPairCodeField.text)
                }
            }

            Kirigami.InlineMessage {
                Layout.fillWidth: true
                visible: amirrorBackend.wifiAdbStatus.length > 0
                type: amirrorBackend.wifiAdbBusy
                    ? Kirigami.MessageType.Information
                    : (amirrorBackend.wifiAdbSuccess
                        ? Kirigami.MessageType.Positive
                        : (amirrorBackend.wifiAdbWarning ? Kirigami.MessageType.Warning : Kirigami.MessageType.Error))
                text: amirrorBackend.wifiAdbStatus
            }
        }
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
                icon.name: "document-send"
                enabled: amirrorBackend.selectedOnline
                Accessible.name: amirrorBackend.trKey("action_transfer_files")
                onClicked: fileTransferDialog.open()
                background: Rectangle { color: "transparent" }
                contentItem: RowLayout {
                    spacing: Kirigami.Units.smallSpacing
                    Kirigami.Icon {
                        source: "document-send"
                        implicitWidth: Kirigami.Units.iconSizes.small
                        implicitHeight: Kirigami.Units.iconSizes.small
                        color: amirrorBackend.selectedOnline
                            ? (amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground)
                            : (amirrorBackend.darkScheme ? SpinaTokens.darkForegroundSecondary : SpinaTokens.lightForegroundSecondary)
                    }
                    Controls.Label {
                        text: amirrorBackend.trKey("hub_send_file")
                        color: amirrorBackend.selectedOnline
                            ? (amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground)
                            : (amirrorBackend.darkScheme ? SpinaTokens.darkForegroundSecondary : SpinaTokens.lightForegroundSecondary)
                    }
                }
            }

            Controls.ToolButton {
                icon.name: "network-wireless"
                Accessible.name: amirrorBackend.trKey("wifi_title")
                onClicked: wifiAdbDialog.open()
                background: Rectangle { color: "transparent" }
                contentItem: RowLayout {
                    spacing: Kirigami.Units.smallSpacing
                    Kirigami.Icon {
                        source: "network-wireless"
                        implicitWidth: Kirigami.Units.iconSizes.small
                        implicitHeight: Kirigami.Units.iconSizes.small
                        color: amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground
                    }
                    Controls.Label {
                        text: amirrorBackend.trKey("action_wifi_adb")
                        color: amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground
                    }
                }
            }

            Controls.ToolButton {
                icon.name: "view-refresh"
                Accessible.name: amirrorBackend.trKey("action_refresh")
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
                        text: amirrorBackend.trKey("action_refresh")
                        color: amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground
                    }
                }
            }

            Controls.ToolButton {
                icon.name: "configure"
                Accessible.name: amirrorBackend.trKey("nav_settings")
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
                        text: amirrorBackend.trKey("nav_settings")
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
            type: (!amirrorBackend.selectedOnline && (amirrorBackend.statusText === amirrorBackend.trKey("status_unauthorized_hint") || amirrorBackend.statusText.indexOf("unauthorized") >= 0))
                ? Kirigami.MessageType.Warning
                : Kirigami.MessageType.Information
            text: (!amirrorBackend.selectedOnline && (amirrorBackend.statusText === amirrorBackend.trKey("status_unauthorized_hint") || amirrorBackend.statusText.indexOf("unauthorized") >= 0))
                ? amirrorBackend.statusText
                : amirrorBackend.waylandClipboardNotice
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
                        text: amirrorBackend.trKey("hub_android_devices")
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
                            required property int batteryLevel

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
                                        text: transportLabel + " • " + resolution + (batteryLevel >= 0 ? " • " + batteryLevel + "%" : "")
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
                            text: amirrorBackend.trKey("hub_empty_devices")
                            explanation: amirrorBackend.statusText
                        }
                    }
                }
            }

            // Video stage column
            Rectangle {
                Layout.fillWidth: true
                Layout.fillHeight: true
                implicitHeight: Kirigami.Units.gridUnit * 32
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
                            text: amirrorBackend.selectedName.length > 0 ? amirrorBackend.selectedName : amirrorBackend.trKey("hub_empty_no_selected")
                            color: amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground
                            Layout.fillWidth: true
                        }

                        Controls.Label {
                            visible: amirrorBackend.selectedBatteryLabel.length > 0
                            text: amirrorBackend.selectedBatteryLabel + " • "
                            color: amirrorBackend.darkScheme ? SpinaTokens.darkForegroundSecondary : SpinaTokens.lightForegroundSecondary
                        }

                        Controls.Label {
                            visible: amirrorBackend.selectedOnline
                            text: amirrorBackend.targetFps + " fps • " + amirrorBackend.videoQuality
                            color: amirrorBackend.darkScheme ? SpinaTokens.darkForegroundSecondary : SpinaTokens.lightForegroundSecondary
                        }
                    }

                    RowLayout {
                        Layout.alignment: Qt.AlignHCenter
                        spacing: Kirigami.Units.smallSpacing

                        Controls.Label {
                            text: amirrorBackend.mirrorActive ? amirrorBackend.trKey("status_mirroring") : (amirrorBackend.selectedOnline ? amirrorBackend.trKey("status_connected") : amirrorBackend.trKey("status_offline"))
                            color: amirrorBackend.mirrorActive
                                ? (amirrorBackend.darkScheme ? SpinaTokens.darkSuccess : SpinaTokens.lightSuccess)
                                : (amirrorBackend.darkScheme ? SpinaTokens.darkForegroundSecondary : SpinaTokens.lightForegroundSecondary)
                        }

                        Controls.Label {
                            text: "• " + amirrorBackend.trKey("inspector_clipboard") + ": " + amirrorBackend.clipboardModeLabel
                            color: amirrorBackend.darkScheme ? SpinaTokens.darkForegroundSecondary : SpinaTokens.lightForegroundSecondary
                        }
                    }

                    Rectangle {
                        id: stageBox
                        readonly property real stageDpr: Screen.devicePixelRatio
                        Layout.alignment: Qt.AlignHCenter
                        Layout.fillWidth: amirrorBackend.flexDisplay
                        Layout.preferredWidth: Kirigami.Units.gridUnit * 16
                        Layout.preferredHeight: amirrorBackend.flexDisplay
                            ? Math.max(Kirigami.Units.gridUnit * 21, devicesPage.availableHeight - Kirigami.Units.gridUnit * 14)
                            : Kirigami.Units.gridUnit * 21
                        radius: Kirigami.Units.cornerRadius
                        color: amirrorBackend.darkScheme ? SpinaTokens.darkSurfaceElevated : SpinaTokens.lightSurface
                        border.color: amirrorBackend.darkScheme ? SpinaTokens.darkBorder : SpinaTokens.lightBorder
                        border.width: 1
                        clip: true

                        onWidthChanged: amirrorBackend.notifyStageResized(width, height, stageDpr)
                        onHeightChanged: amirrorBackend.notifyStageResized(width, height, stageDpr)
                        onStageDprChanged: amirrorBackend.notifyStageResized(width, height, stageDpr)

                        PinchHandler {
                            property real lastScale: 1.0
                            property real lastRotation: 0.0
                            target: null
                            function emitPinch(phase, factor, deltaRotRad) {
                                const surf = videoSurface.rhiAvailable ? videoSurface : videoSwSurface
                                if (surf.width <= 0 || surf.height <= 0) return
                                const pt = stageBox.mapToItem(surf, centroid.position.x, centroid.position.y)
                                amirrorBackend.sendPinchGesture(phase, pt.x, pt.y, factor, surf.frameWidth, surf.frameHeight, surf.width, surf.height, deltaRotRad)
                            }
                            onActiveChanged: { if (active) { lastScale = 1.0; lastRotation = 0.0; emitPinch(0, 1.0, 0.0) } else emitPinch(2, 1.0, 0.0) }
                            onActiveScaleChanged: { if (active && activeScale > 0) { emitPinch(1, activeScale / Math.max(0.05, lastScale), 0.0); lastScale = activeScale } }
                            onActiveRotationChanged: { if (active) { const dr = (activeRotation - lastRotation) * Math.PI / 180.0; lastRotation = activeRotation; emitPinch(1, 1.0, dr) } }
                        }

                        VideoRhiItem {
                            id: videoSurface
                            anchors.fill: parent
                            anchors.margins: Kirigami.Units.smallSpacing
                            visible: rhiAvailable
                            backdropColor: amirrorBackend.darkScheme ? SpinaTokens.darkBackground : SpinaTokens.lightSurface
                            streamActive: amirrorBackend.mirrorActive
                            Accessible.name: "Android mirrored screen"

                            onPointerInput: (action, frameW, frameH, nx, ny) => amirrorBackend.sendPointerInput(action, frameW, frameH, nx, ny)
                            onScrollInput: (frameW, frameH, px, py, dx, dy) => amirrorBackend.sendScrollInput(frameW, frameH, px, py, dx, dy)
                            onDisplayActionInput: (action) => amirrorBackend.sendDisplayAction(action)
                            onKeyInput: (action, androidKeycode, metaState) => amirrorBackend.sendKeyInput(action, androidKeycode, metaState)
                            onPinchGesture: (phase, cx, cy, factor, frameW, frameH) => amirrorBackend.sendPinchGesture(phase, cx, cy, factor, frameW, frameH)
                        }

                        VideoSwItem {
                            id: videoSwSurface
                            anchors.fill: parent
                            anchors.margins: Kirigami.Units.smallSpacing
                            visible: !videoSurface.rhiAvailable && hasFrame
                            backdropColor: amirrorBackend.darkScheme ? SpinaTokens.darkBackground : SpinaTokens.lightSurface
                            Accessible.name: "Android mirrored screen"

                            onPointerInput: (action, frameW, frameH, nx, ny) => amirrorBackend.sendPointerInput(action, frameW, frameH, nx, ny)
                            onScrollInput: (frameW, frameH, px, py, dx, dy) => amirrorBackend.sendScrollInput(frameW, frameH, px, py, dx, dy)
                            onDisplayActionInput: (action) => amirrorBackend.sendDisplayAction(action)
                            onKeyInput: (action, androidKeycode, metaState) => amirrorBackend.sendKeyInput(action, androidKeycode, metaState)
                            onPinchGesture: (phase, cx, cy, factor, frameW, frameH) => amirrorBackend.sendPinchGesture(phase, cx, cy, factor, frameW, frameH)
                        }

                        Connections {
                            target: amirrorBackend
                            function onFrameDecoded(frame) {
                                if (videoSurface.rhiAvailable) {
                                    videoSurface.presentFrame(frame)
                                } else {
                                    videoSwSurface.presentFrame(frame)
                                }
                            }
                            function onFrameCleared() {
                                videoSurface.clearFrame()
                                videoSwSurface.clearFrame()
                            }
                        }

                        Component.onCompleted: {
                            amirrorBackend.notifyStageResized(width, height, stageDpr)
                            if (amirrorBackend.mirrorActive) {
                                const initialFrame = amirrorBackend.latestDecodedFrame()
                                if (videoSurface.rhiAvailable) {
                                    videoSurface.presentFrame(initialFrame)
                                } else {
                                    videoSwSurface.presentFrame(initialFrame)
                                }
                            }
                        }

                        ColumnLayout {
                            anchors.centerIn: parent
                            spacing: Kirigami.Units.mediumSpacing
                            width: parent.width - Kirigami.Units.largeSpacing * 2
                            visible: !videoSurface.hasFrame && !videoSwSurface.hasFrame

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
                                        return amirrorBackend.trKey("status_no_device");
                                    }
                                    if (amirrorBackend.mirrorActive) {
                                        return amirrorBackend.trKey("status_connecting_video");
                                    }
                                    if (amirrorBackend.selectedOnline) {
                                        return amirrorBackend.trKey("status_ready_to_mirror");
                                    }
                                    const st = amirrorBackend.selectedResolution.toLowerCase();
                                    if (st === "unauthorized") {
                                        return amirrorBackend.trKey("status_device_unauthorized");
                                    }
                                    if (st === "no permissions") {
                                        return amirrorBackend.trKey("status_no_permissions");
                                    }
                                    return amirrorBackend.trKey("status_device_offline");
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
                                        return amirrorBackend.decoderStatus + "\n" + (
                                            !amirrorBackend.audioEnabled
                                                ? amirrorBackend.trKey("status_audio_off")
                                                : (amirrorBackend.pipeWireRunning
                                                    ? amirrorBackend.trKey("status_audio_pw_running")
                                                    : amirrorBackend.trKey("status_audio_standby"))
                                        );
                                    }
                                    const st = amirrorBackend.selectedResolution.toLowerCase();
                                    if (st === "unauthorized") {
                                        return amirrorBackend.trKey("status_auth_accept_hint");
                                    }
                                    if (st === "no permissions") {
                                        return amirrorBackend.trKey("status_udev_hint");
                                    }
                                    return amirrorBackend.trKey("status_reconnect_hint");
                                }
                            }
                        }
                    }

                    GridLayout {
                        readonly property bool isCompact: devicesPage.availableWidth < Kirigami.Units.gridUnit * 38
                        Layout.alignment: Qt.AlignHCenter
                        columns: isCompact ? 2 : 4
                        columnSpacing: Kirigami.Units.mediumSpacing
                        rowSpacing: Kirigami.Units.smallSpacing

                        Controls.Button {
                            id: startMirrorBtn
                            Layout.alignment: Qt.AlignHCenter
                            text: amirrorBackend.mirrorActive ? amirrorBackend.trKey("action_stop_mirror") : amirrorBackend.trKey("action_start_mirror")
                            icon.name: amirrorBackend.mirrorActive ? "media-playback-stop" : "media-playback-start"
                            enabled: amirrorBackend.selectedOnline || amirrorBackend.mirrorActive
                            leftPadding: Kirigami.Units.largeSpacing
                            rightPadding: Kirigami.Units.largeSpacing
                            topPadding: Kirigami.Units.smallSpacing
                            bottomPadding: Kirigami.Units.smallSpacing
                            onClicked: amirrorBackend.startMirrorRequested()
                            Accessible.name: amirrorBackend.mirrorActive ? amirrorBackend.trKey("action_stop_mirror") : amirrorBackend.trKey("action_start_mirror")
                            background: Rectangle {
                                radius: Kirigami.Units.cornerRadius
                                opacity: startMirrorBtn.enabled ? 1.0 : 0.45
                                color: amirrorBackend.mirrorActive
                                    ? (amirrorBackend.darkScheme ? SpinaTokens.darkDanger : SpinaTokens.lightDanger)
                                    : (amirrorBackend.darkScheme ? SpinaTokens.darkAccent : SpinaTokens.lightAccent)
                            }
                            contentItem: RowLayout {
                                spacing: Kirigami.Units.smallSpacing
                                Kirigami.Icon {
                                    source: amirrorBackend.mirrorActive ? "media-playback-stop" : "media-playback-start"
                                    implicitWidth: Kirigami.Units.iconSizes.small
                                    implicitHeight: Kirigami.Units.iconSizes.small
                                    color: amirrorBackend.darkScheme ? SpinaTokens.darkOnAccent : SpinaTokens.lightOnAccent
                                }
                                Controls.Label {
                                    text: startMirrorBtn.text
                                    font.bold: true
                                    color: amirrorBackend.darkScheme ? SpinaTokens.darkOnAccent : SpinaTokens.lightOnAccent
                                }
                            }
                        }

                        Controls.Button {
                            id: transferFilesBtn
                            Layout.alignment: Qt.AlignHCenter
                            text: amirrorBackend.trKey("action_transfer_files")
                            icon.name: "document-send"
                            enabled: amirrorBackend.selectedOnline
                            leftPadding: Kirigami.Units.largeSpacing
                            rightPadding: Kirigami.Units.largeSpacing
                            topPadding: Kirigami.Units.smallSpacing
                            bottomPadding: Kirigami.Units.smallSpacing
                            onClicked: fileTransferDialog.open()
                            Accessible.name: amirrorBackend.trKey("action_transfer_files")
                            background: Rectangle {
                                radius: Kirigami.Units.cornerRadius
                                opacity: transferFilesBtn.enabled ? 1.0 : 0.45
                                color: amirrorBackend.darkScheme ? SpinaTokens.darkSurfaceElevated : SpinaTokens.lightSurface
                                border.width: 1
                                border.color: amirrorBackend.darkScheme ? SpinaTokens.darkBorder : SpinaTokens.lightBorder
                            }
                            contentItem: RowLayout {
                                spacing: Kirigami.Units.smallSpacing
                                Kirigami.Icon {
                                    source: "document-send"
                                    implicitWidth: Kirigami.Units.iconSizes.small
                                    implicitHeight: Kirigami.Units.iconSizes.small
                                    color: amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground
                                }
                                Controls.Label {
                                    text: transferFilesBtn.text
                                    color: amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground
                                }
                            }
                        }

                        Controls.Button {
                            id: sendTextBtn
                            Layout.alignment: Qt.AlignHCenter
                            text: amirrorBackend.trKey("action_send_text")
                            icon.name: "edit-paste"
                            enabled: amirrorBackend.selectedOnline && !amirrorBackend.cameraMode
                            leftPadding: Kirigami.Units.largeSpacing
                            rightPadding: Kirigami.Units.largeSpacing
                            topPadding: Kirigami.Units.smallSpacing
                            bottomPadding: Kirigami.Units.smallSpacing
                            onClicked: sendTextDialog.open()
                            Accessible.name: amirrorBackend.trKey("action_send_text")
                            background: Rectangle {
                                radius: Kirigami.Units.cornerRadius
                                opacity: sendTextBtn.enabled ? 1.0 : 0.45
                                color: amirrorBackend.darkScheme ? SpinaTokens.darkSurfaceElevated : SpinaTokens.lightSurface
                                border.width: 1
                                border.color: amirrorBackend.darkScheme ? SpinaTokens.darkBorder : SpinaTokens.lightBorder
                            }
                            contentItem: RowLayout {
                                spacing: Kirigami.Units.smallSpacing
                                Kirigami.Icon {
                                    source: "edit-paste"
                                    implicitWidth: Kirigami.Units.iconSizes.small
                                    implicitHeight: Kirigami.Units.iconSizes.small
                                    color: amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground
                                }
                                Controls.Label {
                                    text: sendTextBtn.text
                                    color: amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground
                                }
                            }
                        }

                        Controls.Button {
                            id: sendImageBtn
                            Layout.alignment: Qt.AlignHCenter
                            text: amirrorBackend.trKey("mirror_send_image")
                            icon.name: "image-x-generic"
                            enabled: amirrorBackend.selectedOnline && !amirrorBackend.cameraMode
                            leftPadding: Kirigami.Units.largeSpacing
                            rightPadding: Kirigami.Units.largeSpacing
                            topPadding: Kirigami.Units.smallSpacing
                            bottomPadding: Kirigami.Units.smallSpacing
                            onClicked: amirrorBackend.sendClipboardImage()
                            Accessible.name: amirrorBackend.trKey("mirror_send_image_clipboard")
                            background: Rectangle {
                                radius: Kirigami.Units.cornerRadius
                                opacity: sendImageBtn.enabled ? 1.0 : 0.45
                                color: amirrorBackend.darkScheme ? SpinaTokens.darkSurfaceElevated : SpinaTokens.lightSurface
                                border.width: 1
                                border.color: amirrorBackend.darkScheme ? SpinaTokens.darkBorder : SpinaTokens.lightBorder
                            }
                            contentItem: RowLayout {
                                spacing: Kirigami.Units.smallSpacing
                                Kirigami.Icon {
                                    source: "image-x-generic"
                                    implicitWidth: Kirigami.Units.iconSizes.small
                                    implicitHeight: Kirigami.Units.iconSizes.small
                                    color: amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground
                                }
                                Controls.Label {
                                    text: sendImageBtn.text
                                    color: amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground
                                }
                            }
                        }
                    }

                    RowLayout {
                        Layout.alignment: Qt.AlignHCenter; spacing: Kirigami.Units.smallSpacing
                        Controls.Button { text: amirrorBackend.cameraMode && amirrorBackend.mirrorActive ? amirrorBackend.trKey("mirror_exit_camera") : amirrorBackend.trKey("mirror_phone_camera"); icon.name: "camera-video"; enabled: amirrorBackend.selectedOnline || amirrorBackend.cameraMode; Accessible.name: amirrorBackend.trKey("mirror_phone_camera"); onClicked: amirrorBackend.toggleCameraMode() }
                        Controls.Button { text: amirrorBackend.cameraFacing === "front" ? amirrorBackend.trKey("mirror_camera_front") : amirrorBackend.trKey("mirror_camera_back"); icon.name: "camera-rotate"; enabled: amirrorBackend.cameraMode; Accessible.name: amirrorBackend.trKey("mirror_flip_camera"); onClicked: amirrorBackend.flipCamera() }
                        Controls.Button { text: amirrorBackend.cameraTorch ? amirrorBackend.trKey("mirror_torch_on") : amirrorBackend.trKey("mirror_torch_off"); icon.name: "flashlight-on"; enabled: amirrorBackend.canToggleTorch; Accessible.name: amirrorBackend.trKey("mirror_torch"); onClicked: amirrorBackend.toggleCameraTorch() }
                        Controls.Button { text: amirrorBackend.flexDisplay ? amirrorBackend.trKey("mirror_flex_on") : amirrorBackend.trKey("mirror_flex_vd"); icon.name: "video-display"; enabled: amirrorBackend.selectedOnline; Accessible.name: amirrorBackend.trKey("mirror_flex_vd"); onClicked: amirrorBackend.toggleFlexDisplay() }
                        Controls.Button { text: amirrorBackend.isRecording ? amirrorBackend.trKey("mirror_stop_rec") : amirrorBackend.trKey("mirror_record"); icon.name: amirrorBackend.isRecording ? "media-playback-stop" : "media-record"; enabled: amirrorBackend.mirrorActive || amirrorBackend.isRecording; Accessible.name: amirrorBackend.trKey("mirror_record"); onClicked: amirrorBackend.toggleRecording() }
                        Controls.Button { text: amirrorBackend.trKey("mirror_screenshot"); icon.name: "camera-photo"; enabled: videoSurface.hasFrame || videoSwSurface.hasFrame; Accessible.name: amirrorBackend.trKey("action_screenshot"); onClicked: amirrorBackend.saveScreenshot() }
                        Controls.Button { text: amirrorBackend.trKey("mirror_copy_shot"); icon.name: "edit-copy"; enabled: videoSurface.hasFrame || videoSwSurface.hasFrame; Accessible.name: amirrorBackend.trKey("mirror_copy_screenshot"); onClicked: amirrorBackend.copyScreenshot() }
                    }

                    Controls.Label {
                        Layout.fillWidth: true
                        horizontalAlignment: Text.AlignHCenter
                        wrapMode: Text.WordWrap
                        color: amirrorBackend.darkScheme ? SpinaTokens.darkForegroundSecondary : SpinaTokens.lightForegroundSecondary
                        text: amirrorBackend.trKey("hub_hint_mouse")
                    }

                    Controls.Label {
                        Layout.fillWidth: true
                        horizontalAlignment: Text.AlignHCenter
                        wrapMode: Text.WordWrap
                        color: amirrorBackend.darkScheme ? SpinaTokens.darkForegroundSecondary : SpinaTokens.lightForegroundSecondary
                        text: amirrorBackend.statusText + (amirrorBackend.selectedSerial.length > 0 ? " • " + amirrorBackend.trKey("status_serial_label") + " " + amirrorBackend.selectedSerial : "")
                    }
                }
            }
        }
    }
}
