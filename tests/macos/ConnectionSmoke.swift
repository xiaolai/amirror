import CoreImage
import Foundation
import Vision

@main
struct ConnectionSmoke {
    static func main() async throws {
        for good in ["localhost:5555", "192.0.2.1:5555", "example.invalid:1", "[2001:db8::1]:65535"] {
            precondition(ADBEndpoint(good)?.address == good)
        }
        for bad in ["", "host", "-P:444", "a..b:44", "2001:db8::1:5555", "host:65536", "host:0", "256.12.3.1:5555", "host:-1", "[wat]:34", "host:22\nnext", "first host:30"] {
            precondition(ADBEndpoint(bad) == nil)
        }
        precondition(ADBConnection.validCode("083721"))
        precondition(!ADBConnection.validCode("８3721０"))
        let work = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        func adb(_ name: String, _ script: String) throws -> String {
            let target = work.appendingPathComponent(name)
            try ("#!/bin/sh\n" + script).write(to: target, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: target.path)
            return target.path
        }
        let endpoint = ADBEndpoint("example.invalid:5555")!
        let working = try adb("working", """
        case "$3" in
          pair)
            test "$#" -eq 4 || exit 5
            read -r code || exit 6
            test "$code" = 083721 || exit 7
            echo 'Enter pairing code: Successfully paired to example.invalid:5555'
            ;;
          connect) echo 'already connected to example.invalid:5555' ;;
          -s) echo device ;;
          *) exit 8 ;;
        esac
        """)
        try await ADBConnection.perform(endpoint: endpoint, code: "083721", adb: working)
        try await ADBConnection.perform(endpoint: endpoint, code: nil, adb: working)
        let qr = WirelessQR()
        let second = WirelessQR()
        precondition(qr.name != second.name && qr.secret != second.secret)
        precondition(!qr.name.contains(";") && !qr.secret.contains(";"))
        // Decode the rendered QR image with a second implementation.
        let scan = VNDetectBarcodesRequest()
        scan.symbologies = [.qr]
        let original = CIImage(cgImage: qr.image!)
        let padded = CIImage(color: .white).cropped(to: original.extent.insetBy(dx: -6, dy: -6))
        let printImage = original.composited(over: padded).transformed(by: .init(scaleX: 8, y: 8))
        try VNImageRequestHandler(ciImage: printImage).perform([scan])
        precondition(scan.results?.first?.payloadStringValue == qr.payload)
        let list = "List of discovered mdns services\n\(qr.name) _adb-tls-pairing._tcp example.invalid:3222\npeer _adb-tls-connect._tcp. example.invalid:3333\npeer _adb-tls-connect._tcp. example.invalid:3333\nunknown _other._tcp host:4\n"
        let found = WirelessService.parse(list)
        precondition(found.count == 2 && found.first(where: { $0.name == qr.name })?.kind == .pairing)
        let mDNS = try adb("mdns", "test \"$3 $4\" = 'mdns services' || exit 5\nprintf '%s' '" + list + "'")
        let scanned = try await ADBConnection.services(adb: mDNS)
        precondition(scanned == found)
        let qrADB = try adb("qr", "test \"$#\" -eq 4 || exit 4\nread -r code\ntest \"$code\" = '" + qr.secret + "' || exit 6\necho 'Enter pairing code: Successfully paired to example.invalid:3222 [guid=peer]'")
        let guid = try await ADBConnection.handshake(endpoint: endpoint, secret: qr.secret, adb: qrADB)
        precondition(guid == "peer")
        // Two devices can share a gateway. Wait for the GUID of the phone just paired.
        let delayed = try adb("delayed", """
        cd "$(dirname "$0")" || exit 1
        case "$3" in
          devices) echo 'List of devices attached' ;;
          mdns)
            echo 'List of discovered mdns services'
            echo 'different-peer _adb-tls-connect._tcp example.invalid:3444'
            if test -f mdns-seen; then echo 'peer _adb-tls-connect._tcp example.invalid:3333'; fi
            touch mdns-seen ;;
          connect) test "$4" = 'example.invalid:3333' || exit 9
            echo 'connected to example.invalid:3333' ;;
          -s)
            if test -f state-seen; then echo device; else echo offline; fi
            touch state-seen ;;
        esac
        """)
        let delayedResult = try await ADBConnection.finishPairing(guid: "peer", adb: delayed, wait: .seconds(4), interval: .milliseconds(10))
        precondition(delayedResult)
        let automatic = try adb("auto", "test \"$3\" = devices || exit 99\necho 'peer._adb-tls-connect._tcp device'")
        let automaticResult = try await ADBConnection.finishPairing(guid: "peer", adb: automatic)
        precondition(automaticResult)
        let unrouted = try await ADBConnection.finishPairing(guid: "absent", adb: automatic, wait: .zero)
        precondition(!unrouted)
        let legacy = try await ADBConnection.finishPairing(guid: nil, adb: automatic)
        precondition(!legacy)
        let unauthorized = try adb("noauth", "case \"$3\" in connect) echo 'connected to example.invalid:5555';; -s) echo 'error: device unauthorized' >&2; exit 1;; esac")
        do {
            try await ADBConnection.perform(endpoint: endpoint, code: nil, adb: unauthorized)
            preconditionFailure("Expected authorization diagnostics")
        } catch let error as ConnectError { precondition(error.message.contains("approve this Mac")) }
        let entry = SavedEndpoint(name: "Lab Phone", address: endpoint.address)
        let data = SavedEndpoints.save(entry, in: [.init(name: "Old", address: endpoint.address)])
        precondition(SavedEndpoints.decode(data) == [entry])
        let failed = try adb("failed", "echo 'failed to connect to example.invalid:5555'\nexit 0")
        do {
            try await ADBConnection.perform(endpoint: endpoint, code: nil, adb: failed)
            preconditionFailure("ADB may return zero for failed connections")
        } catch is ConnectError {}
        let stalled = try adb("stalled", "exec /bin/sleep 60")
        do {
            try await ADBConnection.perform(endpoint: endpoint, code: nil, adb: stalled, timeout: .milliseconds(60))
            preconditionFailure("Expected a timeout")
        } catch is ConnectError {}
        let cancelled = Task { try await ADBConnection.perform(endpoint: endpoint, code: nil, adb: stalled) }
        try await Task.sleep(for: .milliseconds(100))
        cancelled.cancel()
        do {
            try await cancelled.value
            preconditionFailure("Expected cancellation")
        } catch is CancellationError {}
        print("Endpoint validation, QR image decode, GUID handshake, mDNS discovery, saved address update, code pairing, connection verification, timeout, and cancellation passed.")
    }
}
