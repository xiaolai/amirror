import Foundation

@main
struct CaptureSmoke {
    static func main() throws {
        let primary = AndroidDisplay(id: 0, name: "Main", dimensions: "", physicalID: "1111")
        let secondary = AndroidDisplay(id: 2, name: "Cover", dimensions: "", physicalID: "2222")
        let screens = [primary, secondary]
        let mainCommand = try MirrorCapture.screenshotCommand(display: 0, available: screens)
        let coverCommand = try MirrorCapture.screenshotCommand(display: 2, available: screens)
        let single = try MirrorCapture.screenshotCommand(display: 0, available: [primary])
        precondition(mainCommand.suffix(2) == ["-d", "1111"] && coverCommand.suffix(2) == ["-d", "2222"])
        precondition(single == ["exec-out", "screencap", "-p"])
        do {
            _ = try MirrorCapture.screenshotCommand(display: 1, available: screens)
            preconditionFailure("Unknown secondary display selected")
        } catch is CaptureError {}
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: output) }
        let onePixel = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP438AAAAQBAYDFKhhdAAAAAElFTkSuQmCC")!
        try MirrorCapture.savePNG(onePixel, to: output)
        do {
            try MirrorCapture.savePNG(onePixel.prefix(16), to: output)
            preconditionFailure("Truncated PNG accepted")
        } catch is CaptureError {}
        let saved = try Data(contentsOf: output)
        precondition(saved == onePixel)
        print("Primary and secondary screenshot targeting, PNG writing and interrupted-capture preservation passed.")
    }
}
