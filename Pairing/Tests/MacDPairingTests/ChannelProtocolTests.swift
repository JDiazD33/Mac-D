import Foundation
import Network
import Synchronization
import Testing
@testable import MacDPairing

/// What the Mac accepts from the wire for channels, and how the iPhone reads what the Mac answers.
@Suite("Channel protocol", .serialized)
struct ChannelProtocolTests {
    // MARK: The Mac reads requests

    @Test("Channel requests the format does not allow end the connection, change nothing, and leave the host working")
    func malformedChannelRequests() async throws {
        let phoneIdentity = try DeviceIdentity.ephemeral()
        let paired = PairedDevice(fingerprint: phoneIdentity.fingerprint, name: "iPhone", pairedAt: Date())
        let macStore = InMemoryPairedDeviceStore([paired])
        let mac = try await LoopbackHost.start(store: macStore)
        defer { mac.stop() }
        let channels = ChannelLog(mac.host.channels)
        defer { channels.closeAll() }
        let invitation = await mac.host.openInvitation()

        // The iPhone that sends these is paired, so a refusal can only come from the format.
        func send(_ json: String) async throws {
            let raw = try await openRawConnection(to: mac.endpoint, expecting: mac.identity.fingerprint, as: phoneIdentity)
            defer { raw.cancel() }
            try await raw.write(PairingWire.frame(Data(json.utf8)))
            await expectClosedByPeer(raw)
        }
        let identifier = Data(repeating: 1, count: 16).base64EncodedString()
        let proof = Data(repeating: 2, count: 32).base64EncodedString()
        let head = #""version":1,"deviceName":"x""#

        // A kind that is not lowercase letters, digits and hyphens, 1 to 32 characters, or not even text.
        let thirtyThree = String(repeating: "a", count: 33)
        let kinds = ["\"Control\"", "\"\"", "\"con trol\"", "\"control\\n\"", "\"vídeo\"", "\"con_trol\"", "\"\(thirtyThree)\"", "7", "true", "[]"]
        for kind in kinds {
            try await send(#"{\#(head),"purpose":"channel","channel":\#(kind)}"#)
        }
        // A channel request without its kind.
        try await send(#"{\#(head),"purpose":"channel"}"#)
        try await send(#"{\#(head),"purpose":"channel","channel":null}"#)
        // The kind on purposes that have none.
        try await send(#"{\#(head),"purpose":"verify","channel":"control"}"#)
        try await send(#"{\#(head),"purpose":"pair","channel":"control","invitationID":"\#(identifier)","proof":"\#(proof)"}"#)
        // Invitation fields on a channel request.
        try await send(#"{\#(head),"purpose":"channel","channel":"control","invitationID":"\#(identifier)"}"#)
        try await send(#"{\#(head),"purpose":"channel","channel":"control","proof":"\#(proof)"}"#)
        try await send(#"{\#(head),"purpose":"channel","channel":"control","invitationID":"\#(identifier)","proof":"\#(proof)"}"#)
        // Anything else the format does not define.
        try await send(#"{\#(head),"purpose":"channel","channel":"control","extra":1}"#)
        try await send(#"{"version":2,"deviceName":"x","purpose":"channel","channel":"control"}"#)
        try await send(#"{\#(head),"purpose":"open","channel":"control"}"#)

        await settle(.milliseconds(100))
        #expect(mac.log.events == [.invitationChanged(invitation)])
        #expect(channels.channels.isEmpty)
        #expect(macStore.devices() == [paired])
        #expect(mac.host.trackedConnectionCount(of: phoneIdentity.fingerprint) == 0)

        // The host still works for the same iPhone.
        let phone = PairingClient(identity: phoneIdentity, deviceName: "iPhone", policy: .test)
        let channel = try await phone.openChannel(.control, to: pairedRecord(of: mac.identity), at: mac.endpoint)
        defer { channel.close() }
        #expect(await channels.wait() != nil)
    }

    @Test("A paired iPhone's request gets exactly one reply, then the connection belongs to the consumer")
    func handOver() async throws {
        let phoneIdentity = try DeviceIdentity.ephemeral()
        let paired = PairedDevice(fingerprint: phoneIdentity.fingerprint, name: "iPhone de Ana", pairedAt: Date())
        let mac = try await LoopbackHost.start(store: InMemoryPairedDeviceStore([paired]))
        defer { mac.stop() }
        let channels = ChannelLog(mac.host.channels)
        defer { channels.closeAll() }
        let raw = try await openRawConnection(to: mac.endpoint, expecting: mac.identity.fingerprint, as: phoneIdentity)
        defer { raw.cancel() }

        let request = PairingWire.ClientMessage(purpose: .channel, deviceName: "iPhone de Ana", channel: .video)
        #expect(try await exchange(raw, request) == PairingWire.HostReply(status: .authorized, hostName: "Mac D QA"))
        let channel = try #require(await channels.wait())
        #expect(channel.kind == .video)
        #expect(channel.peer == paired)

        // The Mac did not close the connection when it stopped serving it: the consumer can talk through it.
        try await channel.sendBytes(PairingWire.frame(Data("hello".utf8)))
        #expect(try await raw.receiveFrame(timeout: 5) == Data("hello".utf8))
        // And what the iPhone sends reaches the consumer, not the host.
        try await raw.send(Data("hi".utf8), timeout: 5)
        #expect(await channel.readOnce() == .data(try PairingWire.frame(Data("hi".utf8))))
        #expect(mac.log.events.isEmpty)
        #expect(await eventually { mac.host.connectionCount == 0 ? true : nil } == true)
    }

    // MARK: The iPhone asks

    @Test("Opening a channel sends the kind, no invitation and no proof, and the cleaned name; the connection stays open")
    func openMessage() async throws {
        let after = AfterReply()
        let stub = try await StubHost.start { connection, _ in
            await StubHost.reply(connection, .authorized)
            await after.observe(connection, for: 0.4)
        }
        defer { stub.stop() }
        let client = try makeClient(name: " iPhone\nde Ana ")
        let record = pairedRecord(of: stub.identity)

        let channel = try await client.openChannel(.video, to: record, at: stub.endpoint)
        defer { channel.close() }
        #expect(channel.kind == .video)
        #expect(channel.peer == record)
        #expect(channel.peerFingerprint == stub.identity.fingerprint)

        let message = try #require(stub.record.received.first)
        #expect(stub.record.received.count == 1)
        #expect(message == PairingWire.ClientMessage(purpose: .channel, deviceName: "iPhonede Ana", channel: .video))
        #expect(message.invitationID == nil)
        #expect(message.proof == nil)
        #expect(stub.record.peers == [client.identity.fingerprint])
        // Nobody closed it: the iPhone's connection is the channel now.
        #expect(await eventually { after.outcome } == .stillOpen)
    }

    @Test("Identifying sends a verification, with no invitation and no proof")
    func identifyMessage() async throws {
        let stub = try await StubHost.start { connection, _ in await StubHost.reply(connection, .trusted) }
        defer { stub.stop() }
        let client = try makeClient(name: " iPhone de Ana\n")
        let record = pairedRecord(of: stub.identity)
        #expect(try await client.identify(at: stub.endpoint, among: [record]) == .trusted(record))

        let message = try #require(stub.record.received.first)
        #expect(stub.record.received.count == 1)
        #expect(message == PairingWire.ClientMessage(purpose: .verify, deviceName: "iPhone de Ana"))
        #expect(stub.record.peers == [client.identity.fingerprint])
    }

    static let channelReplies: [(PairingWire.Status, PairingError?)] = [
        (.authorized, nil),
        (.notTrusted, .notTrusted),
        (.failed, .hostFailure),
        (.trusted, .protocolViolation),
        (.awaitingApproval, .protocolViolation),
        (.approved, .protocolViolation),
        (.rejected, .protocolViolation),
        (.expired, .protocolViolation),
        (.alreadyUsed, .protocolViolation),
        (.invalid, .protocolViolation)
    ]

    @Test("Each reply to a channel request means one thing", arguments: channelReplies)
    func channelReply(status: PairingWire.Status, expected: PairingError?) async throws {
        let stub = try await StubHost.start { connection, _ in await StubHost.reply(connection, status) }
        defer { stub.stop() }
        let client = try makeClient()
        let record = pairedRecord(of: stub.identity)
        #expect(await openingFailure(of: client, to: record, at: stub.endpoint) as? PairingError == expected)
    }

    enum Identified: Sendable, Equatable {
        case trusted
        case revoked
        case failure(PairingError)
    }

    static let identifyReplies: [(PairingWire.Status, Identified)] = [
        (.trusted, .trusted),
        (.notTrusted, .revoked),
        (.failed, .failure(.hostFailure)),
        (.authorized, .failure(.protocolViolation)),
        (.awaitingApproval, .failure(.protocolViolation)),
        (.approved, .failure(.protocolViolation)),
        (.rejected, .failure(.protocolViolation)),
        (.expired, .failure(.protocolViolation)),
        (.alreadyUsed, .failure(.protocolViolation)),
        (.invalid, .failure(.protocolViolation))
    ]

    @Test("Each reply to an identity check means one thing, and names the Mac that answered", arguments: identifyReplies)
    func identifyReply(status: PairingWire.Status, expected: Identified) async throws {
        let stub = try await StubHost.start { connection, _ in await StubHost.reply(connection, status) }
        defer { stub.stop() }
        let client = try makeClient()
        let answering = pairedRecord(of: stub.identity, name: "Mac D QA")
        let namesake = PairedDevice(fingerprint: makeFingerprint(0x55), name: "Mac D QA", pairedAt: Date())

        let result: Result<Identification, any Error>
        do {
            result = .success(try await client.identify(at: stub.endpoint, among: [namesake, answering]))
        } catch {
            result = .failure(error)
        }
        switch (result, expected) {
        case (.success(.trusted(let device)), .trusted), (.success(.revoked(let device)), .revoked):
            #expect(device == answering)
        case (.failure(let error), .failure(let wanted)):
            #expect(error as? PairingError == wanted)
        default:
            Issue.record("Expected \(expected), got \(result)")
        }
    }

    @Test("Replies the format does not define are a protocol violation for a channel and for an identity check")
    func malformedReplies() async throws {
        let replies: [Data] = [
            try PairingWire.frame(Data("not json".utf8)),
            try PairingWire.frame(Data(#"{"version":1,"status":"opened"}"#.utf8)),
            try PairingWire.frame(Data(#"{"version":1,"status":"Authorized"}"#.utf8)),
            try PairingWire.frame(Data(#"{"version":2,"status":"authorized"}"#.utf8)),
            try PairingWire.frame(Data(#"{"version":1,"status":"authorized","channel":"control"}"#.utf8)),
            Data([0x00, 0x00, 0x10, 0x01]),
            Data([0x00, 0x00, 0x00, 0x00])
        ]
        for reply in replies {
            let stub = try await StubHost.start { connection, _ in try? await connection.write(reply) }
            defer { stub.stop() }
            let client = try makeClient()
            let record = pairedRecord(of: stub.identity)
            #expect(await openingFailure(of: client, to: record, at: stub.endpoint) as? PairingError == .protocolViolation, "channel, reply \(Array(reply.prefix(8)))")
            let identification = await failure { _ = try await client.identify(at: stub.endpoint, among: [record]) }
            #expect(identification as? PairingError == .protocolViolation, "identify, reply \(Array(reply.prefix(8)))")
        }
    }

    // MARK: Who answers

    @Test("A Mac with another identity gets no channel request and does not see the iPhone's certificate")
    func channelToAnotherIdentity() async throws {
        let stub = try await StubHost.start { connection, _ in await StubHost.reply(connection, .authorized) }
        defer { stub.stop() }
        let client = try makeClient()
        let record = PairedDevice(fingerprint: makeFingerprint(0x42), name: "Mac D QA", pairedAt: Date())

        #expect(await openingFailure(of: client, to: record, at: stub.endpoint) as? PairingError == .identityMismatch)
        await settle(.milliseconds(100))
        #expect(stub.record.received.isEmpty)
        #expect(stub.record.peers.isEmpty)
    }

    @Test("An identity check pins every candidate and only them: the answering Mac may be any of them")
    func identifyPinsTheWholeSet() async throws {
        let stub = try await StubHost.start { connection, _ in await StubHost.reply(connection, .trusted) }
        defer { stub.stop() }
        let client = try makeClient()
        let strangers = [makeFingerprint(0x01), makeFingerprint(0x02), makeFingerprint(0x03)].map {
            PairedDevice(fingerprint: $0, name: "Mac D QA", pairedAt: Date())
        }
        let answering = pairedRecord(of: stub.identity)

        // The answering Mac is accepted wherever it sits in the list.
        #expect(try await client.identify(at: stub.endpoint, among: strangers + [answering]).trustedDevice == answering)
        #expect(try await client.identify(at: stub.endpoint, among: [answering] + strangers).trustedDevice == answering)
        #expect(try await client.identify(at: stub.endpoint, among: [strangers[0], answering, strangers[1]]).trustedDevice == answering)
        #expect(stub.record.received.count == 3)
        // Without it in the list nothing is sent at all.
        #expect(await failure { _ = try await client.identify(at: stub.endpoint, among: strangers) } as? PairingError == .identityMismatch)
        await settle(.milliseconds(100))
        #expect(stub.record.received.count == 3)
        #expect(stub.record.peers.count == 3)
    }

    // MARK: Failures and cancellation

    @Test("When the opening fails after the connection was made, the iPhone closes it", arguments: [PairingWire.Status.notTrusted, .failed, .trusted])
    func failureClosesTheConnection(status: PairingWire.Status) async throws {
        let after = AfterReply()
        let stub = try await StubHost.start { connection, _ in
            await StubHost.reply(connection, status)
            await after.observe(connection, for: 3)
        }
        defer { stub.stop() }
        let client = try makeClient()
        let record = pairedRecord(of: stub.identity)

        #expect(await openingFailure(of: client, to: record, at: stub.endpoint) != nil)
        #expect(await eventually { after.outcome } == .closedByPeer)
    }

    @Test("A Mac that hangs up after the request is a failed connection")
    func hangUpAfterRequest() async throws {
        let stub = try await StubHost.start { _, _ in }
        defer { stub.stop() }
        let client = try makeClient()
        let record = pairedRecord(of: stub.identity)
        let error = await openingFailure(of: client, to: record, at: stub.endpoint)
        guard case .connectionFailed? = error as? PairingError else {
            Issue.record("Expected a failed connection, got \(String(describing: error))")
            return
        }
    }

    @Test("A Mac that never answers the request times out, and the iPhone closes the connection")
    func replyTimeout() async throws {
        let after = AfterReply()
        let stub = try await StubHost.start { connection, _ in await after.observe(connection, for: 5) }
        defer { stub.stop() }
        let client = try makeClient(policy: PairingPolicy.test.with(messageTimeout: 0.3))
        let record = pairedRecord(of: stub.identity)
        let started = ContinuousClock.now
        #expect(await openingFailure(of: client, to: record, at: stub.endpoint) as? PairingError == .timedOut)
        #expect(ContinuousClock.now - started >= .milliseconds(300))
        #expect(ContinuousClock.now - started < .seconds(3))
        #expect(await eventually { after.outcome } == .closedByPeer)
    }

    @Test("Cancelling while the Mac is silent throws CancellationError at once and closes the connection")
    func cancelWhileWaiting() async throws {
        let after = AfterReply()
        let stub = try await StubHost.start { connection, _ in await after.observe(connection, for: 5) }
        defer { stub.stop() }
        let client = try makeClient()
        let record = pairedRecord(of: stub.identity)
        let opening = Task { try await client.openChannel(.control, to: record, at: stub.endpoint) }
        #expect(await eventually { stub.record.received.count == 1 ? true : nil } == true)

        let cancelledAt = ContinuousClock.now
        opening.cancel()
        #expect(await failure { _ = try await opening.value } is CancellationError)
        #expect(ContinuousClock.now - cancelledAt < .seconds(1))
        #expect(await eventually(timeout: .seconds(3)) { after.outcome } == .closedByPeer)
    }

    @Test("A task that is already cancelled never connects, to open a channel or to identify")
    func cancelledBeforeStart() async throws {
        let server = try await SilentServer.start()
        defer { server.stop() }
        let client = try makeClient()
        let record = PairedDevice(fingerprint: makeFingerprint(), name: "Mac", pairedAt: Date())
        let endpoint = server.endpoint
        let opening = Task { () throws -> AuthorizedChannel in
            while !Task.isCancelled { await Task.yield() }
            return try await client.openChannel(.control, to: record, at: endpoint)
        }
        let identification = Task { () throws -> Identification in
            while !Task.isCancelled { await Task.yield() }
            return try await client.identify(at: endpoint, among: [record])
        }
        opening.cancel()
        identification.cancel()
        #expect(await failure { _ = try await opening.value } is CancellationError)
        #expect(await failure { _ = try await identification.value } is CancellationError)
        await settle(.milliseconds(100))
        #expect(server.counters.accepted == 0)
    }

    @Test("Cancelling during the handshake stops right away and closes the connection")
    func cancelDuringHandshake() async throws {
        let server = try await SilentServer.start()
        defer { server.stop() }
        let client = try makeClient()
        let record = PairedDevice(fingerprint: makeFingerprint(), name: "Mac", pairedAt: Date())
        let endpoint = server.endpoint
        let opening = Task { try await client.openChannel(.control, to: record, at: endpoint) }
        #expect(await eventually { server.counters.accepted == 1 ? true : nil } == true)

        let cancelledAt = ContinuousClock.now
        opening.cancel()
        #expect(await failure { _ = try await opening.value } is CancellationError)
        #expect(ContinuousClock.now - cancelledAt < .seconds(1))
        #expect(await eventually(timeout: .seconds(3)) { server.counters.closed == 1 ? true : nil } == true)
    }
}

/// What a scripted Mac saw of the iPhone's connection after it answered.
final class AfterReply: Sendable {
    enum Outcome: Sendable, Equatable {
        /// Neither side did anything for the whole wait.
        case stillOpen
        case closedByPeer
        case sentMore
    }

    private let state = Mutex<Outcome?>(nil)

    var outcome: Outcome? { state.withLock { $0 } }

    /// Reads until something happens or `seconds` pass.
    func observe(_ connection: PairingConnection, for seconds: TimeInterval) async {
        let result: Outcome
        do {
            _ = try await connection.receiveFrame(timeout: seconds)
            result = .sentMore
        } catch TransportError.timedOut {
            result = .stillOpen
        } catch {
            result = .closedByPeer
        }
        state.withLock { $0 = result }
    }
}

/// The kinds a channel request can name.
@Suite("Channel kinds")
struct ChannelKindTests {
    @Test("The channel kinds of Mac D match their wire names")
    func knownKinds() {
        #expect(ChannelKind.control.rawValue == "control")
        #expect(ChannelKind.controlV2.rawValue == "control-v2")
        #expect(ChannelKind.controlV3.rawValue == "control-v3")
        #expect(ChannelKind.controlV4.rawValue == "control-v4")
        #expect(ChannelKind.video.rawValue == "video")
        #expect(ChannelKind(rawValue: "control") == .control)
        #expect(ChannelKind(rawValue: "control-v2") == .controlV2)
        #expect(ChannelKind(rawValue: "control-v3") == .controlV3)
        #expect(ChannelKind(rawValue: "control-v4") == .controlV4)
        #expect(ChannelKind(rawValue: "video") == .video)
        #expect(ChannelKind.control != .video)
        #expect(ChannelKind.control.description == "control")
        #expect(Set([ChannelKind.control, .video, .control]).count == 2)
    }

    @Test("Session control kinds run from the newest to the original one, once each")
    func sessionControlKindsAreOrderedNewestFirst() {
        #expect(ChannelKind.sessionControlKinds == [.controlV4, .controlV3, .controlV2, .control])
        #expect(Set(ChannelKind.sessionControlKinds).count == ChannelKind.sessionControlKinds.count)
        #expect(!ChannelKind.sessionControlKinds.contains(.video))
        #expect(!ChannelKind.sessionControlKinds.contains(.systemAudio))
    }

    @Test("Names are lowercase ASCII letters, digits and hyphens, 1 to 32 characters")
    func validNames() {
        for name in ["control", "video", "a", "0", "a-b-c", "-", "x1", String(repeating: "z", count: 32)] {
            #expect(ChannelKind(rawValue: name)?.rawValue == name, "\(name)")
        }
        let invalid = ["", "Control", "VIDEO", "con trol", "con_trol", "control\n", " control", "v\u{ED}deo", "\u{1F3A5}", "a.b", "a/b", String(repeating: "z", count: 33)]
        for name in invalid {
            #expect(ChannelKind(rawValue: name) == nil, "\(name.debugDescription)")
        }
    }
}
