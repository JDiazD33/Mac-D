import Foundation
import Testing
@testable import MacDPairing

/// The rules of pairing, with a clock the test moves by hand.
@Suite("Pairing authority")
struct PairingAuthorityTests {
    let policy = PairingPolicy(invitationLifetime: 120, approvalTimeout: 60)
    let host = makeFingerprint(0x02)
    let phone = makeFingerprint(0x03)
    let start = Date(timeIntervalSince1970: 1_700_000_000)

    func invitationID(_ number: UInt8) -> Data { Data(repeating: number, count: 16) }
    func secret(_ number: UInt8) -> Data { Data(repeating: number, count: 32) }

    func proof(id: UInt8, secret secretNumber: UInt8? = nil, client: IdentityFingerprint? = nil) -> Data {
        PairingProof.make(
            secret: secret(secretNumber ?? id),
            invitationID: invitationID(id),
            hostFingerprint: host,
            clientFingerprint: client ?? phone
        )
    }

    /// Request IDs count up, so tests can compare them.
    func makeAuthority() -> AuthorityBox {
        let counter = RequestCounter()
        return AuthorityBox(PairingAuthority(hostFingerprint: host, policy: policy, makeRequestID: { counter.next() }))
    }

    func attempt(
        _ authority: AuthorityBox,
        id: UInt8,
        proof: Data?,
        client: IdentityFingerprint? = nil,
        at offset: TimeInterval = 1
    ) -> PairingAuthority.Attempt {
        authority.attempt(
            invitationID: invitationID(id),
            proof: proof,
            deviceName: "iPhone de Ana",
            clientFingerprint: client ?? phone,
            now: start.addingTimeInterval(offset)
        )
    }

    func accepted(_ attempt: PairingAuthority.Attempt) -> PairingRequest? {
        if case .accepted(let request) = attempt { request } else { nil }
    }

    func rejection(_ attempt: PairingAuthority.Attempt) -> PairingRejection? {
        if case .rejected(let rejection) = attempt { rejection } else { nil }
    }

    // MARK: Invitation

    @Test("Opening exposes one invitation that expires after its lifetime")
    func opening() {
        let authority = makeAuthority()
        #expect(authority.invitation == nil)
        let opened = authority.open(invitationID: invitationID(1), secret: secret(1), now: start)
        #expect(opened.invitation.code.invitationID == invitationID(1))
        #expect(opened.invitation.code.hostFingerprint == host)
        #expect(opened.invitation.expiresAt == start.addingTimeInterval(120))
        #expect(opened.cancelled == nil)
        #expect(authority.invitation == opened.invitation)
        #expect(authority.pending == nil)
    }

    @Test("A valid attempt becomes the pending request and uses the invitation up")
    func validAttempt() throws {
        let authority = makeAuthority()
        authority.open(invitationID: invitationID(1), secret: secret(1), now: start)
        let request = try #require(accepted(attempt(authority, id: 1, proof: proof(id: 1), at: 5)))

        #expect(request.deviceName == "iPhone de Ana")
        #expect(request.fingerprint == phone)
        #expect(request.deadline == start.addingTimeInterval(5 + 60))
        #expect(request.verificationCode == VerificationCode(invitationID: invitationID(1), hostFingerprint: host, clientFingerprint: phone))
        #expect(authority.pending == request)
        #expect(authority.invitation == nil)
        #expect(authority.retirement(of: invitationID(1)) == .used)
    }

    @Test("A wrong proof is invalid, and still uses the invitation up")
    func wrongProofConsumes() throws {
        let authority = makeAuthority()
        authority.open(invitationID: invitationID(1), secret: secret(1), now: start)
        let result = attempt(authority, id: 1, proof: proof(id: 1, secret: 9))
        #expect(rejection(result) == .invalid)
        #expect(authority.invitation == nil)
        #expect(authority.pending == nil)
        #expect(authority.retirement(of: invitationID(1)) == .used)
        // The right proof is too late.
        #expect(rejection(attempt(authority, id: 1, proof: proof(id: 1))) == .alreadyUsed)
    }

    @Test("A proof made for another iPhone identity is invalid")
    func proofBoundToIdentity() {
        let authority = makeAuthority()
        authority.open(invitationID: invitationID(1), secret: secret(1), now: start)
        let stolen = proof(id: 1, client: makeFingerprint(0x77))
        #expect(rejection(attempt(authority, id: 1, proof: stolen)) == .invalid)
        #expect(authority.pending == nil)
    }

    @Test("A missing or short proof that names the invitation is invalid and uses it up")
    func malformedProofConsumes() {
        for bad in [nil, Data(), Data(repeating: 0, count: 31), Data(repeating: 0, count: 33)] {
            let authority = makeAuthority()
            authority.open(invitationID: invitationID(1), secret: secret(1), now: start)
            #expect(rejection(attempt(authority, id: 1, proof: bad)) == .invalid)
            #expect(authority.invitation == nil)
            #expect(authority.retirement(of: invitationID(1)) == .used)
        }
    }

    @Test("An unknown invitation is invalid and leaves the active one alone")
    func unknownInvitation() throws {
        let authority = makeAuthority()
        let opened = authority.open(invitationID: invitationID(1), secret: secret(1), now: start).invitation
        #expect(rejection(attempt(authority, id: 2, proof: proof(id: 2))) == .invalid)
        #expect(authority.invitation == opened)
        #expect(accepted(attempt(authority, id: 1, proof: proof(id: 1))) != nil)
    }

    @Test("A request that does not name a well-formed invitation is invalid and leaves the active one alone")
    func malformedInvitationID() {
        let authority = makeAuthority()
        let opened = authority.open(invitationID: invitationID(1), secret: secret(1), now: start).invitation
        let valid = proof(id: 1)
        for id in [nil, Data(), Data(repeating: 1, count: 15), Data(repeating: 1, count: 17)] {
            let result = authority.attempt(invitationID: id, proof: valid, deviceName: "x", clientFingerprint: phone, now: start)
            #expect(rejection(result) == .invalid)
        }
        #expect(authority.invitation == opened)
        #expect(authority.pending == nil)
    }

    @Test("An invitation that expired is rejected as expired, at the deadline and not before")
    func expiry() throws {
        let authority = makeAuthority()
        authority.open(invitationID: invitationID(1), secret: secret(1), now: start)
        #expect(rejection(attempt(authority, id: 1, proof: proof(id: 1), at: 120)) == .expired)
        #expect(authority.invitation == nil)
        #expect(authority.pending == nil)

        authority.open(invitationID: invitationID(2), secret: secret(2), now: start)
        #expect(accepted(attempt(authority, id: 2, proof: proof(id: 2), at: 119.999)) != nil)
    }

    @Test("Trying an expired invitation again keeps saying expired, not already used")
    func expiredStaysExpired() {
        let authority = makeAuthority()
        authority.open(invitationID: invitationID(1), secret: secret(1), now: start)
        #expect(rejection(attempt(authority, id: 1, proof: proof(id: 1), at: 200)) == .expired)
        #expect(authority.retirement(of: invitationID(1)) == .expired)
        #expect(rejection(attempt(authority, id: 1, proof: proof(id: 1), at: 201)) == .expired)
    }

    @Test("A wrong proof on an expired invitation is expired too")
    func expiredBeatsProofCheck() {
        let authority = makeAuthority()
        authority.open(invitationID: invitationID(1), secret: secret(1), now: start)
        #expect(rejection(attempt(authority, id: 1, proof: proof(id: 1, secret: 9), at: 500)) == .expired)
    }

    @Test("The invitation retires at its deadline when asked, once")
    func expireInvitation() {
        let authority = makeAuthority()
        authority.open(invitationID: invitationID(1), secret: secret(1), now: start)
        #expect(!authority.expireInvitation(now: start.addingTimeInterval(119)))
        #expect(authority.invitation != nil)
        #expect(authority.expireInvitation(now: start.addingTimeInterval(120)))
        #expect(authority.invitation == nil)
        #expect(authority.retirement(of: invitationID(1)) == .expired)
        #expect(!authority.expireInvitation(now: start.addingTimeInterval(121)))
        #expect(rejection(attempt(authority, id: 1, proof: proof(id: 1), at: 121)) == .expired)
    }

    @Test("A used invitation is already used for everyone, whatever they present")
    func reuse() throws {
        let authority = makeAuthority()
        authority.open(invitationID: invitationID(1), secret: secret(1), now: start)
        _ = try #require(accepted(attempt(authority, id: 1, proof: proof(id: 1))))
        let other = makeFingerprint(0x55)
        #expect(rejection(attempt(authority, id: 1, proof: proof(id: 1), client: phone)) == .alreadyUsed)
        #expect(rejection(attempt(authority, id: 1, proof: proof(id: 1, client: other), client: other)) == .alreadyUsed)
        #expect(rejection(attempt(authority, id: 1, proof: nil)) == .alreadyUsed)
        #expect(rejection(attempt(authority, id: 1, proof: proof(id: 1, secret: 9))) == .alreadyUsed)
    }

    @Test("A replaced invitation counts as expired")
    func replaced() {
        let authority = makeAuthority()
        authority.open(invitationID: invitationID(1), secret: secret(1), now: start)
        authority.open(invitationID: invitationID(2), secret: secret(2), now: start)
        #expect(authority.invitation?.code.invitationID == invitationID(2))
        #expect(authority.retirement(of: invitationID(1)) == .expired)
        #expect(rejection(attempt(authority, id: 1, proof: proof(id: 1))) == .expired)
        #expect(accepted(attempt(authority, id: 2, proof: proof(id: 2))) != nil)
    }

    @Test("A closed invitation counts as expired")
    func closed() {
        let authority = makeAuthority()
        authority.open(invitationID: invitationID(1), secret: secret(1), now: start)
        let closed = authority.close()
        #expect(closed.closedInvitation)
        #expect(closed.cancelled == nil)
        #expect(authority.invitation == nil)
        #expect(authority.retirement(of: invitationID(1)) == .expired)
        #expect(rejection(attempt(authority, id: 1, proof: proof(id: 1))) == .expired)

        let again = authority.close()
        #expect(!again.closedInvitation)
        #expect(again.cancelled == nil)
    }

    // MARK: Pending request

    @Test("Opening a new invitation drops the request that was waiting")
    func openingCancelsPending() throws {
        let authority = makeAuthority()
        authority.open(invitationID: invitationID(1), secret: secret(1), now: start)
        let request = try #require(accepted(attempt(authority, id: 1, proof: proof(id: 1))))
        let opened = authority.open(invitationID: invitationID(2), secret: secret(2), now: start)
        #expect(opened.cancelled == request)
        #expect(authority.pending == nil)
        #expect(authority.approve(request.id, now: start) == .unknown)
        #expect(authority.retirement(of: invitationID(1)) == .used)
    }

    @Test("Closing drops the request that was waiting")
    func closingCancelsPending() throws {
        let authority = makeAuthority()
        authority.open(invitationID: invitationID(1), secret: secret(1), now: start)
        let request = try #require(accepted(attempt(authority, id: 1, proof: proof(id: 1))))
        let closed = authority.close()
        #expect(closed.cancelled == request)
        #expect(!closed.closedInvitation)
        #expect(authority.pending == nil)
        #expect(authority.reject(request.id) == nil)
    }

    @Test("Only one request waits at a time, and a new one needs a new invitation")
    func singlePending() throws {
        let authority = makeAuthority()
        authority.open(invitationID: invitationID(1), secret: secret(1), now: start)
        let first = try #require(accepted(attempt(authority, id: 1, proof: proof(id: 1))))
        // A second identity cannot use the same invitation while the first request waits.
        let other = makeFingerprint(0x55)
        #expect(rejection(attempt(authority, id: 1, proof: proof(id: 1, client: other), client: other)) == .alreadyUsed)
        #expect(authority.pending == first)

        authority.open(invitationID: invitationID(2), secret: secret(2), now: start)
        let second = try #require(accepted(attempt(authority, id: 2, proof: proof(id: 2, client: other), client: other)))
        #expect(second.id != first.id)
        #expect(authority.pending == second)
    }

    @Test("Approving before the deadline approves and releases the request")
    func approve() throws {
        let authority = makeAuthority()
        authority.open(invitationID: invitationID(1), secret: secret(1), now: start)
        let request = try #require(accepted(attempt(authority, id: 1, proof: proof(id: 1), at: 10)))
        #expect(authority.approve(request.id, now: start.addingTimeInterval(69.999)) == .approved(request))
        #expect(authority.pending == nil)
        #expect(authority.approve(request.id, now: start.addingTimeInterval(20)) == .unknown)
    }

    @Test("Approving after the deadline is expired, and the request is released too")
    func approveTooLate() throws {
        let authority = makeAuthority()
        authority.open(invitationID: invitationID(1), secret: secret(1), now: start)
        let request = try #require(accepted(attempt(authority, id: 1, proof: proof(id: 1), at: 10)))
        #expect(authority.approve(request.id, now: start.addingTimeInterval(70)) == .expired(request))
        #expect(authority.pending == nil)
        #expect(authority.approve(request.id, now: start.addingTimeInterval(71)) == .unknown)
    }

    @Test("Approving an unknown request does nothing")
    func approveUnknown() throws {
        let authority = makeAuthority()
        #expect(authority.approve(UUID(), now: start) == .unknown)
        authority.open(invitationID: invitationID(1), secret: secret(1), now: start)
        let request = try #require(accepted(attempt(authority, id: 1, proof: proof(id: 1))))
        #expect(authority.approve(UUID(), now: start) == .unknown)
        #expect(authority.pending == request)
    }

    @Test("Rejecting and cancelling release the request, and only that one")
    func rejectAndCancel() throws {
        let authority = makeAuthority()
        authority.open(invitationID: invitationID(1), secret: secret(1), now: start)
        let request = try #require(accepted(attempt(authority, id: 1, proof: proof(id: 1))))
        #expect(authority.reject(UUID()) == nil)
        #expect(authority.cancel(UUID()) == nil)
        #expect(authority.pending == request)
        #expect(authority.reject(request.id) == request)
        #expect(authority.pending == nil)
        #expect(authority.reject(request.id) == nil)

        authority.open(invitationID: invitationID(2), secret: secret(2), now: start)
        let second = try #require(accepted(attempt(authority, id: 2, proof: proof(id: 2))))
        #expect(authority.cancel(second.id) == second)
        #expect(authority.pending == nil)
        #expect(authority.approve(second.id, now: start) == .unknown)
    }

    @Test("A request nobody answered expires at its deadline")
    func expireRequest() throws {
        let authority = makeAuthority()
        authority.open(invitationID: invitationID(1), secret: secret(1), now: start)
        let request = try #require(accepted(attempt(authority, id: 1, proof: proof(id: 1), at: 10)))
        #expect(authority.expireRequest(request.id, now: start.addingTimeInterval(69)) == nil)
        #expect(authority.pending == request)
        #expect(authority.expireRequest(UUID(), now: start.addingTimeInterval(80)) == nil)
        #expect(authority.expireRequest(request.id, now: start.addingTimeInterval(70)) == request)
        #expect(authority.pending == nil)
        #expect(authority.expireRequest(request.id, now: start.addingTimeInterval(71)) == nil)
    }

    // MARK: History

    @Test("The history of retired invitations is bounded")
    func boundedHistory() {
        let authority = makeAuthority()
        let total = PairingAuthority.historyLimit + 8
        for number in 1...total {
            authority.open(invitationID: invitationID(UInt8(number)), secret: secret(UInt8(number)), now: start)
        }
        // The last one is active; the rest were replaced. Only the newest ones are remembered.
        let retired = total - 1
        let forgotten = retired - PairingAuthority.historyLimit
        #expect(forgotten > 0)
        for number in 1...forgotten {
            #expect(authority.retirement(of: invitationID(UInt8(number))) == nil, "invitation \(number)")
            #expect(rejection(attempt(authority, id: UInt8(number), proof: nil)) == .invalid)
        }
        for number in (forgotten + 1)...retired {
            #expect(authority.retirement(of: invitationID(UInt8(number))) == .expired, "invitation \(number)")
        }
        #expect(authority.invitation?.code.invitationID == invitationID(UInt8(total)))
    }

    @Test("Used and expired are remembered separately")
    func historyKeepsReasons() throws {
        let authority = makeAuthority()
        authority.open(invitationID: invitationID(1), secret: secret(1), now: start)
        _ = try #require(accepted(attempt(authority, id: 1, proof: proof(id: 1))))
        authority.open(invitationID: invitationID(2), secret: secret(2), now: start)
        authority.open(invitationID: invitationID(3), secret: secret(3), now: start)
        #expect(rejection(attempt(authority, id: 1, proof: nil)) == .alreadyUsed)
        #expect(rejection(attempt(authority, id: 2, proof: nil)) == .expired)
    }

    @Test("Opening again with a retired ID makes it active, not retired")
    func reopeningRetiredID() throws {
        let authority = makeAuthority()
        authority.open(invitationID: invitationID(1), secret: secret(1), now: start)
        authority.open(invitationID: invitationID(2), secret: secret(2), now: start)
        #expect(authority.retirement(of: invitationID(1)) == .expired)
        authority.open(invitationID: invitationID(1), secret: secret(1), now: start)
        #expect(authority.retirement(of: invitationID(1)) == nil)
        #expect(accepted(attempt(authority, id: 1, proof: proof(id: 1))) != nil)
    }
}

/// The authority is a value with mutating methods, which `#expect` cannot call on a local.
/// A reference wrapper lets tests call it inside expectations.
final class AuthorityBox {
    private var authority: PairingAuthority

    init(_ authority: PairingAuthority) {
        self.authority = authority
    }

    var invitation: PairingInvitation? { authority.invitation }
    var pending: PairingRequest? { authority.pending }

    func retirement(of invitationID: Data) -> PairingAuthority.Retirement? {
        authority.retirement(of: invitationID)
    }

    @discardableResult
    func open(invitationID: Data, secret: Data, now: Date) -> (invitation: PairingInvitation, cancelled: PairingRequest?) {
        authority.open(invitationID: invitationID, secret: secret, now: now)
    }

    func close() -> (closedInvitation: Bool, cancelled: PairingRequest?) {
        authority.close()
    }

    func expireInvitation(now: Date) -> Bool {
        authority.expireInvitation(now: now)
    }

    func attempt(
        invitationID: Data?,
        proof: Data?,
        deviceName: String,
        clientFingerprint: IdentityFingerprint,
        now: Date
    ) -> PairingAuthority.Attempt {
        authority.attempt(
            invitationID: invitationID,
            proof: proof,
            deviceName: deviceName,
            clientFingerprint: clientFingerprint,
            now: now
        )
    }

    func approve(_ requestID: UUID, now: Date) -> PairingAuthority.Approval {
        authority.approve(requestID, now: now)
    }

    func reject(_ requestID: UUID) -> PairingRequest? {
        authority.reject(requestID)
    }

    func cancel(_ requestID: UUID) -> PairingRequest? {
        authority.cancel(requestID)
    }

    func expireRequest(_ requestID: UUID, now: Date) -> PairingRequest? {
        authority.expireRequest(requestID, now: now)
    }
}

/// Request IDs that count up from 1.
final class RequestCounter {
    private var value = 0

    func next() -> UUID {
        value += 1
        return UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", value))!
    }
}
