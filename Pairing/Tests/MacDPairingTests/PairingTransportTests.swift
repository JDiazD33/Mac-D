import CryptoKit
import Foundation
import Network
import Security
import Synchronization
import Testing
@testable import MacDPairing

/// TLS options with a verify block that accepts any certificate, for peers that are not Mac D.
private func permissiveTLS(
    identity: SecIdentity?,
    minimum: tls_protocol_version_t = .TLSv13,
    maximum: tls_protocol_version_t? = nil
) -> NWProtocolTLS.Options {
    let tls = NWProtocolTLS.Options()
    let options = tls.securityProtocolOptions
    if let identity, let local = sec_identity_create(identity) {
        sec_protocol_options_set_local_identity(options, local)
    }
    sec_protocol_options_set_min_tls_protocol_version(options, minimum)
    if let maximum { sec_protocol_options_set_max_tls_protocol_version(options, maximum) }
    sec_protocol_options_set_verify_block(options, { _, _, complete in complete(true) }, DispatchQueue(label: "com.macd.tests.verify"))
    return tls
}

/// A hand-made client: connects, and reports whether it ever got a conversation with the host.
private func hostRefuses(_ tls: NWProtocolTLS.Options, endpoint: NWEndpoint) async -> Bool {
    let raw = PairingConnection(NWConnection(to: endpoint, using: NWParameters(tls: tls, tcp: NWProtocolTCP.Options())))
    defer { raw.cancel() }
    do {
        try await raw.start(timeout: 5)
    } catch TransportError.timedOut {
        Issue.record("The handshake hung instead of failing")
        return false
    } catch {
        return true
    }
    // TLS 1.3 lets a client finish before the server judges its certificate, so ask for the host's answer.
    do {
        _ = try await raw.send(PairingWire.payload(of: PairingWire.ClientMessage(purpose: .verify, deviceName: "x")), timeout: 5)
        _ = try await raw.receiveFrame(timeout: 5)
        return false
    } catch TransportError.timedOut {
        Issue.record("The host neither answered nor closed")
        return false
    } catch {
        return true
    }
}

@Suite("TLS requirements", .serialized)
struct PairingTransportTests {
    @Test("The listener parameters are TCP with TLS on top")
    func listenerParameters() throws {
        let identity = try DeviceIdentity.ephemeral()
        let parameters = PairingHost.listenerParameters(for: identity)
        #expect(parameters.defaultProtocolStack.applicationProtocols.contains { $0 is NWProtocolTLS.Options })
        #expect(parameters.defaultProtocolStack.transportProtocol is NWProtocolTCP.Options)
        // Every call builds its own parameters, so listeners never share state.
        #expect(PairingHost.listenerParameters(for: identity) !== parameters)
    }

    @Test("Both sides keep TCP keepalive on, so a peer that vanished is noticed and its channel ends")
    func keepalive() throws {
        let identity = try DeviceIdentity.ephemeral()
        let parameters = [
            PairingHost.listenerParameters(for: identity),
            PairingTLS.clientParameters(identity: identity, expecting: makeFingerprint(), recorder: PeerRecorder()),
            PairingTLS.clientParameters(identity: identity, expecting: [makeFingerprint(1), makeFingerprint(2)], recorder: PeerRecorder())
        ]
        for parameters in parameters {
            let tcp = try #require(parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)
            #expect(tcp.enableKeepalive)
            #expect(tcp.keepaliveIdle == PairingTLS.keepaliveIdle)
            #expect(tcp.keepaliveInterval == PairingTLS.keepaliveInterval)
            #expect(tcp.keepaliveCount == PairingTLS.keepaliveCount)
            #expect(tcp.noDelay)
        }
        // A vanished peer is found out within a minute: idle time, then every probe unanswered.
        #expect(PairingTLS.keepaliveIdle + PairingTLS.keepaliveInterval * PairingTLS.keepaliveCount <= 60)
    }

    @Test("Both sides ask Wi-Fi for the video service class instead of best effort")
    func videoServiceClass() throws {
        let identity = try DeviceIdentity.ephemeral()
        let parameters = [
            PairingHost.listenerParameters(for: identity),
            PairingTLS.clientParameters(identity: identity, expecting: makeFingerprint(), recorder: PeerRecorder()),
            PairingTLS.clientParameters(identity: identity, expecting: [makeFingerprint(1), makeFingerprint(2)], recorder: PeerRecorder())
        ]
        for parameters in parameters {
            #expect(parameters.serviceClass == PairingTLS.serviceClass)
        }
        #expect(PairingTLS.serviceClass == .interactiveVideo)
    }

    @Test("A connection the host accepts inherits the listener's service class, which is how video gets it")
    func acceptedConnectionsKeepTheServiceClass() async throws {
        let hostIdentity = try DeviceIdentity.ephemeral()
        let parameters = PairingHost.listenerParameters(for: hostIdentity)
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters, on: .any)
        let accepted = Mutex<[NWConnection]>([])
        listener.newConnectionHandler = { connection in
            accepted.withLock { $0.append(connection) }
            connection.start(queue: DispatchQueue(label: "com.macd.tests.service-class"))
        }
        let port = try await startListener(listener)
        defer {
            listener.cancel()
            for connection in accepted.withLock({ $0 }) { connection.cancel() }
        }

        let client = try await openRawConnection(
            to: .hostPort(host: "127.0.0.1", port: port),
            expecting: hostIdentity.fingerprint,
            as: try DeviceIdentity.ephemeral()
        )
        defer { client.cancel() }
        #expect(client.connection.parameters.serviceClass == .interactiveVideo)
        #expect(accepted.withLock { $0.map(\.parameters.serviceClass) } == [.interactiveVideo])
    }

    @Test("The host speaks TLS 1.3 only")
    func hostRequiresTLS13() async throws {
        let mac = try await LoopbackHost.start()
        defer { mac.stop() }
        let identity = try DeviceIdentity.ephemeral()
        let old = permissiveTLS(identity: identity.secIdentity, minimum: .TLSv12, maximum: .TLSv12)
        #expect(await hostRefuses(old, endpoint: mac.endpoint))
        await settle(.milliseconds(100))
        #expect(mac.log.events.isEmpty)
    }

    @Test("The host refuses a client whose key is not P-256")
    func hostRefusesOtherKeyTypes() async throws {
        let mac = try await LoopbackHost.start()
        defer { mac.stop() }
        let outsider = permissiveTLS(identity: try makeP384Identity())
        #expect(await hostRefuses(outsider, endpoint: mac.endpoint))
        await settle(.milliseconds(100))
        #expect(mac.log.events.isEmpty)

        // The same check passes for a P-256 client, so the refusal is about the key.
        let insider = permissiveTLS(identity: try DeviceIdentity.ephemeral().secIdentity)
        #expect(!(await hostRefuses(insider, endpoint: mac.endpoint)))
    }

    @Test("The host refuses a client that offers no certificate")
    func hostRefusesAnonymousClients() async throws {
        let mac = try await LoopbackHost.start()
        defer { mac.stop() }
        #expect(await hostRefuses(permissiveTLS(identity: nil), endpoint: mac.endpoint))
        await settle(.milliseconds(100))
        #expect(mac.log.events.isEmpty)
    }

    @Test("A Mac whose key is not P-256 is a different identity, not a failed connection")
    func clientRefusesOtherKeyTypes() async throws {
        let parameters = NWParameters(tls: permissiveTLS(identity: try makeP384Identity()), tcp: NWProtocolTCP.Options())
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters, on: .any)
        let held = Mutex<[NWConnection]>([])
        listener.newConnectionHandler = { connection in
            held.withLock { $0.append(connection) }
            connection.start(queue: DispatchQueue(label: "com.macd.tests.p384"))
        }
        let port = try await startListener(listener)
        defer {
            listener.cancel()
            for connection in held.withLock({ $0 }) { connection.cancel() }
        }

        let client = try makeClient()
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: port)
        let record = PairedDevice(fingerprint: makeFingerprint(0x42), name: "Mac", pairedAt: Date())
        #expect(await failure { try await client.verify(record, at: endpoint) } as? PairingError == .identityMismatch)
        let code = randomCode(for: makeFingerprint(0x42))
        #expect(await failure(of: startPairing(client, code: code, at: endpoint)) as? PairingError == .identityMismatch)
    }

    @Test("Each connection does a full handshake, so the pin is checked every time")
    func everyConnectionIsVerified() async throws {
        let first = try await LoopbackHost.start(displayName: "Mac D QA")
        let second = try await LoopbackHost.start(displayName: "Mac D QA")
        defer {
            first.stop()
            second.stop()
        }
        let client = try makeClient()
        let record = pairedRecord(of: first.identity)

        // The right Mac several times in a row, then another Mac that claims the same name.
        for _ in 0..<3 {
            #expect(await failure { try await client.verify(record, at: first.endpoint) } as? PairingError == .notTrusted)
        }
        #expect(await failure { try await client.verify(record, at: second.endpoint) } as? PairingError == .identityMismatch)
        #expect(await failure { try await client.verify(record, at: first.endpoint) } as? PairingError == .notTrusted)
    }
}

@Suite("Host without a network")
struct PairingHostTests {
    @Test("Every invitation is new: random ID and secret, this Mac's identity, a lifetime from the clock")
    func openInvitation() async throws {
        let clock = ManualClock()
        let identity = try DeviceIdentity.ephemeral()
        let host = PairingHost(identity: identity, displayName: "Mac D QA", store: InMemoryPairedDeviceStore(), policy: .test, now: { clock.now })
        let log = EventLog(host.events)

        let first = await host.openInvitation()
        clock.advance(by: 5)
        let second = await host.openInvitation()

        #expect(first.code.invitationID.count == 16)
        #expect(first.code.secret.count == 32)
        #expect(first.code.hostFingerprint == identity.fingerprint)
        #expect(first.expiresAt == ManualClock().now.addingTimeInterval(30))
        #expect(second.expiresAt == first.expiresAt.addingTimeInterval(5))
        #expect(first.code.invitationID != second.code.invitationID)
        #expect(first.code.secret != second.code.secret)
        #expect(PairingCode(string: first.code.stringValue) == first.code)
        #expect(await log.wait { $0.count == 2 ? $0 : nil } == [.invitationChanged(first), .invitationChanged(second)])
    }

    @Test("The default invitation lasts two minutes and a request one minute")
    func standardPolicy() async throws {
        let clock = ManualClock()
        let host = PairingHost(identity: try .ephemeral(), displayName: "Mac", store: InMemoryPairedDeviceStore(), now: { clock.now })
        let invitation = await host.openInvitation()
        #expect(invitation.expiresAt == clock.now.addingTimeInterval(120))
        #expect(PairingPolicy.standard == PairingPolicy(invitationLifetime: 120, approvalTimeout: 60, handshakeTimeout: 10, messageTimeout: 10, maximumConnections: 4))
        // Control and video need two channels; the rest is room for a reconnection.
        #expect(PairingPolicy.standard.maximumChannelsPerDevice == 8)
    }

    @Test("Closing and opening report each change once")
    func invitationEvents() async throws {
        let host = PairingHost(identity: try .ephemeral(), displayName: "Mac", store: InMemoryPairedDeviceStore(), policy: .test)
        let log = EventLog(host.events)
        await host.closeInvitation()
        let invitation = await host.openInvitation()
        await host.closeInvitation()
        await host.closeInvitation()
        #expect(await log.wait { $0.count >= 2 ? $0 : nil } == [.invitationChanged(invitation), .invitationChanged(nil)])
        await settle(.milliseconds(100))
        #expect(log.events.count == 2)
    }

    @Test("Approving or rejecting something unknown does nothing")
    func unknownRequests() async throws {
        let store = InMemoryPairedDeviceStore()
        let host = PairingHost(identity: try .ephemeral(), displayName: "Mac", store: store, policy: .test)
        let log = EventLog(host.events)
        await host.approve(UUID())
        await host.reject(UUID())
        _ = await host.openInvitation()
        await host.approve(UUID())
        await host.reject(UUID())
        await settle(.milliseconds(100))
        #expect(log.events.count == 1)
        #expect(store.devices().isEmpty)
    }

    @Test("The event stream ends when the host is released")
    func eventsFinish() async throws {
        var host: PairingHost? = PairingHost(identity: try .ephemeral(), displayName: "Mac", store: InMemoryPairedDeviceStore(), policy: .test)
        let events = try #require(host?.events)
        let finished = Task { () -> Bool in
            for await _ in events {}
            return true
        }
        _ = await host?.openInvitation()
        host = nil
        #expect(try await withTimeout(5) { await finished.value })
    }
}
