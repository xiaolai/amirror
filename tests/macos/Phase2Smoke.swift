import Foundation

private actor Counter {
    var count = 0
    func increment() { count += 1 }
    func value() -> Int { count }
}

@main
struct Phase2Smoke {
    static func main() async throws {
        // 1. ADBTrackParser incremental framing: split chunks, coalesced frames, 0000 unplug, malformed header.
        var parser = ADBTrackParser()
        let frame1Body = "serial-1\tdevice\n"
        let frame1 = String(format: "%04x%@", frame1Body.utf8.count, frame1Body)
        let bytes1 = Data(frame1.utf8)
        precondition(parser.feed(bytes1.prefix(2)) == [])
        precondition(parser.feed(bytes1.dropFirst(2).prefix(5)) == [])
        precondition(parser.feed(bytes1.dropFirst(7)) == [frame1Body])

        let frame2Body = "serial-2\toffline\n"
        let coalesced = "0000" + String(format: "%04x%@", frame2Body.utf8.count, frame2Body)
        precondition(parser.feed(Data(coalesced.utf8)) == ["", frame2Body])

        precondition(parser.feed(Data("ZZZZ".utf8)) == nil)
        precondition(parser.feed(Data("0000".utf8)) == [""])

        // 2. Capped exponential reconnect backoff.
        precondition((0...5).map(ADBTrackParser.backoffSeconds(attempt:)) == [1, 2, 4, 8, 15, 15])

        // 3. Live ADBDeviceTracker event-driven stream with fake adb binary.
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fakeADB = tmp.appendingPathComponent("adb")
        let script = """
        #!/bin/sh
        printf '000cdev1\tdevice\n'
        sleep 0.1
        printf '0000'
        sleep 5
        """
        try script.write(to: fakeADB, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeADB.path)

        let counter = Counter()
        let tracker = ADBDeviceTracker(
            adbPathProvider: { fakeADB.path },
            portProvider: { 5037 },
            onDevicesChanged: { await counter.increment() }
        )
        tracker.start()
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while await counter.value() < 2 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        tracker.stop()
        let finalCount = await counter.value()
        precondition(finalCount >= 2, "Expected at least 2 instant track-devices events")

        // 4. GlobalMirrorDefaults persistence.
        let suite = "amirror.phase2.defaults.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(VideoQuality.sharp.rawValue, forKey: GlobalMirrorDefaults.qualityKey)
        defaults.set(90, forKey: GlobalMirrorDefaults.fpsKey)
        defaults.set(false, forKey: GlobalMirrorDefaults.audioKey)
        defaults.set(false, forKey: GlobalMirrorDefaults.reconnectKey)
        defaults.set(ClipboardSyncMode.textOnly.rawValue, forKey: GlobalMirrorDefaults.clipboardModeKey)
        let profile = GlobalMirrorDefaults.defaultProfile(defaults: defaults)
        precondition(profile.quality == .sharp && profile.fps == 90 && !profile.audio && !profile.reconnect)
        precondition(profile.clipboardSyncMode == .textOnly)

        // 5. PhoneControl includes native rotate action.
        precondition(PhoneControl.allCases.contains(.rotate))

        print("Phase 2 ADBTrackParser, event-driven ADBDeviceTracker, GlobalMirrorDefaults, and native rotate control passed.")
    }
}
