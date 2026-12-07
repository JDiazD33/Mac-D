import Foundation
import Network
import Synchronization
import Testing
@testable import MacDPairing

/// Authorized channels over real TLS 1.3 on the loopback interface, with a real host and a real client.
@Suite("Authorized channels", .serialized)
struct ChannelTests {
    // MARK: Opening

    @Test("A paired iPhone opens a channel: both ends get a working connection and the other's identity")
    func opensAChannel() async throws {
        let macStore = InMemoryPairedDeviceStore()
        let mac = try await LoopbackHost.start(store: macStore)
        defer { mac.stop() }
        let channels = ChannelLog(mac.host.channels)
        defer { channels.closeAll() }
        let phone = try makeClient()
        let macRecord = try await pair(phone, with: mac)
        let phoneRecord = try #require(macStore.device(with: phone.identity.fingerprint))

        let phoneChannel = try await phone.openChannel(.control, to: macRecord, at: mac.endpoint)
        defer { phoneChannel.close() }
        let macChannel = try #require(await channels.wait())

        #expect(phoneChannel.kind == .control)
        #expect(macChannel.kind == .control)
        // Each end holds the record of the other, and its own ID.
        #expect(phoneChannel.peer == macRecord)
        #expect(macChannel.peer == phoneRecord)
        #expect(phoneChannel.id != macChannel.id)
        // Both identities were verified by TLS on the connection that carries the channel.
        #expect(phoneChannel.peerFingerprint == mac.identity.fingerprint)
        #expect(macChannel.peerFingerprint == phone.identity.fingerprint)
        try await expectChannelWorks(mac: macChannel, phone: phoneChannel)

        // The Mac registered it, nobody was asked, and nothing but the pairing reached the person.
        #expect(mac.host.openChannelCount(of: phone.identity.fingerprint) == 1)
        #expect(mac.log.events.compactMap(\.receivedRequest).count == 1)
        #expect(mac.log.events.compactMap(\.verifiedDevice).isEmpty)
    }

    @Test("The channel's queue is the one the connection calls back on")
    func channelQueue() async throws {
        let mac = try await LoopbackHost.start()
        defer { mac.stop() }
        let channels = ChannelLog(mac.host.channels)
        defer { channels.closeAll() }
        let phone = try makeClient()
        let record = try await pair(phone, with: mac)
        let phoneChannel = try await phone.openChannel(.control, to: record, at: mac.endpoint)
        defer { phoneChannel.close() }
        let macChannel = try #require(await channels.wait())

        let key = DispatchSpecificKey<String>()
        macChannel.queue.setSpecific(key: key, value: "channel")
        let connection = macChannel.connection
        async let onQueue: Bool = withTimeout(5) {
            try await bridge(cancel: {}) { (finish: @escaping @Sendable (Result<Bool, any Error>) -> Void) in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 16) { _, _, _, _ in
                    finish(.success(DispatchQueue.getSpecific(key: key) == "channel"))
                }
            }
        }
        try await phoneChannel.sendBytes(Data("x".utf8))
        #expect(try await onQueue)
    }

    @Test("Every channel has its own ID on each side and carries the kind that was asked for")
    func freshIdentifiers() async throws {
        let mac = try await LoopbackHost.start()
        defer { mac.stop() }
        let channels = ChannelLog(mac.host.channels)
        defer { channels.closeAll() }
        let phone = try makeClient()
        let record = try await pair(phone, with: mac)

        // Kinds the Mac has never heard of are delivered as they are: the consumer decides what to serve.
        let telemetry = try #require(ChannelKind(rawValue: "telemetry"))
        let kinds: [ChannelKind] = [.control, .video, telemetry, .control]
        var phoneChannels: [AuthorizedChannel] = []
        for kind in kinds {
            phoneChannels.append(try await phone.openChannel(kind, to: record, at: mac.endpoint))
        }
        defer { phoneChannels.forEach { $0.close() } }
        #expect(await channels.wait(for: kinds.count) != nil)
        let macChannels = channels.channels

        #expect(phoneChannels.map(\.kind) == kinds)
        #expect(macChannels.map(\.kind) == kinds)
        #expect(Set(phoneChannels.map(\.id) + macChannels.map(\.id)).count == 2 * kinds.count)
    }

    @Test("Channels are not served connections: they do not use up the connection limit")
    func channelsDoNotCountTowardsTheConnectionLimit() async throws {
        let mac = try await LoopbackHost.start(policy: PairingPolicy.test.with(maximumConnections: 1))
        defer { mac.stop() }
        let channels = ChannelLog(mac.host.channels)
        defer { channels.closeAll() }
        let phone = try makeClient()
        let record = try await pair(phone, with: mac)

        let first = try await phone.openChannel(.control, to: record, at: mac.endpoint)
        defer { first.close() }
        #expect(await channels.wait(for: 1) != nil)
        #expect(await eventually { mac.host.connectionCount == 0 ? true : nil } == true)

        // With one slot and a channel open, the Mac still answers and still opens another channel.
        #expect(try await phone.identify(at: mac.endpoint, among: [record]).trustedDevice == record)
        let second = try await phone.openChannel(.video, to: record, at: mac.endpoint)
        defer { second.close() }
        #expect(await channels.wait(for: 2) != nil)
        #expect(mac.host.openChannelCount(of: phone.identity.fingerprint) == 2)
        #expect(mac.host.connectionCount == 0)
    }

    @Test("One iPhone cannot hold more channels than the policy allows, and closing one makes room")
    func channelLimitPerDevice() async throws {
        let mac = try await LoopbackHost.start(policy: PairingPolicy.test.with(maximumChannelsPerDevice: 2))
        defer { mac.stop() }
        let channels = ChannelLog(mac.host.channels)
        defer { channels.closeAll() }
        let phone = try makeClient()
        let record = try await pair(phone, with: mac)
        let fingerprint = phone.identity.fingerprint

        let first = try await phone.openChannel(.control, to: record, at: mac.endpoint)
        let second = try await phone.openChannel(.video, to: record, at: mac.endpoint)
        defer {
            first.close()
            second.close()
        }
        #expect(await channels.wait(for: 2) != nil)

        // The Mac answers that it could not, instead of leaving the iPhone to guess.
        #expect(await openingFailure(of: phone, to: record, at: mac.endpoint) as? PairingError == .hostFailure)
        await settle(.milliseconds(100))
        #expect(channels.channels.count == 2)
        #expect(mac.host.openChannelCount(of: fingerprint) == 2)
        #expect(mac.host.trackedConnectionCount(of: fingerprint) == 2)

        // Another iPhone has its own allowance.
        let other = try makeClient(name: "iPhone de Luis")
        let otherRecord = try await pair(other, with: mac)
        let otherChannel = try await other.openChannel(.control, to: otherRecord, at: mac.endpoint)
        defer { otherChannel.close() }
        #expect(await channels.wait(for: 3) != nil)

        // Closing a channel frees its place.
        try #require(channels.channels.first).close()
        #expect(mac.host.openChannelCount(of: fingerprint) == 1)
        let third = try await phone.openChannel(.control, to: record, at: mac.endpoint)
        defer { third.close() }
        #expect(await channels.wait(for: 4) != nil)
        #expect(mac.host.openChannelCount(of: fingerprint) == 2)
    }

    // MARK: Trust

    @Test("An iPhone that was never paired gets no channel, and nothing reaches the consumer")
    func unpairedPhone() async throws {
        let mac = try await LoopbackHost.start()
        defer { mac.stop() }
        let channels = ChannelLog(mac.host.channels)
        defer { channels.closeAll() }
        let phone = try makeClient()
        let record = pairedRecord(of: mac.identity)

        #expect(await openingFailure(of: phone, to: record, at: mac.endpoint) as? PairingError == .notTrusted)
        // The reply is the whole answer: the Mac closes the connection after it.
        let raw = try await openRawConnection(to: mac.endpoint, expecting: mac.identity.fingerprint, as: .ephemeral())
        defer { raw.cancel() }
        let request = PairingWire.ClientMessage(purpose: .channel, deviceName: "iPhone", channel: .control)
        #expect(try await exchange(raw, request) == PairingWire.HostReply(status: .notTrusted, hostName: "Mac D QA"))
        await expectClosedByPeer(raw)

        await settle(.milliseconds(100))
        #expect(channels.channels.isEmpty)
        #expect(mac.host.openChannelCount(of: phone.identity.fingerprint) == 0)
        #expect(mac.log.events.isEmpty)
    }

    @Test("A Mac that cannot read its store answers with a failure, not with a channel")
    func unreadableStore() async throws {
        let mac = try await LoopbackHost.start(store: ReadFailingStore())
        defer { mac.stop() }
        let channels = ChannelLog(mac.host.channels)
        defer { channels.closeAll() }
        let phone = try makeClient()
        let record = pairedRecord(of: mac.identity)

        #expect(await openingFailure(of: phone, to: record, at: mac.endpoint) as? PairingError == .hostFailure)
        await settle(.milliseconds(100))
        #expect(channels.channels.isEmpty)
        #expect(mac.host.trackedConnectionCount(of: phone.identity.fingerprint) == 0)
    }

    @Test("A paired iPhone that asks under another identity is not trusted for a channel")
    func channelBindsToIdentity() async throws {
        let mac = try await LoopbackHost.start()
        defer { mac.stop() }
        let channels = ChannelLog(mac.host.channels)
        defer { channels.closeAll() }
        let phone = try makeClient()
        let record = try await pair(phone, with: mac)

        let sameName = try makeClient(name: "iPhone de Ana")
        #expect(await openingFailure(of: sameName, to: record, at: mac.endpoint) as? PairingError == .notTrusted)
        await settle(.milliseconds(100))
        #expect(channels.channels.isEmpty)
    }

    // MARK: Ending

    @Test("Closing a channel unregisters it and ends the other side; closing again changes nothing")
    func closeUnregisters() async throws {
        let mac = try await LoopbackHost.start()
        defer { mac.stop() }
        let channels = ChannelLog(mac.host.channels)
        defer { channels.closeAll() }
        let phone = try makeClient()
        let record = try await pair(phone, with: mac)
        let fingerprint = phone.identity.fingerprint
        let phoneChannel = try await phone.openChannel(.control, to: record, at: mac.endpoint)
        defer { phoneChannel.close() }
        let macChannel = try #require(await channels.wait())
        #expect(mac.host.openChannelCount(of: fingerprint) == 1)

        macChannel.close()
        #expect(mac.host.openChannelCount(of: fingerprint) == 0)
        #expect(mac.host.trackedConnectionCount(of: fingerprint) == 0)
        await expectChannelEnds(phoneChannel)
        macChannel.close()
        #expect(mac.host.trackedConnectionCount(of: fingerprint) == 0)

        // A revocation now has nothing left to close, and still does its job.
        try await mac.host.revoke(fingerprint)
        #expect(await mac.log.waitFor(.deviceRevoked(fingerprint)))
        #expect(mac.host.trackedConnectionCount(of: fingerprint) == 0)
    }

    @Test("When the iPhone closes its channel, the Mac's end ends and frees its place once the consumer closes it")
    func phoneClosesTheChannel() async throws {
        let mac = try await LoopbackHost.start()
        defer { mac.stop() }
        let channels = ChannelLog(mac.host.channels)
        defer { channels.closeAll() }
        let phone = try makeClient()
        let record = try await pair(phone, with: mac)
        let phoneChannel = try await phone.openChannel(.control, to: record, at: mac.endpoint)
        let macChannel = try #require(await channels.wait())

        phoneChannel.close()
        await expectChannelEnds(macChannel)
        // The host cannot tell that the consumer is done: its place frees up when the consumer says so.
        #expect(mac.host.openChannelCount(of: phone.identity.fingerprint) == 1)
        macChannel.close()
        #expect(mac.host.openChannelCount(of: phone.identity.fingerprint) == 0)
    }

    @Test("Releasing the host closes every channel it handed out")
    func releasingTheHost() async throws {
        let macStore = InMemoryPairedDeviceStore()
        var mac: LoopbackHost? = try await LoopbackHost.start(store: macStore)
        let host = WeakReference(try #require(mac).host)
        let channels = ChannelLog(try #require(mac).host.channels)
        defer { channels.closeAll() }
        let phone = try makeClient()
        let record = try await pair(phone, with: try #require(mac))
        let phoneChannel = try await phone.openChannel(.control, to: record, at: try #require(mac).endpoint)
        defer { phoneChannel.close() }
        let macChannel = try #require(await channels.wait())
        try await expectChannelWorks(mac: macChannel, phone: phoneChannel)

        // The listener holds the host until it is cancelled: stop it, then let go of everything else.
        mac?.stop()
        mac = nil
        #expect(await eventually { host.object == nil ? true : nil } == true)
        await expectChannelEnds(phoneChannel)
        await expectChannelEnds(macChannel)
    }

    @Test("A channel that arrives when nobody consumes the stream any more is closed at once")
    func channelWithoutConsumer() async throws {
        let mac = try await LoopbackHost.start()
        defer { mac.stop() }
        let phone = try makeClient()
        let record = try await pair(phone, with: mac)

        // Start reading and stop at once: the stream is over for good, and nobody holds what comes next.
        let stream = mac.host.channels
        let consumer = Task {
            for await _ in stream {}
        }
        consumer.cancel()
        await consumer.value

        // The Mac still says yes, then finds nobody to give the channel to and closes it.
        let phoneChannel = try await phone.openChannel(.control, to: record, at: mac.endpoint)
        defer { phoneChannel.close() }
        await expectChannelEnds(phoneChannel)
        #expect(mac.host.openChannelCount(of: phone.identity.fingerprint) == 0)
        #expect(mac.host.trackedConnectionCount(of: phone.identity.fingerprint) == 0)
    }
}
