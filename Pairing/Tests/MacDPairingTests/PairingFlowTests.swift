import CryptoKit
import Foundation
import Network
import Security
import Synchronization
import Testing
@testable import MacDPairing

/// The whole protocol over real TLS 1.3 on the loopback interface, with a real host and a real client.
@Suite("Pairing over TLS", .serialized)
struct PairingFlowTests {
    // MARK: Approval

    @Test("An approved request registers both identities, and both screens showed the same code")
    func approvedRequest() async throws {
        let macConfiguration = uniqueKeychainConfiguration()
        let phoneConfiguration = uniqueKeychainConfiguration()
        defer {
            cleanUp(macConfiguration)
            cleanUp(phoneConfiguration)
        }
        let macIdentity = try KeychainIdentityStore(configuration: macConfiguration).loadOrCreate(commonName: "Mac D QA")
        let phoneIdentity = try KeychainIdentityStore(configuration: phoneConfiguration).loadOrCreate(commonName: "iPhone")
        let macStore = KeychainPairedDeviceStore(configuration: macConfiguration)
        let phoneStore = KeychainPairedDeviceStore(configuration: phoneConfiguration)

        let mac = try await LoopbackHost.start(identity: macIdentity, store: macStore)
        defer { mac.stop() }
        let phone = PairingClient(identity: phoneIdentity, deviceName: "iPhone de Ana", policy: .test)

        let invitation = await mac.host.openInvitation()
        let shown = Shown()
        let pairing = startPairing(phone, code: invitation.code, at: mac.endpoint, shown: shown)

        let request = try #require(await mac.log.waitForRequest())
        #expect(request.deviceName == "iPhone de Ana")
        #expect(request.fingerprint == phoneIdentity.fingerprint)
        let phoneCode = try #require(await eventually { shown.code })
        #expect(phoneCode == request.verificationCode)
        #expect(phoneCode.digits == request.verificationCode.digits)
        // Nothing is stored before the person answers.
        #expect(try macStore.devices().isEmpty)

        await mac.host.approve(request.id)
        let macRecord = try await pairing.value
        #expect(macRecord.fingerprint == macIdentity.fingerprint)
        #expect(macRecord.name == "Mac D QA")
        try phoneStore.save(macRecord)

        let phoneRecord = try #require(try macStore.device(with: phoneIdentity.fingerprint))
        #expect(phoneRecord.name == "iPhone de Ana")
        #expect(abs(phoneRecord.pairedAt.timeIntervalSinceNow) < 30)
        #expect(try phoneStore.device(with: macIdentity.fingerprint) == macRecord)
        #expect(try macStore.devices() == [phoneRecord])
        #expect(shown.calls == 1)

        let outcome = try #require(await mac.log.waitForOutcome(of: request))
        #expect(outcome == .approved(phoneRecord))
        #expect(mac.log.events == [
            .invitationChanged(invitation),
            .invitationChanged(nil),
            .requestReceived(request),
            .requestFinished(request.id, .approved(phoneRecord))
        ])

        // Both ends know each other now, so reconnecting needs no new code.
        try await phone.verify(macRecord, at: mac.endpoint)
        #expect(await mac.log.waitFor(.deviceVerified(phoneRecord)))
    }

    @Test("A rejected request stores nothing on either side")
    func rejectedRequest() async throws {
        let macStore = InMemoryPairedDeviceStore()
        let mac = try await LoopbackHost.start(store: macStore)
        defer { mac.stop() }
        let phone = try makeClient()
        let invitation = await mac.host.openInvitation()
        let pairing = startPairing(phone, code: invitation.code, at: mac.endpoint)

        let request = try #require(await mac.log.waitForRequest())
        await mac.host.reject(request.id)
        #expect(await failure(of: pairing) as? PairingError == .rejected)
        #expect(await mac.log.waitForOutcome(of: request) == .rejected)
        #expect(macStore.devices().isEmpty)

        // The phone is not trusted, and the code is gone.
        let record = pairedRecord(of: mac.identity)
        #expect(await failure { try await phone.verify(record, at: mac.endpoint) } as? PairingError == .notTrusted)
        #expect(await failure(of: startPairing(phone, code: invitation.code, at: mac.endpoint)) as? PairingError == .alreadyUsed)
    }

    @Test("The names are cleaned before they reach the prompt and the store")
    func namesAreSanitized() async throws {
        let macStore = InMemoryPairedDeviceStore()
        let mac = try await LoopbackHost.start(store: macStore)
        defer { mac.stop() }
        let phone = try makeClient(name: "  iPhone\nde\u{202E} Ana  ")
        let invitation = await mac.host.openInvitation()
        let pairing = startPairing(phone, code: invitation.code, at: mac.endpoint, hostName: "  Mac\tde Ana \n")
        let request = try #require(await mac.log.waitForRequest())
        #expect(request.deviceName == "iPhonede Ana")
        await mac.host.approve(request.id)
        let record = try await pairing.value
        #expect(record.name == "Macde Ana")
        #expect(macStore.devices().map(\.name) == ["iPhonede Ana"])
    }

    @Test("The phone names the Mac after the host when it has no name of its own")
    func hostNameFallback() async throws {
        let mac = try await LoopbackHost.start(displayName: "Mac de Ana")
        defer { mac.stop() }
        let phone = try makeClient()
        let invitation = await mac.host.openInvitation()
        let pairing = startPairing(phone, code: invitation.code, at: mac.endpoint, hostName: "   ")
        let request = try #require(await mac.log.waitForRequest())
        await mac.host.approve(request.id)
        #expect(try await pairing.value.name == "Mac de Ana")
    }

    @Test("The Mac answers with its display name, and a new name takes effect for the next answer")
    func displayName() async throws {
        let mac = try await LoopbackHost.start(displayName: "Mac de Ana")
        defer { mac.stop() }
        let identity = try DeviceIdentity.ephemeral()
        let verify = PairingWire.ClientMessage(purpose: .verify, deviceName: "iPhone")

        let first = try await openRawConnection(to: mac.endpoint, expecting: mac.identity.fingerprint, as: identity)
        #expect(try await exchange(first, verify) == PairingWire.HostReply(status: .notTrusted, hostName: "Mac de Ana"))
        first.cancel()

        await mac.host.setDisplayName("Otro nombre")
        let second = try await openRawConnection(to: mac.endpoint, expecting: mac.identity.fingerprint, as: identity)
        #expect(try await exchange(second, verify) == PairingWire.HostReply(status: .notTrusted, hostName: "Otro nombre"))
        second.cancel()
    }

    // MARK: Expiry and reuse

    @Test("An expired invitation is rejected without bothering the person")
    func expiredInvitation() async throws {
        let mac = try await LoopbackHost.start(policy: PairingPolicy.test.with(invitationLifetime: 0.2))
        defer { mac.stop() }
        let phone = try makeClient()
        let invitation = await mac.host.openInvitation()
        // The host retires the code by itself when its time is up.
        #expect(await mac.log.waitFor(.invitationChanged(nil)))

        let pairing = startPairing(phone, code: invitation.code, at: mac.endpoint)
        #expect(await failure(of: pairing) as? PairingError == .expired)
        #expect(await mac.log.waitFor(.attemptRejected(.expired)))
        #expect(mac.log.events.compactMap(\.receivedRequest).isEmpty)
    }

    @Test("A code is expired by the clock even before the host's timer fires")
    func expiredByClock() async throws {
        let clock = ManualClock()
        let mac = try await LoopbackHost.start(now: { clock.now })
        defer { mac.stop() }
        let phone = try makeClient()
        let invitation = await mac.host.openInvitation()
        #expect(invitation.expiresAt == clock.now.addingTimeInterval(30))

        clock.advance(by: 31)
        #expect(await failure(of: startPairing(phone, code: invitation.code, at: mac.endpoint)) as? PairingError == .expired)
        #expect(await mac.log.waitFor(.attemptRejected(.expired)))
        #expect(await mac.log.waitFor(.invitationChanged(nil)))
        #expect(mac.log.events.compactMap(\.receivedRequest).isEmpty)
    }

    @Test("A used code is already used, even for a different iPhone identity")
    func reusedCode() async throws {
        let mac = try await LoopbackHost.start()
        defer { mac.stop() }
        let first = try makeClient(name: "Primer iPhone")
        let second = try makeClient(name: "Otro iPhone")
        let invitation = await mac.host.openInvitation()

        let pairing = startPairing(first, code: invitation.code, at: mac.endpoint)
        let request = try #require(await mac.log.waitForRequest())
        await mac.host.reject(request.id)
        #expect(await failure(of: pairing) as? PairingError == .rejected)

        #expect(await failure(of: startPairing(second, code: invitation.code, at: mac.endpoint)) as? PairingError == .alreadyUsed)
        #expect(await failure(of: startPairing(first, code: invitation.code, at: mac.endpoint)) as? PairingError == .alreadyUsed)
        #expect(await mac.log.waitFor(.attemptRejected(.alreadyUsed)))
        #expect(mac.log.events.compactMap(\.receivedRequest) == [request])
    }

    @Test("A code is already used while the first request still waits, and approving later still works")
    func reusedWhileWaiting() async throws {
        let macStore = InMemoryPairedDeviceStore()
        let mac = try await LoopbackHost.start(store: macStore)
        defer { mac.stop() }
        let first = try makeClient(name: "Primer iPhone")
        let intruder = try makeClient(name: "Intruso")
        let invitation = await mac.host.openInvitation()

        let pairing = startPairing(first, code: invitation.code, at: mac.endpoint)
        let request = try #require(await mac.log.waitForRequest())
        #expect(await failure(of: startPairing(intruder, code: invitation.code, at: mac.endpoint)) as? PairingError == .alreadyUsed)

        await mac.host.approve(request.id)
        _ = try await pairing.value
        #expect(macStore.devices().map(\.name) == ["Primer iPhone"])
    }

    @Test("A request nobody answers expires, and approving afterwards stores nothing")
    func approvalTimeout() async throws {
        let macStore = InMemoryPairedDeviceStore()
        let mac = try await LoopbackHost.start(store: macStore, policy: PairingPolicy.test.with(approvalTimeout: 0.3))
        defer { mac.stop() }
        let phone = try makeClient()
        let invitation = await mac.host.openInvitation()
        let started = ContinuousClock.now
        let pairing = startPairing(phone, code: invitation.code, at: mac.endpoint)

        let request = try #require(await mac.log.waitForRequest())
        #expect(await failure(of: pairing) as? PairingError == .expired)
        #expect(await mac.log.waitForOutcome(of: request) == .expired)
        #expect(ContinuousClock.now - started >= .milliseconds(300))

        let eventCount = mac.log.events.count
        await mac.host.approve(request.id)
        await settle()
        #expect(macStore.devices().isEmpty)
        #expect(mac.log.events.count == eventCount)
    }

    @Test("Approving after the deadline passed by the clock is expired and stores nothing")
    func approvingTooLate() async throws {
        let clock = ManualClock()
        let macStore = InMemoryPairedDeviceStore()
        let mac = try await LoopbackHost.start(store: macStore, now: { clock.now })
        defer { mac.stop() }
        let phone = try makeClient()
        let invitation = await mac.host.openInvitation()
        let pairing = startPairing(phone, code: invitation.code, at: mac.endpoint)

        let request = try #require(await mac.log.waitForRequest())
        clock.advance(by: 11)
        await mac.host.approve(request.id)
        #expect(await failure(of: pairing) as? PairingError == .expired)
        #expect(await mac.log.waitForOutcome(of: request) == .expired)
        #expect(macStore.devices().isEmpty)
    }

    // MARK: Invalid attempts

    @Test("A wrong secret is invalid and still uses the code up")
    func wrongSecret() async throws {
        let mac = try await LoopbackHost.start()
        defer { mac.stop() }
        let phone = try makeClient()
        let invitation = await mac.host.openInvitation()
        let forged = PairingCode(
            invitationID: invitation.code.invitationID,
            secret: SecureRandom.data(count: 32),
            hostFingerprint: mac.identity.fingerprint
        )

        #expect(await failure(of: startPairing(phone, code: forged, at: mac.endpoint)) as? PairingError == .invalidCode)
        #expect(await mac.log.waitFor(.attemptRejected(.invalid)))
        #expect(await mac.log.waitFor(.invitationChanged(nil)))
        #expect(await failure(of: startPairing(phone, code: invitation.code, at: mac.endpoint)) as? PairingError == .alreadyUsed)
        #expect(mac.log.events.compactMap(\.receivedRequest).isEmpty)
    }

    @Test("An unknown invitation is invalid and leaves the real code usable")
    func unknownInvitation() async throws {
        let macStore = InMemoryPairedDeviceStore()
        let mac = try await LoopbackHost.start(store: macStore)
        defer { mac.stop() }
        let phone = try makeClient()
        let invitation = await mac.host.openInvitation()

        let stranger = randomCode(for: mac.identity.fingerprint)
        #expect(await failure(of: startPairing(phone, code: stranger, at: mac.endpoint)) as? PairingError == .invalidCode)
        #expect(await mac.log.waitFor(.attemptRejected(.invalid)))

        let pairing = startPairing(phone, code: invitation.code, at: mac.endpoint)
        let request = try #require(await mac.log.waitForRequest())
        await mac.host.approve(request.id)
        _ = try await pairing.value
        #expect(macStore.devices().count == 1)
    }

    @Test("Without any invitation every attempt is invalid")
    func noInvitation() async throws {
        let mac = try await LoopbackHost.start()
        defer { mac.stop() }
        let phone = try makeClient()
        let code = randomCode(for: mac.identity.fingerprint)
        #expect(await failure(of: startPairing(phone, code: code, at: mac.endpoint)) as? PairingError == .invalidCode)
        #expect(await mac.log.waitFor(.attemptRejected(.invalid)))
    }

    @Test("A request without a proof is invalid and uses the code up")
    func missingProof() async throws {
        let mac = try await LoopbackHost.start()
        defer { mac.stop() }
        let invitation = await mac.host.openInvitation()
        let raw = try await openRawConnection(to: mac.endpoint, expecting: mac.identity.fingerprint, as: .ephemeral())
        defer { raw.cancel() }

        let message = PairingWire.ClientMessage(purpose: .pair, deviceName: "iPhone", invitationID: invitation.code.invitationID, proof: nil)
        #expect(try await exchange(raw, message).status == .invalid)
        #expect(await mac.log.waitFor(.attemptRejected(.invalid)))
        #expect(await mac.log.waitFor(.invitationChanged(nil)))
    }

    // MARK: Replacing and closing

    @Test("Closing the invitation while a request waits rejects it")
    func closingWhileWaiting() async throws {
        let macStore = InMemoryPairedDeviceStore()
        let mac = try await LoopbackHost.start(store: macStore)
        defer { mac.stop() }
        let phone = try makeClient()
        let invitation = await mac.host.openInvitation()
        let pairing = startPairing(phone, code: invitation.code, at: mac.endpoint)

        let request = try #require(await mac.log.waitForRequest())
        await mac.host.closeInvitation()
        #expect(await failure(of: pairing) as? PairingError == .rejected)
        #expect(await mac.log.waitForOutcome(of: request) == .rejected)

        await mac.host.approve(request.id)
        await settle()
        #expect(macStore.devices().isEmpty)
    }

    @Test("Closing an unused invitation retires it as expired")
    func closingUnused() async throws {
        let mac = try await LoopbackHost.start()
        defer { mac.stop() }
        let phone = try makeClient()
        let invitation = await mac.host.openInvitation()
        await mac.host.closeInvitation()
        #expect(await mac.log.waitFor(.invitationChanged(nil)))

        #expect(await failure(of: startPairing(phone, code: invitation.code, at: mac.endpoint)) as? PairingError == .expired)
        #expect(await mac.log.waitFor(.attemptRejected(.expired)))
        // Closing again changes nothing.
        let count = mac.log.events.count
        await mac.host.closeInvitation()
        await settle(.milliseconds(100))
        #expect(mac.log.events.count == count)
    }

    @Test("Opening a new invitation while a request waits rejects it, and the new code works")
    func replacingWhileWaiting() async throws {
        let macStore = InMemoryPairedDeviceStore()
        let mac = try await LoopbackHost.start(store: macStore)
        defer { mac.stop() }
        let first = try makeClient(name: "Primer iPhone")
        let second = try makeClient(name: "Segundo iPhone")
        let oldInvitation = await mac.host.openInvitation()
        let pairing = startPairing(first, code: oldInvitation.code, at: mac.endpoint)

        let request = try #require(await mac.log.waitForRequest())
        let newInvitation = await mac.host.openInvitation()
        #expect(newInvitation.code != oldInvitation.code)
        #expect(await failure(of: pairing) as? PairingError == .rejected)
        #expect(await mac.log.waitForOutcome(of: request) == .rejected)

        let retry = startPairing(second, code: newInvitation.code, at: mac.endpoint)
        let secondRequest = try #require(await mac.log.wait { $0.compactMap(\.receivedRequest).dropFirst().first })
        await mac.host.approve(secondRequest.id)
        _ = try await retry.value
        #expect(macStore.devices().map(\.name) == ["Segundo iPhone"])
        // The old code was used by the request that was dropped, so it stays used.
        #expect(await failure(of: startPairing(first, code: oldInvitation.code, at: mac.endpoint)) as? PairingError == .alreadyUsed)
    }

    @Test("Opening a new invitation retires a code nobody used as expired")
    func replacingUnusedInvitation() async throws {
        let mac = try await LoopbackHost.start()
        defer { mac.stop() }
        let phone = try makeClient()
        let oldInvitation = await mac.host.openInvitation()
        let newInvitation = await mac.host.openInvitation()
        #expect(oldInvitation.code.invitationID != newInvitation.code.invitationID)
        #expect(await mac.log.waitFor(.invitationChanged(newInvitation)))

        #expect(await failure(of: startPairing(phone, code: oldInvitation.code, at: mac.endpoint)) as? PairingError == .expired)
        let pairing = startPairing(phone, code: newInvitation.code, at: mac.endpoint)
        let request = try #require(await mac.log.waitForRequest())
        await mac.host.approve(request.id)
        _ = try await pairing.value
    }

    // MARK: The phone leaves

    @Test("A phone that cancels while waiting is reported as cancelled, and a later approval stores nothing")
    func phoneCancels() async throws {
        let macStore = InMemoryPairedDeviceStore()
        let mac = try await LoopbackHost.start(store: macStore)
        defer { mac.stop() }
        let phone = try makeClient()
        let invitation = await mac.host.openInvitation()
        let shown = Shown()
        let pairing = startPairing(phone, code: invitation.code, at: mac.endpoint, shown: shown)

        let request = try #require(await mac.log.waitForRequest())
        #expect(await eventually { shown.code } != nil)
        let cancelledAt = ContinuousClock.now
        pairing.cancel()
        #expect(await failure(of: pairing) is CancellationError)
        #expect(ContinuousClock.now - cancelledAt < .seconds(2))

        #expect(await mac.log.waitForOutcome(of: request) == .cancelled)
        await mac.host.approve(request.id)
        await settle()
        #expect(macStore.devices().isEmpty)
        #expect(mac.log.events.last == .requestFinished(request.id, .cancelled))
        #expect(await eventually { mac.host.connectionCount == 0 ? true : nil } == true)
    }

    @Test("A phone that sends anything more while waiting leaves its request cancelled")
    func phoneMisbehavesWhileWaiting() async throws {
        let macStore = InMemoryPairedDeviceStore()
        let mac = try await LoopbackHost.start(store: macStore)
        defer { mac.stop() }
        let invitation = await mac.host.openInvitation()
        let identity = try DeviceIdentity.ephemeral()
        let raw = try await openRawConnection(to: mac.endpoint, expecting: mac.identity.fingerprint, as: identity)
        defer { raw.cancel() }

        let message = PairingWire.ClientMessage(
            purpose: .pair,
            deviceName: "iPhone",
            invitationID: invitation.code.invitationID,
            proof: PairingProof.make(
                secret: invitation.code.secret,
                invitationID: invitation.code.invitationID,
                hostFingerprint: mac.identity.fingerprint,
                clientFingerprint: identity.fingerprint
            )
        )
        #expect(try await exchange(raw, message).status == .awaitingApproval)
        let request = try #require(await mac.log.waitForRequest())

        try await raw.send(PairingWire.payload(of: message), timeout: 5)
        #expect(await mac.log.waitForOutcome(of: request) == .cancelled)
        await expectClosedByPeer(raw)
        await mac.host.approve(request.id)
        await settle(.milliseconds(100))
        #expect(macStore.devices().isEmpty)
    }

    // MARK: Identity checks

    @Test("A Mac with the same name and another identity is refused for pairing, and receives nothing")
    func impostorPairing() async throws {
        let realStore = InMemoryPairedDeviceStore()
        let real = try await LoopbackHost.start(displayName: "Mac D QA", store: realStore)
        let impostor = try await LoopbackHost.start(displayName: "Mac D QA")
        defer {
            real.stop()
            impostor.stop()
        }
        #expect(real.identity.fingerprint != impostor.identity.fingerprint)
        let phone = try makeClient()
        let invitation = await real.host.openInvitation()
        let impostorInvitation = await impostor.host.openInvitation()

        // The phone holds the real code but reaches the impostor.
        #expect(await failure(of: startPairing(phone, code: invitation.code, at: impostor.endpoint)) as? PairingError == .identityMismatch)
        await settle()
        #expect(impostor.log.events == [.invitationChanged(impostorInvitation)])
        #expect(real.log.events == [.invitationChanged(invitation)])

        // The code was not burned: the real Mac still accepts it.
        let pairing = startPairing(phone, code: invitation.code, at: real.endpoint)
        let request = try #require(await real.log.waitForRequest())
        await real.host.approve(request.id)
        #expect(try await pairing.value.fingerprint == real.identity.fingerprint)
        #expect(realStore.devices().count == 1)
    }

    @Test("A Mac with the same name and another identity is refused for verification, and receives nothing")
    func impostorVerification() async throws {
        let phoneIdentity = try DeviceIdentity.ephemeral()
        let real = try await LoopbackHost.start(displayName: "Mac D QA", store: InMemoryPairedDeviceStore([
            PairedDevice(fingerprint: phoneIdentity.fingerprint, name: "iPhone", pairedAt: Date())
        ]))
        let impostor = try await LoopbackHost.start(displayName: "Mac D QA", store: InMemoryPairedDeviceStore([
            PairedDevice(fingerprint: phoneIdentity.fingerprint, name: "iPhone", pairedAt: Date())
        ]))
        defer {
            real.stop()
            impostor.stop()
        }
        let phone = PairingClient(identity: phoneIdentity, deviceName: "iPhone", policy: .test)
        let record = pairedRecord(of: real.identity)

        #expect(await failure { try await phone.verify(record, at: impostor.endpoint) } as? PairingError == .identityMismatch)
        await settle()
        #expect(impostor.log.events.isEmpty)

        try await phone.verify(record, at: real.endpoint)
        let verified = try #require(await real.log.wait { $0.compactMap(\.verifiedDevice).first })
        #expect(verified.fingerprint == phoneIdentity.fingerprint)
        #expect(verified.name == "iPhone")
    }

    @Test("An iPhone that was never paired is not trusted")
    func unpairedVerification() async throws {
        let mac = try await LoopbackHost.start()
        defer { mac.stop() }
        let phone = try makeClient()
        let record = pairedRecord(of: mac.identity)
        #expect(await failure { try await phone.verify(record, at: mac.endpoint) } as? PairingError == .notTrusted)
        await settle(.milliseconds(100))
        #expect(mac.log.events.isEmpty)
    }

    @Test("Verification stops working as soon as the Mac forgets the iPhone")
    func verificationAfterRevocation() async throws {
        let macStore = InMemoryPairedDeviceStore()
        let mac = try await LoopbackHost.start(store: macStore)
        defer { mac.stop() }
        let phone = try makeClient()
        let invitation = await mac.host.openInvitation()
        let pairing = startPairing(phone, code: invitation.code, at: mac.endpoint)
        let request = try #require(await mac.log.waitForRequest())
        await mac.host.approve(request.id)
        let record = try await pairing.value

        try await phone.verify(record, at: mac.endpoint)
        macStore.remove(phone.identity.fingerprint)
        #expect(await failure { try await phone.verify(record, at: mac.endpoint) } as? PairingError == .notTrusted)
    }

    @Test("A paired iPhone that is verified under another identity is not trusted")
    func verificationBindsToIdentity() async throws {
        let macStore = InMemoryPairedDeviceStore()
        let mac = try await LoopbackHost.start(store: macStore)
        defer { mac.stop() }
        let phone = try makeClient()
        let invitation = await mac.host.openInvitation()
        let pairing = startPairing(phone, code: invitation.code, at: mac.endpoint)
        let request = try #require(await mac.log.waitForRequest())
        await mac.host.approve(request.id)
        let record = try await pairing.value

        let sameName = try makeClient(name: "iPhone de Ana")
        #expect(await failure { try await sameName.verify(record, at: mac.endpoint) } as? PairingError == .notTrusted)
    }

    @Test("Both devices can restart with new certificates: the identity is the key, not the certificate")
    func restartKeepsIdentity() async throws {
        let macKey = P256.Signing.PrivateKey()
        let phoneKey = P256.Signing.PrivateKey()
        let macStore = InMemoryPairedDeviceStore()
        let firstMac = try await LoopbackHost.start(identity: DeviceIdentity(privateKey: macKey), store: macStore)
        defer { firstMac.stop() }
        let firstPhone = PairingClient(identity: try DeviceIdentity(privateKey: phoneKey), deviceName: "iPhone de Ana", policy: .test)

        let invitation = await firstMac.host.openInvitation()
        let pairing = startPairing(firstPhone, code: invitation.code, at: firstMac.endpoint)
        let request = try #require(await firstMac.log.waitForRequest())
        await firstMac.host.approve(request.id)
        let record = try await pairing.value

        // New launch: same keys, new certificates, a new listener on another port.
        let secondMac = try await LoopbackHost.start(identity: DeviceIdentity(privateKey: macKey), store: macStore)
        defer { secondMac.stop() }
        let secondPhone = PairingClient(identity: try DeviceIdentity(privateKey: phoneKey), deviceName: "iPhone de Ana", policy: .test)
        #expect(secondMac.identity.fingerprint == firstMac.identity.fingerprint)
        #expect(SecCertificateCopyData(secondMac.identity.certificate) as Data != SecCertificateCopyData(firstMac.identity.certificate) as Data)

        try await secondPhone.verify(record, at: secondMac.endpoint)
        #expect(await secondMac.log.wait { $0.compactMap(\.verifiedDevice).first?.fingerprint } == secondPhone.identity.fingerprint)
    }

    @Test("Pairing the same iPhone again replaces its record instead of adding another")
    func pairingAgain() async throws {
        let macStore = InMemoryPairedDeviceStore()
        let mac = try await LoopbackHost.start(store: macStore)
        defer { mac.stop() }
        let phoneIdentity = try DeviceIdentity.ephemeral()

        for name in ["Antes", "Después"] {
            let phone = PairingClient(identity: phoneIdentity, deviceName: name, policy: .test)
            let invitation = await mac.host.openInvitation()
            let pairing = startPairing(phone, code: invitation.code, at: mac.endpoint)
            let request = try #require(await mac.log.wait { $0.compactMap(\.receivedRequest).last(where: { $0.deviceName == name }) })
            await mac.host.approve(request.id)
            _ = try await pairing.value
        }
        #expect(macStore.devices().map(\.name) == ["Después"])
        #expect(macStore.devices().map(\.fingerprint) == [phoneIdentity.fingerprint])
    }

    // MARK: Failures

    @Test("When the Mac cannot save the pairing, both sides learn that it failed")
    func saveFailure() async throws {
        let mac = try await LoopbackHost.start(store: SaveFailingStore())
        defer { mac.stop() }
        let phone = try makeClient()
        let invitation = await mac.host.openInvitation()
        let pairing = startPairing(phone, code: invitation.code, at: mac.endpoint)

        let request = try #require(await mac.log.waitForRequest())
        await mac.host.approve(request.id)
        #expect(await failure(of: pairing) as? PairingError == .hostFailure)
        #expect(await mac.log.waitForOutcome(of: request) == .failed)
    }

    @Test("When the Mac cannot read its store, verification fails instead of claiming the iPhone is unknown")
    func readFailure() async throws {
        let mac = try await LoopbackHost.start(store: ReadFailingStore())
        defer { mac.stop() }
        let phone = try makeClient()
        let record = pairedRecord(of: mac.identity)
        #expect(await failure { try await phone.verify(record, at: mac.endpoint) } as? PairingError == .hostFailure)
        #expect(mac.log.events.isEmpty)
    }

    // MARK: Limits and hostile peers

    @Test("Connections beyond the limit are closed, and the slot frees up when one ends")
    func connectionLimit() async throws {
        let mac = try await LoopbackHost.start(policy: PairingPolicy.test.with(maximumConnections: 1))
        defer { mac.stop() }
        let idle = try await openRawConnection(to: mac.endpoint, expecting: mac.identity.fingerprint, as: .ephemeral())
        defer { idle.cancel() }
        #expect(await eventually { mac.host.connectionCount == 1 ? true : nil } == true)

        let phone = try makeClient()
        let record = pairedRecord(of: mac.identity)
        let error = await failure { try await phone.verify(record, at: mac.endpoint) }
        guard case .connectionFailed? = error as? PairingError else {
            Issue.record("Expected a failed connection, got \(String(describing: error))")
            return
        }
        #expect(mac.host.connectionCount == 1)

        idle.cancel()
        #expect(await eventually { mac.host.connectionCount == 0 ? true : nil } == true)
        #expect(await failure { try await phone.verify(record, at: mac.endpoint) } as? PairingError == .notTrusted)
    }

    @Test("Slow or silent peers are disconnected: no first message")
    func silentAfterHandshake() async throws {
        let mac = try await LoopbackHost.start(policy: PairingPolicy.test.with(messageTimeout: 0.3))
        defer { mac.stop() }
        let raw = try await openRawConnection(to: mac.endpoint, expecting: mac.identity.fingerprint, as: .ephemeral())
        defer { raw.cancel() }
        let started = ContinuousClock.now
        await expectClosedByPeer(raw)
        #expect(ContinuousClock.now - started >= .milliseconds(250))
        #expect(await eventually { mac.host.connectionCount == 0 ? true : nil } == true)
    }

    @Test("Slow or silent peers are disconnected: no handshake")
    func silentBeforeHandshake() async throws {
        let mac = try await LoopbackHost.start(policy: PairingPolicy.test.with(handshakeTimeout: 0.3))
        defer { mac.stop() }
        let raw = PairingConnection(NWConnection(to: mac.endpoint, using: .tcp))
        try await raw.start(timeout: 5)
        defer { raw.cancel() }
        let started = ContinuousClock.now
        await expectClosedByPeer(raw)
        #expect(ContinuousClock.now - started >= .milliseconds(250))
        #expect(await eventually { mac.host.connectionCount == 0 ? true : nil } == true)
    }

    @Test("Malformed messages end the connection, touch nothing, and leave the host working")
    func malformedMessages() async throws {
        let macStore = InMemoryPairedDeviceStore()
        let mac = try await LoopbackHost.start(store: macStore)
        defer { mac.stop() }
        let invitation = await mac.host.openInvitation()
        let identity = try DeviceIdentity.ephemeral()

        func garbage(_ bytes: Data) async throws {
            let raw = try await openRawConnection(to: mac.endpoint, expecting: mac.identity.fingerprint, as: identity)
            defer { raw.cancel() }
            try await raw.write(bytes)
            await expectClosedByPeer(raw)
        }
        func frame(_ json: String) throws -> Data {
            try PairingWire.frame(Data(json.utf8))
        }

        // A frame that announces more than 4096 bytes, an empty frame, text that is not JSON,
        // an unknown version, an unknown purpose, a verification that carries a proof.
        try await garbage(Data([0x00, 0x00, 0x10, 0x01]))
        try await garbage(Data([0xFF, 0xFF, 0xFF, 0xFF]))
        try await garbage(Data([0x00, 0x00, 0x00, 0x00]))
        try await garbage(frame("hello"))
        try await garbage(frame(#"{"version":2,"purpose":"verify","deviceName":"x"}"#))
        try await garbage(frame(#"{"version":1,"purpose":"unpair","deviceName":"x"}"#))
        try await garbage(frame(#"{"version":1,"purpose":"verify","deviceName":"x","extra":1}"#))
        let proof = Data(repeating: 1, count: 32).base64EncodedString()
        try await garbage(frame(#"{"version":1,"purpose":"verify","deviceName":"x","proof":"\#(proof)"}"#))

        await settle(.milliseconds(100))
        #expect(mac.log.events == [.invitationChanged(invitation)])
        #expect(macStore.devices().isEmpty)

        // The code is still good.
        let phone = try makeClient()
        let pairing = startPairing(phone, code: invitation.code, at: mac.endpoint)
        let request = try #require(await mac.log.waitForRequest())
        await mac.host.approve(request.id)
        _ = try await pairing.value
    }

    @Test("A frame cut in the middle ends the connection")
    func truncatedFrame() async throws {
        let mac = try await LoopbackHost.start(policy: PairingPolicy.test.with(messageTimeout: 0.5))
        defer { mac.stop() }
        let raw = try await openRawConnection(to: mac.endpoint, expecting: mac.identity.fingerprint, as: .ephemeral())
        defer { raw.cancel() }
        try await raw.write(Data([0x00, 0x00, 0x00, 0x40]) + Data("{\"version\"".utf8))
        await expectClosedByPeer(raw)
        #expect(mac.log.events.isEmpty)
    }

    @Test("A client without a certificate gets no conversation")
    func clientWithoutIdentity() async throws {
        let mac = try await LoopbackHost.start()
        defer { mac.stop() }
        // TLS with no client certificate at all.
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv13)
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, _, complete in complete(true) }, DispatchQueue(label: "test.verify"))
        let raw = PairingConnection(NWConnection(to: mac.endpoint, using: NWParameters(tls: tls, tcp: NWProtocolTCP.Options())))
        defer { raw.cancel() }

        if let error = await failure(of: { try await raw.start(timeout: 5) }) {
            if case TransportError.timedOut = error { Issue.record("The handshake hung") }
        } else {
            // TLS 1.3 lets the client finish before the server judges its missing certificate.
            await expectClosedByPeer(raw)
        }
        await settle(.milliseconds(100))
        #expect(mac.log.events.isEmpty)
        #expect(await eventually { mac.host.connectionCount == 0 ? true : nil } == true)
    }
}
