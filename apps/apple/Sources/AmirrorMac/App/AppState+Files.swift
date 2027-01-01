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
        let nonFileCount = urls.count - localPaths.count
        guard !localPaths.isEmpty else {
            statusMessage = "Only local files can be dropped onto aMirror"
            return
        }
        guard let client = coreClient, let adbPath = Self.locateAdbPath() else {
            statusMessage = "Cannot transfer files: core library or adb unavailable"
            return
        }
        statusMessage = "Sending \(localPaths.count) item(s) to \(displayName)…"
        Task { @MainActor [weak self] in
            let msg: String = await Task.detached {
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
                let skipped = ((obj?["skipped"] as? NSNumber)?.intValue ?? 0) + nonFileCount
                let firstErr = ((obj?["results"] as? [[String: Any]]) ?? []).compactMap { $0["error"] as? String }.first
                    ?? (obj?["error"] as? String)
                return Self.formatDropOutcome(ok: ok, succeeded: succeeded, failed: failed, skipped: skipped, displayName: displayName, error: firstErr)
            }.value
            self?.statusMessage = msg
        }
    }

    public nonisolated static func displayToastText(forKey key: String, params: [String: String] = [:]) -> String {
        let s = params["succeeded"] ?? "0"; let f = params["failed"] ?? "0"; let k = params["skipped"] ?? "0"
        return ["files.drop.success": "Sent \(s) item(s)", "files.drop.partial": "Sent \(s), skipped \(k), failed \(f)",
                "files.drop.failed": "Transfer failed (\(f) item(s))", "files.drop.unsupported": "Skipped \(k) unsupported item(s)",
                "clipboard.image.sent": "Sent clipboard image", "clipboard.image.failed": "Clipboard image send failed",
                "clipboard.error.privacy_blocked": "Blocked by clipboard privacy policy", "clipboard.error.invalid_png": "Invalid PNG clipboard image"][key] ?? key
    }

    public nonisolated static func countNonFileDropURLs(_ urls: [URL]) -> Int {
        urls.reduce(0) { $0 + ($1.isFileURL ? 0 : 1) }
    }

    public nonisolated static func applyQuitLockFromResponse(_ obj: [String: Any]?, ok: Bool) {
        guard let obj else {
            if ok { ActiveTransferGuard.shared.setWorkerQuitLocked(true) }
            return
        }
        let rev = (obj["queue_rev"] as? NSNumber)?.uint64Value
        if let ql = obj["quit_locked"] as? Bool {
            ActiveTransferGuard.shared.setWorkerQuitLocked(ql, rev: rev)
        } else if ok {
            ActiveTransferGuard.shared.setWorkerQuitLocked(true, rev: rev)
        }
        // Fail closed when enqueue failed without an authoritative quit_locked field.
    }

    public nonisolated static func formatDropOutcome(ok: Bool, succeeded: Int, failed: Int, skipped: Int, displayName: String, error: String?) -> String {
        let parts = [(succeeded, "sent"), (skipped, "skipped"), (failed, "failed")].filter { $0.0 > 0 }.map { "\($0.1) \($0.0)" }
        let summary = parts.isEmpty ? (ok ? "completed" : "no files transferred") : parts.joined(separator: ", ")
        return (failed > 0 ? error.flatMap { $0.isEmpty ? nil : " — \($0)" } : nil).map { "Drop to \(displayName): \(summary)\($0)" } ?? "Drop to \(displayName): \(summary)"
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
        Task { @MainActor [weak self] in
            let parsed: [RemoteFileEntry]? = await Task.detached {
                guard let data = try? client.dispatchJSON([
                    "op": AmirrorDispatchOp.filesList,
                    "adb_path": adbPath,
                    "port": 5037,
                    "serial": dev.serial,
                    "folder": folderStr,
                ]),
                      let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      obj["ok"] as? Bool == true else {
                    return nil
                }
                return ((obj["entries"] as? [[String: Any]]) ?? []).compactMap { row -> RemoteFileEntry? in
                    guard let name = row["name"] as? String else { return nil }
                    return RemoteFileEntry(
                        name: name,
                        directory: row["directory"] as? Bool ?? false,
                        sizeBytes: (row["size_bytes"] as? NSNumber)?.int64Value
                    )
                }
            }.value
            guard let self else { return }
            guard let parsed else {
                self.fileStatusMessage = SpinaStrings.tr("files_list_failed_fmt").replacingOccurrences(of: "{path}", with: "/sdcard/\(folderStr)")
                return
            }
            self.remoteFiles = parsed
            self.fileStatusMessage = SpinaStrings.tr("files_item_count_fmt")
                .replacingOccurrences(of: "{count}", with: "\(parsed.count)")
                .replacingOccurrences(of: "{path}", with: "/sdcard/\(folderStr)")
        }
    }

    public func promptPullRemoteFile(_ item: RemoteFileEntry) {
        guard let dev = selectedDevice, dev.online else {
            fileStatusMessage = SpinaStrings.tr("files_connect_to_pull")
            return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = item.name
        panel.canCreateDirectories = true
        panel.prompt = SpinaStrings.tr("files_save_prompt")
        panel.message = "\(item.name) — \(dev.displayName)"
        guard panel.runModal() == .OK, let destURL = panel.url else { return }
        enqueuePullFile(remoteName: item.name, destinationURL: destURL)
    }

    public func enqueuePullFile(remoteName: String, destinationURL: URL) {
        guard let dev = selectedDevice, dev.online,
              let client = coreClient,
              let adbPath = Self.locateAdbPath() else {
            fileStatusMessage = SpinaStrings.tr("files_pull_unavailable")
            return
        }
        let folderStr = currentRemoteFolderString
        fileStatusMessage = "Queueing pull for \(remoteName)…"
        Task { @MainActor [weak self] in
            let msg: String = await Task.detached {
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
                Self.applyQuitLockFromResponse(obj, ok: ok)
                let err = obj?["error"] as? String ?? "pull rejected"
                return ok ? "Pulling \(remoteName)…" : "Pull failed: \(err)"
            }.value
            self?.fileStatusMessage = msg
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
        Task { @MainActor [weak self] in
            let msg: String = await Task.detached {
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
                Self.applyQuitLockFromResponse(obj, ok: ok)
                let err = obj?["error"] as? String ?? "push rejected"
                return ok ? "Pushing \(name)…" : "Push failed: \(err)"
            }.value
            self?.fileStatusMessage = msg
        }
    }

    public func cancelTransfer(id: String) {
        guard let client = coreClient else { return }
        Task { @MainActor [weak self] in
            await Task.detached {
                _ = try? client.dispatchJSON(["op": AmirrorDispatchOp.filesQueueCancel, "id": id])
            }.value
            self?.refreshTransferQueueStatus()
        }
    }

    public func startFilePollingIfNeeded() { refreshTransferQueueStatus() }
    public func stopFilePolling() {}

    func applyFilesSlice(_ dict: [String: Any], rev: UInt64? = nil) {
        if let ql = dict["quit_locked"] as? Bool {
            ActiveTransferGuard.shared.setWorkerQuitLocked(ql, rev: rev)
        }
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
        Task { @MainActor [weak self] in
            let rows: [FileTransferRow]? = await Task.detached {
                guard let data = try? client.dispatchJSON(["op": AmirrorDispatchOp.filesQueueStatus]),
                      let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      obj["ok"] as? Bool == true else { return nil }
                Self.applyQuitLockFromResponse(obj, ok: false)
                return ((obj["items"] as? [[String: Any]]) ?? []).compactMap { Self.decodeTransferRow($0) }
            }.value
            if let rows { self?.fileTransferQueue = rows }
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
        let qRev = (qObj["queue_rev"] as? NSNumber)?.uint64Value
        ActiveTransferGuard.shared.setWorkerQuitLocked(qObj["quit_locked"] as? Bool ?? true, rev: qRev)
        defer {
            let agg = (try? client.dispatchJSON(["op": AmirrorDispatchOp.filesQueueStatus]))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let aggRev = (agg?["queue_rev"] as? NSNumber)?.uint64Value
            if let ql = agg?["quit_locked"] as? Bool {
                ActiveTransferGuard.shared.setWorkerQuitLocked(ql, rev: aggRev)
            }
            // If status poll failed, preserve current guard state rather than clobbering a newer MainActor clear.
        }
        func waitForTerminal(until end: Date) throws -> Bool {
            while Date() < end {
                let sObj = (try? client.dispatchJSON(["op": AmirrorDispatchOp.filesQueueStatus, "id": jobId]))
                    .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                if let item = sObj?["item"] as? [String: Any], let row = decodeTransferRow(item) {
                    if row.state == "completed" { return true }
                    if row.state == "failed" { throw NSError(domain: "local.adbmirror.files", code: -2, userInfo: [NSLocalizedDescriptionKey: row.failureReason ?? "Pull failed"]) }
                    if row.state == "cancelled" { throw NSError(domain: "local.adbmirror.files", code: -3, userInfo: [NSLocalizedDescriptionKey: "Pull cancelled"]) }
                }
                Thread.sleep(forTimeInterval: 0.1)
            }
            return false
        }
        if try waitForTerminal(until: Date().addingTimeInterval(timeoutSeconds)) { return }
        let cData = try? client.dispatchJSON(["op": AmirrorDispatchOp.filesQueueCancel, "id": jobId])
        let cancelled = (cData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["cancelled"] as? Bool) ?? false
        if !cancelled, try waitForTerminal(until: Date().addingTimeInterval(30)) { return }
        throw NSError(domain: "local.adbmirror.files", code: -4, userInfo: [NSLocalizedDescriptionKey: "Pull timed out for \(remoteName)"])
    }
}
