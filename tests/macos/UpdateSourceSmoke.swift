import Foundation

@main
struct UpdateSourceSmoke {
    static func main() async throws {
        try installAttribution()
        try await releaseDiscovery()
        print("Update source smoke tests passed.")
    }

    private static func installAttribution() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }

        func makeBundle(_ location: String, version: String) throws -> URL {
            let bundle = root.appendingPathComponent(location, isDirectory: true)
            let contents = bundle.appendingPathComponent("Contents", isDirectory: true)
            try files.createDirectory(at: contents, withIntermediateDirectories: true)
            let plist = try PropertyListSerialization.data(
                fromPropertyList: [
                    "CFBundleIdentifier": "com.example.amirror-fixture",
                    "CFBundleShortVersionString": version,
                    "CFBundlePackageType": "APPL",
                ],
                format: .xml,
                options: 0
            )
            try plist.write(to: contents.appendingPathComponent("Info.plist"))
            return bundle
        }

        let installed = try makeBundle("Custom Applications/amirror.app", version: "1.6.3")
        let duplicate = try makeBundle("Downloads/amirror.app", version: "1.6.3")
        let newer = try makeBundle("Other Applications/amirror.app", version: "1.6.4")
        let prefix = root.appendingPathComponent("custom-brew", isDirectory: true)
        let room = prefix.appendingPathComponent("Caskroom", isDirectory: true)
        let cask = room.appendingPathComponent("amirror", isDirectory: true)
        let environment = ["HOMEBREW_PREFIX": prefix.path]
        func isBrew(_ bundle: URL) -> Bool {
            UpdateSource.isHomebrewInstall(bundleURL: bundle, environment: environment)
        }

        precondition(!isBrew(installed), "Regular installation")
        let metadata = cask.appendingPathComponent(".metadata", isDirectory: true)
        try files.createDirectory(at: metadata, withIntermediateDirectories: true)
        try Data(#"{"source":{"tap":"xiaolai/tap","version":"1.6.3"}}"#.utf8)
            .write(to: metadata.appendingPathComponent("INSTALL_RECEIPT.json"))
        precondition(!isBrew(installed), "Receipt alone does not identify the app")

        let versionDirectory = cask.appendingPathComponent("1.6.3", isDirectory: true)
        try files.createDirectory(at: versionDirectory, withIntermediateDirectories: true)
        let record = versionDirectory.appendingPathComponent("amirror.app")
        try files.createSymbolicLink(atPath: record.path, withDestinationPath: "../../../../Custom Applications/amirror.app")
        precondition(isBrew(installed), "Live Homebrew record for the running bundle")
        precondition(UpdateSource.isHomebrewInstall(bundleURL: record, environment: [:]))
        precondition(!isBrew(duplicate), "Same name and version at another location")
        let alias = root.appendingPathComponent("alias.app")
        try files.createSymbolicLink(at: alias, withDestinationURL: installed)
        precondition(isBrew(alias), "Symlink to the same bundle")
        precondition(UpdateSource.isHomebrewInstall(bundleURL: installed, environment: ["HOMEBREW_CASKROOM": room.path]))

        let bin = prefix.appendingPathComponent("bin", isDirectory: true)
        try files.createDirectory(at: bin, withIntermediateDirectories: true)
        let brew = bin.appendingPathComponent("brew")
        try Data("#!/bin/sh\ntouch \"$0.executed\"\n".utf8).write(to: brew)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: brew.path)
        let linkedBin = root.appendingPathComponent("path-bin", isDirectory: true)
        try files.createDirectory(at: linkedBin, withIntermediateDirectories: true)
        try files.createSymbolicLink(at: linkedBin.appendingPathComponent("brew"), withDestinationURL: brew)
        precondition(UpdateSource.isHomebrewInstall(bundleURL: installed, environment: ["PATH": linkedBin.path]))
        precondition(!files.fileExists(atPath: brew.path + ".executed"))
        precondition(!files.fileExists(atPath: linkedBin.appendingPathComponent("brew.executed").path))

        try files.removeItem(at: record)
        try files.createSymbolicLink(at: record, withDestinationURL: newer)
        precondition(!isBrew(newer), "Stale link at the right destination with the wrong version")
        try files.removeItem(at: record)
        try files.createSymbolicLink(at: record, withDestinationURL: root.appendingPathComponent("Missing/amirror.app"))
        precondition(!isBrew(installed), "Dangling link")
        try files.removeItem(at: record)
        try files.copyItem(at: installed, to: record)
        precondition(!isBrew(record), "Regular directory in the Caskroom")
    }

    private static func releaseDiscovery() async throws {
        let github = "https://api.github.com/repos/xiaolai/amirror/releases/latest"
        let tap = "https://raw.githubusercontent.com/xiaolai/homebrew-tap/HEAD/Casks/amirror.rb"
        let direct = try await UpdateSource.latest(homebrew: false) { url, _ in
            precondition(url.absoluteString == github)
            return Data(#"{"tag_name":"v1.10.0","draft":false,"prerelease":false,"html_url":"https://example.invalid/"}"#.utf8)
        }
        precondition(direct.version == "1.10.0")
        precondition(direct.notesURL.absoluteString == "https://github.com/xiaolai/amirror/releases/tag/v1.10.0")
        precondition(direct.isNewer(than: "1.9.99"))
        precondition(!direct.isNewer(than: "1.10"))
        precondition(!direct.isNewer(than: "2.0.0"))
        precondition(!direct.isNewer(than: "1.9.0-beta"))
        precondition(!direct.isNewer(than: "1..0"))
        precondition(!direct.isNewer(than: "1.99999999999999999999999999"))

        let brew = try await UpdateSource.latest(homebrew: true) { url, _ in
            precondition(url.absoluteString == tap, "A newer GitHub release is irrelevant to a Homebrew install")
            return Data(cask.utf8)
        }
        precondition(brew.version == "1.6.3")
        precondition(!brew.isNewer(than: "1.6.3"))
        precondition(brew.isNewer(than: "1.6.2"))
        precondition(brew.notesURL.absoluteString == "https://github.com/xiaolai/amirror/releases/tag/v1.6.3")

        for body in [
            "not JSON",
            #"{"tag_name":"v1.6.4"}"#,
            #"{"tag_name":"v1.6.4","draft":true,"prerelease":false}"#,
            #"{"tag_name":"v1.6.4","draft":false,"prerelease":true}"#,
            #"{"tag_name":"v1.6.4-beta","draft":false,"prerelease":false}"#,
            #"{"tag_name":"v1.6.4%2F..","draft":false,"prerelease":false}"#,
        ] {
            await expectFailure(homebrew: false, data: Data(body.utf8))
        }
        for body in [
            "<html>version \"1.6.4\"</html>",
            cask.replacingOccurrences(of: #"version "1.6.3""#, with: #"version ENV["VERSION"]"#),
            cask.replacingOccurrences(of: #"version "1.6.3""#, with: #"version "1.6.3-beta""#),
            cask.replacingOccurrences(of: #"version "1.6.3""#, with: "version \"1.6.3\"\n  version \"1.8.0\""),
            cask.replacingOccurrences(of: "xiaolai/amirror", with: "other/amirror"),
        ] {
            await expectFailure(homebrew: true, data: Data(body.utf8))
        }
        await expectFailure(homebrew: true, data: Data([0xFF]))
        await expectFailure(homebrew: true, data: Data(repeating: 0x20, count: 16 * 1024 + 1))
        await expectFailure(homebrew: false, data: Data(repeating: 0x20, count: 512 * 1024 + 1))

        do {
            _ = try await UpdateSource.latest(homebrew: true) { _, _ in throw URLError(.notConnectedToInternet) }
            preconditionFailure("Transport failures must reach the caller")
        } catch let error as URLError {
            precondition(error.code == .notConnectedToInternet)
        }
    }

    private static func expectFailure(homebrew: Bool, data: Data) async {
        do {
            _ = try await UpdateSource.latest(homebrew: homebrew) { _, _ in data }
            preconditionFailure("Malformed update response was accepted")
        } catch {
            // Expected.
        }
    }

    private static let cask = #"""
    cask "amirror" do
      version "1.6.3"
      sha256 "fixture"

      url "https://github.com/xiaolai/amirror/releases/download/v#{version}/amirror-#{version}.zip"
      app "amirror.app"
    end
    """#
}
