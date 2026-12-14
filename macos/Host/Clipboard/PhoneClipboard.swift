import AppKit
import Foundation
import Darwin

enum ScrcpyClipboardCodec {
    static let getClipboardMessageType: UInt8 = 8
    static let copyKeyNone: UInt8 = 0
    static let deviceClipboardMessageType: UInt8 = 0

    enum CodecError: Error, Equatable {
        case truncatedHeader
        case unexpectedMessageType(UInt8)
        case payloadTooLarge(Int)
        case truncatedPayload(expected: Int, actual: Int)
        case invalidUTF8
    }

    static func encodeGetClipboard(copyKey: UInt8 = copyKeyNone) -> Data {
        Data([getClipboardMessageType, copyKey])
    }

    static func decodeDeviceClipboard(_ frame: Data, maxBytes: Int = PhoneClipboard.maxBytes) throws -> String {
        guard frame.count >= 5 else { throw CodecError.truncatedHeader }
        let kind = frame[frame.startIndex]
        guard kind == deviceClipboardMessageType else { throw CodecError.unexpectedMessageType(kind) }
        let b0 = UInt32(frame[frame.index(frame.startIndex, offsetBy: 1)])
        let b1 = UInt32(frame[frame.index(frame.startIndex, offsetBy: 2)])
        let b2 = UInt32(frame[frame.index(frame.startIndex, offsetBy: 3)])
        let b3 = UInt32(frame[frame.index(frame.startIndex, offsetBy: 4)])
        let length = Int((b0 << 24) | (b1 << 16) | (b2 << 8) | b3)
        guard length <= maxBytes else { throw CodecError.payloadTooLarge(length) }
        let payloadStart = frame.index(frame.startIndex, offsetBy: 5)
        let payload = frame[payloadStart...]
        guard payload.count == length else {
            throw CodecError.truncatedPayload(expected: length, actual: payload.count)
        }
        if length == 0 { return "" }
        guard let text = String(bytes: payload, encoding: .utf8) else { throw CodecError.invalidUTF8 }
        return text
    }
}

enum PhoneClipboard {
    static let maxBytes = 262_130

    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func copyFeedback(for text: String) -> String {
        if text.isEmpty {
            return "Device clipboard is empty"
        }
        let unit = text.count == 1 ? "char" : "chars"
        return "Copied device clipboard (\(text.count) \(unit))"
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

    static func read(from device: MirrorDevice) async throws -> String {
        guard device.online else { throw Failure(message: "Connect and authorize the device first.") }
        guard let helper = Bundle.main.url(forResource: "send-text", withExtension: "pl") else {
            throw Failure(message: "The clipboard helper is missing from amirror. Reinstall the application.")
        }

        return try await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
            process.arguments = [helper.path, DeviceDiscovery.adbPath, device.serial, String(device.port), "get"]
            let outputPipe = Pipe()
            let errorsPipe = Pipe()
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = outputPipe
            process.standardError = errorsPipe
            try process.run()

            // Read stdout and stderr concurrently to avoid pipe buffer deadlocks on large clips.
            async let stdoutTask = Task.detached(priority: .userInitiated) {
                outputPipe.fileHandleForReading.readDataToEndOfFile()
            }.value
            async let stderrTask = Task.detached(priority: .userInitiated) {
                errorsPipe.fileHandleForReading.readDataToEndOfFile()
            }.value
            let (stdoutData, stderrData) = await (stdoutTask, stderrTask)
            process.waitUntilExit()

            guard process.terminationStatus == 0 else {
                let detail = String(decoding: stderrData.prefix(512), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                throw Failure(message: detail.isEmpty ? "Couldn’t read the device clipboard. Check the phone’s connection." : detail)
            }
            guard stdoutData.count <= maxBytes else {
                throw Failure(message: "Device clipboard exceeds the 262,130-byte limit.")
            }
            if stdoutData.isEmpty { return "" }
            guard let text = String(bytes: stdoutData, encoding: .utf8) else {
                throw Failure(message: "Device clipboard text is not valid UTF-8.")
            }
            return text
        }.value
    }

    @MainActor
    static func copyToMacPasteboard(from device: MirrorDevice) async throws -> String {
        let text = try await read(from: device)
        if !text.isEmpty {
            UniversalClipboardHub.shared.adoptPulledAndroidText(text, from: device)
        }
        return copyFeedback(for: text)
    }
}
