import Foundation

/// Executables and matching resources included in a release bundle.
enum MirrorTools {
    private static var helpers: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers", isDirectory: true)
    }

    private static func executable(_ name: String) -> String? {
        let path = helpers.appendingPathComponent(name).path
        return FileManager.default.isExecutableFile(atPath: path) ? path : nil
    }

    static var adbPath: String? { executable("adb") }
    static var hostedScrcpyPath: String? { executable("scrcpy-hosted") }
    static var scrcpyPath: String? { executable("scrcpy") }

    static var viewerChromePath: String? {
        let path = Bundle.main.privateFrameworksURL?.appendingPathComponent("libMirrorChrome.dylib").path
        return path.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
    }

    static var environment: [String: String] {
        var environment = ProcessInfo.processInfo.environment
        if let adbPath { environment["ADB"] = adbPath }
        if let dir = Bundle.main.resourceURL?.appendingPathComponent("scrcpy", isDirectory: true) {
            let server = dir.appendingPathComponent("scrcpy-server").path
            if FileManager.default.fileExists(atPath: server) {
                environment["SCRCPY_SERVER_PATH"] = server
                environment["SCRCPY_ICON_DIR"] = dir.path
            }
        }
        return environment
    }
}
