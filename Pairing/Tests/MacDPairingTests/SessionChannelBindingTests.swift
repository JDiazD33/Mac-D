import CryptoKit
import Foundation
import Testing
@testable import MacDPairing

@Suite("Video and control channel binding", .serialized)
struct SessionChannelBindingTests {
    @Test("All control kinds bind the TLS streams and share a diagnostics ID", arguments: ChannelKind.sessionControlKinds)
    func bindSession(controlKind: ChannelKind) async throws {
        let fixture = try await Fixture.start()
        defer { fixture.stop() }
        let binding = SessionChannelBinding()
        let (phoneControl, macControl) = try await fixture.open(controlKind)
        try await binding.offer(control: macControl)

        async let connecting = SessionChannelBinding.connect(control: phoneControl) {
            try await fixture.openClient(.video)
        }
        let macVideo = try #require(await fixture.log.wait(for: 2))
        let mac = try await binding.accept(video: macVideo)
        let phone = try await connecting
        defer { phone.close() }

        #expect(mac.id == macControl.id)
        #expect(phone.id == phoneControl.id)
        #expect(mac.controlKind == controlKind)
        #expect(phone.controlKind == controlKind)
        #expect(mac.diagnosticsID == phone.diagnosticsID)
        #expect(mac.diagnosticsID.count == 16)
        #expect(mac.peer.fingerprint == fixture.phone.identity.fingerprint)
        #expect(phone.peer.fingerprint == fixture.mac.identity.fingerprint)

        let statuses: [SessionHostStatus] = [
            .controlAvailable, .accessibilityPermissionRequired, .screenRecordingPermissionRequired,
            .screenSharingUnavailable,
        ]
        for status in statuses { try await status.send(on: mac.control) }
        try await phone.control.write(Data([4, 5, 6]))
        try await mac.video.write(Data([7, 8, 9]))
        #expect(try await read(3, from: mac.control) == Data([4, 5, 6]))
        #expect(try await read(3, from: phone.video) == Data([7, 8, 9]))
        for status in statuses {
            #expect(try await SessionHostStatus.read(from: phone.control, timeout: 2) == status)
        }
        try await mac.control.write(Data([0xff]))
        let invalidStatus = await failure { _ = try await SessionHostStatus.read(from: phone.control) }
        #expect(invalidStatus as? PairingError == .protocolViolation)

        await binding.close(sessionID: mac.id)
        await expectChannelEnds(phoneControl)
    }

    @Test("A host that closes an unknown authorized control kind can be retried with legacy control")
    func legacyHostClosesExtendedControl() async throws {
        let fixture = try await Fixture.start()
        defer { fixture.stop() }
        let (extended, macExtended) = try await fixture.open(.controlV2)
        // The old app's route default closes an authorized channel with an unknown kind.
        macExtended.close()
        let error = await failure {
            try await SessionChannelBinding.connect(control: extended, timeout: 2) {
                try await fixture.openClient(.video)
            }.close()
        }
        #expect(error as? SessionChannelBinding.NegotiationError == .unsupportedControlVersion)

        let binding = SessionChannelBinding()
        let (legacy, macLegacy) = try await fixture.open(.control)
        try await binding.offer(control: macLegacy)
        async let connecting = SessionChannelBinding.connect(control: legacy) {
            try await fixture.openClient(.video)
        }
        let macVideo = try #require(await fixture.log.wait(for: 3))
        let mac = try await binding.accept(video: macVideo)
        let phone = try await connecting
        defer { phone.close() }
        #expect(mac.controlKind == .control)
        #expect(phone.controlKind == .control)
        #expect(mac.diagnosticsID == phone.diagnosticsID)
        await binding.close(sessionID: mac.id)
    }

    @Test("The iPhone settles on the newest control kind that both it and the Mac speak", arguments: 0..<4, 0..<4)
    func negotiationSettlesOnTheNewestSharedControlKind(macLevel: Int, phoneLevel: Int) async throws {
        // Level 0 is the original control kind and 3 the newest. A Mac that predates a kind closes
        // that channel before it sends any byte, which is what every older app does with an unknown kind.
        let kinds = Array(ChannelKind.sessionControlKinds.reversed())
        #expect(kinds == [.control, .controlV2, .controlV3, .controlV4])
        let fixture = try await Fixture.start()
        defer { fixture.stop() }
        let binding = SessionChannelBinding()

        var attempts: [ChannelKind] = []
        var settled: BoundSessionChannels?
        for level in stride(from: phoneLevel, through: 0, by: -1) {
            let kind = kinds[level]
            attempts.append(kind)
            let (phoneControl, macControl) = try await fixture.open(kind)
            guard level <= macLevel else {
                macControl.close()
                let error = await failure {
                    try await SessionChannelBinding.connect(control: phoneControl, timeout: 2) {
                        try await fixture.openClient(.video)
                    }.close()
                }
                #expect(error as? SessionChannelBinding.NegotiationError == .unsupportedControlVersion)
                continue
            }
            try await binding.offer(control: macControl)
            let expectedChannels = fixture.log.channels.count + 1
            async let connecting = SessionChannelBinding.connect(control: phoneControl) {
                try await fixture.openClient(.video)
            }
            let macVideo = try #require(await fixture.log.wait(for: expectedChannels))
            let mac = try await binding.accept(video: macVideo)
            settled = try await connecting
            #expect(mac.controlKind == kind)
            #expect(mac.diagnosticsID == settled?.diagnosticsID)
            break
        }
        defer { settled?.close() }

        let expected = min(macLevel, phoneLevel)
        #expect(settled?.controlKind == kinds[expected])
        #expect(attempts == stride(from: phoneLevel, through: expected, by: -1).map { kinds[$0] })
        if let settled { await binding.close(sessionID: settled.id) }
    }

    @Test("A partial offer and an offer timeout do not signal an unsupported control version", arguments: [true, false])
    func extendedOfferFailureDoesNotAllowFallback(truncated: Bool) async throws {
        let fixture = try await Fixture.start()
        defer { fixture.stop() }
        let (phoneControl, macControl) = try await fixture.open(.controlV2)
        if truncated {
            try await AuthorizedChannelIO(macControl).write(Data([10, 20, 30]))
            macControl.close()
        }

        let error = await failure {
            try await SessionChannelBinding.connect(control: phoneControl, timeout: 1) {
                try await fixture.openClient(.video)
            }.close()
        }
        if truncated {
            #expect(error as? PairingError == .connectionFailed("The session channel closed"))
        } else {
            #expect(error as? PairingError == .timedOut)
        }
        #expect(fixture.log.channels.count == 1)
    }

    @Test("The expanded control kinds still require a paired iPhone", arguments: [ChannelKind.controlV2, .controlV3, .controlV4])
    func expandedControlRequiresTrust(kind: ChannelKind) async throws {
        let fixture = try await Fixture.start()
        defer { fixture.stop() }
        let unknown = try makeClient()
        let error = await failure {
            try await fixture.openClient(kind, using: unknown).close()
        }
        #expect(error as? PairingError == .notTrusted)
        #expect(fixture.log.channels.isEmpty)
    }

    @Test("The offer belongs to one peer and one generation, and can be accepted once")
    func rejectIncorrectChannels() async throws {
        let fixture = try await Fixture.start()
        defer { fixture.stop() }
        let binding = SessionChannelBinding()
        let (oldControl, oldMacControl) = try await fixture.open(.control)
        try await binding.offer(control: oldMacControl)
        let oldToken = try await read(16, from: AuthorizedChannelIO(oldControl))
        let (newControl, newMacControl) = try await fixture.open(.controlV2)
        try await binding.offer(control: newMacControl)
        defer { newControl.close() }
        await expectChannelEnds(oldControl)
        let token = try await read(16, from: AuthorizedChannelIO(newControl))
        #expect(token != oldToken)
        await binding.close(sessionID: oldMacControl.id)

        let (foreignVideo, macForeignVideo) = try await fixture.open(.video, using: fixture.otherPhone)
        try await AuthorizedChannelIO(foreignVideo).write(token)
        let foreignError = await failure { _ = try await binding.accept(video: macForeignVideo) }
        #expect(foreignError as? PairingError == .identityMismatch)
        await expectChannelEnds(foreignVideo)

        let (staleVideo, macStaleVideo) = try await fixture.open(.video)
        try await AuthorizedChannelIO(staleVideo).write(oldToken)
        let staleError = await failure { _ = try await binding.accept(video: macStaleVideo) }
        #expect(staleError as? PairingError == .protocolViolation)
        await expectChannelEnds(staleVideo)

        let (phoneVideo, macVideo) = try await fixture.open(.video)
        let video = AuthorizedChannelIO(phoneVideo)
        defer { video.close() }
        try await video.write(token)
        let session = try await binding.accept(video: macVideo)
        #expect(session.id == newMacControl.id)
        #expect(try await read(1, from: video) == Data([1]))

        let (replayedVideo, macReplayedVideo) = try await fixture.open(.video)
        try await AuthorizedChannelIO(replayedVideo).write(token)
        let replayError = await failure { _ = try await binding.accept(video: macReplayedVideo) }
        #expect(replayError as? PairingError == .protocolViolation)
        await expectChannelEnds(replayedVideo)

        let (thirdControl, thirdMacControl) = try await fixture.open(.control)
        let activeError = await failure { try await binding.offer(control: thirdMacControl) }
        #expect(activeError as? PairingError == .hostFailure)
        await expectChannelEnds(thirdControl)
        await binding.close(sessionID: oldMacControl.id)
        try await session.video.write(Data([42]))
        #expect(try await read(1, from: video) == Data([42]))
        await binding.close(sessionID: session.id)
    }

    @Test("A pending offer expires and closes the control channel")
    func expiresOffer() async throws {
        let fixture = try await Fixture.start()
        defer { fixture.stop() }
        let binding = SessionChannelBinding(timeout: 0.3)
        let (phoneControl, macControl) = try await fixture.open(.control)
        try await binding.offer(control: macControl)
        let token = try await read(16, from: AuthorizedChannelIO(phoneControl))
        await expectChannelEnds(phoneControl)

        let (phoneVideo, macVideo) = try await fixture.open(.video)
        try await AuthorizedChannelIO(phoneVideo).write(token)
        let error = await failure { _ = try await binding.accept(video: macVideo) }
        #expect(error as? PairingError == .protocolViolation)
        await expectChannelEnds(phoneVideo)
    }

    @Test("Only one of two concurrent video connections can claim the same offer")
    func onlyOneClaim() async throws {
        let fixture = try await Fixture.start()
        defer { fixture.stop() }
        let binding = SessionChannelBinding()
        let (phoneControl, macControl) = try await fixture.open(.control)
        defer { phoneControl.close() }
        try await binding.offer(control: macControl)
        let token = try await read(16, from: AuthorizedChannelIO(phoneControl))

        let (first, macFirst) = try await fixture.open(.video)
        defer { first.close() }
        let (second, macSecond) = try await fixture.open(.video)
        defer { second.close() }
        try await AuthorizedChannelIO(first).write(token)
        try await AuthorizedChannelIO(second).write(token)

        async let firstClaim = try? binding.accept(video: macFirst)
        async let secondClaim = try? binding.accept(video: macSecond)
        let (firstSession, secondSession) = await (firstClaim, secondClaim)
        #expect([firstSession, secondSession].compactMap { $0 }.count == 1)
        let session = try #require(firstSession ?? secondSession)
        #expect(session.id == macControl.id)

        let winner = firstSession != nil ? first : second
        let loser = firstSession != nil ? second : first
        #expect(try await read(1, from: AuthorizedChannelIO(winner)) == Data([1]))
        await expectChannelEnds(loser)
        await binding.close(sessionID: session.id)
    }

    @Test("The client handles a fragmented offer and retains bytes sent with the acceptance")
    func streamBoundaries() async throws {
        let fixture = try await Fixture.start()
        defer { fixture.stop() }
        let (phoneControl, macControl) = try await fixture.open(.control)
        let control = AuthorizedChannelIO(macControl)
        let token = Data(repeating: 42, count: 16)
        let frame = Data([4, 5, 6])
        async let connecting = SessionChannelBinding.connect(control: phoneControl) {
            try await fixture.openClient(.video)
        }

        try await control.write(Data(token.prefix(5)))
        try await control.write(Data(token.dropFirst(5)))
        let macVideo = try #require(await fixture.log.wait(for: 2))
        let video = AuthorizedChannelIO(macVideo)
        #expect(try await read(16, from: video) == token)
        try await video.write(Data([1]) + frame)

        let session = try await connecting
        defer { session.close() }
        #expect(try await read(frame.count, from: session.video) == frame)
    }

    @Test("The client times out waiting for acceptance and closes both channels")
    func clientTimesOut() async throws {
        let fixture = try await Fixture.start()
        defer { fixture.stop() }
        let (phoneControl, macControl) = try await fixture.open(.control)
        let token = Data(repeating: 42, count: 16)
        try await AuthorizedChannelIO(macControl).write(token)

        let connecting = Task {
            try await SessionChannelBinding.connect(control: phoneControl, timeout: 1) {
                try await fixture.openClient(.video)
            }
        }
        defer { connecting.cancel() }
        let macVideo = try #require(await fixture.log.wait(for: 2))
        #expect(try await read(16, from: AuthorizedChannelIO(macVideo)) == token)
        let error = await failure { try await connecting.value.close() }
        #expect(error as? PairingError == .timedOut)
        await expectChannelEnds(macControl)
        await expectChannelEnds(macVideo)
    }

    @Test("On-demand audio can be muted, retried and revoked without reopening the session")
    func audioLifecycle() async throws {
        let fixture = try await Fixture.start()
        defer { fixture.stop() }
        let binding = SessionChannelBinding()
        let (phoneControl, macControl) = try await fixture.open(.controlV2)
        try await binding.offer(control: macControl)
        async let connecting = SessionChannelBinding.connect(control: phoneControl) {
            try await fixture.openClient(.video)
        }
        let macVideo = try #require(await fixture.log.wait(for: 2))
        let mac = try await binding.accept(video: macVideo)
        let phone = try await connecting
        defer { phone.close() }
        #expect(fixture.log.channels.map(\.kind) == [.controlV2, .video])

        let (foreignPhone, foreignMac) = try await fixture.open(.systemAudio, using: fixture.otherPhone)
        #expect(await failure { _ = try await mac.bindAudio(foreignMac, as: .host) } as? PairingError == .identityMismatch)
        await expectChannelEnds(foreignPhone)

        let (firstPhone, firstMac) = try await fixture.open(.systemAudio)
        async let acceptingFirst = mac.bindAudio(firstMac, as: .host)
        let firstClient = try await phone.bindAudio(firstPhone, as: .client)
        let firstHost = try await acceptingFirst
        try await firstHost.write(Data([7]))
        #expect(try await read(1, from: firstClient) == Data([7]))
        phone.closeAudio()
        await expectChannelEnds(firstMac)
        mac.closeAudio(firstHost)
        try await mac.video.write(Data([8]))
        #expect(try await read(1, from: phone.video) == Data([8]))
        try await phone.control.write(Data([9]))
        #expect(try await read(1, from: mac.control) == Data([9]))

        let (nextPhone, nextMac) = try await fixture.open(.systemAudio)
        async let acceptingNext = mac.bindAudio(nextMac, as: .host)
        let secondClient = try await phone.bindAudio(nextPhone, as: .client)
        let secondHost = try await acceptingNext
        mac.closeAudio(firstHost)
        try await secondHost.write(Data([10]))
        #expect(try await read(1, from: secondClient) == Data([10]))

        try await fixture.mac.host.revoke(fixture.phone.identity.fingerprint)
        await expectChannelEnds(nextPhone)
        await expectChannelEnds(phoneControl)
        await binding.close(sessionID: mac.id)
    }

    @Test("Audio offers reject replay and a previous session secret, and session close interrupts negotiation")
    func audioOffers() async throws {
        let fixture = try await Fixture.start()
        defer { fixture.stop() }
        let binding = SessionChannelBinding()
        let (phoneControl, macControl) = try await fixture.open(.controlV2)
        try await binding.offer(control: macControl)
        let token = try await read(16, from: AuthorizedChannelIO(phoneControl))
        let (phoneVideo, macVideo) = try await fixture.open(.video)
        let video = AuthorizedChannelIO(phoneVideo)
        try await video.write(token)
        let mac = try await binding.accept(video: macVideo)
        #expect(try await read(1, from: video) == Data([1]))

        let (first, macFirst) = try await fixture.open(.systemAudio)
        async let accepting = mac.bindAudio(macFirst, as: .host)
        let firstIO = AuthorizedChannelIO(first)
        let challenge = try await read(32, from: firstIO)
        let proof = Data(HMAC<SHA256>.authenticationCode(for: challenge, using: SymmetricKey(data: token)))
        try await firstIO.write(proof)
        let bound = try await accepting
        #expect(try await read(1, from: firstIO) == Data([1]))
        mac.closeAudio(bound)
        firstIO.close()

        for replay in [true, false] {
            let (next, macNext) = try await fixture.open(.systemAudio)
            async let rejecting = failure { _ = try await mac.bindAudio(macNext, as: .host) }
            let nextIO = AuthorizedChannelIO(next)
            let fresh = try await read(32, from: nextIO)
            #expect(fresh != challenge)
            let wrongKey = SymmetricKey(size: .bits128)
            try await nextIO.write(replay ? proof : Data(HMAC<SHA256>.authenticationCode(for: fresh, using: wrongKey)))
            #expect(await rejecting as? PairingError == .protocolViolation)
            await expectChannelEnds(next)
        }
        let (pending, macPending) = try await fixture.open(.systemAudio)
        async let interrupted = failure { _ = try await mac.bindAudio(macPending, as: .host) }
        _ = try await read(32, from: AuthorizedChannelIO(pending))
        await binding.close(sessionID: mac.id)
        #expect(await interrupted != nil)
        await expectChannelEnds(pending)
        let (late, macLate) = try await fixture.open(.systemAudio)
        #expect(await failure { _ = try await mac.bindAudio(macLate, as: .host) } as? PairingError == .protocolViolation)
        await expectChannelEnds(late)
    }

    private func read(_ count: Int, from channel: AuthorizedChannelIO) async throws -> Data {
        try await withTimeout(3) {
            var bytes = Data()
            while bytes.count < count {
                let chunk = try #require(try await channel.read(maximumLength: count - bytes.count))
                bytes.append(chunk)
            }
            return bytes
        }
    }

    private struct Fixture: Sendable {
        let mac: LoopbackHost
        let log: ChannelLog
        let phone: PairingClient
        let otherPhone: PairingClient

        static func start() async throws -> Fixture {
            let phone = try makeClient()
            let otherPhone = try makeClient()
            let peers = [pairedRecord(of: phone.identity), pairedRecord(of: otherPhone.identity)]
            let mac = try await LoopbackHost.start(store: InMemoryPairedDeviceStore(peers))
            return Fixture(mac: mac, log: ChannelLog(mac.host.channels), phone: phone, otherPhone: otherPhone)
        }

        func openClient(_ kind: ChannelKind, using client: PairingClient? = nil) async throws -> AuthorizedChannel {
            try await (client ?? phone).openChannel(kind, to: pairedRecord(of: mac.identity), at: mac.endpoint)
        }

        func open(_ kind: ChannelKind, using client: PairingClient? = nil) async throws -> (AuthorizedChannel, AuthorizedChannel) {
            let number = log.channels.count + 1
            let phoneChannel = try await openClient(kind, using: client)
            do {
                let macChannel = try #require(await log.wait(for: number))
                return (phoneChannel, macChannel)
            } catch {
                phoneChannel.close()
                throw error
            }
        }

        func stop() {
            log.closeAll()
            mac.stop()
        }
    }
}
