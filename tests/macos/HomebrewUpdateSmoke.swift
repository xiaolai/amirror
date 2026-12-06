import Foundation

@main
struct HomebrewUpdateSmoke {
    static func main() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }

        let prefix = root.appendingPathComponent("brew", isDirectory: true)
        let bin = prefix.appendingPathComponent("bin", isDirectory: true)
        let brew = bin.appendingPathComponent("brew")
        let library = prefix.appendingPathComponent("Library/Homebrew", isDirectory: true)
        let room = prefix.appendingPathComponent("Caskroom", isDirectory: true)
        let metadata = room.appendingPathComponent("amirror/.metadata", isDirectory: true)
        let receipt = metadata.appendingPathComponent("INSTALL_RECEIPT.json")
        let version = "1.6.13"
        let record = room.appendingPathComponent("amirror/\(version)", isDirectory: true)
        let bundle = root.appendingPathComponent("Applications/amirror.app", isDirectory: true)
        let contents = bundle.appendingPathComponent("Contents", isDirectory: true)
        let environment = ["HOMEBREW_PREFIX": prefix.path]
        for directory in [bin, library, metadata, record, contents] {
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        let plist = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleShortVersionString": version], format: .xml, options: 0
        )
        try plist.write(to: contents.appendingPathComponent("Info.plist"))
        try files.createSymbolicLink(at: record.appendingPathComponent("amirror.app"), withDestinationURL: bundle)

        func find() -> HomebrewInstallation? {
            HomebrewInstallation.find(bundleURL: bundle, environment: environment)
        }

        try Data("#!/bin/sh\nexit 91\n".utf8).write(to: brew)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: brew.path)
        try Data(#"{"source":{"tap":"xiaolai/tap"}}"#.utf8).write(to: receipt)
        precondition(find() == nil, "An arbitrary executable named brew cannot be used")

        for file in ["brew.sh", "brew.rb"] {
            try Data().write(to: library.appendingPathComponent(file))
        }
        try Data(#"{"source":{"tap":"another/tap"}}"#.utf8).write(to: receipt)
        precondition(find() == nil, "Only the owning amirror tap can upgrade the app")
        try Data(#"{"source":{"tap":"xiaolai/tap"}}"#.utf8).write(to: receipt)
        guard let installation = find() else { preconditionFailure("Attributed Homebrew install was rejected") }
        precondition(installation.executable.resolvingSymlinksInPath() == brew.resolvingSymlinksInPath())
        precondition(HomebrewInstallation.arguments == ["upgrade", "--cask", "--no-quit", "xiaolai/tap/amirror"])
        do {
            try installation.validate(version: "1.6.14", requirement: #"identifier "local.adbmirror.mac""#)
            preconditionFailure("Wrong version was verified")
        } catch HomebrewInstallation.Failure.versionMismatch {
            // Expected.
        }
        do {
            try installation.validate(version: version, requirement: #"identifier "local.adbmirror.mac""#)
            preconditionFailure("Unsigned bundle was verified")
        } catch HomebrewInstallation.Failure.invalidSignature {
            // Expected.
        }
        print("Homebrew update smoke tests passed.")
    }
}
