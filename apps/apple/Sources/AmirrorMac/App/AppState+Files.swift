import AmirrorCoreFFI
import AppKit
import Foundation

extension AppState {
    public var currentRemoteFolderString: String {
        currentRemoteFolder.joined(separator: "/")
    }

    /// Delegates drop classification (`.apk` install vs `/sdcard/Download` push + media scan)
    /// and filename sanitization strictly to Rust `FilesCoordinator` (`files_drop`).
    public func handleDroppedFiles(_ urls: [URL], onDeviceSerial serial: String, displayName: String) {
        let localPaths = urls.filter(\.isFileURL).map(\.path)
        guard !localPaths.isEmpty else {
            statusMessage = "Only local files can be dropped onto aMirror"
            return
        }
        guard let client = coreClient, let adbPath = Self.locateAdbPath() else {
            statusMessage = "Cannot transfer files: core library or adb unavailable"
            return
        }
        statusMessage = "Sending \(localPaths.count) item(s) to \(displayName)…"
        Task.detached { [weak self] in
            let data = try? client.dispatchJSON([
                "op": AmirrorDispatchOp.filesDrop,
                "adb_path": adbPath,
                "port": 5037,
                "serial": serial,
                "paths": localPaths,
            ])
            let obj = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let ok = obj?["ok"] as? Bool ?? false
            let succeeded = (obj?["succeeded"] as? NSNumber)?.intValue ?? 0
            let failed = (obj?["failed"] as? NSNumber)?.intValue ?? 0
            let skipped = (obj?["skipped"] as? NSNumber)?.intValue ?? 0
            let firstErr = ((obj?["results"] as? [[String: Any]]) ?? []).compactMap { $0["error"] as? String }.first
                ?? (obj?["error"] as? String)
            let msg = Self.formatDropOutcome(ok: ok, succeeded: succeeded, failed: failed, skipped: skipped, displayName: displayName, error: firstErr)
            await MainActor.run {
                self?.statusMessage = msg
            }
        }
    }

    public nonisolated static func displayToastText(forKey key: String, params: [String: String] = [:]) -> String {
        switch key {
        case "files.drop.success": return "Sent \(params["succeeded"] ?? "0") item(s)"
        case "files.drop.partial": return "Sent \(params["succeeded"] ?? "0"), skipped \(params["skipped"] ?? "0"), failed \(params["failed"] ?? "0")"
        case "files.drop.failed": return "Transfer failed (\(params["failed"] ?? "0") item(s))"
        case "files.drop.unsupported": return "Skipped \(params["skipped"] ?? "0") unsupported item(s)"
        case "clipboard.image.sent": return "Sent clipboard image"
        case "clipboard.image.failed": return "Clipboard image send failed"
        case "clipboard.error.privacy_blocked": return "Blocked by clipboard privacy policy"
        case "clipboard.error.invalid_png": return "Invalid PNG clipboard image"
        default: return key
        }
    }

    public nonisolated static func formatDropOutcome(ok: Bool, succeeded: Int, failed: Int, skipped: Int, displayName: String, error: String?) -> String {
        var parts: [String] = []
        if succeeded > 0 { parts.append("sent \(succeeded)") }
        if skipped > 0 { parts.append("skipped \(skipped)") }
        if failed > 0 { parts.append("failed \(failed)") }
        let summary = parts.isEmpty ? (ok ? "completed" : "no files transferred") : parts.joined(separator: ", ")
        if let error, !error.isEmpty, failed > 0 { return "Drop to \(displayName): \(summary) — \(error)" }
        return "Drop to \(displayName): \(summary)"
    }

    /// Reads `/sdcard/<folder>` enriched with remote byte sizes directly from Rust `FilesCoordinator`.
    public func refreshRemoteFiles(folder: [String]? = nil) {
        let targetFolder = folder ?? currentRemoteFolder
        currentRemoteFolder = targetFolder
        guard let dev = selectedDevice, dev.online,
              let client = coreClient,
              let adbPath = Self.locateAdbPath() else {
            if remoteFiles.isEmpty { fileStatusMessage = "Connect a device to browse /sdcard" }
            return
        }
        let folderStr = targetFolder.joined(separator: "/")
        fileStatusMessage = "Loading /sdcard/\(folderStr)…"
        Task.detached { [weak self] in
            guard let data = try? client.dispatchJSON([
                "op": AmirrorDispatchOp.filesList,
                "adb_path": adbPath,
                "port": 5037,
                "serial": dev.serial,
                "folder": folderStr,
            ]),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  obj["ok"] as? Bool == true else {
                await MainActor.run { self?.fileStatusMessage = "Could not list /sdcard/\(folderStr)" }
                return
            }
            let rawEntries = (obj["entries"] as? [[String: Any]]) ?? []
            let parsed = rawEntries.compactMap { row -> RemoteFileEntry? in
                guard let name = row["name"] as? String else { return nil }
                return RemoteFileEntry(
                    name: name,
                    directory: row["directory"] as? Bool ?? false,
                    sizeBytes: (row["size_bytes"] as? NSNumber)?.int64Value
                )
            }
            await MainActor.run {
                guard let self else { return }
                self.remoteFiles = parsed
                let c = parsed.count
                self.fileStatusMessage = "\(c) \(c == 1 ? "item" : "items") in /sdcard/\(folderStr)"
            }
        }
    }

    public func promptPullRemoteFile(_ item: RemoteFileEntry) {
        guard let dev = selectedDevice, dev.online else {
            fileStatusMessage = "Connect an online device to pull files"
            return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = item.name
        panel.canCreateDirectories = true
        panel.prompt = "Save"
        panel.message = "Save \(item.name) from \(dev.displayName) (never overwrites existing files)."
        guard panel.runModal() == .OK, let destURL = panel.url else { return }
        enqueuePullFile(remoteName: item.name, destinationURL: destURL)
    }

    public func enqueuePullFile(remoteName: String, destinationURL: URL) {
        guard let dev = selectedDevice, dev.online,
              let client = coreClient,
              let adbPath = Self.locateAdbPath() else {
            fileStatusMessage = "Cannot pull: device, core library, or adb unavailable"
            return
        }
        let folderStr = currentRemoteFolderString
        fileStatusMessage = "Queueing pull for \(remoteName)…"
        Task.detached { [weak self] in
            let data = try? client.dispatchJSON([
                "op": AmirrorDispatchOp.filesQueuePull,
                "adb_path": adbPath,
                "port": 5037,
                "serial": dev.serial,
                "folder": folderStr,
                "remote_name": remoteName,
                "dest_path": destinationURL.path,
                "case_sensitive_dest": false,
            ])
            let obj = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let ok = obj?["ok"] as? Bool ?? false
            ActiveTransferGuard.shared.setWorkerQuitLocked(obj?["quit_locked"] as? Bool ?? false)
            let err = obj?["error"] as? String ?? "pull rejected"
            await MainActor.run {
                self?.fileStatusMessage = ok ? "Pulling \(remoteName)…" : "Pull failed: \(err)"
            }
        }
    }

    public func promptPushLocalFile() {
        guard let dev = selectedDevice, dev.online else {
            fileStatusMessage = "Connect an online device to push files"
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Push"
        panel.message = "Choose a file or folder to push into /sdcard/\(currentRemoteFolderString)."
        guard panel.runModal() == .OK, let sourceURL = panel.url else { return }
        enqueuePushFile(localURL: sourceURL)
    }

    public func enqueuePushFile(localURL: URL) {
        guard let dev = selectedDevice, dev.online,
              let client = coreClient,
              let adbPath = Self.locateAdbPath() else {
            fileStatusMessage = "Cannot push: device, core library, or adb unavailable"
            return
        }
        let folderStr = currentRemoteFolderString
        let name = localURL.lastPathComponent
        fileStatusMessage = "Queueing push for \(name)…"
        Task.detached { [weak self] in
            let data = try? client.dispatchJSON([
                "op": AmirrorDispatchOp.filesQueuePush,
                "adb_path": adbPath,
                "port": 5037,
                "serial": dev.serial,
                "folder": folderStr,
                "local_path": localURL.path,
            ])
            let obj = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let ok = obj?["ok"] as? Bool ?? false
            ActiveTransferGuard.shared.setWorkerQuitLocked(obj?["quit_locked"] as? Bool ?? false)
            let err = obj?["error"] as? String ?? "push rejected"
            await MainActor.run {
                self?.fileStatusMessage = ok ? "Pushing \(name)…" : "Push failed: \(err)"
            }
        }
    }

    public func cancelTransfer(id: String) {
        guard let client = coreClient else { return }
        Task.detached { [weak self] in
            _ = try? client.dispatchJSON(["op": AmirrorDispatchOp.filesQueueCancel, "id": id])
            await MainActor.run { self?.refreshTransferQueueStatus() }
        }
    }

    public func startFilePollingIfNeeded() { refreshTransferQueueStatus() }
    public func stopFilePolling() {}

    func applyFilesSlice(_ dict: [String: Any]) {
        ActiveTransferGuard.shared.setWorkerQuitLocked(dict["quit_locked"] as? Bool ?? false)
        let rawItems = (dict["items"] as? [[String: Any]]) ?? []
        let rows = rawItems.compactMap { Self.decodeTransferRow($0) }
        let wasActive = fileTransferQueue.contains(where: \.isActive)
        let prevCompleted = Set(fileTransferQueue.filter { $0.state == "completed" }.map(\.id))
        let newCompleted = Set(rows.filter { $0.state == "completed" }.map(\.id))
        fileTransferQueue = rows
        if (wasActive && !rows.contains(where: \.isActive)) || !newCompleted.subtracting(prevCompleted).isEmpty {
            refreshRemoteFiles()
        }
    }

    public func refreshTransferQueueStatus() {
        guard let client = coreClient else { return }
        Task.detached { [weak self] in
            guard let data = try? client.dispatchJSON(["op": AmirrorDispatchOp.filesQueueStatus]),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  obj["ok"] as? Bool == true else { return }
            ActiveTransferGuard.shared.setWorkerQuitLocked(obj["quit_locked"] as? Bool ?? false)
            let rows = ((obj["items"] as? [[String: Any]]) ?? []).compactMap { Self.decodeTransferRow($0) }
            await MainActor.run { self?.fileTransferQueue = rows }
        }
    }

    public nonisolated static func decodeTransferRow(_ dict: [String: Any]) -> FileTransferRow? {
        guard let id = dict["id"] as? String,
              let direction = dict["direction"] as? String,
              let name = dict["name"] as? String else { return nil }
        let statusObj = dict["status"] as? [String: Any]
        let state = (dict["state"] as? String) ?? (statusObj?["state"] as? String) ?? "queued"
        let reason = (dict["failure_reason"] as? String) ?? (statusObj?["reason"] as? String)
        return FileTransferRow(
            id: id, direction: direction, name: name,
            remoteFolder: dict["remote_folder"] as? String ?? "",
            localPath: dict["local_path"] as? String ?? "",
            totalBytes: (dict["total_bytes"] as? NSNumber)?.uint64Value ?? 0,
            transferredBytes: (dict["transferred_bytes"] as? NSNumber)?.uint64Value ?? 0,
            state: state, failureReason: reason
        )
    }

    /// Runs a real `files_queue_pull` for Finder `NSFilePromiseProvider` (`commit_no_overwrite`
    /// runs atomically inside Rust `amirror-files::worker`).
    public nonisolated static func performFilePromisePull(
        client: AmirrorCoreClient,
        adbPath: String,
        serial: String,
        folder: String,
        remoteName: String,
        destinationURL: URL,
        timeoutSeconds: TimeInterval = 300
    ) throws {
        ActiveTransferGuard.shared.beginPromiseDownload()
        defer { ActiveTransferGuard.shared.endPromiseDownload() }
        let qData = try client.dispatchJSON([
            "op": AmirrorDispatchOp.filesQueuePull,
            "adb_path": adbPath, "port": 5037, "serial": serial,
            "folder": folder, "remote_name": remoteName,
            "dest_path": destinationURL.path, "case_sensitive_dest": false,
        ])
        guard let qObj = (try? JSONSerialization.jsonObject(with: qData)) as? [String: Any],
              qObj["ok"] as? Bool == true,
              let jobId = qObj["id"] as? String else {
            let err = (try? JSONSerialization.jsonObject(with: qData) as? [String: Any])?["error"] as? String
            throw NSError(domain: "local.adbmirror.files", code: -1, userInfo: [NSLocalizedDescriptionKey: err ?? "Could not enqueue pull for \(remoteName)"])
        }
        ActiveTransferGuard.shared.setWorkerQuitLocked(qObj["quit_locked"] as? Bool ?? true)
        var cancelledTimedOutJob = false
        defer {
            let agg = (try? client.dispatchJSON(["op": AmirrorDispatchOp.filesQueueStatus]))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let stillLocked: Bool
            if cancelledTimedOutJob, let items = agg?["items"] as? [[String: Any]] {
                stillLocked = items.compactMap { decodeTransferRow($0) }.contains { $0.id != jobId && $0.isActive }
            } else {
                stillLocked = agg?["quit_locked"] as? Bool ?? false
            }
            ActiveTransferGuard.shared.setWorkerQuitLocked(stillLocked)
        }
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            let sData = try client.dispatchJSON(["op": AmirrorDispatchOp.filesQueueStatus, "id": jobId])
            if let sObj = (try? JSONSerialization.jsonObject(with: sData)) as? [String: Any],
               let item = sObj["item"] as? [String: Any],
               let row = decodeTransferRow(item) {
                switch row.state {
                case "completed": return
                case "failed": throw NSError(domain: "local.adbmirror.files", code: -2, userInfo: [NSLocalizedDescriptionKey: row.failureReason ?? "Pull failed"])
                case "cancelled": throw NSError(domain: "local.adbmirror.files", code: -3, userInfo: [NSLocalizedDescriptionKey: "Pull cancelled"])
                default: break
                }
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        let cData = try? client.dispatchJSON(["op": AmirrorDispatchOp.filesQueueCancel, "id": jobId])
        let cancelled = (cData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["cancelled"] as? Bool) ?? false
        cancelledTimedOutJob = cancelled
        if !cancelled {
            let fData = try? client.dispatchJSON(["op": AmirrorDispatchOp.filesQueueStatus, "id": jobId])
            if let fItem = (fData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["item"] as? [String: Any]),
               decodeTransferRow(fItem)?.state == "completed" {
                return
            }
            if FileManager.default.fileExists(atPath: destinationURL.path) { return }
        }
        throw NSError(domain: "local.adbmirror.files", code: -4, userInfo: [NSLocalizedDescriptionKey: "Pull timed out for \(remoteName)"])
    }
}
