import Foundation

@main
struct VNCRFBSmoke {
    static func main() async throws {
        let port = UInt16(CommandLine.arguments[1])!
        let mode = CommandLine.arguments[2]
        let client = RFBClient(host: "127.0.0.1", port: port)
        if ["none-only", "wrong-password", "server-refused"].contains(mode) {
            do {
                try await client.connect(password: "bench123")
                preconditionFailure("Connection should have been rejected")
            } catch RFBError.authenticationRequired where mode == "none-only" {
                await client.close()
                return
            } catch RFBError.authenticationFailed where mode == "wrong-password" {
                await client.close()
                return
            } catch RFBError.serverRefused where mode == "server-refused" {
                await client.close()
                return
            }
        }

        try await client.connect(password: "bench123")
        if mode == "invalid-rectangle" {
            do {
                _ = try await client.nextUpdate()
                preconditionFailure("Out-of-bounds rectangle should have been rejected")
            } catch RFBError.invalidFrame {
                await client.close()
                return
            }
        }

        let red: [UInt8] = [0, 0, 255]
        let green: [UInt8] = [0, 255, 0]
        let blue: [UInt8] = [255, 0, 0]
        let white: [UInt8] = [255, 255, 255]

        let initial = try await frame(from: client)
        check(initial, width: 2, height: 2, colors: [red, green, blue, white])
        try await client.pointer(mask: 1, x: 0, y: 0, generation: 0)
        try await client.pointer(mask: 0, x: 0, y: 0, generation: 0)
        try await client.pointer(mask: 1, x: 0, y: 0, generation: 0)
        try await client.pointer(mask: 1, x: 1, y: 1, generation: 0)
        try await client.pointer(mask: 0, x: 1, y: 1, generation: 0)
        try await client.press(0xFF0D)
        try await client.type("A中文")

        let patched = try await frame(from: client)
        check(patched, width: 2, height: 2, colors: [red, white, blue, white])
        check(initial, width: 2, height: 2, colors: [red, green, blue, white])
        try await client.pointer(mask: 1, x: 1, y: 1, generation: 0)
        guard case .resized(let generation) = try await client.nextUpdate() else {
            preconditionFailure("DesktopSize should invalidate the previous display")
        }
        try await client.pointer(mask: 1, x: 0, y: 0, generation: 0)
        try await client.pointer(mask: 1, x: 0, y: 0, generation: generation)
        let resized = try await frame(from: client)
        check(resized, width: 3, height: 1, colors: [white, green, red])
        try await client.pointer(mask: 1, x: 2, y: 0, generation: 0)
        try await client.pointer(mask: 1, x: 2, y: 0, generation: generation)
        try await client.pointer(mask: 0, x: 2, y: 0, generation: generation)
        await client.close()
    }

    private static func frame(from client: RFBClient) async throws -> RFBFrame {
        guard case .frame(let frame) = try await client.nextUpdate() else {
            preconditionFailure("Expected a pixel update")
        }
        return frame
    }

    private static func check(_ frame: RFBFrame, width: Int, height: Int, colors: [[UInt8]]) {
        precondition(frame.width == width && frame.height == height, "Unexpected frame dimensions")
        let pixels = Array(frame.pixels)
        precondition(pixels.count == width * height * 4, "Unexpected framebuffer byte count")
        for (index, color) in colors.enumerated() {
            let start = index * 4
            precondition(Array(pixels[start..<(start + 3)]) == color, "Unexpected color at pixel \(index)")
        }
    }
}
