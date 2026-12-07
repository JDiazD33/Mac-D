import CryptoKit
import Foundation

/// The in-memory X.509 v3 certificate that carries a device's P-256 key in TLS.
/// Peers never trust the certificate itself, only the fingerprint of its public key.
enum SelfSignedCertificate {
    /// X.520 `ub-common-name`. Longer names are cut so strict parsers accept the certificate.
    static let maximumCommonNameLength = 64
    static let backdating: TimeInterval = 86_400
    static let lifetime: TimeInterval = 365 * 86_400

    enum OID {
        static let ecdsaWithSHA256: [UInt] = [1, 2, 840, 10045, 4, 3, 2]
        static let commonName: [UInt] = [2, 5, 4, 3]
        static let basicConstraints: [UInt] = [2, 5, 29, 19]
        static let keyUsage: [UInt] = [2, 5, 29, 15]
        static let extendedKeyUsage: [UInt] = [2, 5, 29, 37]
        static let serverAuth: [UInt] = [1, 3, 6, 1, 5, 5, 7, 3, 1]
        static let clientAuth: [UInt] = [1, 3, 6, 1, 5, 5, 7, 3, 2]
    }

    /// 16 random bytes whose DER INTEGER is positive and exactly 16 bytes long.
    static func randomSerial() -> [UInt8] {
        var serial = Array(SecureRandom.data(count: 16))
        serial[0] &= 0x7F
        if serial[0] == 0 { serial[0] = 0x01 }
        return serial
    }

    /// Returns the DER certificate. `serial` is a big-endian, non-negative magnitude.
    static func make(
        privateKey: P256.Signing.PrivateKey,
        commonName: String,
        now: Date,
        serial: [UInt8] = randomSerial()
    ) throws -> Data {
        let signatureAlgorithm = DER.sequence(DER.objectIdentifier(OID.ecdsaWithSHA256))
        let name = DER.sequence(DER.set(DER.sequence(
            DER.objectIdentifier(OID.commonName),
            DER.utf8String(String(commonName.prefix(maximumCommonNameLength)))
        )))
        let validity = DER.sequence(
            DER.time(now.addingTimeInterval(-backdating)),
            DER.time(now.addingTimeInterval(lifetime))
        )
        let extensions = DER.explicit(3, DER.sequence(
            DER.sequence(
                DER.objectIdentifier(OID.basicConstraints),
                DER.boolean(true),
                DER.octetString(DER.sequence())
            ),
            DER.sequence(
                DER.objectIdentifier(OID.keyUsage),
                DER.boolean(true),
                DER.octetString(DER.bitString([0x80], unusedBits: 7))
            ),
            DER.sequence(
                DER.objectIdentifier(OID.extendedKeyUsage),
                DER.octetString(DER.sequence(
                    DER.objectIdentifier(OID.serverAuth),
                    DER.objectIdentifier(OID.clientAuth)
                ))
            )
        ))
        let toBeSigned = DER.sequence(
            DER.explicit(0, DER.integer(2)),
            DER.unsignedInteger(serial),
            signatureAlgorithm,
            name,
            validity,
            name,
            Array(privateKey.publicKey.derRepresentation),
            extensions
        )
        let signature = try privateKey.signature(for: Data(toBeSigned)).derRepresentation
        return Data(DER.sequence(toBeSigned, signatureAlgorithm, DER.bitString(Array(signature))))
    }
}
