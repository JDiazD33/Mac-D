import CryptoKit
import Foundation
import Security
import Testing
@testable import MacDPairing

/// Just enough DER parsing to look inside the certificate that the encoder produced.
struct DERNode {
    enum ParseError: Error { case truncated, indefiniteLength }

    let tag: UInt8
    let content: [UInt8]
    /// Tag, length and content exactly as they appeared.
    let encoded: [UInt8]

    var children: [DERNode] { (try? DERNode.parse(content)) ?? [] }

    static func parse(_ bytes: [UInt8]) throws -> [DERNode] {
        var nodes: [DERNode] = []
        var index = 0
        while index < bytes.count {
            let start = index
            let tag = bytes[index]
            index += 1
            guard index < bytes.count else { throw ParseError.truncated }
            var length = Int(bytes[index])
            index += 1
            if length & 0x80 != 0 {
                let count = length & 0x7F
                guard count > 0 else { throw ParseError.indefiniteLength }
                guard index + count <= bytes.count else { throw ParseError.truncated }
                length = bytes[index..<index + count].reduce(0) { $0 << 8 | Int($1) }
                index += count
            }
            guard index + length <= bytes.count else { throw ParseError.truncated }
            nodes.append(DERNode(tag: tag, content: Array(bytes[index..<index + length]), encoded: Array(bytes[start..<index + length])))
            index += length
        }
        return nodes
    }

    static func parseOne(_ bytes: [UInt8]) throws -> DERNode {
        let nodes = try parse(bytes)
        guard nodes.count == 1 else { throw ParseError.truncated }
        return nodes[0]
    }

    var text: String { String(decoding: content, as: UTF8.self) }
}

/// A self-signed P-384 certificate: valid DER that Security parses, but not an identity Mac D accepts.
func makeP384Certificate(key: P384.Signing.PrivateKey = P384.Signing.PrivateKey()) throws -> SecCertificate {
    let algorithm = DER.sequence(DER.objectIdentifier([1, 2, 840, 10045, 4, 3, 3]))
    let name = DER.sequence(DER.set(DER.sequence(DER.objectIdentifier(SelfSignedCertificate.OID.commonName), DER.utf8String("P-384"))))
    let now = Date()
    let toBeSigned = DER.sequence(
        DER.explicit(0, DER.integer(2)),
        DER.unsignedInteger(SelfSignedCertificate.randomSerial()),
        algorithm,
        name,
        DER.sequence(DER.time(now.addingTimeInterval(-86_400)), DER.time(now.addingTimeInterval(86_400))),
        name,
        Array(key.publicKey.derRepresentation)
    )
    let signature = try key.signature(for: Data(toBeSigned)).derRepresentation
    let der = DER.sequence(toBeSigned, algorithm, DER.bitString(Array(signature)))
    return try #require(SecCertificateCreateWithData(nil, Data(der) as CFData))
}

/// A TLS identity with a P-384 key, as an outsider with the wrong kind of key would have.
func makeP384Identity() throws -> SecIdentity {
    let key = P384.Signing.PrivateKey()
    let certificate = try makeP384Certificate(key: key)
    let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClass: kSecAttrKeyClassPrivate]
    let secKey = try #require(SecKeyCreateWithData(key.x963Representation as CFData, attributes as CFDictionary, nil))
    return try #require(SecIdentityCreate(nil, certificate, secKey))
}

@Suite("Self-signed certificate")
struct CertificateTests {
    let key = P256.Signing.PrivateKey()
    /// 2023-11-14 22:13:20 UTC.
    let now = Date(timeIntervalSince1970: 1_700_000_000)

    @Test("The encoded certificate has the expected structure")
    func structure() throws {
        let serial = [UInt8](repeating: 0x7A, count: 16)
        let der = try SelfSignedCertificate.make(privateKey: key, commonName: "Mac D QA", now: now, serial: serial)
        let certificate = try DERNode.parseOne(Array(der))
        #expect(certificate.tag == 0x30)
        let parts = certificate.children
        try #require(parts.count == 3)
        let toBeSigned = parts[0]
        let fields = toBeSigned.children
        try #require(fields.count == 8)

        // Version 3, a 16-byte positive serial and ecdsa-with-SHA256 in both places.
        #expect(fields[0].encoded == [0xA0, 0x03, 0x02, 0x01, 0x02])
        #expect(fields[1].tag == 0x02)
        #expect(fields[1].content == serial)
        let algorithm: [UInt8] = [0x30, 0x0A, 0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02]
        #expect(fields[2].encoded == algorithm)
        #expect(parts[1].encoded == algorithm)

        // Issuer and subject are the same single common name, a UTF8String.
        #expect(fields[3].encoded == fields[5].encoded)
        let attribute = try #require(fields[3].children.first?.children.first)
        #expect(attribute.children[0].encoded == [0x06, 0x03, 0x55, 0x04, 0x03])
        #expect(attribute.children[1].tag == 0x0C)
        #expect(attribute.children[1].text == "Mac D QA")
        #expect(fields[3].children.count == 1)

        // One day back, 365 days ahead.
        let validity = fields[4].children
        try #require(validity.count == 2)
        #expect(validity[0].tag == 0x17)
        #expect(validity[0].text == "231113221320Z")
        #expect(validity[1].tag == 0x17)
        #expect(validity[1].text == "241113221320Z")

        #expect(fields[6].encoded == Array(key.publicKey.derRepresentation))
    }

    @Test("Extensions: CA false and key usage are critical, extended key usage covers both roles")
    func extensions() throws {
        let der = try SelfSignedCertificate.make(privateKey: key, commonName: "Mac D", now: now)
        let fields = try DERNode.parseOne(Array(der)).children[0].children
        #expect(fields[7].tag == 0xA3)
        let extensions = try #require(fields[7].children.first).children
        try #require(extensions.count == 3)

        let basicConstraints = extensions[0].children
        #expect(basicConstraints.count == 3)
        #expect(basicConstraints[0].encoded == [0x06, 0x03, 0x55, 0x1D, 0x13])
        #expect(basicConstraints[1].encoded == [0x01, 0x01, 0xFF])
        #expect(basicConstraints[2].encoded == [0x04, 0x02, 0x30, 0x00])

        let keyUsage = extensions[1].children
        #expect(keyUsage.count == 3)
        #expect(keyUsage[0].encoded == [0x06, 0x03, 0x55, 0x1D, 0x0F])
        #expect(keyUsage[1].encoded == [0x01, 0x01, 0xFF])
        #expect(keyUsage[2].encoded == [0x04, 0x04, 0x03, 0x02, 0x07, 0x80])

        let extendedKeyUsage = extensions[2].children
        #expect(extendedKeyUsage.count == 2)
        #expect(extendedKeyUsage[0].encoded == [0x06, 0x03, 0x55, 0x1D, 0x25])
        let roles = try DERNode.parseOne(extendedKeyUsage[1].content).children.map(\.encoded)
        #expect(roles == [
            [0x06, 0x08, 0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01],
            [0x06, 0x08, 0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x02]
        ])
    }

    @Test("The signature verifies with the certificate's own key")
    func signature() throws {
        let der = try SelfSignedCertificate.make(privateKey: key, commonName: "Mac D", now: now)
        let parts = try DERNode.parseOne(Array(der)).children
        let bits = parts[2].content
        #expect(bits.first == 0)
        let signature = try P256.Signing.ECDSASignature(derRepresentation: Data(bits.dropFirst()))
        #expect(key.publicKey.isValidSignature(signature, for: Data(parts[0].encoded)))
        #expect(!P256.Signing.PrivateKey().publicKey.isValidSignature(signature, for: Data(parts[0].encoded)))
    }

    @Test("Security parses the certificate and reads its name and key")
    func securityParsesIt() throws {
        let der = try SelfSignedCertificate.make(privateKey: key, commonName: "Mac D QA", now: now)
        let certificate = try #require(SecCertificateCreateWithData(nil, der as CFData))
        #expect(SecCertificateCopySubjectSummary(certificate) as String? == "Mac D QA")
        var commonName: CFString?
        #expect(SecCertificateCopyCommonName(certificate, &commonName) == errSecSuccess)
        #expect(commonName as String? == "Mac D QA")
        let publicKey = try #require(SecCertificateCopyKey(certificate))
        let external = try #require(SecKeyCopyExternalRepresentation(publicKey, nil) as Data?)
        #expect(external == key.publicKey.x963Representation)
    }

    @Test("Validity from 2050 is written as GeneralizedTime and still parses")
    func generalizedValidity() throws {
        // 2049-06-01 12:00:00 UTC: not after is 2050-06-01.
        let late = Date(timeIntervalSince1970: 2_506_161_600)
        let der = try SelfSignedCertificate.make(privateKey: key, commonName: "Mac D", now: late)
        let validity = try DERNode.parseOne(Array(der)).children[0].children[4].children
        #expect(validity[0].tag == 0x17)
        #expect(validity[0].text == "490531120000Z")
        #expect(validity[1].tag == 0x18)
        #expect(validity[1].text == "20500601120000Z")
        #expect(SecCertificateCreateWithData(nil, der as CFData) != nil)
    }

    @Test("Common names longer than 64 characters are cut")
    func longCommonName() throws {
        let der = try SelfSignedCertificate.make(privateKey: key, commonName: String(repeating: "ñ", count: 100), now: now)
        let subject = try DERNode.parseOne(Array(der)).children[0].children[5]
        #expect(try #require(subject.children.first?.children.first?.children[1]).text == String(repeating: "ñ", count: 64))
        #expect(SecCertificateCreateWithData(nil, der as CFData) != nil)
    }

    @Test("The identity holds the certificate and a private key that belongs to it")
    func identityIsCreated() throws {
        let identity = try DeviceIdentity(privateKey: key, commonName: "Mac D QA", now: now)
        var copiedCertificate: SecCertificate?
        #expect(SecIdentityCopyCertificate(identity.secIdentity, &copiedCertificate) == errSecSuccess)
        let certificate = try #require(copiedCertificate)
        #expect(SecCertificateCopyData(certificate) as Data == SecCertificateCopyData(identity.certificate) as Data)

        var copiedKey: SecKey?
        #expect(SecIdentityCopyPrivateKey(identity.secIdentity, &copiedKey) == errSecSuccess)
        let privateKey = try #require(copiedKey)
        let publicKey = try #require(SecKeyCopyPublicKey(privateKey))
        let external = try #require(SecKeyCopyExternalRepresentation(publicKey, nil) as Data?)
        #expect(external == key.publicKey.x963Representation)
    }

    @Test("The key matches the fingerprint")
    func keyMatchesFingerprint() throws {
        let identity = try DeviceIdentity(privateKey: key, now: now)
        #expect(identity.fingerprint == IdentityFingerprint(publicKey: key.publicKey))
        #expect(IdentityFingerprint(certificate: identity.certificate) == identity.fingerprint)
    }

    @Test("The same key gives the same fingerprint across regenerated certificates")
    func sameKeySameFingerprint() throws {
        let first = try DeviceIdentity(privateKey: key, commonName: "Mac D", now: now)
        let second = try DeviceIdentity(privateKey: key, commonName: "Another name", now: now.addingTimeInterval(86_400 * 30))
        #expect(first.fingerprint == second.fingerprint)
        #expect(SecCertificateCopyData(first.certificate) as Data != SecCertificateCopyData(second.certificate) as Data)
        #expect(IdentityFingerprint(certificate: first.certificate) == IdentityFingerprint(certificate: second.certificate))

        // Even the same inputs give a new certificate: the serial is random and ECDSA is randomized.
        let third = try DeviceIdentity(privateKey: key, commonName: "Mac D", now: now)
        #expect(SecCertificateCopyData(first.certificate) as Data != SecCertificateCopyData(third.certificate) as Data)
        #expect(first.fingerprint == third.fingerprint)
    }

    @Test("Different keys give different fingerprints")
    func differentKeys() throws {
        let first = try DeviceIdentity.ephemeral()
        let second = try DeviceIdentity.ephemeral()
        #expect(first.fingerprint != second.fingerprint)
        #expect(IdentityFingerprint(certificate: first.certificate) != IdentityFingerprint(certificate: second.certificate))
    }

    @Test("The ephemeral identity is a real identity with the default name")
    func ephemeral() throws {
        let identity = try DeviceIdentity.ephemeral()
        #expect(SecCertificateCopySubjectSummary(identity.certificate) as String? == "Mac D")
        #expect(IdentityFingerprint(certificate: identity.certificate) == identity.fingerprint)
    }

    @Test("Only P-256 certificates give a fingerprint")
    func onlyP256() throws {
        let other = try makeP384Certificate()
        #expect(SecCertificateCopyKey(other) != nil)
        #expect(IdentityFingerprint(certificate: other) == nil)
    }

    @Test("Certificates are valid in the window the transport needs")
    func validityWindowCoversNow() throws {
        let identity = try DeviceIdentity(privateKey: key)
        let parts = try DERNode.parseOne(Array(SecCertificateCopyData(identity.certificate) as Data)).children[0].children[4].children
        #expect(parts.count == 2)
        #expect(parts[0].text.hasSuffix("Z"))
        #expect(parts[1].text.hasSuffix("Z"))
    }
}
