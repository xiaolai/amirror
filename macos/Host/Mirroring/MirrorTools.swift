import Foundation

/// Executables and matching resources included in a release bundle.
/// Legacy `scrcpy-hosted` and upstream `scrcpy` CLI binaries were removed in Phase 2.
enum MirrorTools {
    private static var helpers: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers", isDirectory: true)
    }

    private static func executable(_ name: String) -> String? {
        let path = helpers.appendingPathComponent(name).path
        return FileManager.default.isExecutableFile(atPath: path) ? path : nil
    }

    static var adbPath: String? { executable("adb") }

    static var environment: [String: String] {
        var environment = ProcessInfo.processInfo.environment
        if let adbPath { environment["ADB"] = adbPath }
        if let dir = Bundle.main.resourceURL?.appendingPathComponent("scrcpy", isDirectory: true) {
            let server = dir.appendingPathComponent("scrcpy-server").path
            if FileManager.default.fileExists(atPath: server) {
                environment["SCRCPY_SERVER_PATH"] = server
            }
        }
        return environment
    }
}
