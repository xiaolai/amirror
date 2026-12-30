import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as Controls
import org.kde.kirigami as Kirigami
import app.amirror.tokens

Kirigami.ApplicationWindow {
    id: root

    title: "amirror"
    width: initialWindowWidth
    height: initialWindowHeight
    minimumWidth: Kirigami.Units.gridUnit * 22
    minimumHeight: Kirigami.Units.gridUnit * 20

    Kirigami.Theme.inherit: false
    Kirigami.Theme.colorSet: Kirigami.Theme.Window
    Kirigami.Theme.backgroundColor: amirrorBackend.darkScheme ? SpinaTokens.darkBackground : SpinaTokens.lightSurface
    Kirigami.Theme.alternateBackgroundColor: amirrorBackend.darkScheme ? SpinaTokens.darkSurface : SpinaTokens.lightBackground
    Kirigami.Theme.textColor: amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground
    Kirigami.Theme.disabledTextColor: amirrorBackend.darkScheme ? SpinaTokens.darkForegroundSecondary : SpinaTokens.lightForegroundSecondary
    Kirigami.Theme.highlightColor: amirrorBackend.darkScheme ? SpinaTokens.darkAccent : SpinaTokens.lightAccent
    Kirigami.Theme.highlightedTextColor: amirrorBackend.darkScheme ? SpinaTokens.darkOnAccent : SpinaTokens.lightOnAccent
    Kirigami.Theme.positiveTextColor: amirrorBackend.darkScheme ? SpinaTokens.darkSuccess : SpinaTokens.lightSuccess
    Kirigami.Theme.neutralTextColor: amirrorBackend.darkScheme ? SpinaTokens.darkWarning : SpinaTokens.lightWarning
    Kirigami.Theme.negativeTextColor: amirrorBackend.darkScheme ? SpinaTokens.darkDanger : SpinaTokens.lightDanger

    palette.window: amirrorBackend.darkScheme ? SpinaTokens.darkBackground : SpinaTokens.lightSurface
    palette.windowText: amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground
    palette.base: amirrorBackend.darkScheme ? SpinaTokens.darkSurface : SpinaTokens.lightBackground
    palette.alternateBase: amirrorBackend.darkScheme ? SpinaTokens.darkSurfaceElevated : SpinaTokens.lightSurface
    palette.text: amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground
    palette.button: amirrorBackend.darkScheme ? SpinaTokens.darkSurfaceElevated : SpinaTokens.lightSurfaceElevated
    palette.buttonText: amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground
    palette.highlight: amirrorBackend.darkScheme ? SpinaTokens.darkAccent : SpinaTokens.lightAccent
    palette.highlightedText: amirrorBackend.darkScheme ? SpinaTokens.darkOnAccent : SpinaTokens.lightOnAccent

    globalDrawer: Kirigami.GlobalDrawer {
        id: navDrawer
        isMenu: false
        modal: !root.wideScreen
        collapsible: false
        width: Kirigami.Units.gridUnit * 12

        Kirigami.Theme.inherit: false
        Kirigami.Theme.colorSet: Kirigami.Theme.View
        Kirigami.Theme.backgroundColor: amirrorBackend.darkScheme ? SpinaTokens.darkSurface : SpinaTokens.lightBackground
        Kirigami.Theme.textColor: amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground
        Kirigami.Theme.highlightColor: amirrorBackend.darkScheme ? SpinaTokens.darkAccent : SpinaTokens.lightAccent
        Kirigami.Theme.highlightedTextColor: amirrorBackend.darkScheme ? SpinaTokens.darkOnAccent : SpinaTokens.lightOnAccent

        background: Rectangle {
            color: amirrorBackend.darkScheme ? SpinaTokens.darkSurface : SpinaTokens.lightBackground
            Rectangle {
                anchors.top: parent.top
                anchors.bottom: parent.bottom
                anchors.right: parent.right
                width: 1
                color: amirrorBackend.darkScheme ? SpinaTokens.darkBorder : SpinaTokens.lightBorder
            }
        }

        header: RowLayout {
            Layout.fillWidth: true
            spacing: Kirigami.Units.smallSpacing

            Kirigami.Icon {
                source: "smartphone"
                implicitWidth: Kirigami.Units.iconSizes.smallMedium
                implicitHeight: Kirigami.Units.iconSizes.smallMedium
                color: amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground
            }

            Controls.Label {
                text: "amirror"
                font.bold: true
                color: amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground
                Layout.fillWidth: true
            }
        }

        topContent: [
            Controls.ItemDelegate {
                readonly property bool isActive: pageStack.currentItem && pageStack.currentItem.objectName === "devicesPage"
                Layout.fillWidth: true
                text: "Devices"
                Accessible.name: "Devices"
                onClicked: pageStack.replace(devicesComponent)
                background: Rectangle {
                    radius: Kirigami.Units.cornerRadius
                    color: parent.isActive
                        ? (amirrorBackend.darkScheme ? SpinaTokens.darkAccent : SpinaTokens.lightAccent)
                        : "transparent"
                }
                contentItem: RowLayout {
                    spacing: Kirigami.Units.smallSpacing
                    Kirigami.Icon {
                        source: "smartphone"
                        implicitWidth: Kirigami.Units.iconSizes.small
                        implicitHeight: Kirigami.Units.iconSizes.small
                        color: parent.parent.isActive
                            ? (amirrorBackend.darkScheme ? SpinaTokens.darkOnAccent : SpinaTokens.lightOnAccent)
                            : (amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground)
                    }
                    Controls.Label {
                        text: "Devices"
                        Layout.fillWidth: true
                        color: parent.parent.isActive
                            ? (amirrorBackend.darkScheme ? SpinaTokens.darkOnAccent : SpinaTokens.lightOnAccent)
                            : (amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground)
                    }
                }
            },
            Controls.ItemDelegate {
                readonly property bool isActive: pageStack.currentItem && pageStack.currentItem.objectName === "settingsPage"
                Layout.fillWidth: true
                text: "Settings"
                Accessible.name: "Settings"
                onClicked: pageStack.replace(settingsComponent)
                background: Rectangle {
                    radius: Kirigami.Units.cornerRadius
                    color: parent.isActive
                        ? (amirrorBackend.darkScheme ? SpinaTokens.darkAccent : SpinaTokens.lightAccent)
                        : "transparent"
                }
                contentItem: RowLayout {
                    spacing: Kirigami.Units.smallSpacing
                    Kirigami.Icon {
                        source: "configure"
                        implicitWidth: Kirigami.Units.iconSizes.small
                        implicitHeight: Kirigami.Units.iconSizes.small
                        color: parent.parent.isActive
                            ? (amirrorBackend.darkScheme ? SpinaTokens.darkOnAccent : SpinaTokens.lightOnAccent)
                            : (amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground)
                    }
                    Controls.Label {
                        text: "Settings"
                        Layout.fillWidth: true
                        color: parent.parent.isActive
                            ? (amirrorBackend.darkScheme ? SpinaTokens.darkOnAccent : SpinaTokens.lightOnAccent)
                            : (amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground)
                    }
                }
            },
            Controls.ItemDelegate {
                Layout.fillWidth: true
                text: "Refresh"
                Accessible.name: "Refresh devices"
                onClicked: {
                    amirrorBackend.refreshDevices()
                    root.showPassiveNotification("Refreshed device list")
                }
                background: Rectangle {
                    color: "transparent"
                }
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
                        Layout.fillWidth: true
                        color: amirrorBackend.darkScheme ? SpinaTokens.darkForeground : SpinaTokens.lightForeground
                    }
                }
            }
        ]

        actions: []
    }

    pageStack.globalToolBar.style: Kirigami.ApplicationHeaderStyle.None

    pageStack.initialPage: initialPageName === "settings" ? settingsComponent : devicesComponent

    Component {
        id: devicesComponent
        DevicesPage {}
    }

    Component {
        id: settingsComponent
        SettingsPage {}
    }

    Connections {
        target: amirrorBackend
        function onNotificationRequested(message) {
            root.showPassiveNotification(message)
        }
    }
}
