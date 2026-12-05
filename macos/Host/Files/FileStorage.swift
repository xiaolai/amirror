import Foundation
import Darwin

struct PhoneFolder: Hashable, Sendable {
    let components: [String]
    static let root = PhoneFolder(components: [])
    static let downloads = PhoneFolder(components: ["Download"])
    var path: String { (["/sdcard"] + components).joined(separator: "/") }
    var displayName: String { components.isEmpty ? "Shared Storage" : components.joined(separator: " / ") }
    var parent: Self { Self(components: Array(components.dropLast())) }
    func appending(_ name: String) -> Self { Self(components: components + [name]) }
}

struct PhoneFile: Identifiable, Hashable, Sendable {
    let name: String
    let directory: Bool
    var id: String { name }
}

enum PhoneFiles {
    static func validName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.utf8.contains(0)
    }
    private static func quote(_ name: String) -> String {
        "'" + name.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
    struct Failure: LocalizedError {
        var errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
    // Cancellation may race with Process.run(). Serialize both so an early stop also
    // prevents a later launch. The pipes are drained by the worker thread.
    private final class CommandProcess: @unchecked Sendable {
        let process = Process()
        private let lock = NSLock()
        private var stopped = false
        func launch() throws {
            lock.lock()
            defer { lock.unlock() }
            guard !stopped else { throw CancellationError() }
            try process.run()
        }
        func stop() {
            lock.lock()
            defer { lock.unlock() }
            stopped = true
            if process.isRunning { process.terminate() }
        }
    }
    private static func command(_ device: MirrorDevice, _ args: [String],
                                adbPath: String = DeviceDiscovery.adbPath) async throws -> Data {
        let job = CommandProcess()
        return try await withTaskCancellationHandler {
            let result = try await Task.detached(priority: .utility) {
                let p = job.process
                p.executableURL = URL(fileURLWithPath: adbPath)
                p.arguments = ["-H", "127.0.0.1", "-P", String(device.port), "-s", device.serial] + args
                let pipe = Pipe()
                p.standardOutput = pipe
                p.standardError = pipe
                p.standardInput = FileHandle.nullDevice
                try job.launch()
                let timeout = DispatchWorkItem { job.stop() }
                if args.first != "push" && args.first != "pull" {
                    DispatchQueue.global().asyncAfter(deadline: .now() + 600, execute: timeout)
                }
                defer { timeout.cancel() }
                let result = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                guard p.terminationStatus == 0 else {
                    let detail = String(decoding: result.suffix(1024), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    throw Failure(detail.isEmpty ? "The file transfer was interrupted." : detail)
                }
                return result
            }.value
            try Task.checkCancellation()
            return result
        } onCancel: { job.stop() }
    }
    // Every shell action first resolves the selected directory within the shared storage root.
    private static func shell(in folder: PhoneFolder, action: String) throws -> [String] {
        guard folder.components.allSatisfy(validName) else { throw Failure("Invalid folder name.") }
        let check = """
        root=$(cd -P /sdcard && pwd -P) && cd -P \(quote(folder.path)) || exit 1
        case "$PWD/" in "$root/"*) ;; *) echo 'Folder is outside shared storage.' >&2; exit 1;; esac
        """
        return ["shell", "-T", check + "\n" + action]
    }

    static func entries(_ device: MirrorDevice, in folder: PhoneFolder) async throws -> [PhoneFile] {
        let script = """
        [ -r . ] || { echo 'Folder is not readable.' >&2; exit 1; }
        for f in ./* ./.[!.]* ./..?*; do
          [ -L "$f" ] && continue
          if [ -d "$f" ]; then t=D; elif [ -f "$f" ]; then t=F; else continue; fi
          case "${f#./}" in .adb-mirror-transfer-*) continue;; esac
          printf '%s%s\\0' "$t" "${f#./}"
        done
        """
        let data = try await command(device, shell(in: folder, action: script))
        return data.split(separator: 0).compactMap { record in
            guard let type = record.first, type == 68 || type == 70,
                  let name = String(bytes: record.dropFirst(), encoding: .utf8), validName(name) else { return nil }
            return PhoneFile(name: name, directory: type == 68)
        }.sorted {
            if $0.directory != $1.directory { return $0.directory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    private static func localDirectories(_ url: URL) throws -> [String] {
        var directories: [String] = []
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        func inspect(_ file: URL) throws -> Bool {
            let info = try file.resourceValues(forKeys: keys)
            guard info.isSymbolicLink != true, info.isDirectory == true || info.isRegularFile == true else {
                throw Failure("Only regular files and folders can be transferred. Check \(file.lastPathComponent).")
            }
            return info.isDirectory == true
        }
        if try inspect(url) {
            directories.append(".")
            var listingError: Error?
            guard let tree = fm.enumerator(at: url, includingPropertiesForKeys: Array(keys), errorHandler: { _, error in
                listingError = error
                return false
            }) else { throw Failure("The folder could not be read.") }
            for case let child as URL in tree {
                if try inspect(child) {
                    let relative = child.resolvingSymlinksInPath().pathComponents.dropFirst(url.resolvingSymlinksInPath().pathComponents.count)
                    directories.append(relative.joined(separator: "/"))
                }
            }
            if let listingError { throw listingError }
        }
        return directories
    }

    static func send(_ file: URL, to device: MirrorDevice, in folder: PhoneFolder = .downloads,
                     transferID: UUID = UUID(), adbPath: String = DeviceDiscovery.adbPath) async throws {
        guard validName(file.lastPathComponent), !file.lastPathComponent.hasPrefix(".adb-mirror-transfer-") else {
            throw Failure("Choose a file with a different name.")
        }
        let directories = try await Task.detached(priority: .utility) { try localDirectories(file) }.value
        let dest = quote("./" + file.lastPathComponent)
        let stage = ".adb-mirror-transfer-" + transferID.uuidString
        let check = "[ ! -e \(dest) ] && [ ! -L \(dest) ] || { echo 'An item with that name already exists on the phone.' >&2; exit 1; }"
        @Sendable func run(_ args: [String]) async throws -> Data {
            try await command(device, args, adbPath: adbPath)
        }
        // Reusing a queue item's UUID on retry clears only that item's incomplete staging area.
        do {
            _ = try await run(shell(in: folder, action: check + "\nrm -rf ./\(stage) && mkdir ./\(stage)"))
            _ = try await run(["push", file.path, folder.path + "/" + stage + "/payload"])
            // adb push omits empty folders. Rebuild the directory skeleton in staging.
            var arguments = ""
            for directory in directories {
                let next = " " + quote("./" + stage + "/payload/" + directory)
                if arguments.utf8.count + next.utf8.count > 24_000 && !arguments.isEmpty {
                    _ = try await run(shell(in: folder, action: "mkdir -p" + arguments))
                    arguments = ""
                }
                arguments += next
            }
            if !arguments.isEmpty {
                _ = try await run(shell(in: folder, action: "mkdir -p" + arguments))
            }
            let commit = check + "\nmv -nT ./\(stage)/payload \(dest) && [ ! -e ./\(stage)/payload ]"
            try Task.checkCancellation()
            // Once the rename starts, wait for adb's result even if Stop is pressed.
            // Killing adb here could hide a successful move and turn it into a failed retry.
            try await Task.detached(priority: .utility) {
                _ = try await run(shell(in: folder, action: commit))
                _ = try? await run(shell(in: folder, action: "rmdir ./\(stage)"))
            }.value
        } catch {
            _ = try? await Task.detached {
                try await run(shell(in: folder, action: "rm -rf ./\(stage)"))
            }.value
            throw error
        }
    }

    // Some Android volumes allow names that alias each other on a Mac disk.
    // Check the tree before asking adb to populate the staging directory.
    static func validateDownload(_ data: Data, name: String, caseSensitive: Bool) throws {
        guard data.first == 0 else { throw Failure("This folder contains a link or unsupported item.") }
        let prefix = "./" + name + "/"
        var seen = Set<String>()
        for path in data.dropFirst().split(separator: 0) {
            guard let raw = String(bytes: path, encoding: .utf8), raw.hasPrefix(prefix) else {
                throw Failure("A phone file name cannot be represented on this Mac.")
            }
            let relative = String(raw.dropFirst(prefix.count))
            guard relative.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ validName(String($0)) }) else {
                throw Failure("Invalid path in the selected folder.")
            }
            let key = caseSensitive ? relative : relative.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
            guard seen.insert(key).inserted else {
                throw Failure("Two phone file names would refer to the same Mac path: " + relative)
            }
        }
    }

    static func receive(_ name: String, on device: MirrorDevice, to dest: URL, in folder: PhoneFolder = .downloads,
                        replaceExisting: Bool = true) async throws {
        guard validName(name) else { throw Failure("Invalid file name.") }
        let fm = FileManager.default
        if !replaceExisting && fm.fileExists(atPath: dest.path) { throw Failure("An item with that name already exists on the Mac.") }
        let source = quote("./" + name)
        let verify = """
        [ ! -L \(source) ] && { [ -f \(source) ] || [ -d \(source) ]; } || { echo 'This item is unavailable.' >&2; exit 1; }
        if [ -d \(source) ]; then
          find \(source) ! -type f ! -type d -print0 || exit 1
          printf '\\0'
          find \(source) -mindepth 1 -print0 || exit 1
        else
          printf '\\0'
        fi
        """
        let manifest = try await command(device, shell(in: folder, action: verify))
        let volume = try dest.deletingLastPathComponent().resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        try validateDownload(manifest, name: name, caseSensitive: volume.volumeSupportsCaseSensitiveNames == true)
        let stage = dest.deletingLastPathComponent().appendingPathComponent(".adb-mirror-transfer-" + UUID().uuidString)
        defer { try? fm.removeItem(at: stage) }
        _ = try await command(device, ["pull", folder.path + "/" + name, stage.path])
        if replaceExisting && fm.fileExists(atPath: dest.path) {
            _ = try fm.replaceItemAt(dest, withItemAt: stage)
        } else if renamex_np(stage.path, dest.path, UInt32(RENAME_EXCL)) != 0 {
            let code = errno
            if code == EEXIST { throw Failure("An item with that name already exists on the Mac.") }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
    }
}
