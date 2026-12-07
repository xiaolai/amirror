import Darwin
import Foundation
import Network

struct CastAddress: Hashable, Identifiable, Sendable {
    let interface: String
    let address: IPv4Address

    var id: String { "\(interface)/\(address)" }
    var label: String { "\(address) (\(interface))" }

    static func available() -> [Self] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let list else { return [] }
        defer { freeifaddrs(list) }

        var choices = Set<Self>()
        for entry in sequence(first: list, next: { $0.pointee.ifa_next }) {
            let info = entry.pointee
            guard info.ifa_flags & UInt32(IFF_UP | IFF_RUNNING) == UInt32(IFF_UP | IFF_RUNNING),
                  info.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
                  let socket = info.ifa_addr, socket.pointee.sa_family == UInt8(AF_INET) else { continue }
            let data = socket.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { v4 in
                withUnsafeBytes(of: v4.pointee.sin_addr.s_addr) { Data($0) }
            }
            if let address = IPv4Address(data), isPrivate(address) {
                choices.insert(Self(interface: String(cString: info.ifa_name), address: address))
            }
        }
        return choices.sorted {
            let lhsRank = Self.priority(of: $0)
            let rhsRank = Self.priority(of: $1)
            return lhsRank == rhsRank
                ? $0.id.localizedStandardCompare($1.id) == .orderedAscending
                : lhsRank < rhsRank
        }
    }

    static func preferred(from addresses: [Self]) -> Self? {
        addresses.min { lhs, rhs in
            let l = priority(of: lhs)
            let r = priority(of: rhs)
            return l == r ? lhs.id.localizedStandardCompare(rhs.id) == .orderedAscending : l < r
        }
    }

    private static func priority(of candidate: Self) -> Int {
        let bytes = candidate.address.rawValue
        let isLAN = bytes[0] == 192 && bytes[1] == 168
            || bytes[0] == 10
            || (bytes[0] == 172 && (16...31).contains(bytes[1]))
        let isEthernetOrWiFi = candidate.interface.hasPrefix("en")
        if isEthernetOrWiFi && isLAN { return 0 }
        if isLAN { return 1 }
        if isEthernetOrWiFi { return 2 }
        return 3
    }

    static func isPrivate(_ address: IPv4Address) -> Bool {
        let bytes = address.rawValue
        return switch (bytes[0], bytes[1]) {
        case (10, _), (172, 16...31), (192, 168), (169, 254), (100, 64...127): true
        default: false
        }
    }

    static func isPrivate(_ endpoint: NWEndpoint) -> Bool {
        switch endpoint {
        case .hostPort(host: .ipv4(let address), port: _): isPrivate(address)
        default: false
        }
    }
}
