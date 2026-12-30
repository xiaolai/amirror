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

    private static func runScrcpy(_ executable: String, _ arguments: [String], device: MirrorDevice) async throws -> String {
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
            guard process.terminationStatus == 0 else {
                throw CaptureError(text: "Android could not complete the app request. Check the connection and unlock the device.")
            }
            return output
        }.value
    }

    private static func runADB(_ adb: String, _ arguments: [String], device: MirrorDevice,
                               allowMissingActivity: Bool = false) async throws -> String {
        let res = try await AmirrorCoreBridge.runAdb(
            adbPath: adb,
            port: device.port,
            pinHost: true,
            arguments: ["-s", device.serial] + arguments,
            timeout: 30
        )
        let output = String(decoding: res.combined, as: UTF8.self)
        guard res.succeeded || (allowMissingActivity && missingActivity(in: output)) else {
            throw CaptureError(text: "Android could not complete the app request. Check the connection and unlock the device.")
        }
        return output
    }

    static func list(_ device: MirrorDevice) async throws -> [LaunchableApp] {
        guard let scrcpy = MirrorTools.scrcpyPath else { throw CaptureError(text: "The bundled viewer is missing.") }
        let data = try await runScrcpy(scrcpy, ["--serial", device.serial, "--list-apps"], device: device)
        guard data.contains("List of apps:") else { throw CaptureError(text: "Android could not list apps. Unlock the device and refresh.") }
        return LaunchableApp.parse(data)
    }

    static func start(_ app: LaunchableApp, on device: MirrorDevice, display: Int,
                      adb: String = DeviceDiscovery.adbPath) async throws {
        guard LaunchableApp.validPackage(app.id), app.id.last?.isNewline == false, display >= 0 else {
            throw CaptureError(text: "Invalid Android app or display.")
        }
        let shell = ["shell", "-T"]
        let displayOptions = display == 0 ? [] : ["--display", String(display)]
        var attemptedLaunch = false
        for category in ["android.intent.category.LAUNCHER", "android.intent.category.LEANBACK_LAUNCHER"] {
            let intent = ["-a", "android.intent.action.MAIN", "-c", category]
            // Package manager resolves launcher filters without requiring CATEGORY_DEFAULT.
            let resolution = try await runADB(adb, shell + ["cmd", "package", "resolve-activity", "--brief", "--user", "current"] +
                intent + ["-p", app.id], device: device, allowMissingActivity: true)
            guard let component = launcherComponent(in: resolution, package: app.id) else { continue }

            attemptedLaunch = true
            // adb joins these arguments into a shell command. Class names can contain '$'.
            let result = try await runADB(adb, shell + ["am", "start", "-W"] + displayOptions +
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
    private struct HostedAppWindow {
        let process: Process
        let transport: HostedADBTransport
        let window: MirrorWindow
    }
    @ObservationIgnored var viewerProcessesChanged: (() -> Void)?
    private var windows: [WindowKey: HostedAppWindow] = [:] {
        didSet { viewerProcessesChanged?() }
    }
    private var quitting = false

    var hasViewerProcess: Bool { windows.values.contains { $0.process.isRunning } }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        favorites = defaults.data(forKey: "mirror.appFavorites").flatMap {
            try? JSONDecoder().decode([String: [LaunchableApp]].self, from: $0)
        } ?? [:]
    }

    func hasOpenWindows(_ deviceID: String) -> Bool {
        windows.contains { $0.key.device == deviceID && $0.value.process.isRunning }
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
                sessions.report("Opened \(app.name) in the phone mirror because Android could not open its separate window.", for: device)
            }
        } else { try await onPhone(app, device, sessions) }
    }

    private func onPhone(_ app: LaunchableApp, _ device: MirrorDevice, _ sessions: MirrorSessions) async throws {
        try await AppLaunchTools.start(app, on: device, display: await sessions.screenshotDisplay(device))
        sessions.showOrStart(device)
    }

    private func newWindow(_ app: LaunchableApp, device: MirrorDevice) async throws {
        let key = WindowKey(device: device.id, package: app.id)
        if let existing = windows[key], existing.process.isRunning {
            existing.window.show()
            return
        }
        guard let scrcpy = MirrorTools.hostedScrcpyPath else {
            throw CaptureError(text: "The bundled hosted viewer is missing.")
        }
        let child = Process()
        let profile = MirrorProfile.read(device.id)
        child.executableURL = URL(fileURLWithPath: scrcpy)
        child.arguments = ["--serial", device.serial, "--window-title", "\(app.name) · \(device.name)",
                           "--new-display", "--flex-display", "--no-vd-destroy-content",
                           "--max-fps=\(profile.fps)", "--no-audio", "--no-clipboard-autosync"] + profile.quality.arguments
        var env = AppLaunchTools.environment(device)
        env["AMIRROR_HOST_VIEWER"] = "1"
        env.removeValue(forKey: "DYLD_INSERT_LIBRARIES")
        env["ADB_MIRROR_SERIAL"] = device.serial
        env.removeValue(forKey: "ADB_MIRROR_DISPLAY_ID")
        let transport = try HostedADBTransport()
        transport.attach(to: child)
        child.environment = env
        let pipe = Pipe()
        child.standardOutput = pipe
        child.standardError = pipe

        let window = MirrorWindow(title: "\(app.name) · \(device.name)", screen: NSScreen.main)
        window.clearBackend(transition: .connecting(onCancel: { [weak self] in
            self?.closeAppWindow(for: key)
        }))
        window.onClose = { [weak self] in
            self?.closeAppWindow(for: key)
        }

        let (displayIDs, continuation) = AsyncStream<Int>.makeStream(bufferingPolicy: .bufferingNewest(1))
        child.terminationHandler = { [weak self] ended in
            continuation.finish()
            Task { @MainActor in
                guard self?.windows[key]?.process === ended else { return }
                let removed = self?.windows.removeValue(forKey: key)
                removed?.transport.stop()
                removed?.window.onClose = nil
                removed?.window.close()
            }
        }
        try child.run()
        windows[key] = HostedAppWindow(process: child, transport: transport, window: window)
        window.show()

        transport.start(onFrame: { [weak self, weak child, weak window] image in
            guard let self, let child, let window, self.windows[key]?.process === child, child.isRunning else { return }
            window.update(image)
        }, onFailure: { [weak self, weak child] _ in
            guard let self, let child, self.windows[key]?.process === child else { return }
            self.closeAppWindow(for: key)
        })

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
            guard !quitting, windows[key]?.process === child, child.isRunning else { throw CancellationError() }
            try await AppLaunchTools.start(app, on: device, display: display)
            guard !quitting, windows[key]?.process === child, child.isRunning else { throw CancellationError() }
            var boundEnv = env
            boundEnv["ADB_MIRROR_DISPLAY_ID"] = String(display)
            let feedback = ViewerFeedback(window: window)
            let input = HostedADBInput(window: window, target: MirrorInputTarget(environment: boundEnv),
                                       feedback: feedback, send: transport.send,
                                       windowAction: { [weak window] in window?.resizeVideo($0) })
            let controls = AndroidControls(adbPath: DeviceDiscovery.adbPath, serial: device.serial,
                                           serverPort: device.port, display: display)
            window.installADB(device: device, displayID: display, profile: profile, controls: controls,
                              input: input, feedback: feedback, foldScale: nil, preferredWidth: nil)
        } catch {
            closeAppWindow(for: key)
            if !child.isRunning && child.terminationStatus == 0 { throw CancellationError() }
            throw error
        }
    }

    private func closeAppWindow(for key: WindowKey) {
        guard let hosted = windows.removeValue(forKey: key) else { return }
        hosted.transport.stop()
        hosted.window.onClose = nil
        hosted.window.close()
        if hosted.process.isRunning { hosted.process.interrupt() }
    }

    func stopAll() {
        quitting = true
        for key in Array(windows.keys) { closeAppWindow(for: key) }
        windows.removeAll()
    }
}
