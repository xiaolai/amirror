import CryptoKit
import Foundation
import Security

/// A pairing-specific, in-memory identity. Android authenticates the exact DER hash from the QR.
struct CastIdentity {
    let identity: sec_identity_t
    let fingerprint: String

    init(address: Data) throws {
        let key = P256.Signing.PrivateKey()
        let algorithm = DER.sequence(DER.oid([0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02])) // ecdsa-with-SHA256
        let subject = DER.sequence(DER.field(0x31, DER.sequence(
            DER.oid([0x55, 0x04, 0x03]), DER.field(0x0c, Data("amirror Helper Pairing".utf8))
        )))
        let curve = DER.sequence(
            DER.oid([0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01]), // id-ecPublicKey
            DER.oid([0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07]) // prime256v1
        )
        let now = Date()
        let serial = try Self.randomBytes(count: 16)
        let certificateBody = DER.sequence(
            DER.field(0xa0, DER.field(0x02, Data([2]))),
            DER.field(0x02, Data([1]) + serial),
            algorithm,
            subject,
            DER.sequence(DER.time(now.addingTimeInterval(-300)), DER.time(now.addingTimeInterval(86_400))),
            subject,
            DER.sequence(curve, DER.bitString(key.publicKey.x963Representation)),
            DER.field(0xa3, DER.sequence(DER.sequence(
                DER.oid([0x55, 0x1d, 0x11]), // subjectAltName
                DER.field(0x04, DER.sequence(DER.field(0x87, address)))
            )))
        )
        let signature = try key.signature(for: certificateBody)
        let certificateDER = DER.sequence(certificateBody, algorithm, DER.bitString(signature.derRepresentation))
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate,
            kSecAttrKeySizeInBits: 256
        ]
        guard let certificate = SecCertificateCreateWithData(nil, certificateDER as CFData),
              let privateKey = SecKeyCreateWithData(key.x963Representation as CFData, attributes as CFDictionary, nil),
              let securityIdentity = SecIdentityCreate(nil, certificate, privateKey),
              let identity = sec_identity_create(securityIdentity) else {
            throw CastError.identity
        }
        self.identity = identity
        fingerprint = Self.hex(Data(SHA256.hash(data: certificateDER)))
    }

    static func randomBytes(count: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw CastError.identity
        }
        return Data(bytes)
    }

    static func hex(_ bytes: Data) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}

struct TrustedHelperDevice: Identifiable, Codable, Equatable, Sendable {
    let deviceID: String
    var name: String
    var boundADBDeviceID: String?
    var lastSeen: Date
    var id: String { deviceID }
}

enum CastTrustStore {
    static let storageKey = "amirror.trustedHelperDevices.v1"

    enum BindingResult: Equatable {
        case allowed
        case rejectedMismatch(existingName: String?)
    }

    static func devices(defaults: UserDefaults = .standard) -> [TrustedHelperDevice] {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([TrustedHelperDevice].self, from: data) else {
            return []
        }
        return decoded.sorted { $0.lastSeen > $1.lastSeen }
    }

    static func validateAndTrust(deviceID: String, name: String, targetADBDeviceID: String?,
                                 defaults: UserDefaults = .standard) -> BindingResult {
        let trimmedID = deviceID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else {
            return targetADBDeviceID == nil ? .allowed : .rejectedMismatch(existingName: nil)
        }
        var list = devices(defaults: defaults)

        if let targetADBDeviceID {
            // Prevent Phone B from hijacking Phone A's existing ADB mirror window.
            if let existingForWindow = list.first(where: { $0.boundADBDeviceID == targetADBDeviceID && $0.deviceID != trimmedID }) {
                return .rejectedMismatch(existingName: existingForWindow.name)
            }
            if let existingForPhone = list.first(where: { $0.deviceID == trimmedID }),
               let otherTarget = existingForPhone.boundADBDeviceID, otherTarget != targetADBDeviceID {
                return .rejectedMismatch(existingName: existingForPhone.name)
            }
        }

        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = cleanName.isEmpty ? "Android Phone" : cleanName
        if let index = list.firstIndex(where: { $0.deviceID == trimmedID }) {
            list[index].name = resolvedName
            if let targetADBDeviceID { list[index].boundADBDeviceID = targetADBDeviceID }
            list[index].lastSeen = Date()
        } else {
            list.append(TrustedHelperDevice(
                deviceID: trimmedID,
                name: resolvedName,
                boundADBDeviceID: targetADBDeviceID,
                lastSeen: Date()
            ))
        }
        save(list, defaults: defaults)
        return .allowed
    }

    static func forget(deviceID: String, defaults: UserDefaults = .standard) {
        let updated = devices(defaults: defaults).filter { $0.deviceID != deviceID }
        save(updated, defaults: defaults)
    }

    private static func save(_ list: [TrustedHelperDevice], defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(list) {
            defaults.set(data, forKey: storageKey)
        }
    }
}

/// The narrow set of DER encodings needed by the fixed X.509 certificate template above.
private enum DER {
    static func field(_ tag: UInt8, _ bytes: Data) -> Data {
        if bytes.count < 128 { return Data([tag, UInt8(bytes.count)]) + bytes }
        let count = bytes.count
        if count <= 255 { return Data([tag, 0x81, UInt8(count)]) + bytes }
        return Data([tag, 0x82, UInt8(count >> 8), UInt8(truncatingIfNeeded: count)]) + bytes
    }

    static func sequence(_ fields: Data...) -> Data {
        field(0x30, fields.reduce(into: Data()) { $0.append($1) })
    }

    static func oid(_ encoded: [UInt8]) -> Data { field(0x06, Data(encoded)) }

    static func bitString(_ bytes: Data) -> Data { field(0x03, Data([0]) + bytes) }

    static func time(_ date: Date) -> Data {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        // RFC 5280 uses UTCTime through 2049 and GeneralizedTime beginning in 2050.
        let generalized = formatter.calendar.component(.year, from: date) >= 2050
        formatter.dateFormat = generalized ? "yyyyMMddHHmmss'Z'" : "yyMMddHHmmss'Z'"
        return field(generalized ? 0x18 : 0x17, Data(formatter.string(from: date).utf8))
    }
}
