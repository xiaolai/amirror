import Foundation
import Observation

@MainActor @Observable
final class DeviceCatalog {
    var devices: [MirrorDevice] = []
    var scanned = false
    var isScanning = false
    var scanError: String?
    var clipboardIssue: String?
    var presentConnectSheet = false
    @ObservationIgnored var onDevicesUpdated: (([MirrorDevice]) -> Void)?
    private let sessions: MirrorSessions

    init(sessions: MirrorSessions) { self.sessions = sessions }

    func onlineDevice(_ id: String?) -> MirrorDevice? {
        guard scanError == nil else { return nil }
        return devices.first { $0.id == id && $0.online }
    }

    func menuName(for device: MirrorDevice) -> String {
        let duplicate = devices.contains { $0.online && $0.name == device.name && $0.id != device.id }
        return duplicate ? "\(device.name) · \(device.detail)" : device.name
    }

    func refresh() async {
        guard !isScanning else { return }
        isScanning = true
        defer {
            scanned = true
            isScanning = false
        }
        do {
            let snapshot = try await DeviceDiscovery.scanSnapshot()
            guard !Task.isCancelled else { return }
            // Re-apply dedup_select_transport on @MainActor against live active/pinned transports at commit time.
            let updated = snapshot.resolve(
                activeTransportSerials: sessions.activeTransportSerials,
                pinnedTransportSerials: sessions.pinnedTransportSerials
            )
            devices = updated
            sessions.sync(updated)
            onDevicesUpdated?(updated)
            scanError = nil
        } catch {
            if !Task.isCancelled {
                sessions.updateADBDiscovery([])
                onDevicesUpdated?([])
                scanError = error.localizedDescription
            }
        }
    }
}
