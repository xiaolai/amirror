import CoreGraphics
import Darwin
import Foundation

@main
struct HostedADBTransportSmoke {
    @MainActor
    static func main() async throws {
        if CommandLine.arguments.count == 2 {
            runChild(CommandLine.arguments[1])
            return
        }

        try await exercise("frame") { image, bridge in
            precondition(image.width == 2 && image.height == 1)
            let bytes = image.dataProvider!.data! as Data
            precondition(bytes == Data([0, 127, 255, 255, 239, 0, 1, 255]))
            precondition(bridge.send(Data([254, 42])))
        }

        for mode in ["oversize", "truncated"] {
            try await exercise(mode) { _, _ in preconditionFailure("accepted a malformed frame") }
        }
        try await exercise("drain") { _, bridge in
            precondition(bridge.send(Data([254, 42])))
            bridge.finishInput()
            precondition(!bridge.send(Data([1])))
        }
        try await exercise("cancel") { _, bridge in bridge.stop() }
        print("Hosted ADB transport passed fragmented frame, reverse input, malformed frame, ordered input drain, and shutdown checks.")
    }

    @MainActor
    private static func exercise(_ mode: String, onFrame: @escaping (CGImage, HostedADBTransport) -> Void) async throws {
        let bridge = try HostedADBTransport()
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = [mode]
        bridge.attach(to: child)
        try child.run()

        defer {
            bridge.stop()
            if child.isRunning { child.terminate() }
        }
        var frames = 0
        var failure: Error?
        bridge.start(onFrame: { image in
            frames += 1
            onFrame(image, bridge)
        }, onFailure: { failure = $0 })

        for _ in 0..<240 {
            if ["frame", "drain", "cancel"].contains(mode), frames == 1, !child.isRunning {
                precondition(failure == nil && child.terminationStatus == 0)
                return
            }
            if (mode == "oversize" || mode == "truncated"), failure != nil { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        preconditionFailure("timed out exercising \(mode)")
    }

    private static func runChild(_ mode: String) {
        let fields: [UInt32] = mode == "oversize" ? [.max, .max, 8, 0] : [2, 1, 8, 0]
        let header = fields.map(\.littleEndian).withUnsafeBytes { Data($0) }
        send(header.prefix(6))
        usleep(30_000)
        send(header.dropFirst(6))
        if mode == "oversize" { return }
        if mode == "truncated" {
            send(Data([0, 127]))
            return
        }
        send(Data([0, 127, 255, 255, 239, 0, 1, 255]))
        if mode == "cancel" {
            var input: UInt8 = 0
            precondition(recv(STDIN_FILENO, &input, 1, 0) == 0)
            return
        }
        var input = [UInt8](repeating: 0, count: 2)
        for index in 0..<input.count {
            precondition(recv(STDIN_FILENO, &input[index], 1, 0) == 1)
        }
        precondition(input == [254, 42])
        if mode == "drain" {
            var trailing: UInt8 = 0
            precondition(recv(STDIN_FILENO, &trailing, 1, 0) == 0)
        }
    }

    private static func send(_ bytes: Data) {
        bytes.withUnsafeBytes { input in
            precondition(Darwin.send(STDIN_FILENO, input.baseAddress, input.count, 0) == input.count)
        }
    }
}
