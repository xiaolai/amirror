import Foundation

@main
struct AppLauncherSmoke {
    @MainActor static func main() async throws {
        let first = LaunchableApp(id: "org.example.chat", name: "聊天")
        let second = LaunchableApp(id: "org.example.tool", name: "A third-party app name with over thirty characters")
        let raw = """
        [server] INFO: List of apps:
         * 聊天                             org.example.chat
         - A third-party app name with over thirty characters
                                          org.example.tool
         - Another name                   org.example.tool
         - A third-party app name with over thirty characters
                                          org.example.tool
        SDL warning
        """
        let parsed = LaunchableApp.parse(raw)
        precondition(Set(parsed) == Set([first, second]))
        precondition(!LaunchableApp.validPackage("org.bad;false"))
        precondition(!LaunchableApp.validPackage("org.$(id)"))
        precondition(AppLaunchTools.virtualDisplay(in: "[server] INFO: New display: 1600x1200/160 (id=12)") == 12)
        precondition(AppLaunchTools.virtualDisplay(in: "[server] INFO: New display: 1600x1200/160 (id=12)\r") == 12)
        precondition(AppLaunchTools.virtualDisplay(in: "On original display (id=0)") == nil)
        precondition(AppLaunchTools.virtualDisplay(in: "[server] INFO: New display: 1600x1200/160 (id=0)") == nil)
        precondition(AppLaunchTools.virtualDisplay(in: "[server] INFO: New display: 1600x1200/160 (id=2147483648)") == nil)
        precondition(AppLaunchTools.virtualDisplay(in: "other log New display: 1600x1200/160 (id=12)") == nil)

        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let favorites = AndroidAppLauncher(defaults: defaults)
        favorites.toggle(first, deviceID: "One")
        favorites.toggle(second, deviceID: "Two")
        let restored = AndroidAppLauncher(defaults: defaults)
        precondition(restored.favorites["One"] == [first])
        precondition(restored.favorites["Two"] == [second])
        restored.reconcileFavorites(with: [], deviceID: "Two")
        precondition(restored.favorites["Two"] == nil)
        restored.toggle(first, deviceID: "One")
        precondition(AndroidAppLauncher(defaults: defaults).favorites.isEmpty)
        try await checkLauncherRouting()
        print("App list parsing, package validation, virtual displays, per-device favorites and launcher routing passed.")
    }

    private static func checkLauncherRouting() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let adb = directory.appendingPathComponent("adb")
        let log = directory.appendingPathComponent("adb.log")
        let script = #"""
        #!/bin/sh
        [ "$ADB_SERVER_SOCKET" = tcp:127.0.0.1:5042 ] && [ "$ANDROID_ADB_SERVER_PORT" = 5042 ] || exit 2
        [ "$1 $2 $3 $4 $5 $6 $7 $8" = "-H 127.0.0.1 -P 5042 -s test-serial shell -T" ] || exit 2
        shift 8
        printf '%s\n' "$*" >> "$0.log"
        case "$*" in
            cmd*LAUNCHER*" -p org.example.chat")
                printf '%s\n' 'priority=0 preferredOrder=0 match=0x108000 specificIndex=-1 isDefault=false' \
                    'org.example.chat/.Main$Nested' ;;
            cmd*LEANBACK_LAUNCHER*" -p org.example.tv")
                printf '%s\n' 'org.example.tv/com.vendor.TvActivity' ;;
            cmd*LAUNCHER*" -p org.example.tv")
                printf '%s\n' 'No activity found' ;;
            cmd*LEANBACK_LAUNCHER*" -p org.example.stale")
                printf '%s\n' 'org.example.stale/.TvActivity' ;;
            cmd*LAUNCHER*" -p org.example.stale")
                printf '%s\n' 'org.example.stale/.RemovedActivity' ;;
            cmd*LEANBACK_LAUNCHER*" -p org.example.invalid")
                printf '%s\n' 'org.example.invalid/.Main;echo injected' ;;
            cmd*LAUNCHER*" -p org.example.invalid")
                printf '%s\n' 'org.example.invalid.other/.Launcher' ;;
            am*RemovedActivity*)
                printf '%s\n' 'Error type 3' 'Error: Activity class {org.example.stale/.RemovedActivity} does not exist.'
                exit 1 ;;
            am*) printf '%s\n' 'Status: ok' ;;
            *) exit 2 ;;
        esac
        """#
        try script.write(to: adb, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: adb.path)
        let device = MirrorDevice(id: "test", name: "Test phone", detail: "", serial: "test-serial",
                                  port: 5042, online: true, isEmulator: false)

        for display in [12, 0] {
            try await AppLaunchTools.start(.init(id: "org.example.chat", name: "Chat"), on: device, display: display, adb: adb.path)
        }
        try await AppLaunchTools.start(.init(id: "org.example.tv", name: "TV"), on: device, display: 12, adb: adb.path)
        try await AppLaunchTools.start(.init(id: "org.example.stale", name: "Stale"), on: device, display: 12, adb: adb.path)
        do {
            try await AppLaunchTools.start(.init(id: "org.example.invalid", name: "Invalid"), on: device, display: 12, adb: adb.path)
            preconditionFailure("Unsafe launcher output must never reach am start")
        } catch let error as CaptureError {
            precondition(error.localizedDescription.contains("could not find a launcher activity for Invalid"))
        }

        let resolve = "cmd package resolve-activity --brief --user current"
        let launch = "-a android.intent.action.MAIN -c android.intent.category.LAUNCHER"
        let leanback = "-a android.intent.action.MAIN -c android.intent.category.LEANBACK_LAUNCHER"
        let commands = try String(contentsOf: log, encoding: .utf8).split(whereSeparator: \.isNewline).map(String.init)
        precondition(commands == [
            "\(resolve) \(launch) -p org.example.chat",
            "am start -W --display 12 \(launch) -n 'org.example.chat/.Main$Nested'",
            "\(resolve) \(launch) -p org.example.chat",
            "am start -W \(launch) -n 'org.example.chat/.Main$Nested'",
            "\(resolve) \(launch) -p org.example.tv",
            "\(resolve) \(leanback) -p org.example.tv",
            "am start -W --display 12 \(leanback) -n 'org.example.tv/com.vendor.TvActivity'",
            "\(resolve) \(launch) -p org.example.stale",
            "am start -W --display 12 \(launch) -n 'org.example.stale/.RemovedActivity'",
            "\(resolve) \(leanback) -p org.example.stale",
            "am start -W --display 12 \(leanback) -n 'org.example.stale/.TvActivity'",
            "\(resolve) \(launch) -p org.example.invalid",
            "\(resolve) \(leanback) -p org.example.invalid",
        ])
    }
}
