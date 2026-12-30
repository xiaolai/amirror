import AmirrorCoreFFI
import AppKit
import Foundation
import Observation

public struct AndroidDeviceRow: Identifiable, Hashable, Sendable {
    public let id: String
    public let serial: String
    public let displayName: String
    public let transportLabel: String
    public let online: Bool
    public let resolution: String
}

@Observable
@MainActor
public final class AppState {
    public var devices: [AndroidDeviceRow] = []
    public var selectedDeviceId: String?
    public var showInspector = true
    public var activeMirrorSerial: String?
    public var statusMessage = "No Android device connected"
    public var coreStatus = "Initializing"

    // Settings seeded from SpinaDefaults
    public var videoQuality: String = SpinaDefaults.mirrorVideoQuality
    public var targetFps: Int = SpinaDefaults.mirrorFps
    public var audioEnabled: Bool = SpinaDefaults.mirrorAudioEnabled
    public var autoReconnect: Bool = SpinaDefaults.mirrorAutoReconnect
    public var keepScreenAwake: Bool = SpinaDefaults.mirrorKeepPhoneScreenAwake
    public var clipboardSyncMode: String = SpinaDefaults.mirrorClipboardSyncMode
    public var keepRunningInTray: Bool = SpinaDefaults.appKeepRunningInTray

    public let coreClient: AmirrorCoreClient?
    private var mirrorWindow: MirrorWindowController?

    public init(coreClient: AmirrorCoreClient? = nil) {
        if let coreClient {
            self.coreClient = coreClient
            self.coreStatus = "Core ABI v\(coreClient.kernelAbiVersion) / Media v\(coreClient.mediaAbiVersion)"
        } else {
            do {
                let loaded = try AmirrorCoreClient()
                self.coreClient = loaded
                self.coreStatus = "Core ABI v\(loaded.kernelAbiVersion) / Media v\(loaded.mediaAbiVersion)"
            } catch {
                self.coreClient = nil
                self.coreStatus = "Core library unavailable"
            }
        }
    }

    public var selectedDevice: AndroidDeviceRow? {
        devices.first { $0.id == selectedDeviceId }
    }

    public func refreshDevices() {
        statusMessage = devices.isEmpty ? "No Android device connected" : "\(devices.count) device(s) ready"
    }

    public func startMirroring(_ device: AndroidDeviceRow) {
        guard let client = coreClient else {
            statusMessage = "Cannot mirror: libamirror_core.dylib unavailable."
            return
        }
        let controller = MirrorWindowController(title: device.displayName, client: client)
        controller.onClose = { [weak self] in
            self?.activeMirrorSerial = nil
            self?.mirrorWindow = nil
        }
        mirrorWindow = controller
        activeMirrorSerial = device.serial
        controller.showWindow(nil)
        NSApp.activate()
    }

    public func handleMenuCommand(_ id: MenuCommandID) {
        switch id {
        case .reconnectDevice:
            refreshDevices()
        case .disconnectDevice:
            mirrorWindow?.close()
            _ = coreClient?.stopSession()
        case .zoomIn:
            mirrorWindow?.applyZoom(.zoomIn)
        case .zoomOut:
            mirrorWindow?.applyZoom(.zoomOut)
        case .actualSize:
            mirrorWindow?.applyZoom(.actualSize)
        case .fitWindow:
            mirrorWindow?.applyZoom(.fit)
        case .alwaysOnTop:
            mirrorWindow?.togglePin()
        case .screenOff:
            _ = coreClient?.setScreenPower(on: false)
        case .screenOn:
            _ = coreClient?.setScreenPower(on: true)
        case .getClipboard:
            _ = coreClient?.getClipboard()
        default:
            break
        }
    }
}
