import Foundation

private actor DisplayFeed {
    var value: Int? = 0
    func update(_ next: Int?) { value = next }
}

@main
struct SessionSmoke {
    @MainActor
    static func main() async throws {
        let sample = """
          mBaseDisplayInfo=DisplayInfo{"Built-in Screen", displayId 0, real 1080 x 2400, uniqueId "local:12345678901234567899"}
          mBaseDisplayInfo=DisplayInfo{"Cover", displayId 1, real 720 x 720, uniqueId "local:999"}
        Display id 0: DisplayInfo{"Built-in Screen", displayId 0, real 1080 x 2400}
        """
        let displays = AndroidDisplay.parse(sample)
        precondition(displays.map(\.id) == [0, 1] && displays[1].physicalID == "999")
        precondition(displays[0].physicalID == "12345678901234567899")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let tool = folder.appendingPathComponent("scrcpy")
        let signal = folder.appendingPathComponent("signal")
        let ready = folder.appendingPathComponent("ready")
        let arguments = folder.appendingPathComponent("arguments")
        let script = #"""
        #!/bin/sh
        cd "$(dirname "$0")" || exit 1
        [ "$SDL_MAC_BACKGROUND_APP" = 1 ] || exit 9
        echo "$@" > arguments
        movie=''
        serial=''
        while [ "$#" -gt 0 ]; do
          case "$1" in
            --record) shift; movie="$1" ;;
            --serial) shift; serial="$1" ;;
          esac
          shift
        done
        finish() {
          if [ -n "$movie" ]; then printf "\000\000\000\011mdatv\000\000\000\011moovx" > "$movie"; fi
          exit 0
        }
        case "$serial" in
          test-missing) trap 'exit 0' INT TERM ;;
          test-term) trap '' INT; trap 'sleep 0.1; finish' TERM ;;
          test-kill) trap '' INT TERM; printf "\000\000\000\011mdatv" > "$movie" ;;
          *) trap finish INT TERM ;;
        esac
        touch ready
        while [ ! -f signal ]; do sleep 0.02; done
        read -r code < signal
        rm -f signal
        exit "$code"
        """#
        try script.write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        let id = UUID().uuidString
        defer { UserDefaults.standard.removeObject(forKey: "mirror.profile." + id) }
        func device(_ serial: String, id: String = id) -> MirrorDevice {
            MirrorDevice(id: id, name: "Fixture", detail: "Fixture", serial: serial, port: 5037, online: true, isEmulator: false)
        }
        var settings = MirrorProfile()
        settings.quality = .compact
        settings.audio = false
        settings.display = 1
        settings.save(id)
        precondition(MirrorProfile.read(id) == settings && settings.arguments.contains("--no-audio"))
        var equivalent = MirrorProfile()
        equivalent.sharedClipboard = true
        equivalent.preferredFrame = .plain
        precondition(!equivalent.requiresViewerRestart(from: MirrorProfile()))
        equivalent.reconnect = false
        equivalent.keepsPhoneScreenAwake = true
        precondition(!equivalent.requiresViewerRestart(from: MirrorProfile()))
        equivalent.sharedClipboard = false
        precondition(equivalent.requiresViewerRestart(from: MirrorProfile()))
        let sessions = MirrorSessions(scrcpy: tool.path)
        func until(_ condition: () -> Bool) async throws {
            for _ in 0..<300 {
                if condition() { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            fatalError("Timed out waiting for fixture state")
        }
        func awaitReady() async throws {
            try await until { FileManager.default.fileExists(atPath: ready.path) }
            try FileManager.default.removeItem(at: ready)
        }
        let usb = device("test-usb"), wireless = device("test-wifi")
        sessions.start(usb)
        try await awaitReady()
        let initialArguments = try String(contentsOf: arguments, encoding: .utf8)
        precondition(!initialArguments.contains("--screen-off-timeout"))
        settings.keepsPhoneScreenAwake = true
        sessions.configure(usb, settings)
        try await Task.sleep(for: .milliseconds(150))
        precondition(sessions.active.contains(id) && !FileManager.default.fileExists(atPath: ready.path))
        try "2\n".write(to: signal, atomically: true, encoding: .utf8)
        try await until { sessions.reconnecting.contains(id) }
        try await Task.sleep(for: .milliseconds(1100))
        sessions.sync([wireless])
        try await awaitReady()
        let reconnectArguments = try String(contentsOf: arguments, encoding: .utf8)
        precondition(reconnectArguments.contains("--screen-off-timeout=2147483"))
        precondition(sessions.active.contains(id) && sessions.reconnecting.isEmpty)
        try "0\n".write(to: signal, atomically: true, encoding: .utf8)
        try await until { sessions.active.isEmpty }
        sessions.sync([wireless])
        precondition(sessions.reconnecting.isEmpty && sessions.active.isEmpty)
        let movie = folder.appendingPathComponent("movie.mp4")
        try Data("existing".utf8).write(to: movie)
        sessions.change(wireless, movie: movie)
        try await awaitReady()
        let existing = try Data(contentsOf: movie)
        precondition(existing == Data("existing".utf8))
        sessions.change(wireless, movie: nil)
        try await awaitReady()
        let final = try Data(contentsOf: movie)
        precondition(final.suffix(5) == Data("moovx".utf8) && sessions.recording.isEmpty)
        try "2\n".write(to: signal, atomically: true, encoding: .utf8)
        try await until { sessions.reconnecting.contains(id) }
        sessions.stop(id)
        sessions.sync([wireless])
        precondition(sessions.active.isEmpty && sessions.reconnecting.isEmpty)
        let quitMovie = folder.appendingPathComponent("quit.mp4")
        sessions.change(usb, movie: quitMovie)
        try await awaitReady()
        precondition(sessions.stopAll().isEmpty)
        precondition(FileManager.default.fileExists(atPath: quitMovie.path))
        precondition(sessions.issues.isEmpty)
        let failedLaunch = MirrorSessions(scrcpy: "/nonexistent-amirror-test-executable")
        failedLaunch.start(usb)
        precondition(failedLaunch.issues.count == 1 && failedLaunch.issues.first?.device.id == id)
        let failedIssue = failedLaunch.issues[0]
        failedLaunch.dismissIssue(failedIssue.id)
        precondition(failedLaunch.issues.isEmpty)
        let forced = MirrorSessions(scrcpy: tool.path)
        let termMovie = folder.appendingPathComponent("term.mp4")
        let partialMovie = folder.appendingPathComponent("partial.mp4")
        let partialID = UUID().uuidString
        settings.save(partialID)
        defer { UserDefaults.standard.removeObject(forKey: "mirror.profile." + partialID) }
        try Data("keep this recording".utf8).write(to: partialMovie)
        forced.change(device("test-term"), movie: termMovie)
        try await awaitReady()
        forced.change(device("test-kill", id: partialID), movie: partialMovie)
        try await awaitReady()
        let missingID = UUID().uuidString
        settings.save(missingID)
        defer { UserDefaults.standard.removeObject(forKey: "mirror.profile." + missingID) }
        let missingMovie = folder.appendingPathComponent("missing.mp4")
        forced.change(device("test-missing", id: missingID), movie: missingMovie)
        try await awaitReady()
        let failures = forced.stopAll()
        precondition(failures.map(\.destination) == [missingMovie, partialMovie])
        precondition(failures[0].recoveryFile == nil)
        let termResult = try Data(contentsOf: termMovie)
        let partialDestination = try Data(contentsOf: partialMovie)
        let leftovers = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(".adb-mirror-") }
        precondition(termResult.suffix(5) == Data("moovx".utf8))
        precondition(partialDestination == Data("keep this recording".utf8))
        precondition(leftovers.count == 1 && failures[1].recoveryFile?.resolvingSymlinksInPath().path == leftovers[0].resolvingSymlinksInPath().path)
        let partialData = try Data(contentsOf: leftovers[0])
        precondition(partialData.suffix(5) == Data("mdatv".utf8))
        precondition(forced.active.isEmpty && forced.recording.isEmpty)
        print("Quit finalized the recorder that handled SIGTERM and preserved the partial recording after SIGKILL.")
        let feed = DisplayFeed()
        let folding = MirrorSessions(scrcpy: tool.path, awakeDisplay: { _ in await feed.value })
        settings.display = -1
        settings.save(id)
        folding.start(usb)
        try await awaitReady()
        func recordedDisplay(_ id: Int) throws -> Bool {
            try String(contentsOf: arguments, encoding: .utf8).contains("--display-id=\(id)")
        }
        let first = try recordedDisplay(0)
        precondition(first)
        await feed.update(1)
        folding.sync([usb])
        try await awaitReady()
        let cover = try recordedDisplay(1)
        precondition(cover)
        let snap = await folding.screenshotDisplay(usb)
        precondition(snap == 1)
        let duringFold = folder.appendingPathComponent("fold.mp4")
        folding.change(usb, movie: duringFold)
        try await awaitReady()
        await feed.update(0)
        folding.sync([usb])
        try await Task.sleep(for: .milliseconds(100))
        precondition(folding.recording.contains(id) && !FileManager.default.fileExists(atPath: ready.path))
        folding.change(usb, movie: nil)
        try await awaitReady()
        let inner = try recordedDisplay(0)
        precondition(inner && FileManager.default.fileExists(atPath: duringFold.path))
        folding.stopAll()
        let standalone = MirrorWindow(title: "Helper Standalone", screen: nil)
        standalone.installHelper(model: "Pixel 10a", switchToADB: nil, controlsActive: true, blockedReason: "") { _, _, _ in }
        let snapshot = folding.menuMirrorSnapshot(standaloneKeyWindow: standalone)
        precondition(snapshot?.canPin == true && snapshot?.canDisconnect == true)
        precondition(snapshot?.controls.contains("home") == true)
        standalone.close()
        print("Auto-follow, screenshot targeting and uninterrupted recording across a posture change passed.")
        print("Display mapping, profile settings, reconnect, close, cancel and recording finalization passed.")
    }
}
