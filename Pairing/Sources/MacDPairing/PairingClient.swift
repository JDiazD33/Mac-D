import Foundation
import Network
import dnssd

/// iPhone side of pairing. Every method throws `PairingError`, or `CancellationError` when the task is
/// cancelled; cancelling closes the connection right away.
public struct PairingClient: Sendable {
    public let identity: DeviceIdentity
    public let deviceName: String
    public let policy: PairingPolicy

    public init(identity: DeviceIdentity, deviceName: String, policy: PairingPolicy = .standard) {
        self.identity = identity
        self.deviceName = deviceName
        self.policy = policy
    }

    /// Pairs with the Mac at `endpoint`, whose TLS identity must match `code`.
    /// `onAwaitingApproval` runs once the Mac shows the request. The caller stores the returned record.
    public func pair(
        code: PairingCode,
        at endpoint: NWEndpoint,
        hostName: String,
        onAwaitingApproval: @escaping @Sendable (VerificationCode) -> Void = { _ in }
    ) async throws -> PairedDevice {
        let clientFingerprint = identity.fingerprint
        let request = try PairingWire.payload(of: PairingWire.ClientMessage(
            purpose: .pair,
            deviceName: PairingWire.sanitizedName(deviceName),
            invitationID: code.invitationID,
            proof: PairingProof.make(
                secret: code.secret,
                invitationID: code.invitationID,
                hostFingerprint: code.hostFingerprint,
                clientFingerprint: clientFingerprint
            )
        ))
        let timeouts = policy

        return try await converse(at: endpoint, expecting: [code.hostFingerprint]) { connection, _ in
            try await connection.send(request, timeout: timeouts.messageTimeout)
            let first = try await Self.receiveReply(from: connection, timeout: timeouts.messageTimeout)
            switch first.status {
            case .awaitingApproval:
                break
            case .rejected, .expired, .alreadyUsed, .invalid, .failed:
                throw Self.error(for: first.status)
            case .approved, .trusted, .notTrusted, .authorized:
                throw PairingError.protocolViolation
            }

            // Both sides derive the same digits from the same inputs, so the person can compare them.
            onAwaitingApproval(VerificationCode(
                invitationID: code.invitationID,
                hostFingerprint: code.hostFingerprint,
                clientFingerprint: clientFingerprint
            ))

            let last = try await Self.receiveReply(
                from: connection,
                timeout: timeouts.approvalTimeout + timeouts.messageTimeout
            )
            switch last.status {
            case .approved:
                let name = PairingWire.sanitizedName(hostName, fallback: last.hostName.map { PairingWire.sanitizedName($0, fallback: "Mac") } ?? "Mac")
                return PairedDevice(fingerprint: code.hostFingerprint, name: name, pairedAt: Date())
            case .rejected, .expired, .failed:
                throw Self.error(for: last.status)
            case .awaitingApproval, .alreadyUsed, .invalid, .trusted, .notTrusted, .authorized:
                throw PairingError.protocolViolation
            }
        }
    }

    /// Checks that the Mac at `endpoint` holds the paired identity and still trusts this iPhone.
    /// Throws `identityMismatch` when another identity answers, and `notTrusted` when the Mac no longer
    /// recognizes this iPhone. It is `identify(at:among:)` for a single Mac.
    public func verify(_ host: PairedDevice, at endpoint: NWEndpoint) async throws {
        switch try await identify(at: endpoint, among: [host]) {
        case .trusted:
            return
        case .revoked:
            throw PairingError.notTrusted
        }
    }

    /// Learns which of `candidates` answers at `endpoint`, and whether that Mac still trusts this iPhone.
    /// The TLS identity must belong to one of them, whatever name it advertises: any other identity throws
    /// `identityMismatch` before this iPhone presents its certificate, and no candidates throw it without
    /// connecting at all. When two candidates share a name, the fingerprint tells them apart.
    /// `.revoked` carries the record of the Mac that answered, which no longer trusts this iPhone.
    public func identify(at endpoint: NWEndpoint, among candidates: [PairedDevice]) async throws -> Identification {
        try Task.checkCancellation()
        let known = Dictionary(candidates.map { ($0.fingerprint, $0) }, uniquingKeysWith: { first, _ in first })
        guard !known.isEmpty else { throw PairingError.identityMismatch }
        let request = try PairingWire.payload(of: PairingWire.ClientMessage(
            purpose: .verify,
            deviceName: PairingWire.sanitizedName(deviceName)
        ))
        let timeouts = policy

        return try await converse(at: endpoint, expecting: Set(known.keys)) { connection, presented in
            guard let host = known[presented] else { throw PairingError.identityMismatch }
            try await connection.send(request, timeout: timeouts.messageTimeout)
            let reply = try await Self.receiveReply(from: connection, timeout: timeouts.messageTimeout)
            switch reply.status {
            case .trusted:
                return .trusted(host)
            case .notTrusted:
                return .revoked(host)
            case .failed:
                throw Self.error(for: reply.status)
            case .awaitingApproval, .approved, .rejected, .expired, .alreadyUsed, .invalid, .authorized:
                throw PairingError.protocolViolation
            }
        }
    }

    /// Opens an authorized channel to a paired Mac after both identities are verified: the Mac proves
    /// `host.fingerprint` in TLS, and this iPhone's certificate is checked against the Mac's records before
    /// it authorizes the channel. Throws `notTrusted` when the Mac no longer trusts this iPhone, and
    /// `hostFailure` when it refused for another reason, such as too many open channels.
    ///
    /// On success the connection stays open and belongs to the caller, who calls `close()` on the channel
    /// when its work ends. Any failure, and cancelling the task, closes it.
    public func openChannel(_ kind: ChannelKind, to host: PairedDevice, at endpoint: NWEndpoint) async throws -> AuthorizedChannel {
        let request = try PairingWire.payload(of: PairingWire.ClientMessage(
            purpose: .channel,
            deviceName: PairingWire.sanitizedName(deviceName),
            channel: kind
        ))
        let timeouts = policy

        return try await converse(at: endpoint, expecting: [host.fingerprint], keepsConnection: true) { connection, _ in
            try await connection.send(request, timeout: timeouts.messageTimeout)
            let reply = try await Self.receiveReply(from: connection, timeout: timeouts.messageTimeout)
            switch reply.status {
            case .authorized:
                // A task that was cancelled meanwhile must not get a channel it will never close.
                try Task.checkCancellation()
                return AuthorizedChannel(peer: host, kind: kind, connection: connection.connection, queue: connection.queue)
            case .notTrusted, .failed:
                throw Self.error(for: reply.status)
            case .awaitingApproval, .approved, .rejected, .expired, .alreadyUsed, .invalid, .trusted:
                throw PairingError.protocolViolation
            }
        }
    }

    // MARK: Connection

    /// Connects pinned to `expected`, runs `conversation` with the identity that answered, and closes the
    /// connection. With `keepsConnection` a conversation that returns leaves it open for the caller; one that
    /// throws, or a cancelled task, still closes it.
    private func converse<Result: Sendable>(
        at endpoint: NWEndpoint,
        expecting expected: Set<IdentityFingerprint>,
        keepsConnection: Bool = false,
        _ conversation: @Sendable (PairingConnection, IdentityFingerprint) async throws -> Result
    ) async throws -> Result {
        try Task.checkCancellation()
        let recorder = PeerRecorder()
        let parameters = PairingTLS.clientParameters(identity: identity, expecting: expected, recorder: recorder)
        let connection = PairingConnection(NWConnection(to: endpoint, using: parameters))
        var completed = false
        defer {
            if !(completed && keepsConnection) { connection.cancel() }
        }
        do {
            try await connection.start(timeout: policy.handshakeTimeout)
            // The verify block already pinned the identity. Check what the connection really negotiated.
            guard let presented = connection.peerFingerprint(), expected.contains(presented) else {
                throw PairingError.identityMismatch
            }
            let result = try await conversation(connection, presented)
            completed = true
            return result
        } catch {
            throw Self.translate(error, expected: expected, recorder: recorder)
        }
    }

    private static func receiveReply(from connection: PairingConnection, timeout: TimeInterval) async throws -> PairingWire.HostReply {
        try PairingWire.decodeHostReply(try await connection.receiveFrame(timeout: timeout))
    }

    /// Statuses that end an attempt.
    private static func error(for status: PairingWire.Status) -> PairingError {
        switch status {
        case .rejected: .rejected
        case .expired: .expired
        case .alreadyUsed: .alreadyUsed
        case .invalid: .invalidCode
        case .notTrusted: .notTrusted
        case .failed: .hostFailure
        case .awaitingApproval, .approved, .trusted, .authorized: .protocolViolation
        }
    }

    static func translate(_ error: any Error, expected: IdentityFingerprint, recorder: PeerRecorder) -> any Error {
        translate(error, expected: [expected], recorder: recorder)
    }

    static func translate(_ error: any Error, expected: Set<IdentityFingerprint>, recorder: PeerRecorder) -> any Error {
        if error is CancellationError || Task.isCancelled { return CancellationError() }
        if let error = error as? PairingError { return error }
        // A different certificate makes the pinned verify block fail the handshake, which Network
        // reports as a connection that is waiting or failed, so look at what was presented first.
        if recorder.presentedOutside(expected) { return PairingError.identityMismatch }
        guard let error = error as? TransportError else {
            return PairingError.connectionFailed(String(describing: error))
        }
        switch error {
        case .timedOut:
            return PairingError.timedOut
        case .protocolViolation:
            return PairingError.protocolViolation
        case .closed:
            return PairingError.connectionFailed("The Mac closed the connection")
        case .localNetworkDenied:
            return PairingError.localNetworkDenied
        case .network(let networkError):
            if case .dns(let code) = networkError, Int(code) == Int(kDNSServiceErr_PolicyDenied) {
                return PairingError.localNetworkDenied
            }
            return PairingError.connectionFailed(networkError.debugDescription)
        }
    }
}
