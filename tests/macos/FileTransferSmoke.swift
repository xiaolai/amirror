import Foundation

@main
struct FileTransferSmoke {
    static func main() async throws {
        let args = CommandLine.arguments
        if args.count == 2, args[1] == "--fixture" {
            try await cancellationFixture()
            return
        }
        let device: MirrorDevice
        if args.count == 3, args[1].hasPrefix("emulator-"), let port = Int(args[2]) {
            device = MirrorDevice(id: args[1], name: "Fixture", detail: "", serial: args[1], port: port, online: true, isEmulator: true)
        } else if let emulator = try await DeviceDiscovery.scan().first(where: { $0.online && $0.isEmulator }) {
            device = emulator
        } else { throw CocoaError(.fileNoSuchFile) }
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        let name = "adb-mirror-\(UUID().uuidString) ' 中文"
        let fileName = "a ' quote 文.txt"
        let source = dir.appendingPathComponent(name)
        let empty = source.appendingPathComponent("empty")
        let copy = dir.appendingPathComponent("copy")
        try fm.createDirectory(at: empty, withIntermediateDirectories: true)
        let content = Data([0, 26, 34, 128, 255])
        try content.write(to: source.appendingPathComponent(fileName))
        try await PhoneFiles.send(source, to: device)
        defer {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: DeviceDiscovery.adbPath)
            let quoted = "'/sdcard/Download/" + name.replacingOccurrences(of: "'", with: "'\\''") + "'"
            p.arguments = ["-P", String(device.port), "-s", device.serial, "shell", "rm -rf " + quoted]
            try? p.run()
            p.waitUntilExit()
        }
        let folder = PhoneFolder.downloads.appending(name)
        let entries = try await PhoneFiles.entries(device, in: folder)
        precondition(entries.contains(PhoneFile(name: fileName, directory: false)))
        precondition(entries.contains(PhoneFile(name: "empty", directory: true)))
        do {
            try await PhoneFiles.send(source, to: device)
            fatalError("Overwrote an existing phone folder")
        } catch let error as PhoneFiles.Failure { precondition(error.localizedDescription.contains("already exists")) }
        try await PhoneFiles.receive(name, on: device, to: copy, replaceExisting: false)
        let saved = try Data(contentsOf: copy.appendingPathComponent(fileName))
        precondition(saved == content && fm.fileExists(atPath: copy.appendingPathComponent("empty").path))
        let second = dir.appendingPathComponent("second")
        try Data([7]).write(to: second)
        do {
            try await PhoneFiles.receive(fileName, on: device, to: second, in: folder, replaceExisting: false)
            fatalError("Overwrote an existing Mac file")
        } catch let error as PhoneFiles.Failure { precondition(error.localizedDescription.contains("already exists")) }
        let preserved = try Data(contentsOf: second)
        precondition(preserved == Data([7]))
        try fm.removeItem(at: second)
        try await PhoneFiles.receive(fileName, on: device, to: second, in: folder, replaceExisting: false)
        try Data([2]).write(to: second)
        try await PhoneFiles.receive(fileName, on: device, to: second, in: folder)
        let replaced = try Data(contentsOf: second)
        precondition(replaced == content)
        let link = dir.appendingPathComponent("symbolic")
        try fm.createSymbolicLink(at: link, withDestinationURL: source)
        do {
            try await PhoneFiles.send(link, to: device)
            fatalError("Followed a local link")
        } catch let error as PhoneFiles.Failure { precondition(error.localizedDescription.contains("regular")) }
        do {
            _ = try await PhoneFiles.entries(device, in: .root.appending(".."))
            fatalError("Accepted traversal")
        } catch let error as PhoneFiles.Failure { precondition(error.localizedDescription.contains("Invalid")) }
        let aliases = Data("\0./fixture/A\0./fixture/a\0".utf8)
        try PhoneFiles.validateDownload(aliases, name: "fixture", caseSensitive: true)
        do {
            try PhoneFiles.validateDownload(aliases, name: "fixture", caseSensitive: false)
            fatalError("Accepted a case collision on a case-insensitive volume")
        } catch let error as PhoneFiles.Failure { precondition(error.localizedDescription.contains("same Mac path")) }
        print("Folder round-trip, empty folder, UTF-8, quote, collisions, retry, explicit replacement, case-insensitive volume, local link and traversal checks passed.")
    }

    private static func cancellationFixture() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        let adb = dir.appendingPathComponent("adb")
        let input = dir.appendingPathComponent("source")
        let ready = dir.appendingPathComponent("ready")
        let release = dir.appendingPathComponent("release")
        let destination = dir.appendingPathComponent("destination")
        let content = Data([0, 26, 34, 128, 255])
        try content.write(to: input)
        let script = #"""
        #!/bin/sh
        cd "$(dirname "$0")" || exit 1
        mode=$6
        shift 6
        wait_for_test() {
          touch ready
          for i in $(seq 1 250); do
            [ ! -f release ] || return 0
            sleep 0.02
          done
          return 1
        }
        if [ "$1" = push ]; then
          cp "$2" stage/payload || exit 1
          if [ "$mode" = before-commit ]; then
            trap 'exit 42' TERM
            wait_for_test || exit 1
            exit 42
          fi
          exit 0
        fi
        case "$3" in
          *'mv -nT '*)
            trap '' TERM
            [ ! -e destination ] && mv stage/payload destination && wait_for_test ;;
          *'&& mkdir '*) mkdir stage ;;
          *'rm -rf '*) rm -rf stage ;;
          *'rmdir '*) rmdir stage ;;
          *) exit 1 ;;
        esac
        """#
        try script.write(to: adb, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: adb.path)
        let stage = dir.appendingPathComponent("stage")
        for mode in ["before-commit", "after-commit"] {
            let device = MirrorDevice(id: mode, name: "Fixture", detail: "", serial: mode,
                                      port: 5037, online: true, isEmulator: false)
            let transfer = Task { try await PhoneFiles.send(input, to: device, adbPath: adb.path) }
            for _ in 0..<250 {
                if fm.fileExists(atPath: ready.path) { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            precondition(fm.fileExists(atPath: ready.path), "Transfer did not reach \(mode)")
            transfer.cancel()
            try Data().write(to: release)
            if mode == "before-commit" {
                do {
                    try await transfer.value
                    fatalError("Cancelled push succeeded")
                } catch is PhoneFiles.Failure {}
                precondition(!fm.fileExists(atPath: destination.path))
            } else {
                try await transfer.value
                let saved = try Data(contentsOf: destination)
                precondition(saved == content)
            }
            precondition(!fm.fileExists(atPath: stage.path))
            try fm.removeItem(at: ready)
            try fm.removeItem(at: release)
        }
        print("Cancellation during push cleans staging. Cancellation after commit reports success and preserves the upload.")
    }
}
