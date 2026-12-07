import CryptoKit
import Foundation

/// What the iPhone sends to show it scanned the QR code: an HMAC keyed with the invitation secret
/// over the invitation and both identities. A proof made for one pairing is useless for any other.
enum PairingProof {
    static let label = Data("MacD pairing proof v1".utf8)
    static let byteCount = SHA256.byteCount

    static func make(
        secret: Data,
        invitationID: Data,
        hostFingerprint: IdentityFingerprint,
        clientFingerprint: IdentityFingerprint
    ) -> Data {
        let message = message(invitationID: invitationID, hostFingerprint: hostFingerprint, clientFingerprint: clientFingerprint)
        return Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: secret)))
    }

    /// Compares in constant time. A proof of the wrong length is simply invalid.
    static func isValid(
        _ proof: Data,
        secret: Data,
        invitationID: Data,
        hostFingerprint: IdentityFingerprint,
        clientFingerprint: IdentityFingerprint
    ) -> Bool {
        let message = message(invitationID: invitationID, hostFingerprint: hostFingerprint, clientFingerprint: clientFingerprint)
        return HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: message, using: SymmetricKey(data: secret))
    }

    /// Label, zero byte, invitation ID, Mac fingerprint, iPhone fingerprint.
    private static func message(
        invitationID: Data,
        hostFingerprint: IdentityFingerprint,
        clientFingerprint: IdentityFingerprint
    ) -> Data {
        var message = label
        message.append(0)
        message.append(invitationID)
        message.append(hostFingerprint.bytes)
        message.append(clientFingerprint.bytes)
        return message
    }
}
