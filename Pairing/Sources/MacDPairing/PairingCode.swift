import CryptoKit
import Foundation

/// Content of the single-use QR code: invitation ID, secret and the Mac's identity.
public struct PairingCode: Sendable, Equatable {
    public static let prefix = "MACD1:"
    static let invitationIDLength = 16
    static let secretLength = 32

    public let invitationID: Data
    /// Never log or display this value.
    let secret: Data
    public let hostFingerprint: IdentityFingerprint

    init(invitationID: Data, secret: Data, hostFingerprint: IdentityFingerprint) {
        precondition(invitationID.count == Self.invitationIDLength, "Invalid invitation ID length")
        precondition(secret.count == Self.secretLength, "Invalid secret length")
        self.invitationID = Data(invitationID)
        self.secret = Data(secret)
        self.hostFingerprint = hostFingerprint
    }

    /// Parses `MACD1:` followed by unpadded base64url of invitation ID, secret and fingerprint.
    public init?(string: String) {
        guard string.hasPrefix(Self.prefix) else { return nil }
        let body = string.dropFirst(Self.prefix.count)
        let expectedLength = Self.invitationIDLength + Self.secretLength + IdentityFingerprint.byteCount
        guard let payload = Data(base64URLEncoded: body), payload.count == expectedLength else { return nil }
        let secretStart = Self.invitationIDLength
        let fingerprintStart = secretStart + Self.secretLength
        guard let fingerprint = IdentityFingerprint(bytes: payload.subdata(in: fingerprintStart..<payload.count)) else {
            return nil
        }
        self.init(
            invitationID: payload.subdata(in: 0..<secretStart),
            secret: payload.subdata(in: secretStart..<fingerprintStart),
            hostFingerprint: fingerprint
        )
    }

    /// The text to encode in the QR code.
    public var stringValue: String {
        Self.prefix + (invitationID + secret + hostFingerprint.bytes).base64URLEncodedString()
    }
}

/// Six digits that both screens show, so the person can compare them before approving.
public struct VerificationCode: Sendable, Hashable, CustomStringConvertible {
    public let digits: String

    /// Accepts exactly six ASCII digits. Intended for previews and tests.
    public init?(digits: String) {
        guard digits.utf8.count == 6, digits.utf8.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }) else {
            return nil
        }
        self.digits = digits
    }

    init(invitationID: Data, hostFingerprint: IdentityFingerprint, clientFingerprint: IdentityFingerprint) {
        var hash = SHA256()
        hash.update(data: Data("MacD verification code v1".utf8))
        hash.update(data: Data([0]))
        hash.update(data: invitationID)
        hash.update(data: hostFingerprint.bytes)
        hash.update(data: clientFingerprint.bytes)
        let digest = Array(hash.finalize())
        let value = (UInt32(digest[0]) << 24 | UInt32(digest[1]) << 16 | UInt32(digest[2]) << 8 | UInt32(digest[3])) % 1_000_000
        digits = String(format: "%06u", value)
    }

    /// Grouped for reading, e.g. "482 913".
    public var description: String {
        "\(digits.prefix(3)) \(digits.suffix(3))"
    }
}

extension Data {
    init?<S: StringProtocol>(base64URLEncoded text: S) {
        guard !text.isEmpty, text.utf8.count % 4 != 1 else { return nil }
        let isValid = text.utf8.allSatisfy { character in
            switch character {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "_"):
                true
            default:
                false
            }
        }
        guard isValid else { return nil }
        var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.utf8.count % 4) % 4)
        self.init(base64Encoded: base64)
    }

    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
