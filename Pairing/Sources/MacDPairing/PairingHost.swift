import Foundation
import Network
import Synchronization

/// Mac side of pairing. It owns the QR invitation, waits for local approval, answers identity checks from
/// paired iPhones, authorizes their channels and revokes them. Give it every connection the listener accepts.
///
/// Every connection is tracked by the identity TLS revealed for its peer, from the first moment, so that
/// `revoke(_:)` can close all of them: a pairing still waiting, a verification, an open channel.
public actor PairingHost {
    public nonisolated let identity: DeviceIdentity
    /// Single consumer. Finishes when the host is released.
    public nonisolated let events: AsyncStream<PairingHostEvent>
    /// Channels that paired iPhones opened and the Mac authorized, in arrival order. Single consumer.
    /// Each channel belongs to its consumer, which calls `close()` when its work ends. Revoking the device
    /// closes it, and so does releasing the host. A channel that arrives when nobody consumes the stream
    /// any more is closed at once. Any valid `ChannelKind` is delivered: the consumer decides which kinds
    /// it serves and closes the rest.
    public nonisolated let channels: AsyncStream<AuthorizedChannel>

    private let eventContinuation: AsyncStream<PairingHostEvent>.Continuation
    private let channelContinuation: AsyncStream<AuthorizedChannel>.Continuation
    private let store: any PairedDeviceStore
    private let policy: PairingPolicy
    private let now: @Sendable () -> Date
    private var displayName: String

    private var authority: PairingAuthority
    private var invitationTimer: Task<Void, Never>?
    /// The request the person is looking at, and how to tell the connection that carries it.
    private var waiting: WaitingRequest?
    /// Connections being served. A connection that became a channel stops counting.
    private let activeConnections = Mutex(0)
    /// Every connection whose peer is known, and the open channels. It is how a revocation reaches them.
    private let registry = ConnectionRegistry()
    private var checkpoint: (@Sendable (HostCheckpoint, IdentityFingerprint) async -> Void)?

    public init(
        identity: DeviceIdentity,
        displayName: String,
        store: any PairedDeviceStore,
        policy: PairingPolicy = .standard,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        let (events, continuation) = AsyncStream.makeStream(of: PairingHostEvent.self)
        let (channels, channelContinuation) = AsyncStream.makeStream(of: AuthorizedChannel.self)
        self.identity = identity
        self.events = events
        self.eventContinuation = continuation
        self.channels = channels
        self.channelContinuation = channelContinuation
        self.store = store
        self.policy = policy
        self.now = now
        self.displayName = displayName
        authority = PairingAuthority(hostFingerprint: identity.fingerprint, policy: policy)
    }

    deinit {
        invitationTimer?.cancel()
        waiting?.timer.cancel()
        // Channels outlive `serve` but not the host: nobody would be left to revoke them.
        registry.closeAll()
        eventContinuation.finish()
        channelContinuation.finish()
    }

    /// The name returned to iPhones, normally the advertised Bonjour name.
    public func setDisplayName(_ name: String) {
        displayName = name
    }

    /// Removes the device's record, closes every connection and channel it holds, and emits `deviceRevoked`.
    /// The device needs a new code and a new approval to connect again: `verify`, `identify` and `channel`
    /// from it get `notTrusted` from now on. A pairing request of this device that is still waiting for the
    /// person is cancelled, and so is its connection.
    ///
    /// The connections close even when the record cannot be removed: the error is thrown afterwards, no event
    /// is emitted, and the device stays paired. Revoking a device that is not paired closes whatever it holds
    /// and emits the event all the same, so repeating a revocation is harmless.
    public func revoke(_ fingerprint: IdentityFingerprint) throws {
        // The record goes first, with no suspension before the connections close, so nothing can authorize
        // this device in between.
        let removal = Result { try store.remove(fingerprint) }
        closeConnections(of: fingerprint)
        try removal.get()
        emit(.deviceRevoked(fingerprint))
    }

    /// Replaces any previous code and cancels a request that is still waiting.
    @discardableResult
    public func openInvitation() -> PairingInvitation {
        let opened = authority.open(
            invitationID: SecureRandom.data(count: PairingCode.invitationIDLength),
            secret: SecureRandom.data(count: PairingCode.secretLength),
            now: now()
        )
        if let cancelled = opened.cancelled {
            conclude(cancelled, as: .rejected, decision: .rejected)
        }
        scheduleExpiry(of: opened.invitation)
        emit(.invitationChanged(opened.invitation))
        return opened.invitation
    }

    /// Invalidates the current code and rejects a request that is still waiting.
    public func closeInvitation() {
        let closed = authority.close()
        invitationTimer?.cancel()
        invitationTimer = nil
        if let cancelled = closed.cancelled {
            conclude(cancelled, as: .rejected, decision: .rejected)
        }
        if closed.closedInvitation {
            emit(.invitationChanged(nil))
        }
    }

    public func approve(_ requestID: PairingRequest.ID) {
        switch authority.approve(requestID, now: now()) {
        case .unknown:
            return
        case .expired(let request):
            conclude(request, as: .expired, decision: .expired)
        case .approved(let request):
            let device = PairedDevice(fingerprint: request.fingerprint, name: request.deviceName, pairedAt: now())
            do {
                try store.save(device)
                conclude(request, as: .approved(device), decision: .approved)
            } catch {
                conclude(request, as: .failed, decision: .failed)
            }
        }
    }

    public func reject(_ requestID: PairingRequest.ID) {
        guard let request = authority.reject(requestID) else { return }
        conclude(request, as: .rejected, decision: .rejected)
    }

    /// Takes ownership of a connection accepted by a listener built with `listenerParameters(for:)`.
    /// It counts toward `maximumConnections` until it ends or becomes a channel, which the consumer owns.
    public nonisolated func handle(_ connection: NWConnection) {
        let admitted = activeConnections.withLock { count in
            guard count < policy.maximumConnections else { return false }
            count += 1
            return true
        }
        guard admitted else {
            connection.cancel()
            return
        }
        Task {
            await serve(PairingConnection(connection))
            activeConnections.withLock { $0 -= 1 }
        }
    }

    /// Connections being served right now. Channels handed to their consumer are not among them.
    nonisolated var connectionCount: Int {
        activeConnections.withLock { $0 }
    }

    /// Channels of `fingerprint` that were handed out and not closed yet.
    nonisolated func openChannelCount(of fingerprint: IdentityFingerprint) -> Int {
        registry.channelCount(of: fingerprint)
    }

    /// Connections of `fingerprint` the host can close on a revocation, channels included.
    nonisolated func trackedConnectionCount(of fingerprint: IdentityFingerprint) -> Int {
        registry.connectionCount(of: fingerprint)
    }

    /// Where tests can stop a connection to make a revocation land at an exact moment.
    enum HostCheckpoint: Sendable, Equatable {
        /// TLS finished and the peer is known; nothing was read or registered yet.
        case handshaken
        /// A channel request passed the checks and is registered; the reply was not sent yet.
        case authorized
        /// The reply went out; the channel was not handed over yet.
        case replied
    }

    /// Test seam: `hook` runs at every checkpoint and holds the connection for as long as it takes.
    func setCheckpoint(_ hook: (@Sendable (HostCheckpoint, IdentityFingerprint) async -> Void)?) {
        checkpoint = hook
    }

    private func pause(at point: HostCheckpoint, peer: IdentityFingerprint) async {
        if let checkpoint { await checkpoint(point, peer) }
    }

    /// TLS 1.3 with this identity and a required client certificate.
    public nonisolated static func listenerParameters(for identity: DeviceIdentity) -> NWParameters {
        PairingTLS.hostParameters(identity: identity)
    }

    /// TLS on a specific private IP and TCP port, with no Bonjour registration.
    public nonisolated static func makeDirectListener(for identity: DeviceIdentity, at address: DirectAddress) throws -> NWListener {
        guard address.isPrivateIP else { throw DirectListenerError.privateIPRequired }
        let parameters = listenerParameters(for: identity)
        parameters.requiredLocalEndpoint = address.endpoint
        return try NWListener(using: parameters)
    }

    public enum DirectListenerError: Error {
        case privateIPRequired
    }

    // MARK: Connections

    private func serve(_ connection: PairingConnection) async {
        var tracking: UUID?
        var handedOff = false
        defer {
            // A connection that became a channel stays open and registered: its consumer owns it now.
            if !handedOff {
                if let tracking { registry.untrack(tracking) }
                connection.cancel()
            }
        }
        do {
            try await connection.start(timeout: policy.handshakeTimeout)
            // The transport verified that the client holds a P-256 key; this is who it is.
            guard let peer = connection.peerFingerprint() else { return }
            await pause(at: .handshaken, peer: peer)
            let id = registry.track(connection, of: peer)
            tracking = id
            let message = try PairingWire.decodeClientMessage(
                try await connection.receiveFrame(timeout: policy.messageTimeout)
            )
            switch message.purpose {
            case .pair:
                try await servePairing(message, from: peer, over: connection)
            case .verify:
                try await serveVerification(message, from: peer, over: connection)
            case .channel:
                handedOff = try await serveChannel(message, from: peer, over: connection, id: id)
            }
        } catch {
            // A peer that is slow, malformed or gone is simply disconnected.
        }
    }

    private func servePairing(
        _ message: PairingWire.ClientMessage,
        from peer: IdentityFingerprint,
        over connection: PairingConnection
    ) async throws {
        let invitationBefore = authority.invitation
        let attempt = authority.attempt(
            invitationID: message.invitationID,
            proof: message.proof,
            deviceName: PairingWire.sanitizedName(message.deviceName),
            clientFingerprint: peer,
            now: now()
        )
        if authority.invitation != invitationBefore {
            invitationTimer?.cancel()
            invitationTimer = nil
            emit(.invitationChanged(authority.invitation))
        }

        let request: PairingRequest
        switch attempt {
        case .rejected(let rejection):
            emit(.attemptRejected(rejection))
            try await reply(PairingWire.Status(rejection), over: connection)
            return
        case .accepted(let accepted):
            request = accepted
        }

        let (decisions, continuation) = AsyncStream.makeStream(of: Decision.self)
        waiting = WaitingRequest(id: request.id, decisions: continuation, timer: scheduleExpiry(of: request))
        emit(.requestReceived(request))
        do {
            try await reply(.awaitingApproval, over: connection)
        } catch {
            abandon(request.id)
            throw error
        }

        // The only way to notice that the iPhone left is a read that ends. The iPhone sends nothing
        // more, so anything that arrives counts as leaving too. Closing the connection ends the read.
        Task { [weak self] in
            _ = try? await connection.receiveFrame()
            await self?.abandon(request.id)
        }

        var decision = Decision.cancelled
        for await next in decisions {
            decision = next
            break
        }
        abandon(request.id)

        switch decision {
        case .approved: try await reply(.approved, over: connection)
        case .rejected: try await reply(.rejected, over: connection)
        case .expired: try await reply(.expired, over: connection)
        case .failed: try await reply(.failed, over: connection)
        case .cancelled: break
        }
    }

    private func serveVerification(
        _ message: PairingWire.ClientMessage,
        from peer: IdentityFingerprint,
        over connection: PairingConnection
    ) async throws {
        guard message.invitationID == nil, message.proof == nil else { throw TransportError.protocolViolation }
        let device: PairedDevice?
        do {
            device = try store.device(with: peer)
        } catch {
            try await reply(.failed, over: connection)
            return
        }
        guard let device else {
            try await reply(.notTrusted, over: connection)
            return
        }
        emit(.deviceVerified(device))
        try await reply(.trusted, over: connection)
    }

    /// Authorizes the connection as a channel when the peer is a paired iPhone. Returns whether the connection
    /// was handed to the consumer of `channels`; when it was not, the caller closes it.
    private func serveChannel(
        _ message: PairingWire.ClientMessage,
        from peer: IdentityFingerprint,
        over connection: PairingConnection,
        id: UUID
    ) async throws -> Bool {
        guard message.invitationID == nil, message.proof == nil, let kind = message.channel else {
            throw TransportError.protocolViolation
        }
        // From the lookup to the registration there is no suspension. A revocation runs on this actor too:
        // either it ran before, and the device is unknown here, or it runs after, and closes the connection.
        let device: PairedDevice?
        do {
            device = try store.device(with: peer)
        } catch {
            try await reply(.failed, over: connection)
            return false
        }
        guard let device else {
            try await reply(.notTrusted, over: connection)
            return false
        }
        switch registry.promote(id, limit: policy.maximumChannelsPerDevice) {
        case .promoted:
            break
        case .closed:
            return false
        case .limitReached:
            try await reply(.failed, over: connection)
            return false
        }

        await pause(at: .authorized, peer: peer)
        try await reply(.authorized, over: connection)
        await pause(at: .replied, peer: peer)
        // A revocation that ran while the reply was on its way has closed the connection already.
        guard registry.isTracked(id) else { return false }

        let channel = AuthorizedChannel(
            id: id,
            peer: device,
            kind: kind,
            connection: connection.connection,
            queue: connection.queue
        ) { [registry] in registry.untrack(id) }
        if case .terminated = channelContinuation.yield(channel) {
            // Nobody consumes channels any more, so nobody would ever close this one.
            channel.close()
        }
        return true
    }

    /// A pairing request of this device stops being answerable, and every connection it holds ends.
    private func closeConnections(of fingerprint: IdentityFingerprint) {
        if let request = authority.pending, request.fingerprint == fingerprint {
            abandon(request.id)
        }
        registry.closeAll(of: fingerprint)
    }

    private func reply(_ status: PairingWire.Status, over connection: PairingConnection) async throws {
        let hostName = PairingWire.sanitizedName(displayName, fallback: "Mac")
        let payload = try PairingWire.payload(of: PairingWire.HostReply(status: status, hostName: hostName))
        try await connection.send(payload, timeout: policy.messageTimeout)
    }

    // MARK: State

    private enum Decision: Sendable {
        case approved
        case rejected
        case expired
        case failed
        /// The iPhone left, so there is nobody to answer.
        case cancelled
    }

    private struct WaitingRequest {
        let id: PairingRequest.ID
        let decisions: AsyncStream<Decision>.Continuation
        let timer: Task<Void, Never>
    }

    /// Reports the end of a request that left the authority, and wakes the connection that carries it.
    private func conclude(_ request: PairingRequest, as outcome: PairingOutcome, decision: Decision) {
        emit(.requestFinished(request.id, outcome))
        guard let current = waiting, current.id == request.id else { return }
        waiting = nil
        current.timer.cancel()
        current.decisions.yield(decision)
        current.decisions.finish()
    }

    /// The iPhone is gone or the connection ended. Does nothing when the request already has an outcome.
    private func abandon(_ requestID: PairingRequest.ID) {
        guard let request = authority.cancel(requestID) else { return }
        conclude(request, as: .cancelled, decision: .cancelled)
    }

    private func emit(_ event: PairingHostEvent) {
        eventContinuation.yield(event)
    }

    // MARK: Timers

    private func scheduleExpiry(of invitation: PairingInvitation) {
        invitationTimer?.cancel()
        let invitationID = invitation.code.invitationID
        invitationTimer = Task { [weak self, now] in
            await Self.sleep(until: invitation.expiresAt, now: now)
            guard !Task.isCancelled else { return }
            await self?.invitationDidExpire(invitationID)
        }
    }

    private func scheduleExpiry(of request: PairingRequest) -> Task<Void, Never> {
        Task { [weak self, now] in
            await Self.sleep(until: request.deadline, now: now)
            guard !Task.isCancelled else { return }
            await self?.requestDidExpire(request.id)
        }
    }

    private func invitationDidExpire(_ invitationID: Data) {
        guard authority.invitation?.code.invitationID == invitationID, authority.expireInvitation(now: now()) else { return }
        invitationTimer = nil
        emit(.invitationChanged(nil))
    }

    private func requestDidExpire(_ requestID: PairingRequest.ID) {
        guard let request = authority.expireRequest(requestID, now: now()) else { return }
        conclude(request, as: .expired, decision: .expired)
    }

    /// Sleeps until `date` by the injected clock. Wakes up early only when cancelled.
    private static func sleep(until date: Date, now: @Sendable () -> Date) async {
        while !Task.isCancelled {
            let remaining = date.timeIntervalSince(now())
            guard remaining > 0 else { return }
            try? await Task.sleep(for: .seconds(remaining))
        }
    }
}

private extension PairingWire.Status {
    init(_ rejection: PairingRejection) {
        switch rejection {
        case .invalid: self = .invalid
        case .expired: self = .expired
        case .alreadyUsed: self = .alreadyUsed
        }
    }
}
