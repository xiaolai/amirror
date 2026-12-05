import Foundation

@main
struct AndroidControlsSmoke {
    static func main() async throws {
        func posture(_ name: String) -> PhonePosture {
            PhonePosture.parse("Committed state: DeviceState{identifier=5, name='\(name)', app_accessible=true}")
        }
        for name in ["CLOSED_HALL", "CLOSED", "FOLDED"] { precondition(posture(name) == .folded) }
        for name in ["TENT", "HALF_OPENED_QVD", "HALF_OPENED_MAIN"] { precondition(posture(name) == .halfOpen) }
        for name in ["OPENED", "OPENED_HALL", "UNFOLDED"] { precondition(posture(name) == .unfolded) }
        precondition(posture("DEFAULT") == .unknown)
        precondition(PhonePosture.parse("5") == .unknown)
        let display = "Display id 1: DisplayInfo{displayId 1, state ON, type INTERNAL, something}, isValid=true"
        precondition(AndroidControls.activeDisplay(in: display) == 1)
        precondition(AndroidControls.activeDisplay(in: display + "\n" + display.replacingOccurrences(of: "id 1:", with: "id 2:")) == nil)
        precondition(AndroidControls.activeDisplay(in: display.replacingOccurrences(of: "ON,", with: "DOZE,")) == nil)
        precondition(AndroidControls.activeDisplay(in: display.replacingOccurrences(of: "INTERNAL,", with: "VIRTUAL,")) == nil)
        precondition(AndroidControls.activeDisplay(in: display.replacingOccurrences(of: "true", with: "false")) == nil)
        let panels = """
          DisplayDeviceInfo{"Built-in Screen": uniqueId="local:135"}
            mIsCliDisplay=false
          DisplayDeviceInfo{"Built-in Screen": uniqueId="local:246"}
            mIsCliDisplay=true
            mBaseDisplayInfo=DisplayInfo{"Built-in Screen", displayId 0, state OFF, committedState OFF, type INTERNAL, uniqueId "local:135"}
            mBaseDisplayInfo=DisplayInfo{"Built-in Screen", displayId 7, state OFF, committedState OFF, type INTERNAL, uniqueId "local:246"}
            mBaseDisplayInfo=DisplayInfo{"scrcpy", displayId 42, state ON, committedState UNKNOWN, type VIRTUAL, uniqueId "virtual:42"}
        """
        let closed = "\nCommitted state: DeviceState{identifier=11, name='CLOSED_HALL'}"
        let opened = "\nCommitted state: DeviceState{identifier=18, name='OPENED'}"
        precondition(AndroidControls.activeDisplay(in: panels + closed) == 7)
        precondition(AndroidControls.activeDisplay(in: panels + opened) == 0)
        precondition(AndroidControls.activeDisplay(in: panels) == nil)
        let litCover = panels.replacingOccurrences(of: "displayId 7, state OFF", with: "displayId 7, state ON")
        precondition(AndroidControls.activeDisplay(in: litCover) == 7)
        precondition(AndroidControls(environment: [:]) == nil)
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: temp) }
        let adb = temp.appendingPathComponent("adb")
        let log = temp.appendingPathComponent("log")
        let script = #"""
        #!/bin/sh
        [ "$1" = "-H" ] && [ "$2" = "127.0.0.1" ] && [ "$3" = "-P" ] && [ "$4" = 5039 ] &&
          [ "$5" = "-s" ] && [ "$6" = "test-device" ] && [ "$7" = "shell" ] && [ "$8" = "-T" ] || exit 1
        echo "$9" >> "$(dirname "$0")/log"
        case "$9" in
          *category.HOME*) echo "example.launcher/.Home" ;;
          *resolve-activity*ALL_APPS*) echo "example.launcher/.Drawer" ;;
          "am start"*) echo "Status: ok" ;;
          *device_state*) echo "Committed state: DeviceState{identifier=42, name='CLOSED_HALL'}" ;;
          *get-displays*) echo 'Display id 1: DisplayInfo{displayId 1, state ON, type INTERNAL, something}' ;;
        esac
        """#
        try script.write(to: adb, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: adb.path)
        let target = AndroidControls(adbPath: adb.path, serial: "test-device", serverPort: 5039, display: 1)
        for action in [PhoneControl.back, .home, .recents, .volumeUp, .volumeDown, .power, .allApps] {
            try await target.send(action)
        }
        let current = try await target.posture(), awake = try await target.activeBuiltInDisplay()
        precondition(current == .folded && awake == 1)
        let commands = try String(contentsOf: log, encoding: .utf8)
        for code in [4, 3, 187, 24, 25, 26] { precondition(commands.contains("input -d 1 keyevent \(code)\n")) }
        precondition(commands.contains("am start -W --display 1 -a android.intent.action.ALL_APPS -p example.launcher"))
        let fallback = #"""
        #!/bin/sh
        dir=$(dirname "$0")
        cmd="$9"
        case "$cmd" in
          *category.HOME*) echo 'test.launcher/.Home' ;;
          *resolve-activity*) echo 'No activity found' ;;
          *keyevent*|*swipe*) echo "$cmd" >> "$dir/fallback-log"; case "$cmd" in *swipe*) touch "$dir/drawer";; esac ;;
          *"dumpsys activity"*) if [ -f "$dir/drawer" ]; then echo 'mCurrentStableState:AllApps'; else echo 'mState:Normal'; fi ;;
          *get-displays*) echo 'Display id 0: DisplayInfo{displayId 0, real 600 x 1000, other}' ;;
        esac
        """#
        try fallback.write(to: adb, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: adb.path)
        do {
            try await target.send(.allApps)
            preconditionFailure("Secondary display must not run a global swipe")
        } catch is AndroidControls.Failure {}
        let primary = AndroidControls(adbPath: adb.path, serial: "test-device", serverPort: 5039, display: 0)
        try await primary.send(.allApps)
        let gestures = try String(contentsOf: temp.appendingPathComponent("fallback-log"), encoding: .utf8)
        precondition(gestures == "input keyevent 284\ninput keyevent 3\ninput swipe 300 750 300 250 280\n")
        print("Passed posture variants, awake display selection, controls scoped to device and display, and distinct launcher drawer.")
    }
}
