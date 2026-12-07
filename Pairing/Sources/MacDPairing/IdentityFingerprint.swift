import CryptoKit
import Foundation
import Security

/// SHA-256 of a device's P-256 SubjectPublicKeyInfo. Mac D pins this value in TLS.
public struct IdentityFingerprint: Hashable, Sendable, Codable, CustomStringConvertible {
    public static let byteCount = 32

    public let bytes: Data

    public init?(bytes: Data) {
        guard bytes.count == Self.byteCount else { return nil }
        self.bytes = Data(bytes)
    }

    /// Accepts exactly 64 hexadecimal characters, in either case.
    public init?(hexString: String) {
        let characters = Array(hexString.utf8)
        guard characters.count == Self.byteCount * 2 else { return nil }
        var bytes = Data(capacity: Self.byteCount)
        var index = 0
        while index < characters.count {
            guard let high = Self.nibble(characters[index]), let low = Self.nibble(characters[index + 1]) else {
                return nil
            }
            bytes.append(high << 4 | low)
            index += 2
        }
        self.bytes = bytes
    }

    init(publicKey: P256.Signing.PublicKey) {
        bytes = Data(SHA256.hash(data: publicKey.derRepresentation))
    }

    /// Nil unless the certificate holds a valid P-256 public key. Other key types are never trusted.
    init?(certificate: SecCertificate) {
        guard let key = SecCertificateCopyKey(certificate),
              let external = SecKeyCopyExternalRepresentation(key, nil) as Data?,
              let publicKey = try? P256.Signing.PublicKey(x963Representation: external) else {
            return nil
        }
        self.init(publicKey: publicKey)
    }

    /// Lowercase, 64 characters. Used as the keychain account of a paired device.
    public var hexString: String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// The first 8 bytes in groups of four uppercase characters, e.g. "D157 7A86 F4A4 2B1C".
    public var displayString: String {
        let prefix = bytes.prefix(8).map { String(format: "%02X", $0) }.joined()
        var groups: [Substring] = []
        var start = prefix.startIndex
        while start < prefix.endIndex {
            let end = prefix.index(start, offsetBy: 4, limitedBy: prefix.endIndex) ?? prefix.endIndex
            groups.append(prefix[start..<end])
            start = end
        }
        return groups.joined(separator: " ")
    }

    public var description: String { displayString }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let value = try container.decode(String.self)
        guard let fingerprint = IdentityFingerprint(hexString: value) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid identity fingerprint")
        }
        self = fingerprint
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(hexString)
    }

    private static func nibble(_ character: UInt8) -> UInt8? {
        switch character {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): character - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): character - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): character - UInt8(ascii: "A") + 10
        default: nil
        }
    }
}
