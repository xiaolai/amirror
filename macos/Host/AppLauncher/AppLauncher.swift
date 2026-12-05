import AppKit
import Darwin
import Observation

struct LaunchableApp: Identifiable, Codable, Hashable, Sendable {
    let id: String
    let name: String

    static func validPackage(_ value: String) -> Bool {
        value.range(of: #"^[A-Za-z][A-Za-z0-9_]*(?:\.[A-Za-z][A-Za-z0-9_]*)*$"#, options: .regularExpression) != nil
    }

    // scrcpy aligns the package at column 34 and wraps long app labels onto a second line.
    static func parse(_ output: String) -> [Self] {
        var byID: [String: Self] = [:]
        var pending: String?
        for row in output.split(whereSeparator: \.isNewline) {
            let line = row.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("* ") || line.hasPrefix("- ") {
                pending = nil
                let entry = String(line.dropFirst(2))
                if let end = entry.lastIndex(of: " ") {
                    let candidate = String(entry[entry.index(after: end)...])
                    let label = String(entry[..<end]).trimmingCharacters(in: .whitespaces)
                    if !label.isEmpty && validPackage(candidate) && (entry[..<end].last == " " || label.utf16.count == 29) {
                        byID[candidate] = Self(id: candidate, name: label)
                        continue
                    }
                }
                pending = entry
            } else if let label = pending {
                if row.first?.isWhitespace == true && validPackage(line) {
                    byID[line] = Self(id: line, name: label)
                }
                pending = nil
            }
        }
        return byID.values.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }
}

enum AppLaunchTools {
    static func environment(_ device: MirrorDevice) -> [String: String] {
        var env = MirrorTools.environment
        env["ADB_SERVER_SOCKET"] = "tcp:127.0.0.1:\(device.port)"
        env["ANDROID_ADB_SERVER_PORT"] = String(device.port)
        env["SDL_MAC_BACKGROUND_APP"] = "1"
        return env
    }

    private static func run(_ executable: String, _ arguments: [String], device: MirrorDevice,
                            allowMissingActivity: Bool = false) async throws -> String {
        try await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.environment = environment(device)
            process.standardInput = FileHandle.nullDevice
            let out = Pipe()
            process.standardOutput = out
            process.standardError = out
            try process.run()
            let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 30, execute: deadline)
            defer { deadline.cancel() }
            let bytes = out.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let output = String(decoding: bytes, as: UTF8.self)
            guard process.terminationStatus == 0 || (allowMissingActivity && missingActivity(in: output)) else {
                throw CaptureError(text: "Android could not complete the app request. Check the connection and unlock the device.")
            }
            return output
        }.value
    }

    static func list(_ device: MirrorDevice) async throws -> [LaunchableApp] {
        guard let scrcpy = MirrorTools.scrcpyPath else { throw CaptureError(text: "The bundled viewer is missing.") }
        let data = try await run(scrcpy, ["--serial", device.serial, "--list-apps"], device: device)
        guard data.contains("List of apps:") else { throw CaptureError(text: "Android could not list apps. Unlock the device and refresh.") }
        return LaunchableApp.parse(data)
    }

    static func start(_ app: LaunchableApp, on device: MirrorDevice, display: Int,
                      adb: String = DeviceDiscovery.adbPath) async throws {
        guard LaunchableApp.validPackage(app.id), app.id.last?.isNewline == false, display >= 0 else {
            throw CaptureError(text: "Invalid Android app or display.")
        }
        let shell = ["-H", "127.0.0.1", "-P", String(device.port), "-s", device.serial, "shell", "-T"]
        let displayOptions = display == 0 ? [] : ["--display", String(display)]
        var attemptedLaunch = false
        for category in ["android.intent.category.LAUNCHER", "android.intent.category.LEANBACK_LAUNCHER"] {
            let intent = ["-a", "android.intent.action.MAIN", "-c", category]
            // Package manager resolves launcher filters without requiring CATEGORY_DEFAULT.
            let resolution = try await run(adb, shell + ["cmd", "package", "resolve-activity", "--brief", "--user", "current"] +
                intent + ["-p", app.id], device: device, allowMissingActivity: true)
            guard let component = launcherComponent(in: resolution, package: app.id) else { continue }

            attemptedLaunch = true
            // adb joins these arguments into a shell command. Class names can contain '$'.
            let result = try await run(adb, shell + ["am", "start", "-W"] + displayOptions +
                intent + ["-n", "'\(component)'"], device: device, allowMissingActivity: true)
            if result.split(whereSeparator: \.isNewline).contains(where: {
                $0.trimmingCharacters(in: .whitespaces) == "Status: ok"
            }) { return }
            if !missingActivity(in: result) { break }
        }
        if attemptedLaunch {
            throw CaptureError(text: "Android could not open \(app.name) on the selected display. Unlock the device and try again.")
        }
        throw CaptureError(text: "Android could not find a launcher activity for \(app.name). Check that the app is installed and enabled, then refresh the app list.")
    }

    private static func launcherComponent(in output: String, package: String) -> String? {
        guard let line = output.split(whereSeparator: \.isNewline).last else { return nil }
        let component = line.trimmingCharacters(in: .whitespaces)
        let parts = component.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].utf8.elementsEqual(package.utf8) else { return nil }
        let activity = String(parts[1])
        let identifier = #"[\p{L}\p{Nl}\p{Sc}\p{Pc}][\p{L}\p{Nl}\p{Sc}\p{Pc}\p{Mn}\p{Mc}\p{Nd}]*"#
        let pattern = #"\A\.?"# + identifier + #"(?:\."# + identifier + #")*\z"#
        guard activity.range(of: pattern, options: .regularExpression) != nil else { return nil }
        return component
    }

    private static func missingActivity(in output: String) -> Bool {
        output.contains("unable to resolve Intent") || output.localizedCaseInsensitiveContains("No activity found") ||
            (output.contains("Error: Activity class ") && output.contains(" does not exist."))
    }

    static func virtualDisplay(in line: String) -> Int? {
        let line = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.hasPrefix("[server] INFO: New display: "), line.last == ")",
              let start = line.range(of: " (id=", options: .backwards),
              let id = Int32(line[start.upperBound..<line.index(before: line.endIndex)]), id > 0
        else { return nil }
        return Int(id)
    }
}

@MainActor @Observable
final class AndroidAppLauncher {
    static let shared = AndroidAppLauncher()
    private let defaults: UserDefaults
    private(set) var favorites: [String: [LaunchableApp]]
    private struct WindowKey: Hashable { let device: String; let package: String }
    @ObservationIgnored var viewerProcessesChanged: (() -> Void)?
    private var windows: [WindowKey: Process] = [:] {
        didSet { viewerProcessesChanged?() }
    }
    private var quitting = false

    var hasViewerProcess: Bool { windows.values.contains { $0.isRunning } }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        favorites = defaults.data(forKey: "mirror.appFavorites").flatMap {
            try? JSONDecoder().decode([String: [LaunchableApp]].self, from: $0)
        } ?? [:]
    }

    func hasOpenWindows(_ deviceID: String) -> Bool {
        windows.contains { $0.key.device == deviceID && $0.value.isRunning }
    }

    func toggle(_ app: LaunchableApp, deviceID: String) {
        var items = favorites[deviceID] ?? []
        if items.contains(where: { $0.id == app.id }) { items.removeAll { $0.id == app.id } }
        else { items.append(app) }
        store(items, deviceID: deviceID)
    }

    private func store(_ items: [LaunchableApp], deviceID: String) {
        favorites[deviceID] = items.isEmpty ? nil : items
        if let data = try? JSONEncoder().encode(favorites) { defaults.set(data, forKey: "mirror.appFavorites") }
    }

    func reconcileFavorites(with available: [LaunchableApp], deviceID: String) {
        guard let saved = favorites[deviceID] else { return }
        let byID = Dictionary(uniqueKeysWithValues: available.map { ($0.id, $0) })
        let updated = saved.compactMap { byID[$0.id] }
        guard updated != saved else { return }
        store(updated, deviceID: deviceID)
    }

    func launch(_ app: LaunchableApp, on device: MirrorDevice, separateWindow: Bool, sessions: MirrorSessions) async throws {
        guard device.online else { throw CaptureError(text: "Connect and unlock \(device.name) first.") }
        if separateWindow {
            do { try await newWindow(app, device: device); return }
            catch is CancellationError { return }
            catch {
                guard !quitting else { return }
                try await onPhone(app, device, sessions)
                sessions.errorMessage = "Opened \(app.name) in the phone mirror because Android could not open its separate window."
            }
        } else { try await onPhone(app, device, sessions) }
    }

    private func onPhone(_ app: LaunchableApp, _ device: MirrorDevice, _ sessions: MirrorSessions) async throws {
        try await AppLaunchTools.start(app, on: device, display: await sessions.screenshotDisplay(device))
        if sessions.active.contains(device.id) { sessions.focus(device.id) }
        else { sessions.start(device) }
    }

    private func newWindow(_ app: LaunchableApp, device: MirrorDevice) async throws {
        let key = WindowKey(device: device.id, package: app.id)
        if let child = windows[key], child.isRunning {
            bringMirrorWindowForward(child.processIdentifier)
            return
        }
        guard let scrcpy = MirrorTools.scrcpyPath else { throw CaptureError(text: "The bundled viewer is missing.") }
        let child = Process()
        let profile = MirrorProfile.read(device.id)
        child.executableURL = URL(fileURLWithPath: scrcpy)
        child.arguments = ["--serial", device.serial, "--window-title", "\(app.name) · \(device.name)",
                           "--new-display", "--flex-display", "--no-vd-destroy-content",
                           "--max-fps=\(profile.fps)", "--no-audio"] + profile.quality.arguments
        var env = AppLaunchTools.environment(device)
        if !profile.sharedClipboard {
            child.arguments?.append("--no-clipboard-autosync")
        }
        // The virtual display does not exist yet. Only this child can read its ID from stdin.
        env.removeValue(forKey: "ADB_MIRROR_DISPLAY_ID")
        let inputTarget: Pipe?
        if let chrome = MirrorTools.viewerChromePath, let adb = MirrorTools.adbPath {
            let pipe = Pipe()
            _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            inputTarget = pipe
            env["DYLD_INSERT_LIBRARIES"] = chrome
            env["ADB_MIRROR_CHROME"] = "1"
            env["ADB_MIRROR_STANDALONE_INPUT"] = "1"
            env["ADB_MIRROR_SERIAL"] = device.serial
            env["ADB"] = adb
        } else {
            inputTarget = nil
        }
        child.environment = env
        if let inputTarget { child.standardInput = inputTarget }
        else { child.standardInput = FileHandle.nullDevice }
        defer { try? inputTarget?.fileHandleForWriting.close() }
        let pipe = Pipe()
        child.standardOutput = pipe
        child.standardError = pipe
        let (displayIDs, continuation) = AsyncStream<Int>.makeStream(bufferingPolicy: .bufferingNewest(1))
        child.terminationHandler = { [weak self] ended in
            continuation.finish()
            Task { @MainActor in
                guard self?.windows[key] === ended else { return }
                self?.windows.removeValue(forKey: key)
            }
        }
        try child.run()
        windows[key] = child
        Task.detached(priority: .utility) {
            // Drain stderr/stdout for the whole viewer lifetime without retaining its log.
            var line = Data()
            while true {
                let chunk = pipe.fileHandleForReading.availableData
                if chunk.isEmpty { break }
                for byte in chunk {
                    if byte == 10 {
                        if let id = AppLaunchTools.virtualDisplay(in: String(decoding: line, as: UTF8.self)) {
                            continuation.yield(id)
                        }
                        line.removeAll(keepingCapacity: true)
                    } else if line.count < 4096 { line.append(byte) }
                }
            }
            continuation.finish()
        }
        let timer = Task {
            try await Task.sleep(for: .seconds(15))
            continuation.finish()
        }
        defer { timer.cancel() }
        var iterator = displayIDs.makeAsyncIterator()
        do {
            guard let display = await iterator.next() else {
                if !child.isRunning && child.terminationStatus == 0 { throw CancellationError() }
                throw CaptureError(text: "Android did not create a display for this app.")
            }
            guard !quitting, windows[key] === child, child.isRunning else { throw CancellationError() }
            try await AppLaunchTools.start(app, on: device, display: display)
            guard !quitting, windows[key] === child, child.isRunning else { throw CancellationError() }
            // A broken handoff leaves Android Keys available in the still-running viewer.
            try? inputTarget?.fileHandleForWriting.write(contentsOf: Data("\(display)\n".utf8))
        } catch {
            if child.isRunning { child.interrupt() }
            else if child.terminationStatus == 0 { throw CancellationError() }
            throw error
        }
    }

    func stopAll() {
        quitting = true
        for child in windows.values where child.isRunning { child.interrupt() }
        windows.removeAll()
    }
}
