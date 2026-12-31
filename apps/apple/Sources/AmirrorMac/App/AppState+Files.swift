import AmirrorCoreFFI
import AppKit
import Foundation

public enum MirrorDropAction: Equatable, Sendable {
    case installApk(URL)
    case pushFile(URL, remoteName: String)
    case reject(String)
}

/// Safe classification, filename sanitization, and POSIX shell quoting for mirror-window drops.
public enum MirrorDropHelper {
    private static let unreservedUriBytes: Set<UInt8> = Set(
        Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~".utf8)
    )

    public static func shellSingleQuote(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    public static func sanitizeRemoteFilename(_ raw: String) -> String {
        let leaf = raw.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
        var cleaned = ""
        cleaned.reserveCapacity(leaf.count)
        for scalar in leaf.unicodeScalars {
            let v = scalar.value
            if v <= 0x1F || v == 0x7F || scalar == "/" || scalar == "\\" {
                cleaned.append("_")
            } else {
                cleaned.unicodeScalars.append(scalar)
            }
        }
        cleaned = cleaned.replacingOccurrences(of: "..", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix(".") {
            cleaned.removeFirst()
        }
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty || cleaned.allSatisfy({ $0 == "." || $0 == "_" }) {
            return "dropped-file"
        }
        if cleaned.utf8.count > 200 {
            let ext = (cleaned as NSString).pathExtension
            let suffix = ext.isEmpty || ext.utf8.count > 24 ? "" : ".\(ext)"
            let budget = max(1, 200 - suffix.utf8.count)
            var base = ""
            for ch in (ext.isEmpty ? cleaned : (cleaned as NSString).deletingPathExtension) {
                let next = String(ch)
                if base.utf8.count + next.utf8.count > budget { break }
                base.append(ch)
            }
            cleaned = base.isEmpty ? "dropped-file\(suffix)" : "\(base)\(suffix)"
        }
        return cleaned
    }

    public static func fileURI(forRemotePath remotePath: String) -> String {
        var encoded = "file://"
        for byte in remotePath.utf8 {
            if byte == 0x2F || unreservedUriBytes.contains(byte) {
                encoded.append(Character(UnicodeScalar(byte)))
            } else {
                encoded.append(String(format: "%%%02X", byte))
            }
        }
        return encoded
    }

    public static func mediaScanArgs(serial: String, remotePath: String) -> [String] {
        let uri = fileURI(forRemotePath: remotePath)
        return [
            "-s", serial, "shell",
            "am", "broadcast",
            "-a", "android.intent.action.MEDIA_SCANNER_SCAN_FILE",
            "-d", shellSingleQuote(uri),
        ]
    }

    public static func classify(
        urls: [URL],
        isDirectory: (URL) -> Bool = { url in
            (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }
    ) -> [MirrorDropAction] {
        urls.map { url in
            guard url.isFileURL else {
                return .reject("Only local files can be dropped onto aMirror")
            }
            if isDirectory(url) {
                return .reject("Folders aren't supported here — drop individual files or use Files…")
            }
            if url.pathExtension.lowercased() == "apk" {
                return .installApk(url)
            }
            return .pushFile(url, remoteName: sanitizeRemoteFilename(url.lastPathComponent))
        }
    }
}

extension AppState {
    public func handleDroppedFiles(_ urls: [URL], onDeviceSerial serial: String, displayName: String) {
        let actions = MirrorDropHelper.classify(urls: urls)
        guard !actions.isEmpty else { return }
        let validActions = actions.filter {
            if case .reject = $0 { return false }
            return true
        }
        let rejects = actions.compactMap { action -> String? in
            if case let .reject(reason) = action { return reason }
            return nil
        }
        guard !validActions.isEmpty else {
            statusMessage = rejects.first ?? "Unsupported item dropped"
            return
        }
        guard let client = coreClient, let adbPath = Self.locateAdbPath() else {
            statusMessage = "Cannot transfer files: core library or adb unavailable"
            return
        }
        let skippedSuffix = rejects.isEmpty ? "" : " (\(rejects.count) skipped)"
        Task.detached { [weak self] in
            var successes: [String] = []
            var failures: [String] = []
            for action in validActions {
                switch action {
                case let .installApk(url):
                    await MainActor.run {
                        self?.statusMessage = "Installing \(url.lastPathComponent) on \(displayName)…"
                    }
                    do {
                        let res = try client.adbExec(
                            adbPath: adbPath,
                            args: ["-s", serial, "install", "-r", url.path],
                            timeoutMs: 120_000,
                            maxBytes: 256 * 1024
                        )
                        let out = String(decoding: res.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                        let err = String(decoding: res.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                        if res.ok, res.status == 0 {
                            successes.append("Installed \(url.lastPathComponent) on \(displayName)")
                        } else {
                            let detail = res.error ?? (err.isEmpty ? (out.isEmpty ? "exit \(res.status ?? -1)" : out) : err)
                            failures.append("Install failed for \(url.lastPathComponent): \(detail)")
                        }
                    } catch {
                        failures.append("Install failed for \(url.lastPathComponent): \(error.localizedDescription)")
                    }
                case let .pushFile(url, remoteName):
                    let remotePath = "/sdcard/Download/\(remoteName)"
                    await MainActor.run {
                        self?.statusMessage = "Sending \(remoteName) to \(displayName)…"
                    }
                    do {
                        let res = try client.adbExec(
                            adbPath: adbPath,
                            args: ["-s", serial, "push", url.path, remotePath],
                            timeoutMs: 120_000,
                            maxBytes: 256 * 1024
                        )
                        guard res.ok, res.status == 0 else {
                            let err = String(decoding: res.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                            let out = String(decoding: res.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                            let detail = res.error ?? (err.isEmpty ? (out.isEmpty ? "exit \(res.status ?? -1)" : out) : err)
                            failures.append("Send failed for \(remoteName): \(detail)")
                            continue
                        }
                        let scan = try? client.adbExec(
                            adbPath: adbPath,
                            args: MirrorDropHelper.mediaScanArgs(serial: serial, remotePath: remotePath),
                            timeoutMs: 10_000,
                            maxBytes: 64 * 1024
                        )
                        if let scan, scan.ok, scan.status == 0 {
                            successes.append("Sent \(remoteName) to Download on \(displayName)")
                        } else {
                            successes.append("Sent \(remoteName) to Download (media scan pending)")
                        }
                    } catch {
                        failures.append("Send failed for \(remoteName): \(error.localizedDescription)")
                    }
                case .reject:
                    continue
                }
            }
            let summary: String
            if let firstFailure = failures.first {
                summary = successes.isEmpty && failures.count == 1
                    ? firstFailure
                    : "\(firstFailure) (\(successes.count) succeeded, \(failures.count) failed)"
            } else {
                summary = successes.count == 1
                    ? successes[0]
                    : "Sent \(successes.count) items to \(displayName)"
            }
            let finalMessage = "\(summary)\(skippedSuffix)"
            await MainActor.run {
                self?.statusMessage = finalMessage
            }
        }
    }

    public var currentRemoteFolderString: String {
        currentRemoteFolder.joined(separator: "/")
    }

    private nonisolated static func shellSingleQuote(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    private nonisolated static func containedSizeScript(for folder: [String], names: [String]) -> String {
        var script = "root=$(cd -P /sdcard && pwd -P) && cur=\"$root\" || exit 1\n"
        for seg in folder {
            let q = shellSingleQuote(seg)
            script += "next=\"$cur/\"\(q)\n[ ! -L \"$next\" ] || exit 1\ncur=\"$next\"\n"
        }
        script += "cd -P \"$cur\" || exit 1\ncase \"$PWD/\" in \"$root/\"*) ;; *) exit 1;; esac\n"
        for name in names {
            let q = shellSingleQuote(name)
            script += "if [ ! -L \(q) ] && [ -f \(q) ]; then sz=$(stat -c '%s' \(q) 2>/dev/null || wc -c < \(q) 2>/dev/null || echo ''); printf '%s\\t%s\\0' \(q) \"$sz\"; fi\n"
        }
        return script
    }

    private nonisolated static func parseRemoteSizes(_ data: Data) -> [String: Int64] {
        var map: [String: Int64] = [:]
        for slice in data.split(separator: 0) {
            let line = String(decoding: slice, as: UTF8.self)
            guard let tab = line.lastIndex(of: "\t") else { continue }
            let name = String(line[..<tab])
            let sizeStr = line[line.index(after: tab)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if let bytes = Int64(sizeStr), bytes >= 0 {
                map[name] = bytes
            }
        }
        return map
    }

    public func refreshRemoteFiles(folder: [String]? = nil) {
        let targetFolder = folder ?? currentRemoteFolder
        currentRemoteFolder = targetFolder
        guard let dev = selectedDevice, dev.online,
              let client = coreClient,
              let adbPath = Self.locateAdbPath() else {
            if remoteFiles.isEmpty {
                fileStatusMessage = "Connect a device to browse /sdcard"
            }
            return
        }
        let folderStr = targetFolder.joined(separator: "/")
        fileStatusMessage = "Loading /sdcard/\(folderStr)…"
        Task.detached { [weak self] in
            guard let data = try? client.dispatchJSON([
                "op": "files_list",
                "adb_path": adbPath,
                "port": 5037,
                "serial": dev.serial,
                "folder": folderStr,
            ]),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  obj["ok"] as? Bool == true else {
                await MainActor.run {
                    self?.fileStatusMessage = "Could not list /sdcard/\(folderStr)"
                }
                return
            }
            let rawEntries = (obj["entries"] as? [[String: Any]]) ?? []
            var parsed: [RemoteFileEntry] = rawEntries.compactMap { row in
                guard let name = row["name"] as? String else { return nil }
                return RemoteFileEntry(name: name, directory: row["directory"] as? Bool ?? false, sizeBytes: nil)
            }
            let fileNames = parsed.filter { !$0.directory }.map(\.name)
            if !fileNames.isEmpty {
                let script = Self.containedSizeScript(for: targetFolder, names: fileNames)
                if let sizeRes = try? client.adbExec(
                    adbPath: adbPath,
                    args: ["-s", dev.serial, "shell", "-T", script],
                    timeoutMs: 8_000,
                    maxBytes: 1024 * 1024
                ), sizeRes.ok, sizeRes.status == 0 {
                    let sizes = Self.parseRemoteSizes(sizeRes.stdout)
                    parsed = parsed.map { entry in
                        entry.directory
                            ? entry
                            : RemoteFileEntry(name: entry.name, directory: false, sizeBytes: sizes[entry.name])
                    }
                }
            }
            parsed.sort { lhs, rhs in
                if lhs.directory != rhs.directory { return lhs.directory }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
            let finalEntries = parsed
            await MainActor.run {
                guard let self else { return }
                self.remoteFiles = finalEntries
                let count = finalEntries.count
                self.fileStatusMessage = "\(count) \(count == 1 ? "item" : "items") in /sdcard/\(folderStr)"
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
                "op": "files_queue_pull",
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
            if let locked = obj?["quit_locked"] as? Bool {
                ActiveTransferGuard.shared.setWorkerQuitLocked(locked)
            }
            let err = obj?["error"] as? String ?? "pull rejected"
            await MainActor.run {
                guard let self else { return }
                if ok {
                    self.fileStatusMessage = "Pulling \(remoteName)…"
                    self.startFilePollingIfNeeded()
                } else {
                    self.fileStatusMessage = "Pull failed: \(err)"
                }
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
                "op": "files_queue_push",
                "adb_path": adbPath,
                "port": 5037,
                "serial": dev.serial,
                "folder": folderStr,
                "local_path": localURL.path,
            ])
            let obj = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let ok = obj?["ok"] as? Bool ?? false
            if let locked = obj?["quit_locked"] as? Bool {
                ActiveTransferGuard.shared.setWorkerQuitLocked(locked)
            }
            let err = obj?["error"] as? String ?? "push rejected"
            await MainActor.run {
                guard let self else { return }
                if ok {
                    self.fileStatusMessage = "Pushing \(name)…"
                    self.startFilePollingIfNeeded()
                } else {
                    self.fileStatusMessage = "Push failed: \(err)"
                }
            }
        }
    }

    public func cancelTransfer(id: String) {
        guard let client = coreClient else { return }
        Task.detached { [weak self] in
            _ = try? client.dispatchJSON([
                "op": "files_queue_cancel",
                "id": id,
            ])
            await MainActor.run {
                self?.refreshTransferQueueStatus()
            }
        }
    }

    public func startFilePollingIfNeeded() {
        refreshTransferQueueStatus()
        guard filePollTask == nil else { return }
        filePollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self else { return }
                self.refreshTransferQueueStatus()
                if !ActiveTransferGuard.shared.hasActiveTransfers
                    && !self.fileTransferQueue.contains(where: \.isActive) {
                    self.stopFilePolling()
                    self.refreshRemoteFiles()
                    return
                }
            }
        }
    }

    public func stopFilePolling() {
        filePollTask?.cancel()
        filePollTask = nil
    }

    public func refreshTransferQueueStatus() {
        guard let client = coreClient else { return }
        Task.detached { [weak self] in
            guard let data = try? client.dispatchJSON(["op": "files_queue_status"]),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  obj["ok"] as? Bool == true else {
                return
            }
            let quitLocked = obj["quit_locked"] as? Bool ?? false
            ActiveTransferGuard.shared.setWorkerQuitLocked(quitLocked)
            let rawItems = (obj["items"] as? [[String: Any]]) ?? []
            let rows = rawItems.compactMap { Self.decodeTransferRow($0) }
            await MainActor.run {
                self?.fileTransferQueue = rows
            }
        }
    }

    public nonisolated static func decodeTransferRow(_ dict: [String: Any]) -> FileTransferRow? {
        guard let id = dict["id"] as? String,
              let direction = dict["direction"] as? String,
              let name = dict["name"] as? String else {
            return nil
        }
        let statusObj = dict["status"] as? [String: Any]
        let state = statusObj?["state"] as? String ?? "queued"
        let reason = statusObj?["reason"] as? String
        let total = (dict["total_bytes"] as? NSNumber)?.uint64Value ?? 0
        let done = (dict["transferred_bytes"] as? NSNumber)?.uint64Value ?? 0
        return FileTransferRow(
            id: id,
            direction: direction,
            name: name,
            remoteFolder: dict["remote_folder"] as? String ?? "",
            localPath: dict["local_path"] as? String ?? "",
            totalBytes: total,
            transferredBytes: done,
            state: state,
            failureReason: reason
        )
    }

    /// Runs a real `files_queue_pull` to completion for Finder drag-and-drop `NSFilePromiseProvider`,
    /// registering with `ActiveTransferGuard` so quitting is blocked until commit finishes.
    /// Uses `AtomicFileCommit.commitNoOverwrite` (`renamex_np(RENAME_EXCL)`) when staging locally.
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

        let tempURL = AtomicFileCommit.siblingTempURL(for: destinationURL)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let qData = try client.dispatchJSON([
            "op": "files_queue_pull",
            "adb_path": adbPath,
            "port": 5037,
            "serial": serial,
            "folder": folder,
            "remote_name": remoteName,
            "dest_path": tempURL.path,
            "case_sensitive_dest": false,
        ])
        guard let qObj = (try? JSONSerialization.jsonObject(with: qData)) as? [String: Any],
              qObj["ok"] as? Bool == true,
              let jobId = qObj["id"] as? String else {
            if let qObj = (try? JSONSerialization.jsonObject(with: qData)) as? [String: Any],
               let locked = qObj["quit_locked"] as? Bool {
                ActiveTransferGuard.shared.setWorkerQuitLocked(locked)
            }
            let err = (try? JSONSerialization.jsonObject(with: qData) as? [String: Any])?["error"] as? String
            throw NSError(
                domain: "local.adbmirror.files",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: err ?? "Could not enqueue pull for \(remoteName)"]
            )
        }
        ActiveTransferGuard.shared.setWorkerQuitLocked(qObj["quit_locked"] as? Bool ?? true)
        var timedOut = false
        defer {
            if timedOut {
                ActiveTransferGuard.shared.setWorkerQuitLocked(false)
            } else if let sData = try? client.dispatchJSON(["op": "files_queue_status"]),
                      let sObj = (try? JSONSerialization.jsonObject(with: sData)) as? [String: Any] {
                ActiveTransferGuard.shared.setWorkerQuitLocked(sObj["quit_locked"] as? Bool ?? false)
            } else {
                ActiveTransferGuard.shared.setWorkerQuitLocked(false)
            }
        }

        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            let sData = try client.dispatchJSON(["op": "files_queue_status", "id": jobId])
            if let sObj = (try? JSONSerialization.jsonObject(with: sData)) as? [String: Any] {
                ActiveTransferGuard.shared.setWorkerQuitLocked(sObj["quit_locked"] as? Bool ?? false)
                if let item = sObj["item"] as? [String: Any],
                   let row = decodeTransferRow(item) {
                    switch row.state {
                    case "completed":
                        try AtomicFileCommit.commitNoOverwrite(tempURL: tempURL, destinationURL: destinationURL)
                        return
                    case "failed":
                        throw NSError(
                            domain: "local.adbmirror.files",
                            code: -2,
                            userInfo: [NSLocalizedDescriptionKey: row.failureReason ?? "Pull failed"]
                        )
                    case "cancelled":
                        throw NSError(
                            domain: "local.adbmirror.files",
                            code: -3,
                            userInfo: [NSLocalizedDescriptionKey: "Pull cancelled"]
                        )
                    default:
                        break
                    }
                }
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        _ = try? client.dispatchJSON(["op": "files_queue_cancel", "id": jobId])
        timedOut = true
        ActiveTransferGuard.shared.setWorkerQuitLocked(false)
        throw NSError(
            domain: "local.adbmirror.files",
            code: -4,
            userInfo: [NSLocalizedDescriptionKey: "Pull timed out for \(remoteName)"]
        )
    }
}
