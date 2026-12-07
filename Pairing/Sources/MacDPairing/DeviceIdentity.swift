import CryptoKit
import Foundation
import Security

/// A TLS identity: a persistent P-256 key and a self-signed certificate rebuilt for each launch.
/// Peers pin `fingerprint`, which depends only on the public key.
public struct DeviceIdentity: @unchecked Sendable {
    public let fingerprint: IdentityFingerprint
    let secIdentity: SecIdentity
    let certificate: SecCertificate

    public init(privateKey: P256.Signing.PrivateKey, commonName: String = "Mac D", now: Date = Date()) throws {
        let fingerprint = IdentityFingerprint(publicKey: privateKey.publicKey)
        let encoded: Data
        do {
            encoded = try SelfSignedCertificate.make(privateKey: privateKey, commonName: commonName, now: now)
        } catch {
            throw IdentityError.certificateEncodingFailed
        }
        guard let certificate = SecCertificateCreateWithData(nil, encoded as CFData),
              IdentityFingerprint(certificate: certificate) == fingerprint else {
            throw IdentityError.certificateEncodingFailed
        }
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate,
            kSecAttrKeySizeInBits: 256
        ]
        guard let key = SecKeyCreateWithData(privateKey.x963Representation as CFData, attributes as CFDictionary, nil) else {
            throw IdentityError.keyConversionFailed
        }
        // Returns nil when the key does not belong to the certificate.
        guard let identity = SecIdentityCreate(nil, certificate, key) else {
            throw IdentityError.identityCreationFailed
        }
        self.fingerprint = fingerprint
        self.secIdentity = identity
        self.certificate = certificate
    }

    /// In-memory identity for tests and DEBUG runs. Nothing is stored in the keychain.
    public static func ephemeral(commonName: String = "Mac D") throws -> DeviceIdentity {
        try DeviceIdentity(privateKey: P256.Signing.PrivateKey(), commonName: commonName)
    }
}

public enum IdentityError: Error, Equatable, Sendable {
    case certificateEncodingFailed
    case keyConversionFailed
    case identityCreationFailed
}
