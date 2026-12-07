import Foundation

/// The rules of pairing with no I/O: one invitation, one pending request, and time passed in by the caller.
///
/// - Any attempt that names the active invitation consumes it, even with a wrong proof.
/// - Retired invitations are remembered (up to `historyLimit`) as used or expired, so a second
///   attempt gets a precise answer. A closed or replaced invitation counts as expired.
/// - A new invitation retires the old one and drops the request that was waiting.
struct PairingAuthority {
    static let historyLimit = 32

    enum Retirement: Equatable {
        case used
        case expired
    }

    enum Attempt: Equatable {
        case accepted(PairingRequest)
        case rejected(PairingRejection)
    }

    enum Approval: Equatable {
        case approved(PairingRequest)
        /// The deadline had passed when the person answered.
        case expired(PairingRequest)
        case unknown
    }

    private struct Active {
        let code: PairingCode
        let expiresAt: Date
    }

    let hostFingerprint: IdentityFingerprint
    let policy: PairingPolicy
    private let makeRequestID: () -> UUID
    private var active: Active?
    private var history: [(id: Data, reason: Retirement)] = []
    /// The only request the person can answer.
    private(set) var pending: PairingRequest?

    init(hostFingerprint: IdentityFingerprint, policy: PairingPolicy, makeRequestID: @escaping () -> UUID = { UUID() }) {
        self.hostFingerprint = hostFingerprint
        self.policy = policy
        self.makeRequestID = makeRequestID
    }

    var invitation: PairingInvitation? {
        active.map { PairingInvitation(code: $0.code, expiresAt: $0.expiresAt) }
    }

    /// How a retired invitation ended. Nil when it is active or was never seen (or forgotten).
    func retirement(of invitationID: Data) -> Retirement? {
        history.first { $0.id == invitationID }?.reason
    }

    /// Opens an invitation with the given ID and secret. Randomness is the caller's job.
    /// Returns the request that was waiting, which no longer can be answered.
    @discardableResult
    mutating func open(invitationID: Data, secret: Data, now: Date) -> (invitation: PairingInvitation, cancelled: PairingRequest?) {
        retireActive()
        history.removeAll { $0.id == invitationID }
        let code = PairingCode(invitationID: invitationID, secret: secret, hostFingerprint: hostFingerprint)
        let expiresAt = now.addingTimeInterval(policy.invitationLifetime)
        active = Active(code: code, expiresAt: expiresAt)
        let cancelled = pending
        pending = nil
        return (PairingInvitation(code: code, expiresAt: expiresAt), cancelled)
    }

    /// Invalidates the active invitation, if any, and the request that was waiting.
    mutating func close() -> (closedInvitation: Bool, cancelled: PairingRequest?) {
        let wasActive = active != nil
        retireActive()
        let cancelled = pending
        pending = nil
        return (wasActive, cancelled)
    }

    /// Retires the active invitation when its time is up. Returns whether it did.
    mutating func expireInvitation(now: Date) -> Bool {
        guard let active, now >= active.expiresAt else { return false }
        retireActive()
        return true
    }

    /// A request from an iPhone whose identity the transport already verified.
    mutating func attempt(
        invitationID: Data?,
        proof: Data?,
        deviceName: String,
        clientFingerprint: IdentityFingerprint,
        now: Date
    ) -> Attempt {
        guard let invitationID, invitationID.count == PairingCode.invitationIDLength else {
            return .rejected(.invalid)
        }
        guard let current = active, current.code.invitationID == invitationID else {
            switch retirement(of: invitationID) {
            case .used: return .rejected(.alreadyUsed)
            case .expired: return .rejected(.expired)
            case nil: return .rejected(.invalid)
            }
        }

        // Naming the active invitation uses it up, whatever comes next.
        active = nil
        if now >= current.expiresAt {
            remember(invitationID, as: .expired)
            return .rejected(.expired)
        }
        remember(invitationID, as: .used)
        guard let proof, PairingProof.isValid(
            proof,
            secret: current.code.secret,
            invitationID: invitationID,
            hostFingerprint: hostFingerprint,
            clientFingerprint: clientFingerprint
        ) else {
            return .rejected(.invalid)
        }

        // An invitation exists only while no request is pending, so there is room for exactly one.
        let request = PairingRequest(
            id: makeRequestID(),
            deviceName: deviceName,
            fingerprint: clientFingerprint,
            verificationCode: VerificationCode(
                invitationID: invitationID,
                hostFingerprint: hostFingerprint,
                clientFingerprint: clientFingerprint
            ),
            deadline: now.addingTimeInterval(policy.approvalTimeout)
        )
        pending = request
        return .accepted(request)
    }

    /// The pending request leaves the authority whatever the answer is.
    mutating func approve(_ requestID: PairingRequest.ID, now: Date) -> Approval {
        guard let request = take(requestID) else { return .unknown }
        return now >= request.deadline ? .expired(request) : .approved(request)
    }

    mutating func reject(_ requestID: PairingRequest.ID) -> PairingRequest? {
        take(requestID)
    }

    /// The iPhone went away before an answer.
    mutating func cancel(_ requestID: PairingRequest.ID) -> PairingRequest? {
        take(requestID)
    }

    /// Drops the pending request when nobody answered before its deadline.
    mutating func expireRequest(_ requestID: PairingRequest.ID, now: Date) -> PairingRequest? {
        guard let pending, pending.id == requestID, now >= pending.deadline else { return nil }
        return take(requestID)
    }

    private mutating func take(_ requestID: PairingRequest.ID) -> PairingRequest? {
        guard let request = pending, request.id == requestID else { return nil }
        pending = nil
        return request
    }

    private mutating func retireActive() {
        guard let current = active else { return }
        active = nil
        remember(current.code.invitationID, as: .expired)
    }

    private mutating func remember(_ invitationID: Data, as reason: Retirement) {
        history.removeAll { $0.id == invitationID }
        history.append((invitationID, reason))
        if history.count > Self.historyLimit {
            history.removeFirst(history.count - Self.historyLimit)
        }
    }
}
