import CryptoKit
import Foundation
import Testing
@testable import MacDPairing

@Suite("DER encoding")
struct DEREncodingTests {
    @Test("Lengths use the short form below 128 and the minimal long form above")
    func lengths() {
        #expect(DER.length(0) == [0x00])
        #expect(DER.length(127) == [0x7F])
        #expect(DER.length(128) == [0x81, 0x80])
        #expect(DER.length(200) == [0x81, 0xC8])
        #expect(DER.length(255) == [0x81, 0xFF])
        #expect(DER.length(256) == [0x82, 0x01, 0x00])
        #expect(DER.length(65_535) == [0x82, 0xFF, 0xFF])
        #expect(DER.length(65_536) == [0x83, 0x01, 0x00, 0x00])
    }

    @Test("ecdsa-with-SHA256 is 1.2.840.10045.4.3.2")
    func ecdsaWithSHA256() {
        #expect(DER.objectIdentifier(SelfSignedCertificate.OID.ecdsaWithSHA256)
            == [0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02])
    }

    @Test("Other object identifiers used by the certificate")
    func otherObjectIdentifiers() {
        #expect(DER.objectIdentifier(SelfSignedCertificate.OID.commonName) == [0x06, 0x03, 0x55, 0x04, 0x03])
        #expect(DER.objectIdentifier(SelfSignedCertificate.OID.basicConstraints) == [0x06, 0x03, 0x55, 0x1D, 0x13])
        #expect(DER.objectIdentifier(SelfSignedCertificate.OID.serverAuth)
            == [0x06, 0x08, 0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01])
        #expect(DER.objectIdentifier(SelfSignedCertificate.OID.clientAuth)
            == [0x06, 0x08, 0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x02])
    }

    @Test("INTEGER keeps the value positive and minimal")
    func integers() {
        #expect(DER.integer(0x80) == [0x02, 0x02, 0x00, 0x80])
        #expect(DER.integer(0) == [0x02, 0x01, 0x00])
        #expect(DER.integer(0x7F) == [0x02, 0x01, 0x7F])
        #expect(DER.integer(2) == [0x02, 0x01, 0x02])
        #expect(DER.integer(256) == [0x02, 0x02, 0x01, 0x00])
        #expect(DER.unsignedInteger([0x00, 0x00, 0x7F]) == [0x02, 0x01, 0x7F])
        #expect(DER.unsignedInteger([0xFF, 0x00]) == [0x02, 0x03, 0x00, 0xFF, 0x00])
        #expect(DER.unsignedInteger([]) == [0x02, 0x01, 0x00])
    }

    @Test("A random serial is positive and encodes to exactly 16 bytes")
    func serials() throws {
        var seen = Set<[UInt8]>()
        for _ in 0..<200 {
            let serial = SelfSignedCertificate.randomSerial()
            seen.insert(serial)
            #expect(serial.count == 16)
            #expect((1...0x7F).contains(serial[0]))
            let encoded = DER.unsignedInteger(serial)
            #expect(encoded == [0x02, 0x10] + serial)
        }
        #expect(seen.count == 200)
    }

    @Test("Booleans, bit strings, octet strings and UTF-8 strings")
    func simpleTypes() {
        #expect(DER.boolean(true) == [0x01, 0x01, 0xFF])
        #expect(DER.boolean(false) == [0x01, 0x01, 0x00])
        #expect(DER.bitString([0x80], unusedBits: 7) == [0x03, 0x02, 0x07, 0x80])
        #expect(DER.bitString([0xAB, 0xCD]) == [0x03, 0x03, 0x00, 0xAB, 0xCD])
        #expect(DER.octetString([1, 2, 3]) == [0x04, 0x03, 1, 2, 3])
        #expect(DER.utf8String("Mac D") == [0x0C, 0x05, 0x4D, 0x61, 0x63, 0x20, 0x44])
        #expect(DER.utf8String("é") == [0x0C, 0x02, 0xC3, 0xA9])
    }

    @Test("Containers and explicit tags")
    func containers() {
        #expect(DER.sequence() == [0x30, 0x00])
        #expect(DER.sequence([0x05, 0x00], [0x05, 0x00]) == [0x30, 0x04, 0x05, 0x00, 0x05, 0x00])
        #expect(DER.set([0x05, 0x00]) == [0x31, 0x02, 0x05, 0x00])
        #expect(DER.explicit(0, DER.integer(2)) == [0xA0, 0x03, 0x02, 0x01, 0x02])
        #expect(DER.explicit(3, DER.sequence()) == [0xA3, 0x02, 0x30, 0x00])

        let long = DER.sequence(DER.octetString([UInt8](repeating: 0xEE, count: 200)))
        #expect(Array(long.prefix(3)) == [0x30, 0x81, 0xCB])
        #expect(long.count == 3 + 203)
        #expect(Array(long[3..<6]) == [0x04, 0x81, 0xC8])
    }

    @Test("Times before 2050 are UTCTime")
    func utcTime() {
        let lastSecondOf2049 = DER.time(Date(timeIntervalSince1970: 2_524_607_999))
        #expect(lastSecondOf2049 == [0x17, 0x0D] + Array("491231235959Z".utf8))
        #expect(DER.time(Date(timeIntervalSince1970: 0)) == [0x17, 0x0D] + Array("700101000000Z".utf8))
        #expect(DER.time(Date(timeIntervalSince1970: 1_709_210_096)) == [0x17, 0x0D] + Array("240229123456Z".utf8))
        #expect(DER.time(Date(timeIntervalSince1970: -631_152_000)) == [0x17, 0x0D] + Array("500101000000Z".utf8))
    }

    @Test("Times from 2050 are GeneralizedTime")
    func generalizedTime() {
        let firstSecondOf2050 = DER.time(Date(timeIntervalSince1970: 2_524_608_000))
        #expect(firstSecondOf2050 == [0x18, 0x0F] + Array("20500101000000Z".utf8))
        #expect(DER.time(Date(timeIntervalSince1970: 4_107_542_400)) == [0x18, 0x0F] + Array("21000301000000Z".utf8))
        // Years before 1950 cannot be a two-digit UTCTime year either.
        #expect(DER.time(Date(timeIntervalSince1970: -631_152_001)) == [0x18, 0x0F] + Array("19491231235959Z".utf8))
    }

    @Test("Fractions of a second are dropped, not rounded up")
    func fractions() {
        #expect(DER.time(Date(timeIntervalSince1970: 1_709_210_096.9)) == [0x17, 0x0D] + Array("240229123456Z".utf8))
    }
}

@Suite("Identity fingerprint")
struct FingerprintTests {
    @Test("Only 32 bytes make a fingerprint")
    func byteCount() {
        #expect(IdentityFingerprint(bytes: Data(count: 31)) == nil)
        #expect(IdentityFingerprint(bytes: Data(count: 33)) == nil)
        #expect(IdentityFingerprint(bytes: Data()) == nil)
        #expect(IdentityFingerprint(bytes: Data(count: 32)) != nil)
    }

    @Test("Hex is lowercase, 64 characters, and parses in either case")
    func hex() throws {
        let bytes = Data((0..<32).map { UInt8(truncatingIfNeeded: $0 * 8 + 0xAB) })
        let fingerprint = try #require(IdentityFingerprint(bytes: bytes))
        let hex = fingerprint.hexString
        #expect(hex.count == 64)
        #expect(hex == hex.lowercased())
        #expect(hex.hasPrefix("ab"))
        #expect(IdentityFingerprint(hexString: hex) == fingerprint)
        #expect(IdentityFingerprint(hexString: hex.uppercased()) == fingerprint)
    }

    @Test("Hex must be exactly 64 hexadecimal characters")
    func hexRejection() {
        let valid = String(repeating: "a1", count: 32)
        #expect(IdentityFingerprint(hexString: valid) != nil)
        #expect(IdentityFingerprint(hexString: String(valid.dropLast())) == nil)
        #expect(IdentityFingerprint(hexString: valid + "a") == nil)
        #expect(IdentityFingerprint(hexString: "") == nil)
        #expect(IdentityFingerprint(hexString: String(valid.dropLast()) + "g") == nil)
        #expect(IdentityFingerprint(hexString: " " + String(valid.dropLast())) == nil)
        #expect(IdentityFingerprint(hexString: valid + "\n") == nil)
        #expect(IdentityFingerprint(hexString: String(repeating: "é", count: 32)) == nil)
    }

    @Test("The display string groups the first 8 bytes in uppercase")
    func display() throws {
        let bytes = try #require(Data(hexString: "d1577a86f4a42b1c" + String(repeating: "00", count: 24)))
        let fingerprint = try #require(IdentityFingerprint(bytes: bytes))
        #expect(fingerprint.displayString == "D157 7A86 F4A4 2B1C")
        #expect(fingerprint.description == "D157 7A86 F4A4 2B1C")
    }

    @Test("A fingerprint is the SHA-256 of the public key's SubjectPublicKeyInfo")
    func derivation() {
        let key = P256.Signing.PrivateKey()
        let expected = Data(SHA256.hash(data: key.publicKey.derRepresentation))
        #expect(IdentityFingerprint(publicKey: key.publicKey).bytes == expected)
    }

    @Test("Codable uses the hex string and rejects anything else")
    func codable() throws {
        let fingerprint = makeFingerprint(0xC4)
        let encoded = try JSONEncoder().encode([fingerprint])
        #expect(String(decoding: encoded, as: UTF8.self) == "[\"\(String(repeating: "c4", count: 32))\"]")
        #expect(try JSONDecoder().decode([IdentityFingerprint].self, from: encoded) == [fingerprint])

        let invalid = Data("[\"abcd\"]".utf8)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode([IdentityFingerprint].self, from: invalid) }
        let wrongType = Data("[12]".utf8)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode([IdentityFingerprint].self, from: wrongType) }
    }

    @Test("Equal bytes are equal fingerprints, and hashing agrees")
    func equality() {
        let first = makeFingerprint(1)
        #expect(first == makeFingerprint(1))
        #expect(first != makeFingerprint(2))
        #expect(Set([first, makeFingerprint(1), makeFingerprint(2)]).count == 2)
    }
}

@Suite("Pairing code")
struct PairingCodeTests {
    func makeCode() -> PairingCode {
        PairingCode(
            invitationID: Data((0..<16).map { UInt8($0) }),
            secret: Data((0..<32).map { UInt8(100 + $0) }),
            hostFingerprint: makeFingerprint(0x5A)
        )
    }

    @Test("The text round trips")
    func roundTrip() throws {
        let code = makeCode()
        let parsed = try #require(PairingCode(string: code.stringValue))
        #expect(parsed == code)
        #expect(parsed.invitationID == code.invitationID)
        #expect(parsed.hostFingerprint == code.hostFingerprint)
    }

    @Test("The text is MACD1: plus 80 bytes of unpadded base64url")
    func format() {
        let text = makeCode().stringValue
        #expect(text.hasPrefix("MACD1:"))
        let body = text.dropFirst("MACD1:".count)
        #expect(body.count == (80 * 4 + 2) / 3)
        #expect(!body.contains("="))
        #expect(!body.contains("+"))
        #expect(!body.contains("/"))
        #expect(PairingCode.prefix == "MACD1:")
    }

    @Test("Codes made from random bytes round trip, including the url-safe characters")
    func randomRoundTrips() throws {
        for _ in 0..<100 {
            let code = PairingCode(
                invitationID: SecureRandom.data(count: 16),
                secret: SecureRandom.data(count: 32),
                hostFingerprint: try #require(IdentityFingerprint(bytes: SecureRandom.data(count: 32)))
            )
            #expect(PairingCode(string: code.stringValue) == code)
        }
    }

    @Test("A different prefix is rejected")
    func badPrefix() {
        let body = String(makeCode().stringValue.dropFirst("MACD1:".count))
        #expect(PairingCode(string: "MACD1:" + body) != nil)
        for prefix in ["", "MACD2:", "macd1:", "MACD1", "MACD:", " MACD1:", "XMACD1:", "MACD1;"] {
            #expect(PairingCode(string: prefix + body) == nil, "prefix \(prefix.debugDescription)")
        }
        #expect(PairingCode(string: body) == nil)
    }

    @Test("A payload of the wrong length is rejected")
    func badLength() {
        for count in [0, 1, 47, 79, 81, 96, 200] {
            let text = "MACD1:" + Data(repeating: 0x41, count: count).base64URLEncodedString()
            #expect(PairingCode(string: text) == nil, "\(count) bytes")
        }
        #expect(PairingCode(string: "MACD1:" + Data(repeating: 0x41, count: 80).base64URLEncodedString()) != nil)
        #expect(PairingCode(string: "MACD1:") == nil)
    }

    @Test("Characters outside the base64url alphabet are rejected")
    func badCharacters() {
        let body = String(makeCode().stringValue.dropFirst("MACD1:".count))
        for bad in ["+", "/", "*", "é", "٣", "\u{0}"] {
            #expect(PairingCode(string: "MACD1:" + body.dropLast() + bad) == nil, "character \(bad.debugDescription)")
        }
    }

    @Test("Padding is rejected")
    func padding() {
        let body = String(makeCode().stringValue.dropFirst("MACD1:".count))
        #expect(PairingCode(string: "MACD1:" + body + "=") == nil)
        #expect(PairingCode(string: "MACD1:" + body + "==") == nil)
        #expect(PairingCode(string: "MACD1:" + body.dropLast() + "=") == nil)
    }

    @Test("Whitespace anywhere is rejected")
    func whitespace() {
        let text = makeCode().stringValue
        #expect(PairingCode(string: text) != nil)
        #expect(PairingCode(string: " " + text) == nil)
        #expect(PairingCode(string: text + " ") == nil)
        #expect(PairingCode(string: text + "\n") == nil)
        #expect(PairingCode(string: "\t" + text) == nil)
        #expect(PairingCode(string: String(text.prefix(20)) + " " + String(text.dropFirst(20))) == nil)
        #expect(PairingCode(string: String(text.prefix(20)) + "\n" + String(text.dropFirst(20))) == nil)
    }

    @Test("A body whose length cannot be base64 is rejected")
    func impossibleBase64Length() {
        #expect(PairingCode(string: "MACD1:A") == nil)
        #expect(PairingCode(string: "MACD1:AAAAA") == nil)
    }
}

@Suite("Verification code")
struct VerificationCodeTests {
    let invitationID = Data(repeating: 0x01, count: 16)
    let host = makeFingerprint(0x02)
    let client = makeFingerprint(0x03)

    @Test("The derivation is fixed: SHA-256 over label, zero, invitation, Mac and iPhone fingerprints")
    func knownAnswer() {
        let code = VerificationCode(invitationID: invitationID, hostFingerprint: host, clientFingerprint: client)
        #expect(code.digits == "481201")
        #expect(code.description == "481 201")
    }

    @Test("It is always six ASCII digits, grouped in threes for reading")
    func format() {
        for _ in 0..<200 {
            let code = VerificationCode(
                invitationID: SecureRandom.data(count: 16),
                hostFingerprint: makeFingerprint(UInt8.random(in: 0...255)),
                clientFingerprint: makeFingerprint(UInt8.random(in: 0...255))
            )
            #expect(code.digits.utf8.count == 6)
            #expect(code.digits.utf8.allSatisfy { (0x30...0x39).contains($0) })
            #expect(code.description == "\(code.digits.prefix(3)) \(code.digits.suffix(3))")
        }
        #expect(VerificationCode(digits: "004829")?.description == "004 829")
    }

    @Test("Both sides derive the same digits from the same inputs")
    func symmetry() {
        let phone = VerificationCode(invitationID: invitationID, hostFingerprint: host, clientFingerprint: client)
        let mac = VerificationCode(invitationID: invitationID, hostFingerprint: host, clientFingerprint: client)
        #expect(phone == mac)
    }

    @Test("It changes with the invitation and with either identity")
    func binding() {
        let base = VerificationCode(invitationID: invitationID, hostFingerprint: host, clientFingerprint: client)
        let otherInvitation = VerificationCode(invitationID: Data(repeating: 0x09, count: 16), hostFingerprint: host, clientFingerprint: client)
        let otherHost = VerificationCode(invitationID: invitationID, hostFingerprint: makeFingerprint(0x09), clientFingerprint: client)
        let otherClient = VerificationCode(invitationID: invitationID, hostFingerprint: host, clientFingerprint: makeFingerprint(0x09))
        let swapped = VerificationCode(invitationID: invitationID, hostFingerprint: client, clientFingerprint: host)
        #expect(base != otherInvitation)
        #expect(base != otherHost)
        #expect(base != otherClient)
        #expect(base != swapped)
    }

    @Test("Only exactly six ASCII digits are accepted from outside")
    func parsing() {
        #expect(VerificationCode(digits: "123456")?.digits == "123456")
        #expect(VerificationCode(digits: "000000") != nil)
        for bad in ["", "12345", "1234567", "12345a", "12 456", "١٢٣٤٥٦", "12345\n", "+12345"] {
            #expect(VerificationCode(digits: bad) == nil, "digits \(bad.debugDescription)")
        }
    }
}

@Suite("Pairing proof")
struct PairingProofTests {
    let secret = Data(repeating: 0x04, count: 32)
    let invitationID = Data(repeating: 0x01, count: 16)
    let host = makeFingerprint(0x02)
    let client = makeFingerprint(0x03)

    func proof() -> Data {
        PairingProof.make(secret: secret, invitationID: invitationID, hostFingerprint: host, clientFingerprint: client)
    }

    func isValid(
        _ proof: Data,
        secret: Data? = nil,
        invitationID: Data? = nil,
        host: IdentityFingerprint? = nil,
        client: IdentityFingerprint? = nil
    ) -> Bool {
        PairingProof.isValid(
            proof,
            secret: secret ?? self.secret,
            invitationID: invitationID ?? self.invitationID,
            hostFingerprint: host ?? self.host,
            clientFingerprint: client ?? self.client
        )
    }

    @Test("The message layout is fixed: label, zero, invitation, Mac fingerprint, iPhone fingerprint")
    func knownAnswer() {
        #expect(proof().map { String(format: "%02x", $0) }.joined()
            == "92b3acb8fc1b54eb54d24790b3bebe327760a33c99f41bfd092a267087335283")
        let swapped = PairingProof.make(secret: secret, invitationID: invitationID, hostFingerprint: client, clientFingerprint: host)
        #expect(swapped.map { String(format: "%02x", $0) }.joined()
            == "943ca33045b157eaccd583fe84d8c05c1b40c9743ac250f18dd6a97fa14448c9")
    }

    @Test("A proof is 32 bytes, repeatable, and valid for the inputs it was made for")
    func validProof() {
        #expect(proof().count == 32)
        #expect(proof() == proof())
        #expect(isValid(proof()))
    }

    @Test("It is bound to the secret")
    func boundToSecret() {
        #expect(!isValid(proof(), secret: Data(repeating: 0x05, count: 32)))
    }

    @Test("It is bound to the invitation")
    func boundToInvitation() {
        #expect(!isValid(proof(), invitationID: Data(repeating: 0x07, count: 16)))
    }

    @Test("It is bound to the Mac fingerprint")
    func boundToHost() {
        #expect(!isValid(proof(), host: makeFingerprint(0x07)))
    }

    @Test("It is bound to the iPhone fingerprint")
    func boundToClient() {
        #expect(!isValid(proof(), client: makeFingerprint(0x07)))
    }

    @Test("The two fingerprints cannot be swapped")
    func orderMatters() {
        #expect(!isValid(proof(), host: client, client: host))
    }

    @Test("Wrong lengths and flipped bits are invalid")
    func tampering() {
        let good = proof()
        #expect(!isValid(Data()))
        #expect(!isValid(good.dropLast()))
        #expect(!isValid(good + [0]))
        for index in 0..<good.count {
            var altered = good
            altered[index] ^= 0x01
            #expect(!isValid(altered), "byte \(index)")
        }
    }
}

@Suite("Wire format")
struct WireFormatTests {
    @Test("A frame is a big-endian length followed by the payload")
    func framing() throws {
        let payload = Data(repeating: 0x7B, count: 258)
        let frame = try PairingWire.frame(payload)
        #expect(Array(frame.prefix(4)) == [0x00, 0x00, 0x01, 0x02])
        #expect(frame.dropFirst(4) == payload)
        #expect(try PairingWire.payloadLength(header: frame.prefix(4)) == 258)
    }

    @Test("Frames larger than 4096 bytes or empty are refused in both directions")
    func frameLimits() throws {
        #expect(PairingWire.maximumFrameLength == 4096)
        #expect(try PairingWire.frame(Data(count: 4096)).count == 4100)
        #expect(throws: TransportError.self) { try PairingWire.frame(Data(count: 4097)) }
        #expect(throws: TransportError.self) { try PairingWire.frame(Data()) }

        #expect(try PairingWire.payloadLength(header: Data([0, 0, 0x10, 0x00])) == 4096)
        #expect(try PairingWire.payloadLength(header: Data([0, 0, 0, 1])) == 1)
        #expect(throws: TransportError.self) { try PairingWire.payloadLength(header: Data([0, 0, 0x10, 0x01])) }
        #expect(throws: TransportError.self) { try PairingWire.payloadLength(header: Data([0, 0, 0, 0])) }
        #expect(throws: TransportError.self) { try PairingWire.payloadLength(header: Data([0xFF, 0xFF, 0xFF, 0xFF])) }
        #expect(throws: TransportError.self) { try PairingWire.payloadLength(header: Data([0, 0, 1])) }
        #expect(throws: TransportError.self) { try PairingWire.payloadLength(header: Data([0, 0, 0, 0, 1])) }
    }

    @Test("A client message round trips and carries version 1")
    func clientMessage() throws {
        let message = PairingWire.ClientMessage(
            purpose: .pair,
            deviceName: "iPhone de Ana",
            invitationID: Data(repeating: 1, count: 16),
            proof: Data(repeating: 2, count: 32)
        )
        let payload = try PairingWire.payload(of: message)
        #expect(try PairingWire.decodeClientMessage(payload) == message)
        let object = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
        #expect(object["version"] as? Int == 1)
        #expect(object["purpose"] as? String == "pair")
        #expect(Set(object.keys) == ["version", "purpose", "deviceName", "invitationID", "proof"])

        let verify = PairingWire.ClientMessage(purpose: .verify, deviceName: "iPhone")
        let verifyObject = try #require(JSONSerialization.jsonObject(with: PairingWire.payload(of: verify)) as? [String: Any])
        #expect(Set(verifyObject.keys) == ["version", "purpose", "deviceName"])
        #expect(try PairingWire.decodeClientMessage(PairingWire.payload(of: verify)) == verify)
    }

    @Test("A host reply round trips with every status")
    func hostReply() throws {
        let statuses: [PairingWire.Status] = [
            .awaitingApproval, .approved, .rejected, .expired, .alreadyUsed, .invalid, .failed, .trusted, .notTrusted, .authorized
        ]
        for status in statuses {
            let reply = PairingWire.HostReply(status: status, hostName: "Mac D QA")
            #expect(try PairingWire.decodeHostReply(PairingWire.payload(of: reply)) == reply)
        }
        let bare = PairingWire.HostReply(status: .trusted)
        #expect(try PairingWire.decodeHostReply(PairingWire.payload(of: bare)) == bare)
        #expect(Set(statuses.map(\.rawValue)).count == 10)
        #expect(PairingWire.Status.authorized.rawValue == "authorized")
    }

    @Test("A channel request round trips, names its kind, and carries no invitation fields")
    func channelMessage() throws {
        let message = PairingWire.ClientMessage(purpose: .channel, deviceName: "iPhone de Ana", channel: .control)
        let payload = try PairingWire.payload(of: message)
        #expect(try PairingWire.decodeClientMessage(payload) == message)
        let object = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
        #expect(object["version"] as? Int == 1)
        #expect(object["purpose"] as? String == "channel")
        #expect(object["channel"] as? String == "control")
        #expect(Set(object.keys) == ["version", "purpose", "deviceName", "channel"])

        // Another kind survives the trip as it is.
        let video = PairingWire.ClientMessage(purpose: .channel, deviceName: "iPhone", channel: .video)
        #expect(try PairingWire.decodeClientMessage(PairingWire.payload(of: video)).channel == .video)
        #expect(PairingWire.Purpose.channel.rawValue == "channel")
    }

    @Test("The channel kind is required for a channel request and forbidden for every other purpose")
    func channelKindRules() {
        func client(_ json: String) -> PairingWire.ClientMessage? {
            try? PairingWire.decodeClientMessage(Data(json.utf8))
        }
        let proof = Data(repeating: 2, count: 32).base64EncodedString()
        let identifier = Data(repeating: 1, count: 16).base64EncodedString()

        #expect(client(#"{"version":1,"purpose":"channel","deviceName":"x","channel":"control"}"#)?.channel == .control)
        #expect(client(#"{"version":1,"purpose":"channel","deviceName":"x","channel":"a-b-3"}"#)?.channel?.rawValue == "a-b-3")
        // Required for a channel request.
        #expect(client(#"{"version":1,"purpose":"channel","deviceName":"x"}"#) == nil)
        #expect(client(#"{"version":1,"purpose":"channel","deviceName":"x","channel":null}"#) == nil)
        // Forbidden for the other purposes.
        #expect(client(#"{"version":1,"purpose":"verify","deviceName":"x","channel":"control"}"#) == nil)
        #expect(client(#"{"version":1,"purpose":"pair","deviceName":"x","invitationID":"\#(identifier)","proof":"\#(proof)","channel":"control"}"#) == nil)
        // The other purposes still decode without it, and a null counts as absent.
        #expect(client(#"{"version":1,"purpose":"verify","deviceName":"x"}"#)?.channel == nil)
        #expect(client(#"{"version":1,"purpose":"verify","deviceName":"x","channel":null}"#)?.channel == nil)
        // The kind is validated: lowercase ASCII letters, digits and hyphens, 1 to 32 characters.
        for kind in ["\"\"", "\"Control\"", "\"con trol\"", "\"con_trol\"", "\"vídeo\"", "\"control\\n\"", "\"\(String(repeating: "a", count: 33))\"", "7", "true", "[]", "{}"] {
            #expect(client(#"{"version":1,"purpose":"channel","deviceName":"x","channel":\#(kind)}"#) == nil, "\(kind)")
        }
        #expect(client(#"{"version":1,"purpose":"channel","deviceName":"x","channel":"\#(String(repeating: "a", count: 32))"}"#) != nil)
        // Nothing else is defined for it.
        #expect(client(#"{"version":1,"purpose":"channel","deviceName":"x","channel":"control","extra":1}"#) == nil)
        #expect(client(#"{"version":2,"purpose":"channel","deviceName":"x","channel":"control"}"#) == nil)
        #expect(client(#"{"version":1,"purpose":"open","deviceName":"x","channel":"control"}"#) == nil)
    }

    @Test("The host says authorized with the same reply as for everything else, and an unknown status stays a violation")
    func authorizedReply() throws {
        let reply = PairingWire.HostReply(status: .authorized, hostName: "Mac D QA")
        let payload = try PairingWire.payload(of: reply)
        let object = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
        #expect(object["status"] as? String == "authorized")
        #expect(Set(object.keys) == ["version", "status", "hostName"])
        #expect(try PairingWire.decodeHostReply(payload) == reply)
        #expect((try? PairingWire.decodeHostReply(Data(#"{"version":1,"status":"opened"}"#.utf8))) == nil)
        #expect((try? PairingWire.decodeHostReply(Data(#"{"version":1,"status":"Authorized"}"#.utf8))) == nil)
        #expect((try? PairingWire.decodeHostReply(Data(#"{"version":1,"status":"authorized","channel":"control"}"#.utf8))) == nil)
    }

    @Test("Anything the format does not define is a protocol violation")
    func violations() {
        func client(_ json: String) -> Bool {
            (try? PairingWire.decodeClientMessage(Data(json.utf8))) != nil
        }
        func host(_ json: String) -> Bool {
            (try? PairingWire.decodeHostReply(Data(json.utf8))) != nil
        }
        #expect(client(#"{"version":1,"purpose":"verify","deviceName":"x"}"#))
        #expect(!client(#"{"version":2,"purpose":"verify","deviceName":"x"}"#))
        #expect(!client(#"{"version":0,"purpose":"verify","deviceName":"x"}"#))
        #expect(!client(#"{"purpose":"verify","deviceName":"x"}"#))
        #expect(!client(#"{"version":1,"purpose":"unpair","deviceName":"x"}"#))
        #expect(!client(#"{"version":1,"purpose":"verify"}"#))
        #expect(!client(#"{"version":1,"purpose":"verify","deviceName":"x","extra":true}"#))
        #expect(!client(#"{"version":1,"purpose":"verify","deviceName":7}"#))
        #expect(!client(#"{"version":"1","purpose":"verify","deviceName":"x"}"#))
        #expect(!client(#"{"version":1,"purpose":"pair","deviceName":"x","invitationID":"***"}"#))
        #expect(!client(#"[]"#))
        #expect(!client("not json"))
        #expect(!client(""))

        #expect(host(#"{"version":1,"status":"trusted"}"#))
        #expect(host(#"{"version":1,"status":"trusted","hostName":"Mac"}"#))
        #expect(!host(#"{"version":2,"status":"trusted"}"#))
        #expect(!host(#"{"version":1,"status":"maybe"}"#))
        #expect(!host(#"{"version":1}"#))
        #expect(!host(#"{"version":1,"status":"trusted","note":"hi"}"#))
        #expect(!host(#"{"version":1,"status":"trusted","hostName":3}"#))
    }

    @Test("Device names lose control, line and direction characters and are trimmed")
    func nameCleaning() {
        #expect(PairingWire.sanitizedName("iPhone de Ana") == "iPhone de Ana")
        #expect(PairingWire.sanitizedName("  iPhone de Ana \n") == "iPhone de Ana")
        #expect(PairingWire.sanitizedName("iPhone\nde\tAna\u{7}") == "iPhonedeAna")
        #expect(PairingWire.sanitizedName("iPhone\r\nAna") == "iPhoneAna")
        #expect(PairingWire.sanitizedName("a\u{0}b\u{7F}c\u{85}d\u{2028}e\u{2029}f") == "abcdef")
        #expect(PairingWire.sanitizedName("Ana\u{202E}rehpone") == "Anarehpone")
        #expect(PairingWire.sanitizedName("\u{200F}Ana\u{2066}x\u{2069}") == "Anax")
        #expect(PairingWire.sanitizedName("iPhone de José 📱 – 田中") == "iPhone de José 📱 – 田中")
        #expect(PairingWire.sanitizedName("\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}") == "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}")
    }

    @Test("Device names are cut at 64 characters, not bytes, and trimmed again")
    func nameLength() {
        #expect(PairingWire.sanitizedName(String(repeating: "a", count: 64)).count == 64)
        #expect(PairingWire.sanitizedName(String(repeating: "a", count: 65)) == String(repeating: "a", count: 64))
        #expect(PairingWire.sanitizedName(String(repeating: "a", count: 5_000)).count == 64)
        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"
        let cut = PairingWire.sanitizedName(String(repeating: family, count: 100))
        #expect(cut.count == 64)
        #expect(cut == String(repeating: family, count: 64))
        #expect(PairingWire.sanitizedName(String(repeating: "a", count: 63) + " bbbb") == String(repeating: "a", count: 63))
    }

    @Test("An empty name falls back")
    func nameFallback() {
        #expect(PairingWire.sanitizedName("") == "iPhone")
        #expect(PairingWire.sanitizedName("   ") == "iPhone")
        #expect(PairingWire.sanitizedName("\n\t\u{7}\u{202E}") == "iPhone")
        #expect(PairingWire.sanitizedName("", fallback: "Mac") == "Mac")
    }
}

extension Data {
    /// Test helper: lowercase or uppercase hex, even length.
    init?(hexString: String) {
        guard hexString.count % 2 == 0 else { return nil }
        var data = Data()
        var index = hexString.startIndex
        while index < hexString.endIndex {
            let next = hexString.index(index, offsetBy: 2)
            guard let byte = UInt8(hexString[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        self = data
    }
}
