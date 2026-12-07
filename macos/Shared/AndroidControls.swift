import Foundation

enum PhoneControl: String, CaseIterable, Sendable {
    case back, home, recents, allApps, rotate, volumeUp, volumeDown, power
}

enum PhonePosture: String, Sendable {
    case folded, halfOpen, unfolded, unknown

    static func parse(_ output: String) -> Self {
        // Identifiers are defined by the vendor. Only interpret Android's committed state name.
        let committed = output.split(whereSeparator: \.isNewline).first {
            $0.contains("Committed state:") || $0.contains("mCommittedState=")
        }
        guard let text = committed.map(String.init),
              let name = AndroidControls.match(text, #"name='([^']+)'"#) else { return .unknown }
        let words = Set(name.uppercased().components(separatedBy: CharacterSet.alphanumerics.inverted))
        if words.contains("HALF") || words.contains("HALFOPEN") || words.contains("TENT") || words.contains("TABLETOP") {
            return .halfOpen
        }
        if !words.isDisjoint(with: ["OPEN", "OPENED", "UNFOLDED", "FLAT"]) { return .unfolded }
        if !words.isDisjoint(with: ["CLOSE", "CLOSED", "FOLDED"]) { return .folded }
        return .unknown
    }
}

struct AndroidControls: Sendable {
    private let adb: String
    private let serial: String
    private let port: Int
    private let display: Int

    init(adbPath: String, serial: String, serverPort: Int, display: Int) {
        adb = adbPath
        self.serial = serial
        port = serverPort
        self.display = display
    }

    init?(environment env: [String: String] = ProcessInfo.processInfo.environment) {
        guard let adb = env["ADB"], adb.hasPrefix("/"), let serial = env["ADB_MIRROR_SERIAL"], !serial.isEmpty,
              let portText = env["ADB_SERVER_SOCKET"].flatMap({ Self.match($0, #"^tcp:127\.0\.0\.1:(\d+)$"#) }),
              let port = Int(portText), (1...65535).contains(port),
              let display = Int(env["ADB_MIRROR_DISPLAY_ID"] ?? "0"), display >= 0 else { return nil }
        self.init(adbPath: adb, serial: serial, serverPort: port, display: display)
    }

    struct Failure: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    fileprivate static func match(_ value: String, _ pattern: String) -> String? {
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let result = expression.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)),
              let range = Range(result.range(at: 1), in: value) else { return nil }
        return String(value[range])
    }

    private func shell(_ command: String) async throws -> String {
        try Task.checkCancellation()
        return try await Task.detached(priority: .utility) {
            let p = Process(), pipe = Pipe()
            p.executableURL = URL(fileURLWithPath: adb)
            p.arguments = ["-H", "127.0.0.1", "-P", String(port), "-s", serial, "shell", "-T", command]
            // A view module may be loaded into scrcpy; never propagate its loader configuration to adb.
            var env = ProcessInfo.processInfo.environment
            for key in env.keys where key.hasPrefix("DYLD_") { env.removeValue(forKey: key) }
            p.environment = env
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = pipe
            p.standardError = pipe
            try p.run()
            let timeout = DispatchWorkItem { if p.isRunning { p.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: timeout)
            defer { timeout.cancel() }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            guard p.terminationStatus == 0 else {
                throw Failure(reason: "Android could not complete the command. Check that this device is connected and unlocked.")
            }
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }.value
    }

    func posture() async throws -> PhonePosture {
        let raw = try await shell("cmd device_state state")
        return PhonePosture.parse(raw)
    }

    static func activeDisplay(in output: String) -> Int? {
        var awake = Set<Int>()
        var cliPhysicalIDs = Set<String>()
        var currentPhysicalID: String?
        var internalPanels: [Int: String] = [:]
        for entry in output.split(whereSeparator: \.isNewline) {
            let line = entry.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("DisplayDeviceInfo{") {
                currentPhysicalID = match(line, #"uniqueId="(local:\d+)""#)
            } else if line == "mIsCliDisplay=true", let physical = currentPhysicalID {
                // Motorola marks the physical outer panel as its CLI display.
                cliPhysicalIDs.insert(physical)
            }
            guard line.hasPrefix("mBaseDisplayInfo=DisplayInfo{") || line.hasPrefix("Display id "),
                  line.contains("type INTERNAL,"), !line.contains("isValid=false"),
                  let digits = match(line, #"^Display id (\d+):"#) ?? match(line, #"\bdisplayId (\d+)[,}]"#),
                  let id = Int(digits) else { continue }
            if line.contains("state ON,") { awake.insert(id) }
            if let physical = match(line, #"uniqueId "(local:\d+)""#) {
                internalPanels[id] = physical
            }
        }
        let covers = internalPanels.filter { cliPhysicalIDs.contains($0.value) }.keys
        if covers.count == 1, let cover = covers.first {
            switch PhonePosture.parse(output) {
            case .folded: return cover
            case .unfolded:
                if awake.isEmpty, internalPanels.count == 2 { return internalPanels.keys.first { $0 != cover } }
            default: break
            }
        }
        return awake.count == 1 ? awake.first : nil
    }

    func activeBuiltInDisplay() async throws -> Int? {
        // Public get-displays may omit secondary built-ins even while they are awake.
        // Filter on-device so only display metadata crosses ADB.
        let snapshot = try await shell("""
            dumpsys display | grep -E '^[[:space:]]*(DisplayDeviceInfo\\{|mIsCliDisplay=|mBaseDisplayInfo=)'; \
            cmd device_state state 2>/dev/null || true
            """)
        if snapshot.contains("mBaseDisplayInfo=DisplayInfo{") { return Self.activeDisplay(in: snapshot) }
        return Self.activeDisplay(in: try await shell("cmd display get-displays"))
    }

    func send(_ action: PhoneControl) async throws {
        let key: Int
        switch action {
        case .back: key = 4
        case .home: key = 3
        case .recents: key = 187
        case .allApps: try await openAllApps(); return
        case .rotate: try await rotateDisplay(); return
        case .volumeUp: key = 24
        case .volumeDown: key = 25
        case .power: key = 26
        }
        let output = try await shell("input" + inputDisplay + " keyevent \(key)")
        if !output.isEmpty { throw Failure(reason: "Android did not accept this button on the selected display.") }
    }

    private func rotateDisplay() async throws {
        let cmd = #"settings put system accelerometer_rotation 0; r="$(settings get system user_rotation 2>/dev/null)"; case "$r" in 0) n=1;; 1) n=2;; 2) n=3;; *) n=0;; esac; settings put system user_rotation "$n""#
        _ = try await shell(cmd)
    }

    private var inputDisplay: String {
        // Android versions predating per-display input support still accept keys on display zero.
        display == 0 ? "" : " -d \(display)"
    }

    private func openAllApps() async throws {
        let unsupported = Failure(reason: "This launcher does not expose an app drawer on the selected display.")
        let home = try await shell("cmd package resolve-activity --brief -a android.intent.action.MAIN -c android.intent.category.HOME")
        guard let component = home.components(separatedBy: .newlines).last,
              Self.match(component, #"^([A-Za-z0-9_.]+/[A-Za-z0-9_.]+)$"#) != nil,
              let package = component.split(separator: "/").first else { throw unsupported }
        // Use only the current home launcher's handler. Other installed apps may claim ALL_APPS.
        let intent = "-a android.intent.action.ALL_APPS -p \(package)"
        let handler = try await shell("cmd package resolve-activity --brief " + intent)
        if handler.split(whereSeparator: \.isNewline).last?.hasPrefix(package + "/") == true {
            let result = try await shell("am start -W --display \(display) " + intent)
            guard result.contains("Status: ok"), !result.contains("Error:") else { throw unsupported }
            return
        }

        // Launcher3 and Pixel Launcher publish their drawer state. Filter at the source
        // so no personal app names, view trees or text are transferred to this computer.
        let reportedState = "dumpsys activity \(component) | grep -E '^[[:space:]]*m(CurrentStable)?State[ :=]+'"
        let stateCommand = "dumpsys activity activities | grep -E 'topResumedActivity=|mResumedActivity:' | grep -Fq ' \(package)/' && " + reportedState
        // Global Android key events can be redirected to the default screen by a launcher.
        // On a secondary display require an explicitly targeted intent.
        guard display == 0 else { throw unsupported }
        _ = try await shell("input keyevent 284")
        try await Task.sleep(for: .milliseconds(450))
        func isDrawer(_ state: String) -> Bool {
            Self.match(state, #"(?im)^\s*m(?:CurrentStable)?State\s*[:=]\s*(AllApps|ALL_APPS)\s*$"#) != nil
        }
        let state = (try? await shell(stateCommand)) ?? ""
        if isDrawer(state) { return }
        // A launcher with no inspectable drawer state may already have handled ALL_APPS.
        // Leave that screen intact instead of navigating Home and guessing a gesture.
        guard !((try? await shell(reportedState)) ?? "").isEmpty else { throw unsupported }
        _ = try await shell("input keyevent 3")
        try await Task.sleep(for: .milliseconds(400))
        guard !((try? await shell(stateCommand)) ?? "").isEmpty else { throw unsupported }
        // Read the logical display size after rotation, not the panel's native dimensions.
        let raw = try await shell("cmd display get-displays")
        guard let line = raw.components(separatedBy: .newlines).first(where: {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix("Display id 0:")
        }), let w = Self.match(line, #"\breal (\d+) x \d+"#).flatMap(Int.init),
            let h = Self.match(line, #"\breal \d+ x (\d+)"#).flatMap(Int.init), w > 0, h > 0 else { throw unsupported }
        _ = try await shell("input swipe \(w/2) \(h*3/4) \(w/2) \(h/4) 280")
        try await Task.sleep(for: .milliseconds(650))
        guard isDrawer((try? await shell(stateCommand)) ?? "") else { throw unsupported }
    }
}

/// Physical dimensions of Motorola's two identified built-in panels. Android's UI density
/// scales text and controls, so only the panel's x/y hardware DPI is used here.
struct FoldMirrorGeometry: Sendable {
    struct Panel: Sendable {
        let pixels: CGSize
        let inches: CGSize

        func oriented(_ landscape: Bool) -> Panel {
            guard (pixels.width > pixels.height) != landscape else { return self }
            return Panel(pixels: CGSize(width: pixels.height, height: pixels.width),
                         inches: CGSize(width: inches.height, height: inches.width))
        }
    }

    let inner: Panel
    let current: Panel

    /// Reproduce scrcpy's normal fit of an unfolded phone to the desktop, then carry the
    /// same points per physical inch to whichever screen is being mirrored.
    func windowWidth(available: CGSize, savedScale: Double?) -> Int? {
        guard available.width >= 1, available.height >= 1 else { return nil }
        let baseline = inner.oriented(false)
        let innerWidth = min(baseline.pixels.width, available.width,
                             available.height * baseline.pixels.width / baseline.pixels.height)
        let scale = savedScale.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? innerWidth / baseline.inches.width
        let width = min(scale * current.inches.width, available.width,
                        available.height * current.pixels.width / current.pixels.height)
        return Int(min(65535, max(1, width.rounded())))
    }

    static func parse(_ text: String, display: Int) -> Self? {
        var panels: [String: Panel] = [:]
        var coverIDs = Set<String>()
        var currentID: String?
        var byDisplay: [Int: String] = [:]
        var baseOrientation: [Int: Bool] = [:]
        var orientations: [Int: Bool] = [:]
        for row in text.split(whereSeparator: \.isNewline) {
            let line = row.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("DisplayDeviceInfo{") {
                currentID = nil
                guard line.contains("type INTERNAL,"),
                      let id = AndroidControls.match(line, #"uniqueId="(local:\d+)""#),
                      let dims = AndroidControls.match(line, #"uniqueId="local:\d+",\s*(\d+ x \d+),"#),
                      let dpi = AndroidControls.match(line, #",\s*(\d+(?:\.\d+)? x \d+(?:\.\d+)?) dpi"#) else { continue }
                let px = dims.components(separatedBy: " x ").compactMap(Double.init)
                let ppi = dpi.components(separatedBy: " x ").compactMap(Double.init)
                guard px.count == 2, ppi.count == 2, px.allSatisfy({ (1...65535).contains($0) }),
                      ppi.allSatisfy({ (30...2000).contains($0) }) else { continue }
                currentID = id
                panels[id] = Panel(pixels: CGSize(width: px[0], height: px[1]),
                                   inches: CGSize(width: px[0] / ppi[0], height: px[1] / ppi[1]))
            } else if line == "mIsCliDisplay=true", let currentID {
                coverIDs.insert(currentID)
            } else if line.hasPrefix("mBaseDisplayInfo=DisplayInfo{") || line.hasPrefix("mOverrideDisplayInfo=DisplayInfo{") {
                guard let number = AndroidControls.match(line, #"\bdisplayId (\d+),"#).flatMap(Int.init) else { continue }
                if let id = AndroidControls.match(line, #"uniqueId "(local:\d+)""#),
                   line.hasPrefix("mBase") { byDisplay[number] = id }
                if let size = AndroidControls.match(line, #"\breal (\d+ x \d+),"#) {
                    let values = size.components(separatedBy: " x ").compactMap(Double.init)
                    if values.count == 2, values.allSatisfy({ $0 > 0 }) {
                        if line.hasPrefix("mOverride") { orientations[number] = values[0] > values[1] }
                        else { baseOrientation[number] = values[0] > values[1] }
                    }
                }
            }
        }
        guard panels.count == 2, coverIDs.count == 1, let cover = coverIDs.first,
              let inner = panels.first(where: { $0.key != cover })?.value,
              let id = byDisplay[display], let current = panels[id] else { return nil }
        return Self(inner: inner, current: current.oriented(orientations[display] ?? baseOrientation[display] ?? false))
    }
}

extension AndroidControls {
    func foldMirrorGeometry() async throws -> FoldMirrorGeometry? {
        let data = try await shell("dumpsys display | grep -E '^[[:space:]]*(DisplayDeviceInfo\\{|mIsCliDisplay=|mBaseDisplayInfo=|mOverrideDisplayInfo=)'")
        return FoldMirrorGeometry.parse(data, display: display)
    }
}
