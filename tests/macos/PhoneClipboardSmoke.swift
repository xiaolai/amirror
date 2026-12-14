import Foundation

@main
struct PhoneClipboardSmoke {
    static func main() throws {
        // 1. Encode GET_CLIPBOARD control message (type 8, copy_key=NONE/COPY)
        let getNone = ScrcpyClipboardCodec.encodeGetClipboard()
        precondition(getNone == Data([0x08, 0x00]), "Expected [0x08, 0x00], got \(Array(getNone))")
        let getCopy = ScrcpyClipboardCodec.encodeGetClipboard(copyKey: 1)
        precondition(getCopy == Data([0x08, 0x01]), "Expected [0x08, 0x01], got \(Array(getCopy))")

        // 2. Decode TYPE_CLIPBOARD device message: ASCII, UTF-8/CJK, empty
        func makeFrame(_ payload: Data, type: UInt8 = 0) -> Data {
            var data = Data([type])
            var len = UInt32(payload.count).bigEndian
            withUnsafeBytes(of: &len) { data.append(contentsOf: $0) }
            data.append(payload)
            return data
        }

        let ascii = try ScrcpyClipboardCodec.decodeDeviceClipboard(makeFrame(Data("Hello Mac".utf8)))
        precondition(ascii == "Hello Mac")

        let cjkText = "你好世界 📋"
        let cjk = try ScrcpyClipboardCodec.decodeDeviceClipboard(makeFrame(Data(cjkText.utf8)))
        precondition(cjk == cjkText)

        let empty = try ScrcpyClipboardCodec.decodeDeviceClipboard(makeFrame(Data()))
        precondition(empty.isEmpty)

        // 3. Error cases
        assertThrows(ScrcpyClipboardCodec.CodecError.truncatedHeader) {
            _ = try ScrcpyClipboardCodec.decodeDeviceClipboard(Data([0x00, 0x00, 0x00]))
        }
        assertThrows(ScrcpyClipboardCodec.CodecError.unexpectedMessageType(1)) {
            _ = try ScrcpyClipboardCodec.decodeDeviceClipboard(makeFrame(Data("x".utf8), type: 1))
        }
        assertThrows(ScrcpyClipboardCodec.CodecError.payloadTooLarge(10)) {
            var big = Data([0x00])
            var len = UInt32(10).bigEndian
            withUnsafeBytes(of: &len) { big.append(contentsOf: $0) }
            _ = try ScrcpyClipboardCodec.decodeDeviceClipboard(big, maxBytes: 4)
        }
        assertThrows(ScrcpyClipboardCodec.CodecError.truncatedPayload(expected: 5, actual: 2)) {
            var truncated = Data([0x00])
            var len = UInt32(5).bigEndian
            withUnsafeBytes(of: &len) { truncated.append(contentsOf: $0) }
            truncated.append(Data("hi".utf8))
            _ = try ScrcpyClipboardCodec.decodeDeviceClipboard(truncated)
        }
        assertThrows(ScrcpyClipboardCodec.CodecError.invalidUTF8) {
            _ = try ScrcpyClipboardCodec.decodeDeviceClipboard(makeFrame(Data([0xFF, 0xFE])))
        }

        // 4. Copy feedback formatting
        precondition(PhoneClipboard.copyFeedback(for: "") == "Device clipboard is empty")
        precondition(PhoneClipboard.copyFeedback(for: "A") == "Copied device clipboard (1 char)")
        precondition(PhoneClipboard.copyFeedback(for: "Hello 世界") == "Copied device clipboard (8 chars)")

        print("PhoneClipboardSmoke passed (11 assertions).")
    }

    private static func assertThrows<E: Error & Equatable>(_ expected: E, _ block: () throws -> Void) {
        do {
            try block()
            preconditionFailure("Expected error \(expected), but succeeded")
        } catch let error as E {
            precondition(error == expected, "Expected \(expected), got \(error)")
        } catch {
            preconditionFailure("Expected \(expected), got unexpected error \(error)")
        }
    }
}
