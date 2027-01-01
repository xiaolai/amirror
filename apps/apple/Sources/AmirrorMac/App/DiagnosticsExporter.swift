import AppKit
import Foundation
import OSLog
import UniformTypeIdentifiers

public enum DiagnosticsExporter {
    public static func redact(_ input: String, knownSerials: [String] = []) -> String {
        var text = input
        for serial in knownSerials where serial.count >= 4 {
            text = text.replacingOccurrences(of: serial, with: "<serial>")
        }
        let rules: [(String, String)] = [
            (#"amirror://pair\?[^\s\"']+"#, "amirror://pair?<redacted>"),
            (#"(?i)(token|pin|secret|password|key)=[^\s&\"']+"#, "$1=<redacted>"),
            (#"/Users/[^/\s\"']+"#, "~"),
            (#"\b(?:\d{1,3}\.){3}\d{1,3}(?::\d{1,5})?\b"#, "<ip>"),
            (#"\b(?:[0-9a-fA-F]{1,4}:){2,7}[0-9a-fA-F]{1,4}\b|\b(?:[0-9a-fA-F]{1,4}:){1,7}:[0-9a-fA-F:]+\b|::[0-9a-fA-F:]+\b"#, "<ipv6>"),
            (#"\b[0-9a-fA-F]{24,}\b"#, "<hex>"),
            (#"\badb-[A-Za-z0-9._-]+-\w+\.\_adb-tls-connect\._tcp\b"#, "<mdns-device>"),
        ]
        for (pattern, replacement) in rules {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(text.startIndex..<text.endIndex, in: text)
                text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: replacement)
            }
        }
        return text
    }

    public static func collectRecentLogs(limit: Int = 80) -> [String] {
        guard let store = try? OSLogStore(scope: .currentProcessIdentifier) else {
            return []
        }
        let since = store.position(date: Date().addingTimeInterval(-3600))
        guard let entries = try? store.getEntries(at: since) else { return [] }
        let df = ISO8601DateFormatter()
        var lines: [String] = []
        for entry in entries {
            guard let log = entry as? OSLogEntryLog else { continue }
            if log.subsystem.localizedCaseInsensitiveContains("amirror")
                || log.subsystem.localizedCaseInsensitiveContains("adbmirror")
                || log.subsystem.isEmpty {
                lines.append("[\(df.string(from: log.date))] \(log.category): \(log.composedMessage)")
            }
        }
        return Array(lines.suffix(limit))
    }

    @MainActor
    public static func buildReport(state: AppState, recentLogs: [String]? = nil) -> String {
        let info = Bundle.main.infoDictionary
        let version = (info?["CFBundleShortVersionString"] as? String) ?? "unknown"
        let build = (info?["CFBundleVersion"] as? String) ?? "unknown"
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        let online = state.devices.filter(\.online).count
        let unauth = state.devices.filter { $0.transportLabel.caseInsensitiveCompare("Unauthorized") == .orderedSame }.count
        let usb = state.devices.filter { $0.transportLabel == "USB" }.count
        let wifi = state.devices.filter { $0.transportLabel == "Wi-Fi" }.count
        let emu = state.devices.filter(\.isEmulator).count
        let serials = state.devices.map(\.serial) + Array(state.resolvedHardwareSerials.values)
        let sessionState = state.activeMirrorSerial == nil ? "idle" : "active"
        let rawLogs = recentLogs ?? collectRecentLogs()
        let scrubbedLogs = rawLogs.map { redact($0, knownSerials: serials) }
        var lines = [
            "aMirror Diagnostics (Redacted)",
            "Generated: \(ISO8601DateFormatter().string(from: Date()))",
            "App Version: \(version) (\(build))",
            "macOS: \(os)",
            "Engine: \(redact(state.coreStatus, knownSerials: serials))",
            "Devices: total=\(state.devices.count) online=\(online) unauthorized=\(unauth) usb=\(usb) wifi=\(wifi) emulator=\(emu)",
            "Session: \(sessionState), cast_active=\(state.castListenerSessionId != nil)",
            "Settings: quality=\(state.videoQuality) codec=\(state.videoCodec) fps=\(state.targetFps) audio=\(state.audioEnabled) audio_source=\(state.audioSourcePreset) clipboard=\(state.clipboardSyncMode) direct_hid=\(state.directHidKeyMode)",
            "",
            "Recent Process Logs (\(scrubbedLogs.count)):",
        ]
        lines.append(contentsOf: scrubbedLogs.isEmpty ? ["(no recent process log entries)"] : scrubbedLogs)
        return redact(lines.joined(separator: "\n"), knownSerials: serials) + "\n"
    }

    @MainActor
    public static func exportWithSavePanel(state: AppState) {
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd-HHmmss"
        let panel = NSSavePanel()
        panel.title = "Export Redacted Diagnostics"
        panel.nameFieldStringValue = "amirror-diagnostics-\(df.string(from: Date())).txt"
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let report = buildReport(state: state)
        do {
            try report.write(to: url, atomically: true, encoding: .utf8)
            state.statusMessage = "Exported diagnostics to \(url.lastPathComponent)"
        } catch {
            state.statusMessage = "Failed to export diagnostics: \(error.localizedDescription)"
        }
    }
}
