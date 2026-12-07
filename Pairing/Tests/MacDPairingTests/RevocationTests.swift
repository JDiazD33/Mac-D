import Foundation
import Network
import Synchronization
import Testing
@testable import MacDPairing

/// Revoking a paired iPhone on the Mac, over real TLS 1.3 on the loopback interface.
@Suite("Revocation", .serialized)
struct RevocationTests {
    // MARK: With an active connection

    @Test("Revoking closes the open channel at both ends and removes the record; only a new approval pairs the iPhone again")
    func revocationEndToEnd() async throws {
        let macStore = InMemoryPairedDeviceStore()
        let mac = try await LoopbackHost.start(store: macStore)
        defer { mac.stop() }
        let channels = ChannelLog(mac.host.channels)
        defer { channels.closeAll() }
        let phone = try makeClient()
        let fingerprint = phone.identity.fingerprint
        let record = try await pair(phone, with: mac)

        let phoneChannel = try await phone.openChannel(.control, to: record, at: mac.endpoint)
        defer { phoneChannel.close() }
        let macChannel = try #require(await channels.wait())
        try await expectChannelWorks(mac: macChannel, phone: phoneChannel)

        try await mac.host.revoke(fingerprint)

        // The iPhone's read ends right away, and so does the Mac's channel.
        await expectChannelEnds(phoneChannel)
        await expectChannelEnds(macChannel)
        #expect(mac.host.openChannelCount(of: fingerprint) == 0)
        #expect(mac.host.trackedConnectionCount(of: fingerprint) == 0)
        // The record is gone and the Mac said so.
        #expect(macStore.device(with: fingerprint) == nil)
        #expect(macStore.devices().isEmpty)
        #expect(await mac.log.waitFor(.deviceRevoked(fingerprint)))

        // Every way in is closed, and each one says why.
        #expect(await openingFailure(of: phone, to: record, at: mac.endpoint) as? PairingError == .notTrusted)
        #expect(try await phone.identify(at: mac.endpoint, among: [record]).revokedDevice == record)
        #expect(await failure { try await phone.verify(record, at: mac.endpoint) } as? PairingError == .notTrusted)
        #expect(channels.channels.count == 1)

        // A new code and a new approval pair it again, and a channel opens with a new ID.
        let again = try await pair(phone, with: mac)
        #expect(again.fingerprint == record.fingerprint)
        #expect(macStore.device(with: fingerprint) != nil)
        let newChannel = try await phone.openChannel(.control, to: again, at: mac.endpoint)
        defer { newChannel.close() }
        let newMacChannel = try #require(await channels.wait(for: 2))
        try await expectChannelWorks(mac: newMacChannel, phone: newChannel)
        #expect(newChannel.id != phoneChannel.id)
        #expect(newMacChannel.id != macChannel.id)
        #expect(try await phone.identify(at: mac.endpoint, among: [again]).trustedDevice == again)
    }

    @Test("Revoking one iPhone leaves another one's channel and record alone")
    func revocationIsPerDevice() async throws {
        let macStore = InMemoryPairedDeviceStore()
        let mac = try await LoopbackHost.start(store: macStore)
        defer { mac.stop() }
        let channels = ChannelLog(mac.host.channels)
        defer { channels.closeAll() }
        let leaving = try makeClient(name: "iPhone de Ana")
        let staying = try makeClient(name: "iPhone de Luis")
        let leavingRecord = try await pair(leaving, with: mac)
        let stayingRecord = try await pair(staying, with: mac)

        let leavingChannel = try await leaving.openChannel(.control, to: leavingRecord, at: mac.endpoint)
        defer { leavingChannel.close() }
        let leavingMacChannel = try #require(await channels.wait(for: 1))
        let stayingChannel = try await staying.openChannel(.control, to: stayingRecord, at: mac.endpoint)
        defer { stayingChannel.close() }
        let stayingMacChannel = try #require(await channels.wait(for: 2))

        try await mac.host.revoke(leaving.identity.fingerprint)
        await expectChannelEnds(leavingChannel)
        await expectChannelEnds(leavingMacChannel)

        try await expectChannelWorks(mac: stayingMacChannel, phone: stayingChannel)
        #expect(mac.host.openChannelCount(of: staying.identity.fingerprint) == 1)
        #expect(macStore.devices().map(\.fingerprint) == [staying.identity.fingerprint])
        #expect(try await staying.identify(at: mac.endpoint, among: [stayingRecord]).trustedDevice == stayingRecord)
        #expect(mac.log.events.compactMap(\.revokedFingerprint) == [leaving.identity.fingerprint])
    }

    @Test("Revoking closes every channel of the device, however many it holds")
    func revocationClosesAllChannels() async throws {
        let mac = try await LoopbackHost.start()
        defer { mac.stop() }
        let channels = ChannelLog(mac.host.channels)
        defer { channels.closeAll() }
        let phone = try makeClient()
        let record = try await pair(phone, with: mac)

        var phoneChannels: [AuthorizedChannel] = []
        for kind in [ChannelKind.control, .video, .controlV2] {
            phoneChannels.append(try await phone.openChannel(kind, to: record, at: mac.endpoint))
        }
        defer { phoneChannels.forEach { $0.close() } }
        #expect(await channels.wait(for: 3) != nil)
        #expect(mac.host.openChannelCount(of: phone.identity.fingerprint) == 3)

        try await mac.host.revoke(phone.identity.fingerprint)
        for channel in phoneChannels + channels.channels {
            await expectChannelEnds(channel)
        }
        #expect(mac.host.trackedConnectionCount(of: phone.identity.fingerprint) == 0)
    }

    @Test("Revoking with queued video drops the backlog and ends the independent control channel")
    func revocationWithABacklog() async throws {
        let mac = try await LoopbackHost.start()
        defer { mac.stop() }
        let channels = ChannelLog(mac.host.channels)
        defer { channels.closeAll() }
        let phone = try makeClient()
        let record = try await pair(phone, with: mac)
        let control = try await phone.openChannel(.control, to: record, at: mac.endpoint)
        defer { control.close() }
        _ = try #require(await channels.wait())
        let phoneChannel = try await phone.openChannel(.video, to: record, at: mac.endpoint)
        defer { phoneChannel.close() }
        let macChannel = try #require(await channels.wait(for: 2))
        let connection = macChannel.connection

        // The consumer watches its connection, as video will.
        async let cancelled: Void = withTimeout(5) {
            try await bridge(cancel: {}) { (finish: @escaping @Sendable (Result<Void, any Error>) -> Void) in
                connection.stateUpdateHandler = { state in
                    if case .cancelled = state { finish(.success(())) }
                }
            }
        }

        // The Mac queues far more than the connection holds, as a video stream does when the iPhone stalls.
        // The iPhone reads nothing, so most of it cannot leave.
        let completions = Mutex<(sent: Int, failed: Int)>((0, 0))
        let chunk = Data(repeating: 0x5A, count: 256 * 1024)
        let queued = 128
        for _ in 0..<queued {
            connection.send(content: chunk, completion: .contentProcessed { error in
                completions.withLock { error == nil ? ($0.sent += 1) : ($0.failed += 1) }
            })
        }
        #expect(await eventually { completions.withLock { $0.sent } >= 1 ? true : nil } == true)

        try await mac.host.revoke(phone.identity.fingerprint)

        // The Mac's end is cleaned up at once, and what was still queued is dropped instead of delivered.
        try await cancelled
        #expect(await eventually { completions.withLock { $0.sent + $0.failed } == queued ? true : nil } == true)
        #expect(completions.withLock { $0.failed } > 0)
        #expect(mac.host.trackedConnectionCount(of: phone.identity.fingerprint) == 0)
        // The independent control stream delivers the disconnect while video still has buffered bytes.
        await expectChannelEnds(control)
        let receivedVideoBytes = await drainByteCount(phoneChannel, within: 1)
        #expect(receivedVideoBytes < queued * chunk.count / 2)
    }

    @Test("Revoking is repeatable and harmless for a device that is not paired")
    func revokingAnUnknownDevice() async throws {
        let macStore = InMemoryPairedDeviceStore()
        let mac = try await LoopbackHost.start(store: macStore)
        defer { mac.stop() }
        let channels = ChannelLog(mac.host.channels)
        defer { channels.closeAll() }
        let phone = try makeClient()
        let record = try await pair(phone, with: mac)
        let phoneChannel = try await phone.openChannel(.control, to: record, at: mac.endpoint)
        defer { phoneChannel.close() }
        let macChannel = try #require(await channels.wait())

        let stranger = makeFingerprint(0x77)
        try await mac.host.revoke(stranger)
        try await mac.host.revoke(stranger)
        #expect(await mac.log.waitFor(.deviceRevoked(stranger)))

        // Nobody else was touched.
        try await expectChannelWorks(mac: macChannel, phone: phoneChannel)
        #expect(macStore.devices().count == 1)

        // Revoking twice ends the same way as once.
        try await mac.host.revoke(phone.identity.fingerprint)
        try await mac.host.revoke(phone.identity.fingerprint)
        await expectChannelEnds(phoneChannel)
        #expect(macStore.devices().isEmpty)
    }

    @Test("When the record cannot be removed, the connections close anyway and the error comes back")
    func removalFailure() async throws {
        let phone = try makeClient()
        let fingerprint = phone.identity.fingerprint
        let stored = PairedDevice(fingerprint: fingerprint, name: "iPhone de Ana", pairedAt: Date())
        let mac = try await LoopbackHost.start(store: RemoveFailingStore([stored]))
        defer { mac.stop() }
        let channels = ChannelLog(mac.host.channels)
        defer { channels.closeAll() }
        let record = pairedRecord(of: mac.identity)

        let phoneChannel = try await phone.openChannel(.control, to: record, at: mac.endpoint)
        defer { phoneChannel.close() }
        let macChannel = try #require(await channels.wait())
        // Another connection of the device, in the middle of a verification.
        let raw = try await openRawConnection(to: mac.endpoint, expecting: mac.identity.fingerprint, as: phone.identity)
        defer { raw.cancel() }
        #expect(await eventually { mac.host.trackedConnectionCount(of: fingerprint) == 2 ? true : nil } == true)

        await #expect(throws: StoreFailure.self) { try await mac.host.revoke(fingerprint) }

        await expectChannelEnds(phoneChannel)
        await expectChannelEnds(macChannel)
        await expectClosedByPeer(raw)
        #expect(mac.host.trackedConnectionCount(of: fingerprint) == 0)
        // The device is still paired, so nothing is announced as revoked, and it can connect again.
        await settle(.milliseconds(100))
        #expect(mac.log.events.compactMap(\.revokedFingerprint).isEmpty)
        #expect(try await phone.identify(at: mac.endpoint, among: [record]).trustedDevice == record)
    }

    // MARK: Connections in flight

    @Test("A verification in flight when its device is revoked is closed")
    func verificationInFlight() async throws {
        let macStore = InMemoryPairedDeviceStore()
        let mac = try await LoopbackHost.start(store: macStore)
        defer { mac.stop() }
        let phone = try makeClient()
        _ = try await pair(phone, with: mac)
        let fingerprint = phone.identity.fingerprint

        // The iPhone is connected and about to ask, and the Mac is waiting for its message.
        let raw = try await openRawConnection(to: mac.endpoint, expecting: mac.identity.fingerprint, as: phone.identity)
        defer { raw.cancel() }
        #expect(await eventually { mac.host.trackedConnectionCount(of: fingerprint) == 1 ? true : nil } == true)

        try await mac.host.revoke(fingerprint)
        await expectClosedByPeer(raw)
        #expect(mac.host.trackedConnectionCount(of: fingerprint) == 0)
        #expect(mac.log.events.compactMap(\.verifiedDevice).isEmpty)
    }

    @Test("A pairing in flight from a device that is revoked meanwhile is closed, and approving it later stores nothing")
    func pairingInFlight() async throws {
        let macStore = InMemoryPairedDeviceStore()
        let mac = try await LoopbackHost.start(store: macStore)
        defer { mac.stop() }
        let phone = try makeClient()
        _ = try await pair(phone, with: mac)
        let fingerprint = phone.identity.fingerprint

        // The same iPhone pairs once more, and the person revokes it while the request is waiting.
        let invitation = await mac.host.openInvitation()
        let shown = Shown()
        let pairing = startPairing(phone, code: invitation.code, at: mac.endpoint, shown: shown)
        let request = try #require(await mac.log.wait { $0.compactMap(\.receivedRequest).dropFirst().first })
        #expect(await eventually { shown.code } != nil)
        #expect(await eventually { mac.host.trackedConnectionCount(of: fingerprint) == 1 ? true : nil } == true)

        try await mac.host.revoke(fingerprint)

        // The request ends as cancelled at once, not when the Mac notices the connection is gone: approving it
        // right away, before anything else could happen, must not pair the device again.
        await mac.host.approve(request.id)
        #expect(macStore.devices().isEmpty)
        #expect(await mac.log.waitForOutcome(of: request) == .cancelled)
        guard case .connectionFailed? = await failure(of: pairing) as? PairingError else {
            Issue.record("Expected the pairing to end with a closed connection")
            return
        }
        await settle(.milliseconds(100))
        #expect(macStore.devices().isEmpty)
        #expect(mac.host.trackedConnectionCount(of: fingerprint) == 0)
        #expect(await eventually { mac.host.connectionCount == 0 ? true : nil } == true)
    }

    @Test("A pairing that waits for approval from someone else is not touched by revoking another device")
    func otherPairingsSurvive() async throws {
        let macStore = InMemoryPairedDeviceStore()
        let mac = try await LoopbackHost.start(store: macStore)
        defer { mac.stop() }
        let paired = try makeClient(name: "iPhone de Ana")
        _ = try await pair(paired, with: mac)
        let newcomer = try makeClient(name: "iPhone de Luis")

        let invitation = await mac.host.openInvitation()
        let pairing = startPairing(newcomer, code: invitation.code, at: mac.endpoint)
        let request = try #require(await mac.log.wait { $0.compactMap(\.receivedRequest).dropFirst().first })

        try await mac.host.revoke(paired.identity.fingerprint)
        await mac.host.approve(request.id)
        #expect(try await pairing.value.fingerprint == mac.identity.fingerprint)
        #expect(macStore.devices().map(\.name) == ["iPhone de Luis"])
    }

    // MARK: An opening that coincides with a revocation

    @Test("A revocation that lands before the Mac checks the iPhone leaves it not trusted")
    func revocationBeforeTheCheck() async throws {
        let mac = try await LoopbackHost.start()
        defer { mac.stop() }
        let channels = ChannelLog(mac.host.channels)
        defer { channels.closeAll() }
        let phone = try makeClient()
        let fingerprint = phone.identity.fingerprint
        let record = try await pair(phone, with: mac)

        // The iPhone is through TLS and the Mac knows who it is, but has not looked at its request.
        let hold = await mac.host.hold(at: .handshaken)
        let opening = Task { try await phone.openChannel(.control, to: record, at: mac.endpoint) }
        #expect(await hold.waitForArrival())
        try await mac.host.revoke(fingerprint)
        hold.release()

        #expect(await failure { _ = try await opening.value } as? PairingError == .notTrusted)
        await settle(.milliseconds(100))
        #expect(channels.channels.isEmpty)
        #expect(mac.host.trackedConnectionCount(of: fingerprint) == 0)
    }

    @Test("A verification that coincides with a revocation hears that the iPhone was revoked")
    func verificationBeforeTheCheck() async throws {
        let mac = try await LoopbackHost.start()
        defer { mac.stop() }
        let phone = try makeClient()
        let record = try await pair(phone, with: mac)

        let hold = await mac.host.hold(at: .handshaken)
        let identification = Task { try await phone.identify(at: mac.endpoint, among: [record]) }
        #expect(await hold.waitForArrival())
        try await mac.host.revoke(phone.identity.fingerprint)
        hold.release()

        #expect(try await identification.value.revokedDevice == record)
        #expect(mac.log.events.compactMap(\.verifiedDevice).isEmpty)
    }

    @Test("A revocation after the Mac registered the channel but before it replied: the channel is never handed over")
    func revocationBeforeTheReply() async throws {
        let mac = try await LoopbackHost.start()
        defer { mac.stop() }
        let channels = ChannelLog(mac.host.channels)
        defer { channels.closeAll() }
        let phone = try makeClient()
        let fingerprint = phone.identity.fingerprint
        let record = try await pair(phone, with: mac)

        let hold = await mac.host.hold(at: .authorized)
        let opening = Task { try await phone.openChannel(.control, to: record, at: mac.endpoint) }
        #expect(await hold.waitForArrival())
        #expect(mac.host.openChannelCount(of: fingerprint) == 1)
        try await mac.host.revoke(fingerprint)
        #expect(mac.host.openChannelCount(of: fingerprint) == 0)
        hold.release()

        // The Mac never said yes, so the iPhone's attempt ends with a closed connection.
        let error = await failure { _ = try await opening.value }
        guard case .connectionFailed? = error as? PairingError else {
            Issue.record("Expected the opening to end with a closed connection, got \(String(describing: error))")
            return
        }
        await settle(.milliseconds(100))
        #expect(channels.channels.isEmpty)
        #expect(mac.host.trackedConnectionCount(of: fingerprint) == 0)
    }

    @Test("A revocation while the reply is being sent: the channel is never handed over and the iPhone cannot use it")
    func revocationAfterTheReply() async throws {
        let mac = try await LoopbackHost.start()
        defer { mac.stop() }
        let channels = ChannelLog(mac.host.channels)
        defer { channels.closeAll() }
        let phone = try makeClient()
        let fingerprint = phone.identity.fingerprint
        let record = try await pair(phone, with: mac)

        // The reply is on its way, and the Mac has not handed the channel to its consumer.
        let hold = await mac.host.hold(at: .replied)
        let opening = Task { try await phone.openChannel(.control, to: record, at: mac.endpoint) }
        #expect(await hold.waitForArrival())
        try await mac.host.revoke(fingerprint)
        hold.release()

        // The iPhone either learns that the opening failed, or holds a channel that is already closed.
        switch await opening.result {
        case .failure:
            break
        case .success(let channel):
            await expectChannelEnds(channel)
            channel.close()
        }
        await settle(.milliseconds(100))
        #expect(channels.channels.isEmpty)
        #expect(mac.host.openChannelCount(of: fingerprint) == 0)
        #expect(mac.host.trackedConnectionCount(of: fingerprint) == 0)
        #expect(await openingFailure(of: phone, to: record, at: mac.endpoint) as? PairingError == .notTrusted)
    }

    @Test("A revocation right after the channel was handed over closes the consumer's channel")
    func revocationAfterTheHandOver() async throws {
        let mac = try await LoopbackHost.start()
        defer { mac.stop() }
        let channels = ChannelLog(mac.host.channels)
        defer { channels.closeAll() }
        let phone = try makeClient()
        let record = try await pair(phone, with: mac)

        let phoneChannel = try await phone.openChannel(.control, to: record, at: mac.endpoint)
        defer { phoneChannel.close() }
        let macChannel = try #require(await channels.wait())
        // The consumer has it, and has not done anything with it yet.
        try await mac.host.revoke(phone.identity.fingerprint)

        await expectChannelEnds(macChannel)
        await expectChannelEnds(phoneChannel)
        // Closing a channel that revocation closed is fine.
        macChannel.close()
        #expect(mac.host.openChannelCount(of: phone.identity.fingerprint) == 0)
    }

    @Test("Opening channels while the device is revoked never leaves a usable one behind")
    func openingRacesRevocation() async throws {
        let mac = try await LoopbackHost.start()
        defer { mac.stop() }
        let channels = ChannelLog(mac.host.channels)
        defer { channels.closeAll() }
        let phone = try makeClient()
        let fingerprint = phone.identity.fingerprint
        let record = try await pair(phone, with: mac)

        // Not deterministic by design: the revocation lands wherever it lands among eight openings.
        // Whatever the order, once it is done, nothing of the device is open.
        let openings = (0..<8).map { _ in
            Task { try await phone.openChannel(.control, to: record, at: mac.endpoint) }
        }
        try await mac.host.revoke(fingerprint)
        var opened: [AuthorizedChannel] = []
        for opening in openings {
            if case .success(let channel) = await opening.result { opened.append(channel) }
        }
        defer { opened.forEach { $0.close() } }

        for channel in opened { await expectChannelEnds(channel) }
        for channel in channels.channels { await expectChannelEnds(channel) }
        // Openings that were still on their way hit a Mac that no longer knew the iPhone.
        #expect(await eventually { mac.host.trackedConnectionCount(of: fingerprint) == 0 ? true : nil } == true)
        #expect(mac.host.openChannelCount(of: fingerprint) == 0)
        #expect(await openingFailure(of: phone, to: record, at: mac.endpoint) as? PairingError == .notTrusted)
    }
}
