import Foundation

@main
struct DefaultsWiringSmoke {
    static func main() {
        let suiteName = "amirror.defaults.wiring.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            fputs("FAIL DefaultsWiringSmoke: could not create isolated UserDefaults suite\n", stderr)
            exit(1)
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(VideoQuality.sharp.rawValue, forKey: GlobalMirrorDefaults.qualityKey)
        defaults.set(90, forKey: GlobalMirrorDefaults.fpsKey)
        defaults.set(false, forKey: GlobalMirrorDefaults.audioKey)
        defaults.set(false, forKey: GlobalMirrorDefaults.reconnectKey)
        defaults.set(ClipboardSyncMode.textOnly.rawValue, forKey: GlobalMirrorDefaults.clipboardModeKey)

        let deviceID = "amirror-defaults-test-\(UUID().uuidString)"
        let fallback = MirrorProfile.read(deviceID, defaults: defaults)
        var failures: [String] = []
        if fallback.quality != .sharp { failures.append("quality expected .sharp, got \(fallback.quality)") }
        if fallback.fps != 90 { failures.append("fps expected 90, got \(fallback.fps)") }
        if fallback.audio != false { failures.append("audio expected false, got \(fallback.audio)") }
        if fallback.reconnect != false { failures.append("reconnect expected false, got \(fallback.reconnect)") }
        if fallback.clipboardSyncMode != .textOnly {
            failures.append("clipboardSyncMode expected .textOnly, got \(fallback.clipboardSyncMode)")
        }

        // Per-device override must win over saved global defaults.
        let overrideID = "amirror-override-test-\(UUID().uuidString)"
        var override = MirrorProfile()
        override.quality = .compact
        override.fps = 30
        override.audio = true
        override.reconnect = true
        override.clipboardSyncMode = .off
        override.save(overrideID, defaults: defaults)
        let readOverride = MirrorProfile.read(overrideID, defaults: defaults)
        if readOverride.quality != .compact { failures.append("override quality expected .compact, got \(readOverride.quality)") }
        if readOverride.fps != 30 { failures.append("override fps expected 30, got \(readOverride.fps)") }
        if readOverride.audio != true { failures.append("override audio expected true, got \(readOverride.audio)") }
        if readOverride.reconnect != true { failures.append("override reconnect expected true, got \(readOverride.reconnect)") }
        if readOverride.clipboardSyncMode != .off {
            failures.append("override clipboardSyncMode expected .off, got \(readOverride.clipboardSyncMode)")
        }

        // Legacy saved profile JSON with retired frameStyle key must decode cleanly.
        let legacyJSON = Data(#"{"quality":"Balanced","fps":30,"audio":false,"display":1,"reconnect":false,"frameStyle":"pixel"}"#.utf8)
        defaults.set(legacyJSON, forKey: "mirror.profile.legacy")
        let legacy = MirrorProfile.read("legacy", defaults: defaults)
        if legacy.display != 1 || legacy.fps != 30 || legacy.audio != false {
            failures.append("legacy profile decode failed: \(legacy)")
        }

        if !failures.isEmpty {
            fputs("FAIL DefaultsWiringSmoke: \(failures.joined(separator: "; "))\n", stderr)
            exit(1)
        }
        print("DefaultsWiringSmoke passed: MirrorProfile.read inherits GlobalMirrorDefaults, preserves per-device overrides, and ignores retired frameStyle.")
    }
}
