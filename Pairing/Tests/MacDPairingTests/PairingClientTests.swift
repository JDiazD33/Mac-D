import Foundation
import Network
import Synchronization
import Testing
import dnssd
@testable import MacDPairing

/// The client against scripted hosts, to cover what a real host never does.
@Suite("Pairing client", .serialized)
struct PairingClientTests {
    // MARK: What the client sends

    @Test("Pairing sends the invitation, a proof bound to both identities, and the cleaned name")
    func pairMessage() async throws {
        let shown = Shown()
        let stub = try await StubHost.start { connection, _ in
            await StubHost.reply(connection, .awaitingApproval)
            // The phone must show the code as soon as it hears this, before the approval.
            let showedIt = await eventually(timeout: .seconds(5)) { shown.calls == 1 ? true : nil } == true
            await StubHost.reply(connection, showedIt ? .approved : .failed)
        }
        defer { stub.stop() }
        let client = try makeClient(name: "  iPhone\nde Ana ")
        let code = stub.makeCode()

        let record = try await client.pair(code: code, at: stub.endpoint, hostName: "Mac D QA") { shown.record($0) }
        #expect(record.fingerprint == stub.identity.fingerprint)
        #expect(record.name == "Mac D QA")
        #expect(abs(record.pairedAt.timeIntervalSinceNow) < 30)

        let message = try #require(stub.record.received.first)
        #expect(stub.record.received.count == 1)
        #expect(message.version == 1)
        #expect(message.purpose == .pair)
        #expect(message.deviceName == "iPhonede Ana")
        #expect(message.invitationID == code.invitationID)
        let proof = try #require(message.proof)
        #expect(PairingProof.isValid(
            proof,
            secret: code.secret,
            invitationID: code.invitationID,
            hostFingerprint: stub.identity.fingerprint,
            clientFingerprint: client.identity.fingerprint
        ))
        #expect(stub.record.peers == [client.identity.fingerprint])

        #expect(shown.calls == 1)
        #expect(shown.code == VerificationCode(
            invitationID: code.invitationID,
            hostFingerprint: stub.identity.fingerprint,
            clientFingerprint: client.identity.fingerprint
        ))
    }

    @Test("Verification sends no invitation and no proof")
    func verifyMessage() async throws {
        let stub = try await StubHost.start { connection, _ in
            await StubHost.reply(connection, .trusted)
        }
        defer { stub.stop() }
        let client = try makeClient(name: " iPhone de Ana\n")
        try await client.verify(pairedRecord(of: stub.identity), at: stub.endpoint)

        let message = try #require(stub.record.received.first)
        #expect(message == PairingWire.ClientMessage(purpose: .verify, deviceName: "iPhone de Ana"))
        #expect(message.invitationID == nil)
        #expect(message.proof == nil)
        #expect(stub.record.peers == [client.identity.fingerprint])
    }

    @Test("A name that is empty after cleaning becomes iPhone")
    func emptyDeviceName() async throws {
        let stub = try await StubHost.start { connection, _ in await StubHost.reply(connection, .trusted) }
        defer { stub.stop() }
        try await makeClient(name: "\n\u{7} ").verify(pairedRecord(of: stub.identity), at: stub.endpoint)
        #expect(stub.record.received.first?.deviceName == "iPhone")
    }

    // MARK: The name of the Mac

    @Test("The stored name is the one the person picked, cleaned; the Mac's own name fills in when it is empty")
    func storedName() async throws {
        let stub = try await StubHost.start { connection, _ in
            await StubHost.reply(connection, .awaitingApproval)
            await StubHost.reply(connection, .approved, hostName: "Nombre\nde la Mac")
        }
        defer { stub.stop() }
        let client = try makeClient()
        #expect(try await client.pair(code: stub.makeCode(), at: stub.endpoint, hostName: "  La Mac de Ana ").name == "La Mac de Ana")
        #expect(try await client.pair(code: stub.makeCode(), at: stub.endpoint, hostName: "").name == "Nombrede la Mac")

        let nameless = try await StubHost.start { connection, _ in
            await StubHost.reply(connection, .awaitingApproval)
            await StubHost.reply(connection, .approved, hostName: nil)
        }
        defer { nameless.stop() }
        #expect(try await client.pair(code: nameless.makeCode(), at: nameless.endpoint, hostName: " ").name == "Mac")
    }

    // MARK: Statuses

    static let refusals: [(PairingWire.Status, PairingError)] = [
        (.rejected, .rejected),
        (.expired, .expired),
        (.alreadyUsed, .alreadyUsed),
        (.invalid, .invalidCode),
        (.failed, .hostFailure)
    ]

    @Test("A refusal as the first reply ends the pairing with the matching error and no prompt", arguments: refusals)
    func firstReplyRefusal(status: PairingWire.Status, expected: PairingError) async throws {
        let stub = try await StubHost.start { connection, _ in await StubHost.reply(connection, status) }
        defer { stub.stop() }
        let shown = Shown()
        let client = try makeClient()
        let error = await failure(of: startPairing(client, code: stub.makeCode(), at: stub.endpoint, shown: shown))
        #expect(error as? PairingError == expected)
        #expect(shown.calls == 0)
    }

    static let finalRefusals: [(PairingWire.Status, PairingError)] = [
        (.rejected, .rejected),
        (.expired, .expired),
        (.failed, .hostFailure)
    ]

    @Test("A refusal after the prompt ends the pairing with the matching error", arguments: finalRefusals)
    func finalReplyRefusal(status: PairingWire.Status, expected: PairingError) async throws {
        let stub = try await StubHost.start { connection, _ in
            await StubHost.reply(connection, .awaitingApproval)
            await StubHost.reply(connection, status)
        }
        defer { stub.stop() }
        let shown = Shown()
        let error = await failure(of: startPairing(try makeClient(), code: stub.makeCode(), at: stub.endpoint, shown: shown))
        #expect(error as? PairingError == expected)
        #expect(shown.calls == 1)
    }

    static let verifyReplies: [(PairingWire.Status, PairingError?)] = [
        (.trusted, nil),
        (.notTrusted, .notTrusted),
        (.failed, .hostFailure),
        (.awaitingApproval, .protocolViolation),
        (.approved, .protocolViolation),
        (.rejected, .protocolViolation),
        (.expired, .protocolViolation),
        (.alreadyUsed, .protocolViolation),
        (.invalid, .protocolViolation),
        (.authorized, .protocolViolation)
    ]

    @Test("Each reply to a verification means one thing", arguments: verifyReplies)
    func verifyReply(status: PairingWire.Status, expected: PairingError?) async throws {
        let stub = try await StubHost.start { connection, _ in await StubHost.reply(connection, status) }
        defer { stub.stop() }
        let client = try makeClient()
        let record = pairedRecord(of: stub.identity)
        let error = await failure { try await client.verify(record, at: stub.endpoint) }
        #expect(error as? PairingError == expected)
    }

    static let pairingViolations: [[PairingWire.Status]] = [
        [.approved],
        [.trusted],
        [.notTrusted],
        [.authorized],
        [.awaitingApproval, .awaitingApproval],
        [.awaitingApproval, .trusted],
        [.awaitingApproval, .notTrusted],
        [.awaitingApproval, .alreadyUsed],
        [.awaitingApproval, .invalid],
        [.awaitingApproval, .authorized]
    ]

    @Test("Replies that make no sense for pairing are a protocol violation", arguments: pairingViolations)
    func pairingViolation(replies: [PairingWire.Status]) async throws {
        let stub = try await StubHost.start { connection, _ in
            for status in replies { await StubHost.reply(connection, status) }
        }
        defer { stub.stop() }
        let error = await failure(of: startPairing(try makeClient(), code: stub.makeCode(), at: stub.endpoint))
        #expect(error as? PairingError == .protocolViolation)
    }

    @Test("Replies the format does not define are a protocol violation")
    func malformedReplies() async throws {
        let replies: [Data] = [
            try PairingWire.frame(Data("not json".utf8)),
            try PairingWire.frame(Data(#"{"version":1,"status":"maybe"}"#.utf8)),
            try PairingWire.frame(Data(#"{"version":2,"status":"trusted"}"#.utf8)),
            try PairingWire.frame(Data(#"{"version":1,"status":"trusted","extra":true}"#.utf8)),
            Data([0x00, 0x00, 0x10, 0x01]),
            Data([0xFF, 0xFF, 0xFF, 0xFF]),
            Data([0x00, 0x00, 0x00, 0x00])
        ]
        for reply in replies {
            let stub = try await StubHost.start { connection, _ in try? await connection.write(reply) }
            defer { stub.stop() }
            let client = try makeClient()
            let record = pairedRecord(of: stub.identity)
            let error = await failure { try await client.verify(record, at: stub.endpoint) }
            #expect(error as? PairingError == .protocolViolation, "reply \(Array(reply.prefix(8)))")
        }
    }

    // MARK: Connection problems

    @Test("A Mac that hangs up after the request is a failed connection")
    func hangUpAfterRequest() async throws {
        let stub = try await StubHost.start { _, _ in }
        defer { stub.stop() }
        let client = try makeClient()
        let error = await failure(of: startPairing(client, code: stub.makeCode(), at: stub.endpoint))
        guard case .connectionFailed? = error as? PairingError else {
            Issue.record("Expected a failed connection, got \(String(describing: error))")
            return
        }
    }

    @Test("A Mac that hangs up while the person decides is a failed connection")
    func hangUpWhileWaiting() async throws {
        let stub = try await StubHost.start { connection, _ in await StubHost.reply(connection, .awaitingApproval) }
        defer { stub.stop() }
        let shown = Shown()
        let error = await failure(of: startPairing(try makeClient(), code: stub.makeCode(), at: stub.endpoint, shown: shown))
        guard case .connectionFailed? = error as? PairingError else {
            Issue.record("Expected a failed connection, got \(String(describing: error))")
            return
        }
        #expect(shown.calls == 1)
    }

    @Test("Nothing listening is a failed connection, not a wait")
    func connectionRefused() async throws {
        // Take a free port by listening and stopping.
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters, on: .any)
        listener.newConnectionHandler = { $0.cancel() }
        let port = try await startListener(listener)
        listener.cancel()
        await settle(.milliseconds(100))

        let client = try makeClient()
        let started = ContinuousClock.now
        let error = await failure(of: startPairing(client, code: randomCode(for: makeFingerprint()), at: .hostPort(host: "127.0.0.1", port: port)))
        guard case .connectionFailed? = error as? PairingError else {
            Issue.record("Expected a failed connection, got \(String(describing: error))")
            return
        }
        #expect(ContinuousClock.now - started < .seconds(3))
    }

    @Test("A Mac with another identity is refused before the phone sends anything")
    func identityMismatchSendsNothing() async throws {
        let stub = try await StubHost.start { connection, _ in await StubHost.reply(connection, .trusted) }
        defer { stub.stop() }
        let client = try makeClient()
        let expected = makeFingerprint(0x42)
        let record = PairedDevice(fingerprint: expected, name: "Mac D QA", pairedAt: Date())
        #expect(await failure { try await client.verify(record, at: stub.endpoint) } as? PairingError == .identityMismatch)
        let code = randomCode(for: expected)
        #expect(await failure(of: startPairing(client, code: code, at: stub.endpoint)) as? PairingError == .identityMismatch)
        await settle(.milliseconds(100))
        #expect(stub.record.received.isEmpty)
        #expect(stub.record.peers.isEmpty)
    }

    // MARK: Time

    @Test("A Mac that never answers the request times out")
    func firstReplyTimeout() async throws {
        let stub = try await StubHost.start { _, _ in try? await Task.sleep(for: .seconds(5)) }
        defer { stub.stop() }
        let client = try makeClient(policy: PairingPolicy.test.with(messageTimeout: 0.3))
        let started = ContinuousClock.now
        #expect(await failure(of: startPairing(client, code: stub.makeCode(), at: stub.endpoint)) as? PairingError == .timedOut)
        #expect(ContinuousClock.now - started >= .milliseconds(300))
        #expect(ContinuousClock.now - started < .seconds(3))
    }

    @Test("The wait for the person's decision lasts the approval time plus the message time")
    func approvalWait() async throws {
        let stub = try await StubHost.start { connection, _ in
            await StubHost.reply(connection, .awaitingApproval)
            try? await Task.sleep(for: .seconds(5))
        }
        defer { stub.stop() }
        let client = try makeClient(policy: PairingPolicy.test.with(approvalTimeout: 0.6, messageTimeout: 0.2))
        let shown = Shown()
        let pairing = startPairing(client, code: stub.makeCode(), at: stub.endpoint, shown: shown)
        #expect(await eventually { shown.calls == 1 ? true : nil } == true)
        let waitStarted = ContinuousClock.now
        #expect(await failure(of: pairing) as? PairingError == .timedOut)
        #expect(ContinuousClock.now - waitStarted >= .milliseconds(700))
        #expect(ContinuousClock.now - waitStarted < .seconds(4))
        #expect(shown.calls == 1)
    }

    @Test("A Mac that never completes the handshake times out")
    func handshakeTimeout() async throws {
        let server = try await SilentServer.start()
        defer { server.stop() }
        let client = try makeClient(policy: PairingPolicy.test.with(handshakeTimeout: 0.3))
        let started = ContinuousClock.now
        #expect(await failure(of: startPairing(client, code: randomCode(for: makeFingerprint()), at: server.endpoint)) as? PairingError == .timedOut)
        #expect(ContinuousClock.now - started >= .milliseconds(300))
        #expect(ContinuousClock.now - started < .seconds(3))
        // The connection is closed, not left behind.
        #expect(await eventually { server.counters.closed == 1 ? true : nil } == true)
    }

    // MARK: Cancellation

    @Test("Cancelling during the handshake stops right away and closes the connection")
    func cancelDuringHandshake() async throws {
        let server = try await SilentServer.start()
        defer { server.stop() }
        let client = try makeClient()
        let pairing = startPairing(client, code: randomCode(for: makeFingerprint()), at: server.endpoint)
        #expect(await eventually { server.counters.accepted == 1 ? true : nil } == true)

        let cancelledAt = ContinuousClock.now
        pairing.cancel()
        #expect(await failure(of: pairing) is CancellationError)
        #expect(ContinuousClock.now - cancelledAt < .seconds(1))
        #expect(await eventually(timeout: .seconds(3)) { server.counters.closed == 1 ? true : nil } == true)
    }

    @Test("Cancelling verification throws CancellationError, not a pairing error")
    func cancelVerification() async throws {
        let server = try await SilentServer.start()
        defer { server.stop() }
        let client = try makeClient()
        let record = PairedDevice(fingerprint: makeFingerprint(), name: "Mac", pairedAt: Date())
        let verification = Task { try await client.verify(record, at: server.endpoint) }
        #expect(await eventually { server.counters.accepted == 1 ? true : nil } == true)
        verification.cancel()
        let error = await failure { try await verification.value }
        #expect(error is CancellationError)
        #expect(await eventually(timeout: .seconds(3)) { server.counters.closed == 1 ? true : nil } == true)
    }

    @Test("A task that is already cancelled never connects")
    func cancelledBeforeStart() async throws {
        let server = try await SilentServer.start()
        defer { server.stop() }
        let client = try makeClient()
        let code = randomCode(for: makeFingerprint())
        let endpoint = server.endpoint
        let task = Task { () throws -> PairedDevice in
            while !Task.isCancelled { await Task.yield() }
            return try await client.pair(code: code, at: endpoint, hostName: "Mac")
        }
        task.cancel()
        #expect(await failure(of: task) is CancellationError)
        await settle(.milliseconds(100))
        #expect(server.counters.accepted == 0)
    }

    @Test("Cancelling while the Mac is silent after the request stops right away")
    func cancelWhileWaitingForReply() async throws {
        let stub = try await StubHost.start { _, _ in try? await Task.sleep(for: .seconds(5)) }
        defer { stub.stop() }
        let client = try makeClient()
        let pairing = startPairing(client, code: stub.makeCode(), at: stub.endpoint)
        #expect(await eventually { stub.record.received.count == 1 ? true : nil } == true)
        let cancelledAt = ContinuousClock.now
        pairing.cancel()
        #expect(await failure(of: pairing) is CancellationError)
        #expect(ContinuousClock.now - cancelledAt < .seconds(1))
    }

    // MARK: Error mapping

    @Test("A TCP wait reports local network denial only when the path says so")
    func waitingPathError() {
        let networkError = NWError.posix(.ENETDOWN)
        let expected = makeFingerprint(1)
        let recorder = PeerRecorder()

        func translated(_ reason: NWPath.UnsatisfiedReason?) -> PairingError? {
            let error = TransportError(waitingWith: networkError, unsatisfiedReason: reason)
            return PairingClient.translate(error, expected: expected, recorder: recorder) as? PairingError
        }

        #expect(translated(.localNetworkDenied) == .localNetworkDenied)
        #expect(translated(.notAvailable) == .connectionFailed(networkError.debugDescription))
        #expect(translated(nil) == .connectionFailed(networkError.debugDescription))
    }

    @Test("Transport failures map to the errors the interface shows")
    func errorMapping() {
        let expected = makeFingerprint(1)
        func translated(_ error: any Error, recorder: PeerRecorder = PeerRecorder()) -> PairingError? {
            PairingClient.translate(error, expected: expected, recorder: recorder) as? PairingError
        }

        let denied = NWError.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied))
        #expect(translated(TransportError.network(denied)) == .localNetworkDenied)
        let refused = NWError.posix(.ECONNREFUSED)
        #expect(translated(TransportError.network(refused)) == .connectionFailed(refused.debugDescription))
        let otherDNS = NWError.dns(DNSServiceErrorType(kDNSServiceErr_NoSuchRecord))
        #expect(translated(TransportError.network(otherDNS)) == .connectionFailed(otherDNS.debugDescription))
        #expect(translated(TransportError.timedOut) == .timedOut)
        #expect(translated(TransportError.protocolViolation) == .protocolViolation)
        #expect(translated(TransportError.closed) == .connectionFailed("The Mac closed the connection"))
        #expect(translated(PairingError.rejected) == .rejected)
        #expect(translated(PairingError.identityMismatch) == .identityMismatch)
        #expect(PairingClient.translate(CancellationError(), expected: expected, recorder: PeerRecorder()) is CancellationError)

        struct Unexpected: Error {}
        guard case .connectionFailed? = translated(Unexpected()) else {
            Issue.record("An unknown error must become a failed connection")
            return
        }
    }

    @Test("A different identity that was presented wins over whatever error followed")
    func presentedIdentity() {
        let expected = makeFingerprint(1)
        let refused = NWError.tls(-9808)
        func translated(_ error: any Error, presented: PeerRecorder.Presentation?) -> PairingError? {
            let recorder = PeerRecorder()
            if let presented { recorder.record(presented) }
            return PairingClient.translate(error, expected: expected, recorder: recorder) as? PairingError
        }

        #expect(translated(TransportError.network(refused), presented: .fingerprint(makeFingerprint(2))) == .identityMismatch)
        #expect(translated(TransportError.network(refused), presented: .unsupported) == .identityMismatch)
        #expect(translated(TransportError.closed, presented: .fingerprint(makeFingerprint(2))) == .identityMismatch)
        #expect(translated(TransportError.timedOut, presented: .fingerprint(makeFingerprint(2))) == .identityMismatch)
        #expect(translated(TransportError.localNetworkDenied, presented: .fingerprint(makeFingerprint(2))) == .identityMismatch)
        // The right identity followed by a failure is just a failure.
        #expect(translated(TransportError.network(refused), presented: .fingerprint(expected)) == .connectionFailed(refused.debugDescription))
        #expect(translated(TransportError.network(refused), presented: nil) == .connectionFailed(refused.debugDescription))
        // A mapped error that is already final is kept.
        #expect(translated(PairingError.rejected, presented: .fingerprint(makeFingerprint(2))) == .rejected)
    }

    @Test("Cancellation wins over local network denial and a recorded identity mismatch")
    func cancelledBeforeTranslatingDenial() async {
        let expected = makeFingerprint(1)
        let recorder = PeerRecorder()
        recorder.record(.fingerprint(makeFingerprint(2)))

        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            let error = PairingClient.translate(TransportError.localNetworkDenied, expected: expected, recorder: recorder)
            return error is CancellationError
        }

        #expect(await task.value)
    }
}
