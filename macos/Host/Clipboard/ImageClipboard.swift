import AppKit
import CryptoKit
import Darwin
import ImageIO
import UniformTypeIdentifiers

enum ImageClipboard {
    static let maxBytes = 8 * 1024 * 1024
    static let maxSourceBytes = 24 * 1024 * 1024
    static let maxDimension = 4096
    static let maxPixels = 12_000_000
    private static let minimumAndroidAPI = 29
    // Android waits four seconds for window focus. Leave time for launch and readback.
    private static let statusTimeout: Duration = .seconds(6)

    struct Target: Hashable, Sendable {
        let adbPath: String
        let serial: String
        let port: Int
        let hardwareSerial: String?

        init(adbPath: String, serial: String, port: Int, hardwareSerial: String? = nil) {
            self.adbPath = adbPath
            self.serial = serial
            self.port = port
            self.hardwareSerial = hardwareSerial
        }
    }

    struct Failure: LocalizedError {
        let errorDescription: String?

        init(_ message: String) { errorDescription = message }
    }

    private static let package = "mirror.clipboard.image"
    private static let trust = AndroidProviderTrust(package: package, authority: "mirror.clipboard.image.upload",
                                                    provider: ".UploadProvider")
    private static let uploadURI = "content://\(trust.authority)"
    private static let installRequired = "Install the bundled image clipboard helper on this Android device first."

    private static var bundledAPK: URL? {
        Bundle.main.url(forResource: "ImageClipboardHelper", withExtension: "apk")
    }
    private static let protocolVersion = "adbmirror-image-v1"
    private static let transfers = Transfers()

    private actor Transfers {
        private var busy = Set<Target>()

        func publish(_ png: Data, to target: Target, apk: URL?) async throws -> String {
            guard busy.insert(target).inserted else {
                throw Failure("An image is already being sent to this Android device.")
            }
            defer { busy.remove(target) }
            return try await ImageClipboard.transfer(png, to: target, apk: apk)
        }
    }

    /// Call on the main actor from the explicit Copy Image to Android action.
    @MainActor
    static func copy(to target: Target) async throws {
        let source = try readImage(.general)
        try await Task.detached(priority: .userInitiated) {
            let png = try normalize(source)
            _ = try await publishPNG(png, to: target)
        }.value
    }

    /// Querying helper availability does not read the Mac pasteboard.
    static func helperAvailable(on target: Target, apk: URL? = nil) async throws -> Bool {
        guard let digest = AndroidProviderTrust.digest(of: apk ?? bundledAPK) else {
            throw Failure("The optional Android image clipboard helper is missing from this build.")
        }
        try await checkAndroidVersion(on: target)
        let user = try await currentUser(target)
        do {
            guard let version = try await status("protocol", user: user, digest: digest, target: target) else {
                throw Failure("The Android image clipboard helper did not respond. Check the device connection and refresh.")
            }
            return version == protocolVersion
        } catch AndroidProviderTrust.Mismatch.unverified {
            return false
        }
    }

    /// Call only after the user chooses to install the optional helper on this target.
    static func installHelper(on target: Target) async throws {
        guard let apk = bundledAPK else {
            throw Failure("The optional Android image clipboard helper is missing from this build.")
        }
        try await installHelper(apk: apk, on: target)
    }

    static func installHelper(apk: URL, on target: Target) async throws {
        let listing = try await run(["devices", "-l"], on: target, selectSerial: false)
        guard listing.exitCode == 0,
              let transport = AndroidProviderTrust.transportID(in: listing.output, serial: target.serial),
              let digest = AndroidProviderTrust.digest(of: apk) else {
            throw Failure("Could not reach the selected device or read the bundled helper.")
        }
        if let serial = target.hardwareSerial {
            let identity = try await run(["shell", "-n", "-T", "getprop ro.serialno"], on: target, transport: transport)
            guard identity.exitCode == 0, identity.output.trimmingCharacters(in: .whitespacesAndNewlines) == serial else {
                throw Failure("The selected Android device is no longer connected.")
            }
        }
        try await checkAndroidVersion(on: target, transport: transport)
        let user = try await currentUser(target, transport: transport)
        let result = try await run(["install", "--user", user, "-r", apk.path], on: target,
                                   transport: transport, timeout: 60)
        guard result.exitCode == 0, result.output.split(whereSeparator: \.isNewline).contains("Success"),
              (try? await status("protocol", user: user, digest: digest, target: target,
                                 transport: transport)) == protocolVersion else {
            throw Failure("Could not install the image clipboard helper on the selected Android device.")
        }
    }

    /// Accepts image representations only. An image file URL is not a clipboard image.
    @MainActor
    static func readImage(_ pasteboard: NSPasteboard) throws -> Data {
        let change = pasteboard.changeCount
        let supported: [NSPasteboard.PasteboardType] = [
            .png, .tiff, .init(UTType.jpeg.identifier), .init(UTType.heic.identifier),
            .init(UTType.gif.identifier), .init(UTType.webP.identifier)
        ]
        let type = pasteboard.availableType(from: supported)
        guard let type, let data = pasteboard.data(forType: type), !data.isEmpty else {
            throw Failure("Copy an image on the Mac first.")
        }
        guard change == pasteboard.changeCount else {
            throw Failure("The Mac clipboard changed. Copy the image again and retry.")
        }
        guard data.count <= maxSourceBytes else {
            throw Failure("The Mac clipboard image exceeds 24 MiB.")
        }
        return data
    }

    static func normalize(_ source: Data) throws -> Data {
        guard !source.isEmpty, source.count <= maxSourceBytes,
              let imageSource = CGImageSourceCreateWithData(source as CFData,
                    [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else {
            throw Failure("Could not read the Mac clipboard image.")
        }
        guard width <= maxDimension, height <= maxDimension, width * height <= maxPixels else {
            throw Failure("The image must be at most 4096 pixels per side and 12 megapixels.")
        }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height),
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, options as CFDictionary) else {
            throw Failure("Could not decode the Mac clipboard image.")
        }
        let png = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil) else {
            throw Failure("Could not prepare the Android clipboard image.")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw Failure("Could not prepare the Android clipboard image.")
        }
        guard png.length <= maxBytes else {
            throw Failure("The Android clipboard PNG exceeds 8 MiB.")
        }
        return png as Data
    }

    @discardableResult
    static func publishPNG(_ png: Data, to target: Target, apk: URL? = nil) async throws -> String {
        try await transfers.publish(png, to: target, apk: apk)
    }

    struct StagedImage: Sendable {
        let token: String
        let contentURI: String
        let user: String
        let digest: String
    }

    /// Stages PNG bytes via UploadProvider so a UID-2000 ClipboardAgent can attempt non-focus-stealing
    /// IClipboard.setPrimaryClip first before falling back to PublishActivity.
    static func stagePNG(_ png: Data, to target: Target, apk: URL? = nil) async throws -> StagedImage {
        guard !png.isEmpty, png.count <= maxBytes else {
            throw Failure("The Android clipboard PNG must be between 1 byte and 8 MiB.")
        }
        guard let digest = AndroidProviderTrust.digest(of: apk ?? bundledAPK) else { throw Failure(installRequired) }
        let user = try await currentUser(target)
        do {
            guard try await status("protocol", user: user, digest: digest, target: target) == protocolVersion else {
                throw Failure(installRequired)
            }
            let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            let hash = SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined()
            let write = try await runTrusted(
                ["content", "write", "--user", user, "--uri", "\(uploadURI)/\(token)/\(hash)"],
                user: user, digest: digest, input: png, on: target
            )
            guard write.exitCode == 0,
                  try await waitFor("ready", token: token, user: user, digest: digest, target: target) else {
                throw Failure("Android could not stage the clipboard image.")
            }
            return StagedImage(
                token: token,
                contentURI: "content://mirror.clipboard.image.provider/\(token).png",
                user: user,
                digest: digest
            )
        } catch AndroidProviderTrust.Mismatch.unverified {
            throw Failure(installRequired)
        }
    }

    static func publishStagedViaActivity(_ staged: StagedImage, on target: Target) async throws {
        let launch = try await runTrusted(["am", "start", "--user", staged.user,
                                           "-n", "\(package)/.PublishActivity", "--es", "token", staged.token],
                                          user: staged.user, digest: staged.digest, on: target)
        guard launch.exitCode == 0,
              try await waitFor("published", token: staged.token, user: staged.user, digest: staged.digest, target: target) else {
            throw Failure("Android did not confirm the image on its clipboard. Unlock the device and try again.")
        }
    }

    private static func transfer(_ png: Data, to target: Target, apk: URL?) async throws -> String {
        guard !png.isEmpty, png.count <= maxBytes else {
            throw Failure("The Android clipboard PNG must be between 1 byte and 8 MiB.")
        }
        guard let digest = AndroidProviderTrust.digest(of: apk ?? bundledAPK) else { throw Failure(installRequired) }
        let user = try await currentUser(target)
        do {
            guard try await status("protocol", user: user, digest: digest, target: target) == protocolVersion else {
                throw Failure(installRequired)
            }
            let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            let hash = SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined()
            let write = try await runTrusted(
                ["content", "write", "--user", user, "--uri", "\(uploadURI)/\(token)/\(hash)"],
                user: user, digest: digest, input: png, on: target
            )
            guard write.exitCode == 0,
                  try await waitFor("ready", token: token, user: user, digest: digest, target: target) else {
                throw Failure("Android could not stage the clipboard image.")
            }
            let launch = try await runTrusted(["am", "start", "--user", user,
                                               "-n", "\(package)/.PublishActivity", "--es", "token", token],
                                              user: user, digest: digest, on: target)
            guard launch.exitCode == 0,
                  try await waitFor("published", token: token, user: user, digest: digest, target: target) else {
                throw Failure("Android did not confirm the image on its clipboard. Unlock the device and try again.")
            }
            return token
        } catch AndroidProviderTrust.Mismatch.unverified {
            throw Failure(installRequired)
        }
    }

    private static func currentUser(_ target: Target, transport: String? = nil) async throws -> String {
        let result = try await run(["shell", "-n", "-T", "am get-current-user"], on: target, transport: transport)
        let value = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.exitCode == 0, let user = Int32(value), user >= 0 else {
            if let issue = AndroidProviderTrust.connectionIssue(in: result.output) { throw issue }
            throw Failure("Could not determine the active Android user. Check the device connection and try again.")
        }
        return String(user)
    }

    private static func checkAndroidVersion(on target: Target, transport: String? = nil) async throws {
        let result = try await run(["shell", "-n", "-T", "getprop ro.build.version.sdk"], on: target,
                                   transport: transport)
        guard result.exitCode == 0, let api = Int(result.output.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            if let issue = AndroidProviderTrust.connectionIssue(in: result.output) { throw issue }
            throw Failure("Could not check the Android version. Check the device connection and refresh.")
        }
        guard api >= minimumAndroidAPI else { throw Failure("Image clipboard requires Android 10 or later.") }
    }

    private static func waitFor(_ expected: String, token: String, user: String, digest: String, target: Target) async throws -> Bool {
        let end = ContinuousClock.now.advanced(by: statusTimeout)
        repeat {
            if try await status("status", token: token, user: user, digest: digest, target: target) == expected { return true }
            try await Task.sleep(for: .milliseconds(150))
        } while ContinuousClock.now < end
        return false
    }

    private static func status(
        _ method: String, token: String? = nil, user: String, digest: String, target: Target, transport: String? = nil
    ) async throws -> String? {
        var arguments = ["content", "call", "--user", user, "--uri", uploadURI, "--method", method]
        if let token { arguments += ["--arg", token] }
        let result = try await runTrusted(arguments, user: user, digest: digest, on: target, transport: transport)
        guard result.exitCode == 0 else { return nil }
        let prefix = "Result: Bundle[{mirrorStatus="
        return result.output.split(whereSeparator: \.isNewline).first { $0.hasPrefix(prefix) && $0.hasSuffix("}]") }
            .map { String($0.dropFirst(prefix.count).dropLast(2)) }
    }

    private static func runTrusted(
        _ command: [String], user: String, digest: String, input: Data? = nil, on target: Target, transport: String? = nil
    ) async throws -> CommandResult {
        let script = trust.command(user: user, digest: digest, serial: target.hardwareSerial, operation: command)
        let shell = input == nil ? ["shell", "-n", "-T", script] : ["shell", "-T", script]
        let result = try await run(shell, input: input, on: target, transport: transport)
        if result.exitCode == AndroidProviderTrust.mismatchExit {
            throw AndroidProviderTrust.Mismatch.unverified
        }
        return result
    }

    private struct CommandResult: Sendable {
        let exitCode: Int32
        let output: String
    }

    private static func run(
        _ arguments: [String], input: Data? = nil, on target: Target, selectSerial: Bool = true,
        transport: String? = nil, timeout: Double = 15
    ) async throws -> CommandResult {
        guard (1...65535).contains(target.port), !target.serial.isEmpty,
              !target.serial.utf8.contains(0),
              FileManager.default.isExecutableFile(atPath: target.adbPath) else {
            throw Failure("Select a connected Android device with ADB available.")
        }
        return try await Task.detached(priority: .utility) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: target.adbPath)
            var selection = ["-H", "localhost", "-P", String(target.port)]
            if let transport { selection += ["-t", transport] }
            else if selectSerial { selection += ["-s", target.serial] }
            process.arguments = selection + arguments
            var environment = ProcessInfo.processInfo.environment
            for key in ["ADB_SERVER_SOCKET", "ANDROID_ADB_SERVER_ADDRESS", "ANDROID_ADB_SERVER_PORT", "ADB_TRACE"] {
                environment.removeValue(forKey: key)
            }
            process.environment = environment

            let output = Pipe()
            let stdin = input.map { _ in Pipe() }
            let writer = stdin?.fileHandleForWriting
            if let writer { _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) }
            process.standardInput = stdin.map { $0 as Any } ?? FileHandle.nullDevice
            process.standardOutput = output
            process.standardError = output
            do {
                try process.run()
            } catch {
                throw Failure("Could not start ADB for the selected Android device.")
            }

            let deadline = DispatchWorkItem {
                if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
            defer { deadline.cancel() }
            if let input, let writer {
                DispatchQueue.global(qos: .utility).async {
                    defer { try? writer.close() }
                    try? writer.write(contentsOf: input)
                }
            }
            var diagnostics = Data()
            let reader = output.fileHandleForReading
            while let chunk = try reader.read(upToCount: 4096), !chunk.isEmpty {
                diagnostics.append(contentsOf: chunk.prefix(max(0, 8192 - diagnostics.count)))
            }
            process.waitUntilExit()
            return CommandResult(exitCode: process.terminationStatus, output: String(decoding: diagnostics, as: UTF8.self))
        }.value
    }
}

// Shared with NotificationTransport. Keep this here so the image smoke test can compile this file alone.
struct AndroidProviderTrust {
    enum Mismatch: Error { case unverified }
    static let mismatchExit: Int32 = 77

    enum ConnectionIssue: LocalizedError {
        case unauthorized, disconnected

        var errorDescription: String? {
            switch self {
            case .unauthorized: "Authorize USB debugging on Android, then refresh."
            case .disconnected: "Reconnect the Android device, then refresh."
            }
        }
    }

    static func connectionIssue(in diagnostics: String) -> ConnectionIssue? {
        let messages = diagnostics.split(whereSeparator: \.isNewline).map { $0.lowercased() }
        if messages.contains(where: { $0.hasPrefix("adb:") && $0.contains("unauthorized") }) {
            return .unauthorized
        }
        if messages.contains(where: { $0.hasPrefix("adb:") && ($0.contains("offline") ||
            $0.contains("not found") || $0.contains("no devices") || $0.contains("failed to connect")) }) {
            return .disconnected
        }
        return nil
    }

    let package: String
    let authority: String
    let provider: String

    static func transportID(in listing: String, serial: String) -> String? {
        let matches = listing.split(whereSeparator: \.isNewline).compactMap { line -> UInt64? in
            let fields = line.split(whereSeparator: \.isWhitespace)
            let prefix = "transport_id:"
            guard fields.count >= 2, fields[0] == serial, fields[1] == "device",
                  let field = fields.dropFirst(2).first(where: { $0.hasPrefix(prefix) }) else { return nil }
            return UInt64(field.dropFirst(prefix.count))
        }
        guard matches.count == 1, let match = matches.first else { return nil }
        return String(match)
    }

    static func digest(of apk: URL?) -> String? {
        guard let apk, let bytes = try? Data(contentsOf: apk), !bytes.isEmpty else { return nil }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    // Query Android's package manager before contacting the provider. Use one ADB shell command
    // so the checks and the operation travel through the same ADB transport and use a numeric user.
    // Only the exact bundled monolithic APK is accepted. A split APK install cannot match.
    func command(user: String, digest: String, serial: String? = nil, operation: [String]) -> String {
        let authorityPattern = authority.replacingOccurrences(of: ".", with: #"\."#)
        let component = package + "/" + provider + "}"
        let fullComponent = package + "/" + package + provider + "}"
        let quote = Self.quote
        let checkSerial = serial.map {
            #"hardware=$(getprop ro.serialno </dev/null) && [ "$hardware" = \#(quote($0)) ] || deny"#
        } ?? ""
        return #"""
        set -o pipefail
        deny() { exit \#(Self.mismatchExit); }
        user=\#(quote(user))
        package=\#(quote(package))
        \#(checkSerial)
        active_user=$(am get-current-user </dev/null) && [ "$active_user" = "$user" ] || deny
        listing=$(pm path --user "$user" "$package" </dev/null) || deny
        case "$listing" in package:/data/app/*/base.apk) ;; *) deny ;; esac
        apk=${listing#package:}
        case "$apk" in *[!a-zA-Z0-9_./~=+-]*) deny ;; esac
        sum=$(sha256sum "$apk" </dev/null) || deny
        [ "${sum%% *}" = \#(quote(digest)) ] || deny
        owner=$(dumpsys package "$package" </dev/null | sed -n '/^ContentProvider Authorities:$/,/^[^[:space:]]/ {
            /^[[:space:]]*\[\#(authorityPattern)\]:[[:space:]]*$/ {
                n
                s/^[[:space:]]*Provider{[0-9a-f][0-9a-f]* \([^[:space:]]*}\)[[:space:]]*$/\1/
                p
            }
        }') || deny
        [ "$owner" = \#(quote(component)) ] || [ "$owner" = \#(quote(fullComponent)) ] || deny
        latest=$(pm path --user "$user" "$package" </dev/null) && [ "$latest" = "$listing" ] || deny
        active_user=$(am get-current-user </dev/null) && [ "$active_user" = "$user" ] || deny
        exec \#(operation.map(quote).joined(separator: " "))
        """#
    }

    private static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
