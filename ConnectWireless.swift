import AppKit
import CoreImage.CIFilterBuiltins
import Foundation

struct WirelessService: Identifiable, Equatable, Sendable {
    enum Kind: String { case pairing = "_adb-tls-pairing._tcp", connect = "_adb-tls-connect._tcp", legacy = "_adb._tcp" }
    let name: String
    let kind: Kind
    let endpoint: ADBEndpoint
    var id: String { name + "|" + kind.rawValue + "|" + endpoint.address }

    static func parse(_ output: String) -> [WirelessService] {
        var seen = Set<String>()
        return output.split(whereSeparator: \.isNewline).compactMap { row in
            let parts = row.split(whereSeparator: \.isWhitespace)
            guard parts.count == 3, let kind = Kind(rawValue: parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "."))),
                  let endpoint = ADBEndpoint(String(parts[2])) else { return nil }
            let service = Self(name: String(parts[0]), kind: kind, endpoint: endpoint)
            return seen.insert(service.id).inserted ? service : nil
        }.sorted { $0.id < $1.id }
    }
}

struct WirelessQR {
    let name = "adbmirror-" + UUID().uuidString.lowercased()
    let secret = UUID().uuidString.replacingOccurrences(of: "-", with: "")
    var payload: String { "WIFI:T:ADB;S:" + name + ";P:" + secret + ";;" }

    var image: CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(payload.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }
}

struct SavedEndpoint: Identifiable, Codable, Equatable {
    let name: String
    let address: String
    var id: String { address }
}

struct SavedEndpoints {
    static let key = "adbMirror.namedEndpoints.v1"
    static func decode(_ data: Data) -> [SavedEndpoint] {
        ((try? JSONDecoder().decode([SavedEndpoint].self, from: data)) ?? [])
            .filter { ADBEndpoint($0.address) != nil && !$0.name.isEmpty }
    }
    static func save(_ entry: SavedEndpoint, in list: [SavedEndpoint]) -> Data {
        var result = list.filter { $0.address != entry.address }
        result.append(entry)
        result.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return (try? JSONEncoder().encode(result)) ?? Data()
    }
}
