import Foundation

/// Transitional Phase 3 surface retained until `UniversalClipboardHub` completes cutover
/// to `amirror-clipboard`. The legacy `ScrcpyClipboardCodec` and Perl `send-text.pl` runner
/// were retired in Phase 2 in favor of `amirror-scrcpy`'s in-process control socket and the
/// standalone `send_clipboard_text` op in `amirror-ffi`.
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
        _ = paste
        throw Failure(message: "Use the active mirror session (in-process Rust control socket) to send clipboard text.")
    }

    static func read(from device: MirrorDevice) async throws -> String {
        guard device.online else { throw Failure(message: "Connect and authorize the device first.") }
        throw Failure(message: "Use the active mirror session (in-process Rust control socket) to read clipboard text.")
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
