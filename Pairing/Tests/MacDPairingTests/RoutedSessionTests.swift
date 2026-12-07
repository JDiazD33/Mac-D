import Foundation
import Network
import Testing
@testable import MacDPairing

/// Simulates a routed connection without Bonjour or an external VPN account. The phone sees an
/// IPv4 address. A TCP forwarder reaches the Mac over IPv6, adds latency and never terminates TLS.
@Suite("Direct sessions through a separate TCP endpoint")
struct RoutedSessionTests {
    @Test("Pair, reopen by address, transfer control, video and audio, then revoke",
          .enabled(if: hasIPv6Loopback()))
    func routedSession() async throws {
        let mac = try await LoopbackHost.start()
        defer { mac.stop() }
        let channels = ChannelLog(mac.host.channels)
        defer { channels.closeAll() }

        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let relay = try NWListener(using: parameters)
        defer { relay.cancel() }
        relay.newConnectionHandler = { incoming in
            let outgoing = NWConnection(to: mac.ipv6Endpoint, using: .tcp)
            incoming.start(queue: .global())
            outgoing.start(queue: .global())
            forward(from: incoming, to: outgoing)
            forward(from: outgoing, to: incoming)
        }
        let port = try await startListener(relay)
        let address = try #require(DirectAddress("127.0.0.1:\(port.rawValue)"))
        let endpoint = address.endpoint

        let phone = try makeClient()
        let invitation = await mac.host.openInvitation()
        let pairing = startPairing(phone, code: invitation.code, at: endpoint, hostName: "")
        let request = try #require(await mac.log.waitForRequest())
        await mac.host.approve(request.id)
        let record = try await pairing.value
        try await phone.verify(record, at: endpoint)

        let binding = SessionChannelBinding()
        let control = try await phone.openChannel(.controlV3, to: record, at: endpoint)
        let hostControl = try #require(await channels.wait())
        try await binding.offer(control: hostControl)
        async let connecting = SessionChannelBinding.connect(control: control) {
            try await phone.openChannel(.video, to: record, at: endpoint)
        }
        let hostVideo = try #require(await channels.wait(for: 2))
        let host = try await binding.accept(video: hostVideo)
        defer { host.close() }
        let client = try await connecting
        defer { client.close() }

        let audio = try await phone.openChannel(.systemAudio, to: record, at: endpoint)
        let hostAudio = try #require(await channels.wait(for: 3))
        async let accepting = host.bindAudio(hostAudio, as: .host)
        let receiver = try await client.bindAudio(audio, as: .client)
        let sender = try await accepting
        try await transfer(16, from: client.control, to: host.control)
        try await transfer(65_536, from: host.video, to: client.video)
        try await transfer(2_048, from: sender, to: receiver)

        try await mac.host.revoke(phone.identity.fingerprint)
        await expectChannelEnds(control)
        await expectChannelEnds(audio)
        #expect(try await phone.identify(at: endpoint, among: [record]).revokedDevice == record)
        #expect(await openingFailure(of: phone, to: record, at: endpoint) as? PairingError == .notTrusted)
    }

    private func transfer(_ count: Int, from writer: AuthorizedChannelIO, to reader: AuthorizedChannelIO) async throws {
        let payload = Data((0..<count).map { UInt8(truncatingIfNeeded: $0) })
        try await writer.write(payload)
        var received = Data()
        while received.count < count, let part = try await reader.read(timeout: 5) {
            received.append(part)
        }
        #expect(received == payload)
    }
}

private func forward(from source: NWConnection, to destination: NWConnection) {
    source.receive(minimumIncompleteLength: 1, maximumLength: 4096) { bytes, _, done, error in
        guard let bytes, !bytes.isEmpty else {
            source.cancel()
            destination.cancel()
            return
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(45)) {
            destination.send(content: bytes, completion: .contentProcessed { sendError in
                if done || error != nil || sendError != nil {
                    source.cancel()
                    destination.cancel()
                } else {
                    forward(from: source, to: destination)
                }
            })
        }
    }
}
