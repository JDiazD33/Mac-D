import CryptoKit
import Foundation
import Synchronization

/// The control and video streams of one session, and its optional on-demand audio stream.
public final class BoundSessionChannels: Sendable, Identifiable {
    /// The control channel's UUID on this side of the connection.
    public let id: UUID
    /// A shared log identifier derived from the offer. Use `id` for local authorization.
    public let diagnosticsID: String
    public let peer: PairedDevice
    public let controlKind: ChannelKind
    public let control: AuthorizedChannelIO
    public let video: AuthorizedChannelIO

    private struct AudioSlot {
        var closed = false
        var io: AuthorizedChannelIO?
    }

    private let audio = Mutex(AudioSlot())
    private let sessionKey: SymmetricKey

    fileprivate init(control: AuthorizedChannel, controlIO: AuthorizedChannelIO, videoIO: AuthorizedChannelIO, token: Data) {
        sessionKey = SymmetricKey(data: token)
        id = control.id
        diagnosticsID = SHA256.hash(data: token).prefix(8).map { String(format: "%02x", $0) }.joined()
        peer = control.peer
        controlKind = control.kind
        self.control = controlIO
        video = videoIO
    }

    deinit {
        close()
    }

    public enum AudioRole: Sendable {
        case host, client
    }

    /// Both ends already authenticated the peer over TLS. The fresh challenge binds this
    /// particular stream to the secret exchanged on this session's control/video channels.
    public func bindAudio(_ channel: AuthorizedChannel, as role: AudioRole) async throws -> AuthorizedChannelIO {
        let io = AuthorizedChannelIO(channel)
        do {
            guard channel.kind == .systemAudio else { throw PairingError.protocolViolation }
            guard channel.peer.fingerprint == peer.fingerprint else { throw PairingError.identityMismatch }
            try audio.withLock { slot in
                try Task.checkCancellation()
                guard !slot.closed, slot.io == nil else { throw PairingError.protocolViolation }
                slot.io = io
            }
            try await withTimeout(5) { [sessionKey] in
                switch role {
                case .host:
                    let offer = SecureRandom.data(count: 32)
                    try await io.write(offer)
                    let answer = try await SessionBindingWire.read(32, from: io)
                    guard HMAC<SHA256>.isValidAuthenticationCode(answer, authenticating: offer, using: sessionKey) else {
                        throw PairingError.protocolViolation
                    }
                    try await io.write(SessionBindingWire.accepted)
                case .client:
                    let offer = try await SessionBindingWire.read(32, from: io)
                    let answer = HMAC<SHA256>.authenticationCode(for: offer, using: sessionKey)
                    try await io.write(Data(answer))
                    guard try await SessionBindingWire.read(1, from: io) == SessionBindingWire.accepted else {
                        throw PairingError.protocolViolation
                    }
                }
            }
            try Task.checkCancellation()
            guard audio.withLock({ $0.io === io }) else { throw TransportError.closed }
            return io
        } catch {
            closeAudio(io)
            throw SessionBindingWire.bindingError(error)
        }
    }

    /// Mute even while the optional stream is still negotiating.
    public func closeAudio() {
        let io = audio.withLock { slot in
            defer { slot.io = nil }
            return slot.io
        }
        io?.close()
    }

    /// Late completion of an earlier audio attempt cannot close its replacement.
    public func closeAudio(_ io: AuthorizedChannelIO) {
        audio.withLock { if $0.io === io { $0.io = nil } }
        io.close()
    }

    /// Closes every stream. On the Mac use `SessionChannelBinding.close(sessionID:)` to also free the slot.
    public func close() {
        let io = audio.withLock { slot in
            slot.closed = true
            defer { slot.io = nil }
            return slot.io
        }
        io?.close()
        control.close()
        video.close()
    }
}

/// Binds two authorized TLS streams from the same peer to a single remote session.
/// Pass each channel to the binding once, before starting any application reads or writes.
public actor SessionChannelBinding {
    public enum NegotiationError: Error, Equatable, Sendable {
        /// The authenticated peer ended a versioned control stream before sending any offer bytes.
        case unsupportedControlVersion
    }

    private struct Offer: Sendable {
        let channel: AuthorizedChannel
        let io: AuthorizedChannelIO
        let token: Data
        let deadline: ContinuousClock.Instant
    }

    private enum State: Sendable {
        case idle
        case pending(Offer)
        case confirming(BoundSessionChannels)
        case active(BoundSessionChannels)

        var id: UUID? {
            switch self {
            case .idle: nil
            case .pending(let offer): offer.channel.id
            case .confirming(let session), .active(let session): session.id
            }
        }

        func close() {
            switch self {
            case .idle: break
            case .pending(let offer): offer.io.close()
            case .confirming(let session), .active(let session): session.close()
            }
        }
    }

    private let timeout: TimeInterval
    private var state = State.idle
    private var expiry: Task<Void, Never>?

    public init(timeout: TimeInterval = 20) {
        self.timeout = timeout
    }

    deinit {
        expiry?.cancel()
        state.close()
    }

    /// Starts a Mac-side offer. A new control channel replaces an incomplete offer.
    /// An active session keeps its slot until the caller closes it by ID.
    public func offer(control channel: AuthorizedChannel) async throws {
        let id = channel.id
        guard state.id != id else { throw PairingError.protocolViolation }
        let io = AuthorizedChannelIO(channel)
        var offered = false
        defer { if !offered { io.close() } }

        try Task.checkCancellation()
        guard [.control, .controlV2, .controlV3].contains(channel.kind) else { throw PairingError.protocolViolation }
        let deadline = try SessionBindingWire.deadline(after: timeout)
        if case .active = state { throw PairingError.hostFailure }
        if let previous = state.id { close(sessionID: previous) }

        let token = SecureRandom.data(count: SessionBindingWire.tokenLength)
        state = .pending(Offer(channel: channel, io: io, token: token, deadline: deadline))
        expiry = Task { [weak self] in
            do {
                try await ContinuousClock().sleep(until: deadline)
            } catch {
                return
            }
            await self?.expire(sessionID: id)
        }

        do {
            try await io.write(token, timeout: try SessionBindingWire.remaining(until: deadline))
            try Task.checkCancellation()
            guard state.id == id else { throw TransportError.closed }
            offered = true
        } catch {
            close(sessionID: id)
            throw SessionBindingWire.bindingError(error)
        }
    }

    /// Accepts a Mac-side video channel only when it answers the current control offer.
    public func accept(video channel: AuthorizedChannel) async throws -> BoundSessionChannels {
        let io = AuthorizedChannelIO(channel)
        var accepted = false
        defer { if !accepted { io.close() } }

        guard channel.kind == .video, case .pending(let offer) = state else {
            throw PairingError.protocolViolation
        }
        guard channel.peer.fingerprint == offer.channel.peer.fingerprint else {
            throw PairingError.identityMismatch
        }

        let id = offer.channel.id
        var claimed = false
        do {
            let answer = try await withTimeout(try SessionBindingWire.remaining(until: offer.deadline)) {
                try await SessionBindingWire.read(SessionBindingWire.tokenLength, from: io)
            }
            try Task.checkCancellation()
            let remaining = try SessionBindingWire.remaining(until: offer.deadline)
            guard case .pending(let current) = state, current.channel.id == id, answer == offer.token else {
                throw PairingError.protocolViolation
            }

            // Claim the offer before suspending. A racing or repeated video cannot use the token again.
            let session = BoundSessionChannels(control: offer.channel, controlIO: offer.io, videoIO: io, token: offer.token)
            state = .confirming(session)
            claimed = true
            try await io.write(SessionBindingWire.accepted, timeout: remaining)
            try Task.checkCancellation()
            _ = try SessionBindingWire.remaining(until: offer.deadline)
            guard case .confirming(let current) = state, current.id == id else { throw TransportError.closed }
            expiry?.cancel()
            expiry = nil
            state = .active(session)
            accepted = true
            return session
        } catch {
            if claimed { close(sessionID: id) }
            throw SessionBindingWire.bindingError(error)
        }
    }

    /// Ends a pending or active Mac-side session. A callback from an earlier session has no effect.
    public func close(sessionID: UUID) {
        guard state.id == sessionID else { return }
        expiry?.cancel()
        expiry = nil
        let closing = state
        state = .idle
        closing.close()
    }

    private func expire(sessionID: UUID) {
        if case .active = state { return }
        close(sessionID: sessionID)
    }

    /// Completes the iPhone-side handshake. Open video to the same pinned Mac in `openVideo`.
    /// One deadline covers reading the offer, opening video, and receiving the acceptance.
    public static func connect(
        control channel: AuthorizedChannel,
        timeout: TimeInterval = 20,
        openVideo: @escaping @Sendable () async throws -> AuthorizedChannel
    ) async throws -> BoundSessionChannels {
        let control = AuthorizedChannelIO(channel)
        var connected = false
        defer { if !connected { control.close() } }
        guard [.control, .controlV2, .controlV3].contains(channel.kind) else { throw PairingError.protocolViolation }
        let deadline = try SessionBindingWire.deadline(after: timeout)

        do {
            let session = try await withTimeout(try SessionBindingWire.remaining(until: deadline)) {
                let token = try await SessionBindingWire.read(
                    SessionBindingWire.tokenLength, from: control, isExtendedControlOffer: channel.kind != .control
                )
                let videoChannel = try await openVideo()
                let video = AuthorizedChannelIO(videoChannel)
                var accepted = false
                defer { if !accepted { video.close() } }
                guard videoChannel.kind == .video else { throw PairingError.protocolViolation }
                guard videoChannel.peer.fingerprint == channel.peer.fingerprint else {
                    throw PairingError.identityMismatch
                }

                try await video.write(token, timeout: try SessionBindingWire.remaining(until: deadline))
                let reply = try await SessionBindingWire.read(1, from: video)
                guard reply == SessionBindingWire.accepted else { throw PairingError.protocolViolation }
                try Task.checkCancellation()
                accepted = true
                return BoundSessionChannels(control: channel, controlIO: control, videoIO: video, token: token)
            }
            try Task.checkCancellation()
            _ = try SessionBindingWire.remaining(until: deadline)
            connected = true
            return session
        } catch {
            throw SessionBindingWire.bindingError(error)
        }
    }
}

private enum SessionBindingWire {
    static let tokenLength = 16
    static let accepted = Data([1])

    static func read(_ count: Int, from io: AuthorizedChannelIO, isExtendedControlOffer: Bool = false) async throws -> Data {
        var data = Data()
        while data.count < count {
            guard let bytes = try await io.read(maximumLength: count - data.count) else {
                try Task.checkCancellation()
                if isExtendedControlOffer && data.isEmpty {
                    throw SessionChannelBinding.NegotiationError.unsupportedControlVersion
                }
                throw TransportError.closed
            }
            data.append(bytes)
        }
        return data
    }

    static func deadline(after timeout: TimeInterval) throws -> ContinuousClock.Instant {
        guard timeout > 0, timeout < TimeInterval(Int64.max) else { throw PairingError.timedOut }
        return ContinuousClock().now.advanced(by: .seconds(timeout))
    }

    static func remaining(until deadline: ContinuousClock.Instant) throws -> TimeInterval {
        let remaining = ContinuousClock().now.duration(to: deadline)
        guard remaining > .zero else { throw PairingError.timedOut }
        let components = remaining.components
        return TimeInterval(components.seconds) + TimeInterval(components.attoseconds) / 1e18
    }

    static func bindingError(_ error: any Error) -> any Error {
        switch error as? TransportError {
        case .timedOut: PairingError.timedOut
        case .closed: PairingError.connectionFailed("The session channel closed")
        default: error
        }
    }
}
