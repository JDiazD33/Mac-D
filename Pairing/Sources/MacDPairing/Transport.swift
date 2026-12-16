import Foundation
import Network
import Security
import Synchronization

/// What can go wrong on a connection. The host only closes on any of them;
/// the client turns them into `PairingError`.
enum TransportError: Error {
    case timedOut
    /// The other side closed the connection, or it ended before a whole frame arrived.
    case closed
    case protocolViolation
    case localNetworkDenied
    case network(NWError)

    init(waitingWith error: NWError, unsatisfiedReason: NWPath.UnsatisfiedReason?) {
        // TN3179 documents the path reason as the local network privacy signal for TCP.
        self = unsatisfiedReason == .localNetworkDenied ? .localNetworkDenied : .network(error)
    }
}

// MARK: - Callbacks as async calls

/// Delivers the result of one callback-based call exactly once, and honours a cancellation that
/// arrives before, during or after the call. The first result wins.
final class OneShot<Value: Sendable>: Sendable {
    typealias Continuation = CheckedContinuation<Value, any Error>

    private enum State {
        case idle
        case waiting(Continuation)
        /// A result arrived before the continuation was installed.
        case completed(Result<Value, any Error>)
        case finished
    }

    private let state = Mutex<State>(.idle)

    /// Returns false when the result is already known: the work must not start.
    func install(_ continuation: Continuation) -> Bool {
        let early: Result<Value, any Error>? = state.withLock { state in
            switch state {
            case .idle:
                state = .waiting(continuation)
                return nil
            case .completed(let result):
                state = .finished
                return result
            case .waiting, .finished:
                preconditionFailure("A continuation is installed only once")
            }
        }
        guard let early else { return true }
        continuation.resume(with: early)
        return false
    }

    func resume(_ result: Result<Value, any Error>) {
        let continuation: Continuation? = state.withLock { state in
            switch state {
            case .idle:
                state = .completed(result)
                return nil
            case .waiting(let continuation):
                state = .finished
                return continuation
            case .completed, .finished:
                return nil
            }
        }
        continuation?.resume(with: result)
    }
}

/// Runs `start` once and waits for the result it passes to `finish`.
/// Cancelling the task finishes the wait with `CancellationError` and calls `cancel`.
func bridge<Value: Sendable>(
    cancel: @escaping @Sendable () -> Void,
    start: (_ finish: @escaping @Sendable (Result<Value, any Error>) -> Void) -> Void
) async throws -> Value {
    let oneShot = OneShot<Value>()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Value, any Error>) in
            guard oneShot.install(continuation) else { return }
            start { oneShot.resume($0) }
        }
    } onCancel: {
        oneShot.resume(.failure(CancellationError()))
        cancel()
    }
}

/// Fails with `TransportError.timedOut` when `operation` takes longer than `seconds`.
/// The operation is cancelled in that case, which closes the connection it was using.
func withTimeout<Value: Sendable>(
    _ seconds: TimeInterval,
    operation: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    try await withThrowingTaskGroup(of: Value.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(for: .seconds(max(0, seconds)))
            throw TransportError.timedOut
        }
        defer { group.cancelAll() }
        guard let first = try await group.next() else { throw TransportError.closed }
        return first
    }
}

// MARK: - Connection

/// One NWConnection with async operations. Every operation reports cancellation promptly
/// and cancels the connection.
final class PairingConnection: Sendable {
    let connection: NWConnection
    /// Where the connection's callbacks run. A channel hands it to whoever takes the connection over.
    let queue = DispatchQueue(label: "com.macd.pairing.connection")

    init(_ connection: NWConnection) {
        self.connection = connection
    }

    /// Closes the connection once what is already queued has been sent.
    func cancel() {
        connection.cancel()
    }

    /// Closes the connection at once and drops whatever is still queued. Revocation uses it: a peer that
    /// is slow to read, or not reading at all, cannot keep a connection open that the person ended.
    func forceCancel() {
        connection.forceCancel()
    }

    /// Starts the connection and waits until TLS is ready. A connection that is only waiting
    /// has not established anything; a pinned identity that does not match ends up there.
    func start(timeout: TimeInterval) async throws {
        try await withTimeout(timeout) { try await self.awaitReady() }
    }

    func send(_ payload: Data, timeout: TimeInterval) async throws {
        let frame = try PairingWire.frame(payload)
        try await withTimeout(timeout) { try await self.write(frame) }
    }

    func receiveFrame(timeout: TimeInterval) async throws -> Data {
        try await withTimeout(timeout) { try await self.receiveFrame() }
    }

    /// Waits as long as it takes. The caller decides when to give up.
    func receiveFrame() async throws -> Data {
        let header = try await read(exactly: PairingWire.headerLength)
        let length = try PairingWire.payloadLength(header: header)
        return try await read(exactly: length)
    }

    /// The leaf certificate the other side presented, read from the TLS metadata once ready.
    /// Nil when there is none or its key is not P-256.
    func peerFingerprint() -> IdentityFingerprint? {
        guard let metadata = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else {
            return nil
        }
        let leaf = Mutex<SecCertificate?>(nil)
        _ = sec_protocol_metadata_access_peer_certificate_chain(metadata.securityProtocolMetadata) { certificate in
            leaf.withLock { leaf in
                if leaf == nil { leaf = sec_certificate_copy_ref(certificate).takeRetainedValue() }
            }
        }
        return leaf.withLock { $0 }.flatMap { IdentityFingerprint(certificate: $0) }
    }

    private func awaitReady() async throws {
        try await bridge(cancel: { [connection] in connection.cancel() }) { finish in
            connection.stateUpdateHandler = { [weak connection] state in
                switch state {
                case .ready:
                    finish(.success(()))
                case .waiting(let error):
                    finish(.failure(TransportError(
                        waitingWith: error,
                        unsatisfiedReason: connection?.currentPath?.unsatisfiedReason
                    )))
                case .failed(let error):
                    finish(.failure(TransportError.network(error)))
                case .cancelled:
                    finish(.failure(TransportError.closed))
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }

    /// Sends bytes as they are. Callers pass a whole frame.
    func write(_ frame: Data) async throws {
        try await bridge(cancel: { [connection] in connection.cancel() }) { finish in
            connection.send(content: frame, completion: .contentProcessed { error in
                finish(error.map { .failure(TransportError.network($0)) } ?? .success(()))
            })
        }
    }

    private func read(exactly count: Int) async throws -> Data {
        try await bridge(cancel: { [connection] in connection.cancel() }) { finish in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                if let error {
                    finish(.failure(TransportError.network(error)))
                } else if let data, data.count == count {
                    finish(.success(data))
                } else {
                    finish(.failure(TransportError.closed))
                }
            }
        }
    }
}

// MARK: - TLS

/// What the other side presented during the handshake, as seen by a verify block.
final class PeerRecorder: Sendable {
    enum Presentation: Equatable, Sendable {
        case fingerprint(IdentityFingerprint)
        /// A certificate whose key is not P-256.
        case unsupported
    }

    private let state = Mutex<Presentation?>(nil)

    var presented: Presentation? { state.withLock { $0 } }

    func record(_ presentation: Presentation) {
        state.withLock { $0 = presentation }
    }

    /// True when a certificate was presented and it is not the expected identity.
    func presentedOtherThan(_ expected: IdentityFingerprint) -> Bool {
        presentedOutside([expected])
    }

    /// True when a certificate was presented and it is none of the expected identities.
    func presentedOutside(_ expected: Set<IdentityFingerprint>) -> Bool {
        guard let presented else { return false }
        guard case .fingerprint(let fingerprint) = presented else { return true }
        return !expected.contains(fingerprint)
    }
}

enum PairingTLS {
    /// Mutual TLS 1.3 with a P-256 certificate on both sides. The Mac accepts any P-256 client
    /// (the pairing messages decide what that client may do); the iPhone only accepts the pinned Mac.
    static func hostParameters(identity: DeviceIdentity) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        configure(options, identity: identity)
        sec_protocol_options_set_peer_authentication_required(options, true)
        sec_protocol_options_set_verify_block(options, { _, trust, complete in
            complete(leafFingerprint(of: trust) != nil)
        }, DispatchQueue(label: "com.macd.pairing.verify"))
        return makeParameters(tls: tls)
    }

    static func clientParameters(
        identity: DeviceIdentity,
        expecting expected: IdentityFingerprint,
        recorder: PeerRecorder
    ) -> NWParameters {
        clientParameters(identity: identity, expecting: [expected], recorder: recorder)
    }

    /// Like the single-identity form, for an iPhone that knows several Macs and finds out which one answers.
    /// The verify block accepts any of them and records the one that was presented; every other identity
    /// fails the handshake before the iPhone presents its certificate.
    static func clientParameters(
        identity: DeviceIdentity,
        expecting expected: Set<IdentityFingerprint>,
        recorder: PeerRecorder
    ) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        configure(options, identity: identity)
        sec_protocol_options_set_verify_block(options, { _, trust, complete in
            let fingerprint = leafFingerprint(of: trust)
            recorder.record(fingerprint.map(PeerRecorder.Presentation.fingerprint) ?? .unsupported)
            complete(fingerprint.map(expected.contains) ?? false)
        }, DispatchQueue(label: "com.macd.pairing.verify"))
        return makeParameters(tls: tls)
    }

    /// Wi-Fi gives each connection a WMM access category from its service class. A session is live video
    /// plus the pointer input that steers it, so it asks for the video category instead of best effort. The
    /// Mac accepts every channel on one listener and cannot tell them apart before the first message, so one
    /// class covers all of them; the pairing and control connections carry so little that it does not matter.
    static let serviceClass = NWParameters.ServiceClass.interactiveVideo

    private static func makeParameters(tls: NWProtocolTLS.Options) -> NWParameters {
        let parameters = NWParameters(tls: tls, tcp: tcpOptions())
        parameters.serviceClass = serviceClass
        return parameters
    }

    /// Seconds of silence before the first probe, between probes, and unanswered probes before the
    /// connection is dropped. A peer that vanished without closing (Wi-Fi gone, device off) is noticed
    /// after about 30 seconds, which ends the channel that would otherwise stay registered forever.
    static let keepaliveIdle = 15
    static let keepaliveInterval = 5
    static let keepaliveCount = 3

    /// Messages are small and each waits for an answer, so there is nothing to batch.
    /// Keepalive applies to every connection of both sides, because the Mac cannot tell a channel from
    /// a pairing before the first message.
    private static func tcpOptions() -> NWProtocolTCP.Options {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = keepaliveIdle
        tcp.keepaliveInterval = keepaliveInterval
        tcp.keepaliveCount = keepaliveCount
        return tcp
    }

    private static func configure(_ options: sec_protocol_options_t, identity: DeviceIdentity) {
        // Without a local identity the handshake fails on both sides, which is the safe outcome.
        if let local = sec_identity_create(identity.secIdentity) {
            sec_protocol_options_set_local_identity(options, local)
        }
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv13)
        // Every connection does a full handshake, so the verify block always runs.
        sec_protocol_options_set_tls_resumption_enabled(options, false)
        sec_protocol_options_set_tls_tickets_enabled(options, false)
    }

    private static func leafFingerprint(of trust: sec_trust_t) -> IdentityFingerprint? {
        let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
        let chain = SecTrustCopyCertificateChain(secTrust) as? [SecCertificate]
        return chain?.first.flatMap { IdentityFingerprint(certificate: $0) }
    }
}
