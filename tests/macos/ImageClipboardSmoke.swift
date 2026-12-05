import AppKit
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

@main
struct ImageClipboardSmoke {
    enum TestFailure: Error { case expectedFailure }

    @MainActor
    static func main() async throws {
        let args = CommandLine.arguments
        let target = ImageClipboard.Target(adbPath: args[2], serial: args[4], port: Int(args[3])!)
        let apk = URL(fileURLWithPath: args[5])
        switch args[1] {
        case "absent", "mismatch":
            let available = try await ImageClipboard.helperAvailable(on: target, apk: apk)
            precondition(!available)
            try await rejects { try await ImageClipboard.publishPNG(try fixture(.png), to: target, apk: apk) }
        case "install":
            try await ImageClipboard.installHelper(apk: apk, on: target)
        case "invalid":
            try await rejects { try await ImageClipboard.publishPNG(Data("invalid PNG".utf8), to: target, apk: apk) }
        case "copy":
            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.releaseGlobally() }
            precondition(pasteboard.setString("plain text", forType: .string))
            try await rejects { try ImageClipboard.readImage(pasteboard) }
            try await rejects { try ImageClipboard.normalize(Data(count: ImageClipboard.maxSourceBytes + 1)) }
            try await rejects { try ImageClipboard.normalize(Data("invalid image".utf8)) }
            try await rejects { try ImageClipboard.normalize(try fixture(.png, width: 4097)) }
            let type: UTType = args[6] == "tiff" ? .tiff : .png
            let bytes = try fixture(type)
            let pasteboardType = NSPasteboard.PasteboardType(type.identifier)
            pasteboard.clearContents()
            precondition(pasteboard.setData(bytes, forType: pasteboardType))
            let generation = pasteboard.changeCount
            let captured = try ImageClipboard.readImage(pasteboard)
            precondition(captured == bytes && pasteboard.changeCount == generation)
            let png = try ImageClipboard.normalize(captured)
            let decoded = CGImageSourceCreateWithData(png as CFData, nil)!
            precondition(CGImageSourceGetType(decoded) == UTType.png.identifier as CFString)
            let image = CGImageSourceCreateImageAtIndex(decoded, 0, nil)!
            precondition(image.width == 37 && image.height == 13)
            let token = try await ImageClipboard.publishPNG(png, to: target, apk: apk)
            let hash = SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined()
            print("\(token) \(hash)")
        default:
            throw TestFailure.expectedFailure
        }
    }

    @MainActor
    private static func rejects(_ operation: () async throws -> Any) async throws {
        do {
            _ = try await operation()
        } catch is ImageClipboard.Failure {
            return
        }
        throw TestFailure.expectedFailure
    }

    private static func fixture(_ type: UTType, width: Int = 37) throws -> Data {
        let bitmap = CGContext(data: nil, width: width, height: 13, bitsPerComponent: 8,
                               bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        bitmap.setFillColor(red: 0.2, green: 0.7, blue: 0.9, alpha: 0.6)
        bitmap.fill(CGRect(x: 2, y: 3, width: 9, height: 8))
        let bytes = NSMutableData()
        let writer = CGImageDestinationCreateWithData(bytes, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(writer, bitmap.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(writer))
        return bytes as Data
    }
}
