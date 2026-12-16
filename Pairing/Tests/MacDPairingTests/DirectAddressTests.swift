import Foundation
import Network
import Testing
@testable import MacDPairing

@Suite("Direct addresses")
struct DirectAddressTests {
    #if os(macOS)
    @Test("Only an unambiguous tunnel is suggested for remote access")
    func suggestedTunnel() throws {
        typealias Interface = DirectAddress.LocalInterface
        let lan = Interface(address: try #require(DirectAddress("192.168.1.2")), name: "en0", isPointToPoint: false)
        let vpn = Interface(address: try #require(DirectAddress("100.64.1.2")), name: "utun3", isPointToPoint: true)
        let v6 = Interface(address: try #require(DirectAddress("fd7a::2")), name: "utun3", isPointToPoint: true)
        let other = Interface(address: try #require(DirectAddress("10.0.0.7")), name: "utun5", isPointToPoint: true)
        #expect(Interface.suggestedTunnel(in: []) == nil)
        #expect(Interface.suggestedTunnel(in: [lan]) == nil)
        #expect(Interface.suggestedTunnel(in: [lan, v6]) == v6)
        #expect(Interface.suggestedTunnel(in: [lan, v6, vpn]) == vpn)
        #expect(Interface.suggestedTunnel(in: [vpn, v6, other]) == nil)
    }
    #endif

    @Test("A single QR carries an exact private route and the existing single-use invitation",
          arguments: ["100.90.80.70", "fd7a:115c:a1e0::abcd"])
    func directCode(_ host: String) throws {
        let invitation = PairingCodeTests().makeCode()
        let address = try #require(DirectAddress(host))
        let qr = try #require(DirectPairingCode(address: address, invitation: invitation))
        #expect(DirectPairingCode(string: qr.stringValue) == qr)
        #expect(DirectPairingCode(string: invitation.stringValue) == nil)
        #expect(DirectPairingCode(string: qr.stringValue + "|") == nil)
        #expect(DirectPairingCode(string: String(qr.stringValue.dropLast())) == nil)
        for value in ["0.0.0.0", "host.local", "127.0.0.1", "203.0.113.2", "10.0.0.1:22", "::1", ""] {
            #expect(DirectPairingCode(string: qr.stringValue.replacingOccurrences(of: host + "|", with: value + "|")) == nil)
        }
        let existing = PairedDevice(fingerprint: invitation.hostFingerprint, name: "Mac", pairedAt: Date())
        let different = PairedDevice(fingerprint: makeFingerprint(7), name: "Mac", pairedAt: Date(), directAddress: address)
        #expect(qr.destination(among: []) == .pair)
        #expect(qr.destination(among: [existing]) == .verify(existing))
        #expect(qr.destination(among: [existing, different]) == .addressInUse)
    }

    @Test("Accepts DNS, IPv4 and IPv6 with a default or explicit TCP port")
    func addressSyntax() throws {
        let name = try #require(DirectAddress("  My-Mac.tailnet.ts.net \n"))
        #expect(name.description == "my-mac.tailnet.ts.net:47653")
        #expect(DirectAddress("100.64.0.42")?.endpoint == .hostPort(host: "100.64.0.42", port: 47653))
        #expect(DirectAddress("fd7a:115c:a1e0::42") == DirectAddress("[fd7a:115c:a1e0::42]:47653"))
        #expect(DirectAddress("[FD7A:115C:A1E0:0:0:0:0:42]:9999")?.description == "[fd7a:115c:a1e0::42]:9999")
    }

    @Test("Rejects malformed destinations", arguments: [
        "", "https://mac.example", "user@mac.example", "mac.example/path", "mac .example", "mac..example",
        "-mac.example", "mac.example:", "mac.example:+1", "mac.example:0", "mac.example:65536",
        "[mac.example]:1234", "[::1]extra", "fe80::1%en0", "999.64.1.1",
    ])
    func invalidAddress(_ input: String) {
        #expect(DirectAddress(input) == nil)
    }

    @Test("Hosting only allows a specific private numeric IP")
    func privateAddresses() {
        for value in ["10.0.0.1", "172.16.0.1", "172.31.255.6", "192.168.0.3", "100.64.1.2", "100.127.9.4", "fd7a::1"] {
            #expect(DirectAddress(value)?.isPrivateIP == true)
        }
        for value in ["0.0.0.0", "127.0.0.1", "172.32.0.1", "100.128.1.2", "203.0.113.1", "::", "::1", "fe80::1", "mac.example"] {
            #expect(DirectAddress(value)?.isPrivateIP == false)
        }
    }

    @Test("Old pairing records and records with a saved address both decode")
    func recordCompatibility() throws {
        let old = PairedDevice(fingerprint: makeFingerprint(), name: "Mac", pairedAt: Date())
        let stored = try JSONEncoder().encode(old)
        #expect(String(decoding: stored, as: UTF8.self).contains("directAddress") == false)
        #expect(try JSONDecoder().decode(PairedDevice.self, from: stored) == old)
        let address = try #require(DirectAddress("100.64.4.2"))
        var updated = old
        updated.directAddress = address
        #expect(try JSONDecoder().decode(PairedDevice.self, from: JSONEncoder().encode(updated)) == updated)
    }

    @Test("A saved destination rejects another known Mac, and a new destination recognizes the existing fingerprint")
    func pinnedAddress() async throws {
        let phone = try makeClient()
        let phoneRecord = PairedDevice(fingerprint: phone.identity.fingerprint, name: "iPhone", pairedAt: Date())
        let first = try await LoopbackHost.start(displayName: "Nombre nuevo", store: InMemoryPairedDeviceStore([phoneRecord]))
        defer { first.stop() }
        let second = try await LoopbackHost.start(store: InMemoryPairedDeviceStore([phoneRecord]))
        defer { second.stop() }
        let oldAddress = try #require(DirectAddress("127.0.0.1:\(second.port.rawValue)"))
        let newAddress = try #require(DirectAddress("127.0.0.1:\(first.port.rawValue)"))
        var firstRecord = pairedRecord(of: first.identity, name: "Nombre anterior")
        firstRecord.directAddress = oldAddress
        let secondRecord = pairedRecord(of: second.identity)
        let store = InMemoryPairedDeviceStore([firstRecord, secondRecord])
        let directory = PairedMacDirectory(store: store)

        let fromDirectory = try await directory.read().devices
        let oldCandidates = PairedMacDirectory.candidates(at: oldAddress, among: fromDirectory)
        await #expect(throws: PairingError.identityMismatch) {
            try await phone.identify(at: oldAddress.endpoint, among: oldCandidates)
        }
        let newCandidates = PairedMacDirectory.candidates(at: newAddress, among: fromDirectory)
        let identification = try await phone.identify(at: newAddress.endpoint, among: newCandidates)
        guard case .trusted(let verified) = identification else {
            Issue.record("Expected the same Mac to authenticate at its new address")
            return
        }
        #expect(verified.fingerprint == first.identity.fingerprint)
        #expect(verified.name == "Nombre anterior")
        let saved = try await directory.saveAddress(newAddress, for: verified)
        #expect(saved.devices.first { $0.id == verified.id }?.directAddress == newAddress)
        #expect(PairedMacDirectory.candidates(at: newAddress, among: saved.devices).map(\.fingerprint) == [verified.id])
        let forgotten = try await directory.forgetAddress(newAddress, of: verified.id)
        #expect(forgotten.devices.first { $0.id == verified.id }?.directAddress == nil)
        #expect(forgotten.devices.count == 2)
    }

    @Test("An address cannot be reassigned without forgetting it, and Bonjour re-pairing preserves it")
    func directoryUpdates() async throws {
        let address = try #require(DirectAddress("100.64.4.2"))
        let first = PairedDevice(fingerprint: makeFingerprint(1), name: "Mac", pairedAt: Date(), directAddress: address)
        let second = PairedDevice(fingerprint: makeFingerprint(2), name: "Mac", pairedAt: Date())
        let directory = PairedMacDirectory(store: InMemoryPairedDeviceStore([first, second]))

        await #expect(throws: PairedMacDirectory.ChangeError.addressInUse) {
            try await directory.remember(second, at: address)
        }
        let newPairing = PairedDevice(fingerprint: first.id, name: "Mac renombrada", pairedAt: first.pairedAt.addingTimeInterval(1))
        let paired = try await directory.remember(newPairing, at: nil)
        #expect(paired.devices.first { $0.id == first.id }?.directAddress == address)
        let staleRevocation = try await directory.removeRevoked(first)
        let current = try #require(staleRevocation.devices.first { $0.id == first.id })
        #expect(current.name == newPairing.name)
        let revoked = try await directory.removeRevoked(current)
        #expect(revoked.devices == [second])
    }
}
