import Foundation
import Network

/// A TCP destination entered on the iPhone. It only locates a Mac; TLS authenticates its identity.
public struct DirectAddress: Hashable, Sendable, Codable, CustomStringConvertible {
    public static let defaultPort: UInt16 = 47653

    public let host: String
    public let port: UInt16

    /// Accepts an IP or DNS name, optionally with a port. An IPv6 address with a port needs brackets.
    public init?(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.first == "[", let close = text.firstIndex(of: "]") {
            let host = String(text[text.index(after: text.startIndex)..<close])
            guard IPv6Address(host) != nil else { return nil }
            let suffix = text[text.index(after: close)...]
            if suffix.isEmpty {
                self.init(host: host)
            } else {
                guard suffix.first == ":", let port = Self.parsePort(suffix.dropFirst()) else { return nil }
                self.init(host: host, port: port)
            }
        } else if let colon = text.firstIndex(of: ":"), colon == text.lastIndex(of: ":") {
            guard let port = Self.parsePort(text[text.index(after: colon)...]) else { return nil }
            self.init(host: String(text[..<colon]), port: port)
        } else {
            self.init(host: text)
        }
    }

    public init?(host: String, port: UInt16 = Self.defaultPort) {
        guard port != 0, (1...254).contains(host.utf8.count),
              host.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        if let ipv4 = IPv4Address(host) {
            self.host = ipv4.debugDescription
        } else if !host.contains("%"), let ipv6 = IPv6Address(host) {
            self.host = ipv6.debugDescription
        } else {
            guard Self.isDNSName(host) else { return nil }
            self.host = host.lowercased()
        }
        self.port = port
    }

    public var endpoint: NWEndpoint {
        .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(integerLiteral: port))
    }

    public var description: String {
        host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }

    /// The Mac only binds a private numeric address, never a hostname, wildcard or public IP.
    public var isPrivateIP: Bool {
        switch NWEndpoint.Host(host) {
        case .ipv4(let address):
            let octets = Array(address.rawValue.prefix(2))
            return octets[0] == 10
                || (octets[0] == 172 && (16...31).contains(octets[1]))
                || (octets[0] == 192 && octets[1] == 168)
                || (octets[0] == 100 && (64...127).contains(octets[1]))
        case .ipv6(let address):
            return address.isUniqueLocal
        case .name:
            return false
        @unknown default:
            return false
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        guard let address = Self(text) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid direct address")
        }
        self = address
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }

    private static func parsePort(_ text: Substring) -> UInt16? {
        guard !text.isEmpty, text.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return UInt16(text)
    }

    private static func isDNSName(_ host: String) -> Bool {
        let name = host.hasSuffix(".") ? host.dropLast() : host[...]
        guard (1...253).contains(name.utf8.count),
              name.utf8.contains(where: { (65...90).contains($0) || (97...122).contains($0) }) else { return false }
        return name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
                && label.utf8.allSatisfy {
                    (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45
                }
        }
    }
}
