import Foundation
import ImageIO

enum MirrorCapture {
    private static func adb(_ device: MirrorDevice, _ arguments: [String], timeout: TimeInterval = 15) async throws -> Data {
        try await Task.detached(priority: .utility) {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: DeviceDiscovery.adbPath)
            task.arguments = ["-H", "127.0.0.1", "-P", String(device.port), "-s", device.serial] + arguments
            let output = Pipe()
            task.standardInput = FileHandle.nullDevice
            task.standardError = FileHandle.nullDevice
            task.standardOutput = output
            try task.run()
            let deadline = DispatchWorkItem { if task.isRunning { task.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
            defer { deadline.cancel() }
            let result = output.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            guard task.terminationStatus == 0 else {
                throw CaptureError(text: "Android could not complete the request. Check the connection and unlock the device.")
            }
            return result
        }.value
    }

    static func displays(_ device: MirrorDevice) async throws -> [AndroidDisplay] {
        // dumpsys includes inactive physical foldable displays; cmd display may only list active ones.
        let raw = try await adb(device, ["shell", "dumpsys", "display"])
        var displays = AndroidDisplay.parse(String(decoding: raw, as: UTF8.self))
        if displays.isEmpty {
            let list = try await adb(device, ["shell", "cmd", "display", "get-displays"])
            displays = AndroidDisplay.parse(String(decoding: list, as: UTF8.self))
        }
        guard !displays.isEmpty else { throw CaptureError(text: "This Android version did not return a display list. The default display is still available.") }
        return displays
    }

    static func screenshot(_ device: MirrorDevice, display: Int, to url: URL) async throws {
        let available = try? await displays(device)
        let command = try screenshotCommand(display: display, available: available)
        let data = try await adb(device, command)
        try await Task.detached(priority: .utility) { try savePNG(data, to: url) }.value
    }

    static func screenshotCommand(display: Int, available: [AndroidDisplay]?) throws -> [String] {
        var command = ["exec-out", "screencap", "-p"]
        if let physical = available?.first(where: { $0.id == display })?.physicalID,
           display != 0 || (available?.count ?? 0) > 1 {
            command += ["-d", physical]
        } else if display != 0 || (available?.count ?? 0) > 1 {
            throw CaptureError(text: "Android exposes no physical screenshot target for display \(display). Record this display instead.")
        }
        return command
    }

    static func savePNG(_ data: Data, to url: URL) throws {
        guard data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]),
              data.suffix(12).elementsEqual([0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130]),
              let image = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(image) == 1,
              CGImageSourceCreateImageAtIndex(image, 0, nil) != nil,
              CGImageSourceGetStatusAtIndex(image, 0) == .statusComplete else {
            throw CaptureError(text: "Android returned no complete screenshot. Check that the selected display is awake and supports screen capture.")
        }
        try data.write(to: url, options: .atomic)
    }
}
