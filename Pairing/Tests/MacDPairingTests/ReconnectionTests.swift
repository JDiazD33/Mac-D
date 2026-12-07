import CryptoKit
import Foundation
import Network
import Security
import Synchronization
import Testing
@testable import MacDPairing

/// Telling Macs apart by identity, and reconnecting to a Mac that moved, over real TLS 1.3 on loopback.
@Suite("Identification and reconnection", .serialized)
struct ReconnectionTests {
    // MARK: Two Macs with the same name

    @Test("Two Macs with the same name are two records, and the iPhone tells them apart by identity")
    func twoMacsWithTheSameName() async throws {
        let phoneConfiguration = uniqueKeychainConfiguration()
        defer { cleanUp(phoneConfiguration) }
        let phoneIdentity = try KeychainIdentityStore(configuration: phoneConfiguration).loadOrCreate(commonName: "iPhone")
        let phoneStore = KeychainPairedDeviceStore(configuration: phoneConfiguration)
        let phone = PairingClient(identity: phoneIdentity, deviceName: "iPhone de Ana", policy: .test)

        let first = try await LoopbackHost.start(displayName: "Mac D QA")
        let second = try await LoopbackHost.start(displayName: "Mac D QA")
        defer {
            first.stop()
            second.stop()
        }
        #expect(first.identity.fingerprint != second.identity.fingerprint)
        let firstChannels = ChannelLog(first.host.channels)
        let secondChannels = ChannelLog(second.host.channels)
        defer {
            firstChannels.closeAll()
            secondChannels.closeAll()
        }

        // The iPhone pairs with both, and its keychain keeps one record per identity although the name is the same.
        let firstRecord = try await pair(phone, with: first)
        try phoneStore.save(firstRecord)
        let secondRecord = try await pair(phone, with: second)
        try phoneStore.save(secondRecord)
        let stored = try phoneStore.devices()
        #expect(stored.count == 2)
        #expect(Set(stored.map(\.fingerprint)) == [first.identity.fingerprint, second.identity.fingerprint])
        #expect(stored.map(\.name) == ["Mac D QA", "Mac D QA"])
        #expect(try phoneStore.device(with: first.identity.fingerprint)?.fingerprint == first.identity.fingerprint)
        #expect(try phoneStore.device(with: second.identity.fingerprint)?.fingerprint == second.identity.fingerprint)

        // Whichever endpoint answers, the answer names the right record, whatever the order of the candidates.
        for candidates in [stored, stored.reversed()] {
            #expect(try await phone.identify(at: first.endpoint, among: candidates).trustedDevice?.fingerprint == first.identity.fingerprint)
            #expect(try await phone.identify(at: second.endpoint, among: candidates).trustedDevice?.fingerprint == second.identity.fingerprint)
        }
        // With a single candidate, the other Mac is a stranger even though it has the same name.
        #expect(await failure { _ = try await phone.identify(at: second.endpoint, among: [firstRecord]) } as? PairingError == .identityMismatch)

        // Each channel reaches the Mac that was asked for.
        let storedFirst = try #require(stored.first { $0.fingerprint == first.identity.fingerprint })
        let toFirst = try await phone.openChannel(.control, to: storedFirst, at: first.endpoint)
        defer { toFirst.close() }
        #expect(toFirst.peer.fingerprint == first.identity.fingerprint)
        #expect(toFirst.peerFingerprint == first.identity.fingerprint)
        #expect(await firstChannels.wait() != nil)
        #expect(secondChannels.channels.isEmpty)

        // A third Mac with the same name and another identity is refused, and receives nothing.
        let impostor = try await LoopbackHost.start(displayName: "Mac D QA", store: InMemoryPairedDeviceStore([
            PairedDevice(fingerprint: phoneIdentity.fingerprint, name: "iPhone de Ana", pairedAt: Date())
        ]))
        defer { impostor.stop() }
        let impostorChannels = ChannelLog(impostor.host.channels)
        defer { impostorChannels.closeAll() }
        #expect(impostor.identity.fingerprint != first.identity.fingerprint)
        #expect(impostor.identity.fingerprint != second.identity.fingerprint)
        #expect(await failure { _ = try await phone.identify(at: impostor.endpoint, among: stored) } as? PairingError == .identityMismatch)
        #expect(await openingFailure(of: phone, to: firstRecord, at: impostor.endpoint) as? PairingError == .identityMismatch)
        await settle()
        // It would have trusted this iPhone if it had been asked: the pin is what stopped the conversation.
        #expect(impostor.log.events.isEmpty)
        #expect(impostorChannels.channels.isEmpty)
        #expect(impostor.host.trackedConnectionCount(of: phoneIdentity.fingerprint) == 0)
    }

    @Test("An unknown Mac with a known name is refused before the iPhone presents its certificate")
    func strangerSeesNoCertificate() async throws {
        let known = try DeviceIdentity.ephemeral(commonName: "Mac D QA")
        let stranger = try await StubHost.start(identity: .ephemeral(commonName: "Mac D QA")) { connection, _ in
            await StubHost.reply(connection, .trusted)
        }
        defer { stranger.stop() }
        let phone = try makeClient()
        let candidates = [pairedRecord(of: known), PairedDevice(fingerprint: makeFingerprint(0x33), name: "Mac D QA", pairedAt: Date())]

        #expect(await failure { _ = try await phone.identify(at: stranger.endpoint, among: candidates) } as? PairingError == .identityMismatch)
        await settle(.milliseconds(100))
        // The stub learns the iPhone's fingerprint only from a certificate the iPhone would have presented.
        #expect(stranger.record.peers.isEmpty)
        #expect(stranger.record.received.isEmpty)
    }

    // MARK: A Mac that changes address

    @Test("The same Mac at another address, with a new certificate and no new code: identity and channel work again")
    func sameMacAtAnotherAddress() async throws {
        let macConfiguration = uniqueKeychainConfiguration()
        defer { cleanUp(macConfiguration) }
        let macIdentityStore = KeychainIdentityStore(configuration: macConfiguration)
        let phone = try makeClient()
        let macStore = InMemoryPairedDeviceStore()

        // First launch: the Mac pairs the iPhone at one address, and stops listening.
        let first = try await LoopbackHost.start(identity: macIdentityStore.loadOrCreate(commonName: "Mac D QA"), store: macStore)
        let record = try await pair(phone, with: first)
        let firstCertificate = SecCertificateCopyData(first.identity.certificate) as Data
        first.stop()

        // Second launch: the same private key makes the same identity, with a new certificate, on another port.
        let relaunched = try #require(try macIdentityStore.load(commonName: "Mac D QA"))
        let second = try await LoopbackHost.start(identity: relaunched, store: macStore)
        defer { second.stop() }
        let channels = ChannelLog(second.host.channels)
        defer { channels.closeAll() }
        #expect(second.identity.fingerprint == first.identity.fingerprint)
        #expect(SecCertificateCopyData(second.identity.certificate) as Data != firstCertificate)
        #expect(second.endpoint != first.endpoint)

        // The iPhone recognizes it by the stored identity: no code, no approval.
        #expect(try await phone.identify(at: second.endpoint, among: [record]).trustedDevice == record)
        let phoneChannel = try await phone.openChannel(.control, to: record, at: second.endpoint)
        defer { phoneChannel.close() }
        let macChannel = try #require(await channels.wait())
        // Both identities were verified before the channel opened, and each end knows who the other is.
        #expect(phoneChannel.peerFingerprint == record.fingerprint)
        #expect(macChannel.peerFingerprint == phone.identity.fingerprint)
        #expect(macChannel.peer.fingerprint == phone.identity.fingerprint)
        try await expectChannelWorks(mac: macChannel, phone: phoneChannel)

        // Nothing of pairing happened on the Mac this time, and its records did not change.
        #expect(second.log.events.contains { $0.isInvitationChange } == false)
        #expect(second.log.events.compactMap(\.receivedRequest).isEmpty)
        #expect(macStore.devices().map(\.fingerprint) == [phone.identity.fingerprint])
    }

    @Test("The same Mac over IPv6 loopback is reached again just as well", .enabled(if: hasIPv6Loopback()))
    func sameMacOverIPv6() async throws {
        let macKey = P256.Signing.PrivateKey()
        let macStore = InMemoryPairedDeviceStore()
        let phone = try makeClient()
        let first = try await LoopbackHost.start(identity: DeviceIdentity(privateKey: macKey, commonName: "Mac D QA"), store: macStore)
        let record = try await pair(phone, with: first)
        first.stop()

        let second = try await LoopbackHost.start(identity: DeviceIdentity(privateKey: macKey, commonName: "Mac D QA"), store: macStore)
        defer { second.stop() }
        let channels = ChannelLog(second.host.channels)
        defer { channels.closeAll() }

        // Another address family and another port for the same Mac.
        #expect(try await phone.identify(at: second.ipv6Endpoint, among: [record]).trustedDevice == record)
        let phoneChannel = try await phone.openChannel(.video, to: record, at: second.ipv6Endpoint)
        defer { phoneChannel.close() }
        let macChannel = try #require(await channels.wait())
        #expect(second.identity.fingerprint == IdentityFingerprint(publicKey: macKey.publicKey))
        #expect(phoneChannel.peerFingerprint == second.identity.fingerprint)
        #expect(macChannel.peer.fingerprint == phone.identity.fingerprint)
        try await expectChannelWorks(mac: macChannel, phone: phoneChannel)
        #expect(second.log.events.compactMap(\.receivedRequest).isEmpty)
    }

    @Test("Another Mac where the iPhone expected one is refused, and the real Mac is accepted wherever it went")
    func movedMacIsCheckedAgain() async throws {
        let macKey = P256.Signing.PrivateKey()
        let macStore = InMemoryPairedDeviceStore()
        let phone = try makeClient()
        let original = try await LoopbackHost.start(identity: DeviceIdentity(privateKey: macKey, commonName: "Mac D QA"), store: macStore)
        let record = try await pair(phone, with: original)
        original.stop()

        // Another Mac answers where the iPhone looks, and the real one is somewhere else.
        let replacement = try await LoopbackHost.start(displayName: "Mac D QA", store: macStore)
        let moved = try await LoopbackHost.start(identity: DeviceIdentity(privateKey: macKey, commonName: "Mac D QA"), store: macStore)
        defer {
            replacement.stop()
            moved.stop()
        }
        #expect(await failure { _ = try await phone.identify(at: replacement.endpoint, among: [record]) } as? PairingError == .identityMismatch)
        #expect(try await phone.identify(at: moved.endpoint, among: [record]).trustedDevice == record)
        #expect(replacement.log.events.isEmpty)
    }

    // MARK: Identifying

    @Test("A Mac that revoked the iPhone is still the Mac the iPhone paired with, and says so")
    func revokedIsStillIdentified() async throws {
        let mac = try await LoopbackHost.start()
        defer { mac.stop() }
        let phone = try makeClient()
        let record = try await pair(phone, with: mac)
        let other = pairedRecord(of: try DeviceIdentity.ephemeral(), name: "Otra Mac")

        #expect(try await phone.identify(at: mac.endpoint, among: [other, record]) == .trusted(record))
        try await mac.host.revoke(phone.identity.fingerprint)
        #expect(try await phone.identify(at: mac.endpoint, among: [other, record]) == .revoked(record))
        // A revoked iPhone is still told apart from a Mac that is simply someone else.
        #expect(await failure { _ = try await phone.identify(at: mac.endpoint, among: [other]) } as? PairingError == .identityMismatch)
    }

    @Test("Identifying without candidates never connects")
    func noCandidates() async throws {
        let server = try await SilentServer.start()
        defer { server.stop() }
        let phone = try makeClient()
        #expect(await failure { _ = try await phone.identify(at: server.endpoint, among: []) } as? PairingError == .identityMismatch)
        await settle(.milliseconds(100))
        #expect(server.counters.accepted == 0)
    }

    @Test("Candidates that are the same Mac twice are one candidate, and the first record wins")
    func duplicateCandidates() async throws {
        let mac = try await LoopbackHost.start()
        defer { mac.stop() }
        let phone = try makeClient()
        let record = try await pair(phone, with: mac)
        let renamed = PairedDevice(fingerprint: record.fingerprint, name: "Otro nombre", pairedAt: record.pairedAt)
        #expect(try await phone.identify(at: mac.endpoint, among: [record, renamed]) == .trusted(record))
        #expect(try await phone.identify(at: mac.endpoint, among: [renamed, record]) == .trusted(renamed))
    }
}
