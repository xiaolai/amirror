import Foundation
import Security

struct HomebrewInstallation: Sendable {
    static let arguments = ["upgrade", "--cask", "--no-quit", "xiaolai/tap/amirror"]

    let bundle: URL
    let room: URL
    let executable: URL

    static func find(bundleURL: URL, environment: [String: String]) -> Self? {
        let bundle = bundleURL.resolvingSymlinksInPath()
        let rooms = UpdateSource.owningCaskrooms(bundleURL: bundleURL, environment: environment)
        let resolvedRooms = Set(rooms.map { $0.resolvingSymlinksInPath() })
        guard resolvedRooms.count == 1, let room = resolvedRooms.first, ownsCask(in: room) else { return nil }

        let executables = rooms.map { $0.deletingLastPathComponent().appendingPathComponent("bin/brew") }
            .filter(isHomebrewExecutable)
        guard Set(executables.map { $0.resolvingSymlinksInPath() }).count == 1,
              let executable = executables.sorted(by: { $0.path < $1.path }).first
        else { return nil }
        return Self(bundle: bundle, room: room, executable: executable)
    }

    private static func isHomebrewExecutable(_ executable: URL) -> Bool {
        let files = FileManager.default
        let resolved = executable.resolvingSymlinksInPath()
        let bin = resolved.deletingLastPathComponent()
        let library = bin.deletingLastPathComponent().appendingPathComponent("Library/Homebrew")
        return resolved.lastPathComponent == "brew" && bin.lastPathComponent == "bin"
            && (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            && files.isExecutableFile(atPath: resolved.path)
            && files.isReadableFile(atPath: library.appendingPathComponent("brew.sh").path)
            && files.isReadableFile(atPath: library.appendingPathComponent("brew.rb").path)
    }

    private static func ownsCask(in room: URL) -> Bool {
        let receipt = room.appendingPathComponent("amirror/.metadata/INSTALL_RECEIPT.json")
        guard let data = try? Data(contentsOf: receipt),
              let record = try? JSONDecoder().decode(Receipt.self, from: data)
        else { return false }
        return record.source.tap == "xiaolai/tap"
    }

    func install(version: String, requirement: String) throws {
        // Recheck the attribution before executing. An external upgrade or move can invalidate it.
        // An external update or an earlier attempt may already have installed the target.
        if (try? validate(version: version, requirement: requirement)) != nil { return }
        let originalRoom = executable.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Caskroom", isDirectory: true)
        guard originalRoom.resolvingSymlinksInPath() == room,
              Self.ownsCask(in: room), linksInstalledBundle(), Self.isHomebrewExecutable(executable)
        else { throw Failure.unavailable }

        let home = FileManager.default.homeDirectoryForCurrentUser
        let process = Process()
        process.executableURL = executable
        process.arguments = Self.arguments
        process.currentDirectoryURL = home
        process.environment = [
            "HOME": home.path,
            "USER": NSUserName(),
            "LOGNAME": NSUserName(),
            "TMPDIR": FileManager.default.temporaryDirectory.path,
            "PATH": executable.deletingLastPathComponent().path + ":/usr/bin:/bin:/usr/sbin:/sbin",
            "NONINTERACTIVE": "1",
            "HOMEBREW_NO_INSTALL_CLEANUP": "1",
            "HOMEBREW_AUTO_UPDATE_SECS": "0",
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() }
        catch { throw Failure.cannotStart }
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw Failure.unsuccessful(process.terminationStatus)
        }
        try validate(version: version, requirement: requirement)
    }

    func validate(version: String, requirement: String) throws {
        guard UpdateSource.bundleVersion(at: bundle) == version,
              Self.ownsCask(in: room), linksInstalledBundle()
        else { throw Failure.versionMismatch(version) }

        var code: SecStaticCode?
        var expectedSigner: SecRequirement?
        guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(requirement as CFString, [], &expectedSigner) == errSecSuccess,
              let expectedSigner,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures),
                                         expectedSigner) == errSecSuccess
        else { throw Failure.invalidSignature }
    }

    private func linksInstalledBundle() -> Bool {
        UpdateSource.owningCaskrooms(bundleURL: bundle, environment: ["HOMEBREW_CASKROOM": room.path])
            .contains(where: { $0.resolvingSymlinksInPath() == room })
    }

    static func currentSigningRequirement() -> String? {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var requirement: SecRequirement?
        var source: CFString?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopyDesignatedRequirement(staticCode, [], &requirement) == errSecSuccess, let requirement,
              SecRequirementCopyString(requirement, [], &source) == errSecSuccess, let source
        else { return nil }
        return source as String
    }

    private struct Receipt: Decodable {
        struct Source: Decodable { let tap: String }
        let source: Source
    }

    enum Failure: LocalizedError {
        case unavailable
        case cannotStart
        case unsuccessful(Int32)
        case versionMismatch(String)
        case invalidSignature

        var errorDescription: String? {
            switch self {
            case .unavailable:
                "The Homebrew installation that owns this copy of amirror couldn’t be verified."
            case .cannotStart:
                "Homebrew couldn’t be started. Check that Homebrew is available, then try again."
            case .unsuccessful(let status):
                "Homebrew couldn’t install the update (exit status \(status)). Check that Homebrew can modify this copy of amirror and that you’re online, then try again."
            case .versionMismatch(let version):
                "amirror \(version) couldn’t be verified at the original installation location. Check for updates and try again."
            case .invalidSignature:
                "The installed app’s signature couldn’t be verified. Check for updates and try again."
            }
        }
    }
}
