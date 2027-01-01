import Foundation

@main
struct OptionalHelperTrustSmoke {
    static func main() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let apk = dir.appendingPathComponent("bundle.apk")
        try Data("synthetic APK bytes".utf8).write(to: apk)
        let digest = AndroidProviderTrust.digest(of: apk)!
        let input = dir.appendingPathComponent("payload")
        let fixture = Data("synthetic provider input".utf8)
        try fixture.write(to: input)

        let image = AndroidProviderTrust(package: "app.amirror", authority: "app.amirror.clipboard.upload",
                                         provider: ".clipboard.image.UploadProvider")
        let notifications = AndroidProviderTrust(package: "app.amirror",
                                                 authority: "app.amirror.notifications",
                                                 provider: ".notifications.BridgeProvider")
        let selected = "device-one device product:fixture transport_id:18"
        let other = "device-two device product:fixture transport_id:19"
        precondition(AndroidProviderTrust.transportID(in: selected + "\n" + other, serial: "device-one") == "18")
        precondition(AndroidProviderTrust.transportID(in: selected + "\n" + selected, serial: "device-one") == nil)
        precondition(AndroidProviderTrust.transportID(in: other, serial: "device-one") == nil)
        precondition(AndroidProviderTrust.connectionIssue(in: "adb: device unauthorized.") == .unauthorized)
        precondition(AndroidProviderTrust.connectionIssue(in: "adb: device offline") == .disconnected)
        precondition(AndroidProviderTrust.connectionIssue(in: "adb: device 'device-one' not found") == .disconnected)
        precondition(AndroidProviderTrust.connectionIssue(in: "Error while contacting companion") == nil)
        for helper in [image, notifications] {
            let path = "package:/data/app/~~test==/selected-123==/base.apk"
            let component = helper.package + "/" + helper.provider
            let shortOwner = "Provider{1234 \(component)}"
            let fullOwner = "Provider{1234 \(helper.package)/\(helper.package)\(helper.provider)}"
            let expected = [
                "LISTING": path, "OWNER": shortOwner, "REGISTERED_PROVIDER": shortOwner,
                "AUTHORITY": helper.authority, "ACTIVE_USER": "11", "HARDWARE_SERIAL": "fixture-serial",
                "DIGEST": digest, "PACKAGE": helper.package,
            ]
            let script = helper.command(user: "11", digest: digest, serial: "fixture-serial", operation: ["/bin/cat"])
            let cases: [(String, [String: String], Bool)] = [
                ("short component", [:], true),
                ("full component", ["OWNER": fullOwner], true),
                ("wrong signer or artifact", ["DIGEST": String(repeating: "0", count: 64)], false),
                ("authority owned by another package", ["OWNER": "Provider{1234 example.other/.Provider}"], false),
                ("wrong provider class", ["OWNER": "Provider{1234 \(helper.package)/.Wrong}"], false),
                ("failed authority lookup", ["DUMP_EXIT": "1"], false),
                ("authority prefix only", ["AUTHORITY": helper.authority + ".other"], false),
                ("other Android user", ["ACTIVE_USER": "0"], false),
                ("other physical device", ["HARDWARE_SERIAL": "other"], false),
                ("missing package", ["LISTING": ""], false),
                ("package replaced", ["AFTER_LISTING": "package:/data/app/replaced/base.apk"], false),
                ("split APKs", ["LISTING": path + "\npackage:/data/app/selected/split_config.apk"], false),
            ]
            for (label, overrides, accepted) in cases {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/sh")
                process.arguments = ["-c", shellFixture + "\n" + script]
                process.environment = expected.merging(overrides) { _, new in new }
                    .merging(["CHECK_PATH": dir.appendingPathComponent("checked").path]) { _, new in new }
                process.standardInput = try FileHandle(forReadingFrom: input)
                let output = Pipe()
                process.standardOutput = output
                try process.run()
                let received = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                precondition(process.terminationStatus == (accepted ? 0 : AndroidProviderTrust.mismatchExit), label)
                precondition(received == (accepted ? fixture : Data()), label)
            }
        }

        let decoder = JSONDecoder()
        func recipient(_ title: String? = nil) throws -> NotificationReplyRecipient {
            var json: [String: Any] = ["app": "example.chat", "body": "synthetic body must be ignored"]
            json["title"] = title
            return try decoder.decode(NotificationReplyRecipient.self,
                                      from: JSONSerialization.data(withJSONObject: json))
        }
        let titled = try recipient("Project chat")
        let exactLimit = try recipient(String(repeating: "🙂", count: 80))
        precondition(titled.hasValidTitle && titled.title == "Project chat")
        precondition(exactLimit.hasValidTitle)
        precondition((try? recipient()) == nil)
        for title in ["", "   ", "Two\nlines", "Spoof\u{202E}", String(repeating: "x", count: 81)] {
            let invalid = try recipient(title)
            precondition(!invalid.hasValidTitle)
        }
        let fullReply = String(repeating: "🙂", count: NotificationReplyLimits.bytes / 4)
        precondition(NotificationReplyLimits.accepts(fullReply))
        precondition(!NotificationReplyLimits.accepts(fullReply + "a"))
        precondition(!NotificationReplyLimits.accepts(" \n "))
        let fullCatalog = Set((1...NotificationTransport.maxSources).map { "example.app.\($0)" })
        precondition(NotificationTransport.fitsSourceLimit(fullCatalog))
        precondition(!NotificationTransport.fitsSourceLimit(fullCatalog.union(["example.extra"])))
        let largeCatalog = Set(fullCatalog.map { $0 + String(repeating: "x", count: 200) })
        precondition(!NotificationTransport.fitsSourceLimit(largeCatalog))
        print("Optional helper trust and notification recipient fixtures passed.")
    }

    private static let shellFixture = #"""
    am() { [ "$1" = get-current-user ] && printf '%s\n' "$ACTIVE_USER"; }
    getprop() { [ "$1" = ro.serialno ] && printf '%s\n' "$HARDWARE_SERIAL"; }
    pm() {
        [ "$1" = path ] && [ "$2" = --user ] && [ "$3" = 11 ] && [ "$4" = "$PACKAGE" ] || return 2
        if [ -n "${AFTER_LISTING:-}" ] && [ -e "$CHECK_PATH" ]; then
            printf '%s\n' "$AFTER_LISTING"
        else
            printf '%s\n' "$LISTING"
        fi
    }
    sha256sum() { [ "$1" = "${LISTING#package:}" ] && printf '%s  %s\n' "$DIGEST" "$1"; }
    dumpsys() {
        [ "$1" = package ] && [ "$2" = "$package" ] || return 2
        if [ -n "${AFTER_LISTING:-}" ]; then : > "$CHECK_PATH"; fi
        printf 'Registered ContentProviders:\n  %s\n\nContentProvider Authorities:\n  [%s]:\n    %s\n\n' \
            "$REGISTERED_PROVIDER" "$AUTHORITY" "$OWNER"
        return "${DUMP_EXIT:-0}"
    }
    """#
}
