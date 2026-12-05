import Foundation
import Darwin

enum PhoneClipboard {
    static let maxBytes = 262_130

    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func send(_ text: String, to device: MirrorDevice, paste: Bool = true) async throws {
        guard device.online else { throw Failure(message: "Connect and authorize the device first.") }
        guard !text.isEmpty else { throw Failure(message: "Enter some text first.") }
        guard text.utf8.count <= maxBytes else { throw Failure(message: "Text exceeds the 262,130-byte clipboard limit.") }
        guard let helper = Bundle.main.url(forResource: "send-text", withExtension: "pl") else {
            throw Failure(message: "The text sender is missing from amirror. Reinstall the application.")
        }

        try await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
            process.arguments = [helper.path, DeviceDiscovery.adbPath, device.serial, String(device.port), paste ? "paste" : "copy"]
            let input = Pipe()
            let errors = Pipe()
            process.standardInput = input
            process.standardOutput = FileHandle.nullDevice
            process.standardError = errors
            let writer = input.fileHandleForWriting
            _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
            try process.run()
            // The helper consumes stdin before opening ADB and bounds each subsequent operation.
            do {
                try writer.write(contentsOf: Data(text.utf8))
                try writer.close()
            } catch {
                try? writer.close()
                process.waitUntilExit()
                throw Failure(message: "Could not deliver the text to the bundled sender.")
            }
            let output = errors.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                let detail = String(decoding: output.prefix(512), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                throw Failure(message: detail.isEmpty ? "Sending failed. Check the phone’s connection." : detail)
            }
        }.value
    }
}
