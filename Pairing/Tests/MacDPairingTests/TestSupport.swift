import Foundation
import Network
import Security
import Synchronization
import Testing
@testable import MacDPairing

// MARK: - Waiting

/// Polls until `check` returns a value. Returns nil after `timeout`, so a missing event fails fast.
func eventually<Value: Sendable>(
    timeout: Duration = .seconds(10),
    _ check: @Sendable () async -> Value?
) async -> Value? {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while clock.now < deadline {
        if let value = await check() { return value }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await check()
}

/// Gives something a moment to happen, to show that it does not. Only for negative checks.
func settle(_ duration: Duration = .milliseconds(300)) async {
    try? await Task.sleep(for: duration)
}

// MARK: - Events

/// Records everything a host emits, in order.
final class EventLog: Sendable {
    private let storage = Mutex<[PairingHostEvent]>([])

    init(_ stream: AsyncStream<PairingHostEvent>) {
        Task { [self] in
            for await event in stream {
                storage.withLock { $0.append(event) }
            }
        }
    }

    var events: [PairingHostEvent] { storage.withLock { $0 } }

    func wait<Value: Sendable>(
        timeout: Duration = .seconds(10),
        _ select: @escaping @Sendable ([PairingHostEvent]) -> Value?
    ) async -> Value? {
        await eventually(timeout: timeout) { select(self.events) }
    }

    func waitForRequest() async -> PairingRequest? {
        await wait { $0.compactMap(\.receivedRequest).first }
    }

    func waitForOutcome(of request: PairingRequest) async -> PairingOutcome? {
        await wait { events in
            events.compactMap { event -> PairingOutcome? in
                if case .requestFinished(request.id, let outcome) = event { outcome } else { nil }
            }.first
        }
    }

    func waitFor(_ event: PairingHostEvent) async -> Bool {
        await wait { $0.contains(event) ? true : nil } == true
    }
}

extension PairingHostEvent {
    var receivedRequest: PairingRequest? {
        if case .requestReceived(let request) = self { request } else { nil }
    }

    var rejection: PairingRejection? {
        if case .attemptRejected(let rejection) = self { rejection } else { nil }
    }

    var verifiedDevice: PairedDevice? {
        if case .deviceVerified(let device) = self { device } else { nil }
    }

    var revokedFingerprint: IdentityFingerprint? {
        if case .deviceRevoked(let fingerprint) = self { fingerprint } else { nil }
    }

    var isInvitationChange: Bool {
        if case .invitationChanged = self { true } else { false }
    }

    /// Everything except invitation changes: what the person would be asked about or told.
    var isAttemptRelated: Bool {
        switch self {
        case .invitationChanged, .deviceRevoked: false
        case .requestReceived, .requestFinished, .attemptRejected, .deviceVerified: true
        }
    }
}

// MARK: - Policies

extension PairingPolicy {
    /// Long enough to be robust on a busy machine; tests of a timeout override the one they need.
    static let test = PairingPolicy(
        invitationLifetime: 30,
        approvalTimeout: 10,
        handshakeTimeout: 5,
        messageTimeout: 5,
        maximumConnections: 4,
        maximumChannelsPerDevice: 8
    )

    func with(
        invitationLifetime: TimeInterval? = nil,
        approvalTimeout: TimeInterval? = nil,
        handshakeTimeout: TimeInterval? = nil,
        messageTimeout: TimeInterval? = nil,
        maximumConnections: Int? = nil,
        maximumChannelsPerDevice: Int? = nil
    ) -> PairingPolicy {
        PairingPolicy(
            invitationLifetime: invitationLifetime ?? self.invitationLifetime,
            approvalTimeout: approvalTimeout ?? self.approvalTimeout,
            handshakeTimeout: handshakeTimeout ?? self.handshakeTimeout,
            messageTimeout: messageTimeout ?? self.messageTimeout,
            maximumConnections: maximumConnections ?? self.maximumConnections,
            maximumChannelsPerDevice: maximumChannelsPerDevice ?? self.maximumChannelsPerDevice
        )
    }
}

// MARK: - Listeners

/// Starts a listener and returns its port once it is ready.
func startListener(_ listener: NWListener) async throws -> NWEndpoint.Port {
    try await bridge(cancel: { listener.cancel() }) { (finish: @escaping @Sendable (Result<Void, any Error>) -> Void) in
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: finish(.success(()))
            case .failed(let error): finish(.failure(error))
            case .cancelled: finish(.failure(CancellationError()))
            default: break
            }
        }
        listener.start(queue: DispatchQueue(label: "com.macd.tests.listener"))
    }
    return try #require(listener.port)
}

/// A host listening on the loopback interface: real TLS, no Bonjour and no local network prompt.
final class LoopbackHost: Sendable {
    let host: PairingHost
    let identity: DeviceIdentity
    let log: EventLog
    let endpoint: NWEndpoint
    let port: NWEndpoint.Port
    private let listener: NWListener

    private init(host: PairingHost, identity: DeviceIdentity, log: EventLog, listener: NWListener, port: NWEndpoint.Port) {
        self.host = host
        self.identity = identity
        self.log = log
        self.listener = listener
        self.port = port
        endpoint = .hostPort(host: "127.0.0.1", port: port)
    }

    /// The same listener through the IPv6 loopback address: another address for the same Mac.
    var ipv6Endpoint: NWEndpoint {
        .hostPort(host: .ipv6(.loopback), port: port)
    }

    static func start(
        displayName: String = "Mac D QA",
        identity: DeviceIdentity? = nil,
        store: any PairedDeviceStore = InMemoryPairedDeviceStore(),
        policy: PairingPolicy = .test,
        now: @escaping @Sendable () -> Date = { Date() }
    ) async throws -> LoopbackHost {
        let identity = try identity ?? DeviceIdentity.ephemeral(commonName: displayName)
        let host = PairingHost(identity: identity, displayName: displayName, store: store, policy: policy, now: now)
        let log = EventLog(host.events)

        let parameters = PairingHost.listenerParameters(for: identity)
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters, on: .any)
        listener.newConnectionHandler = { connection in host.handle(connection) }
        let port = try await startListener(listener)
        return LoopbackHost(host: host, identity: identity, log: log, listener: listener, port: port)
    }

    func stop() {
        listener.cancel()
    }
}

/// Everything a stub host saw, and the connections it must close at the end.
final class StubRecord: Sendable {
    private let state = Mutex<(messages: [PairingWire.ClientMessage], peers: [IdentityFingerprint], live: [PairingConnection])>(([], [], []))

    var received: [PairingWire.ClientMessage] { state.withLock { $0.messages } }
    var peers: [IdentityFingerprint] { state.withLock { $0.peers } }

    func add(_ message: PairingWire.ClientMessage, from peer: IdentityFingerprint) {
        state.withLock {
            $0.messages.append(message)
            $0.peers.append(peer)
        }
    }

    func keep(_ connection: PairingConnection) {
        state.withLock { $0.live.append(connection) }
    }

    func closeAll() {
        for connection in state.withLock({ $0.live }) { connection.cancel() }
    }
}

/// A TLS listener on loopback that follows a script instead of the real host.
/// It completes the handshake and reads the first message, then hands the connection to the script.
final class StubHost: Sendable {
    typealias Script = @Sendable (PairingConnection, PairingWire.ClientMessage) async -> Void

    let identity: DeviceIdentity
    let endpoint: NWEndpoint
    let record: StubRecord
    private let listener: NWListener

    private init(identity: DeviceIdentity, endpoint: NWEndpoint, record: StubRecord, listener: NWListener) {
        self.identity = identity
        self.endpoint = endpoint
        self.record = record
        self.listener = listener
    }

    /// A pairing code addressed to this stub.
    func makeCode() -> PairingCode {
        randomCode(for: identity.fingerprint)
    }

    static func start(identity: DeviceIdentity? = nil, script: @escaping Script) async throws -> StubHost {
        let identity = try identity ?? DeviceIdentity.ephemeral(commonName: "Stub")
        let record = StubRecord()
        let parameters = PairingHost.listenerParameters(for: identity)
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters, on: .any)
        listener.newConnectionHandler = { raw in
            Task {
                let connection = PairingConnection(raw)
                record.keep(connection)
                defer { connection.cancel() }
                guard (try? await connection.start(timeout: 5)) != nil,
                      let peer = connection.peerFingerprint(),
                      let payload = try? await connection.receiveFrame(timeout: 5),
                      let message = try? PairingWire.decodeClientMessage(payload) else { return }
                record.add(message, from: peer)
                await script(connection, message)
            }
        }
        let port = try await startListener(listener)
        return StubHost(identity: identity, endpoint: .hostPort(host: "127.0.0.1", port: port), record: record, listener: listener)
    }

    static func reply(_ connection: PairingConnection, _ status: PairingWire.Status, hostName: String? = "Mac D QA") async {
        let reply = PairingWire.HostReply(status: status, hostName: hostName)
        guard let payload = try? PairingWire.payload(of: reply) else { return }
        try? await connection.send(payload, timeout: 5)
    }

    func stop() {
        listener.cancel()
        record.closeAll()
    }
}

/// Counts what a silent TCP server accepted and how many of those the client closed.
final class SilentCounters: Sendable {
    private let state = Mutex<(accepted: Int, closed: Int, held: [NWConnection])>((0, 0, []))

    var accepted: Int { state.withLock { $0.accepted } }
    var closed: Int { state.withLock { $0.closed } }

    func accept(_ connection: NWConnection) {
        state.withLock {
            $0.accepted += 1
            $0.held.append(connection)
        }
        connection.start(queue: DispatchQueue(label: "com.macd.tests.silent"))
        drain(connection)
    }

    /// Reads and drops whatever arrives, such as a ClientHello, until the other side closes.
    private func drain(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [self] _, _, isComplete, error in
            if isComplete || error != nil {
                state.withLock { $0.closed += 1 }
            } else {
                drain(connection)
            }
        }
    }

    func closeAll() {
        for connection in state.withLock({ $0.held }) { connection.cancel() }
    }
}

/// A TCP listener that never speaks, so a TLS client waits for a handshake that never comes.
final class SilentServer: Sendable {
    let endpoint: NWEndpoint
    let counters: SilentCounters
    private let listener: NWListener

    private init(endpoint: NWEndpoint, counters: SilentCounters, listener: NWListener) {
        self.endpoint = endpoint
        self.counters = counters
        self.listener = listener
    }

    static func start() async throws -> SilentServer {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters, on: .any)
        let counters = SilentCounters()
        listener.newConnectionHandler = { connection in counters.accept(connection) }
        let port = try await startListener(listener)
        return SilentServer(endpoint: .hostPort(host: "127.0.0.1", port: port), counters: counters, listener: listener)
    }

    func stop() {
        listener.cancel()
        counters.closeAll()
    }
}

// MARK: - Keychain

/// A keychain configuration whose service is unique to one test, in the login keychain.
func uniqueKeychainConfiguration() -> KeychainConfiguration {
    KeychainConfiguration(service: "com.macd.tests.\(UUID().uuidString)", usesDataProtectionKeychain: false)
}

/// Deletes everything a configuration stored. Never throws, so it is safe in `defer`.
func cleanUp(_ configuration: KeychainConfiguration) {
    try? KeychainPairedDeviceStore(configuration: configuration).removeAll()
    try? KeychainIdentityStore(configuration: configuration).delete()
}

// MARK: - Clock and stores

/// Time that only moves when the test says so.
final class ManualClock: Sendable {
    private let current: Mutex<Date>

    init(_ start: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
        current = Mutex(start)
    }

    var now: Date { current.withLock { $0 } }

    func advance(by seconds: TimeInterval) {
        current.withLock { $0 = $0.addingTimeInterval(seconds) }
    }
}

struct StoreFailure: Error {}

/// A store that cannot save.
struct SaveFailingStore: PairedDeviceStore {
    func devices() throws -> [PairedDevice] { [] }
    func device(with fingerprint: IdentityFingerprint) throws -> PairedDevice? { nil }
    func save(_ device: PairedDevice) throws { throw StoreFailure() }
    func remove(_ fingerprint: IdentityFingerprint) throws {}
}

/// A store that keeps its records but cannot remove any.
struct RemoveFailingStore: PairedDeviceStore {
    let base: InMemoryPairedDeviceStore

    init(_ devices: [PairedDevice] = []) {
        base = InMemoryPairedDeviceStore(devices)
    }

    func devices() throws -> [PairedDevice] { base.devices() }
    func device(with fingerprint: IdentityFingerprint) throws -> PairedDevice? { base.device(with: fingerprint) }
    func save(_ device: PairedDevice) throws { base.save(device) }
    func remove(_ fingerprint: IdentityFingerprint) throws { throw StoreFailure() }
}

/// A store that cannot read.
struct ReadFailingStore: PairedDeviceStore {
    func devices() throws -> [PairedDevice] { throw StoreFailure() }
    func device(with fingerprint: IdentityFingerprint) throws -> PairedDevice? { throw StoreFailure() }
    func save(_ device: PairedDevice) throws {}
    func remove(_ fingerprint: IdentityFingerprint) throws {}
}

// MARK: - Fixtures

func makeFingerprint(_ seed: UInt8 = 0x11) -> IdentityFingerprint {
    IdentityFingerprint(bytes: Data(repeating: seed, count: IdentityFingerprint.byteCount))!
}

func makeClient(name: String = "iPhone de Ana", policy: PairingPolicy = .test) throws -> PairingClient {
    PairingClient(identity: try .ephemeral(commonName: "Mac D iPhone"), deviceName: name, policy: policy)
}

func randomCode(for host: IdentityFingerprint) -> PairingCode {
    PairingCode(invitationID: SecureRandom.data(count: 16), secret: SecureRandom.data(count: 32), hostFingerprint: host)
}

/// A record for a Mac, as the iPhone would have stored it after pairing.
func pairedRecord(of host: DeviceIdentity, name: String = "Mac D QA") -> PairedDevice {
    PairedDevice(fingerprint: host.fingerprint, name: name, pairedAt: Date())
}

// MARK: - Phone side

/// What the phone shows when the Mac displays the request.
final class Shown: Sendable {
    private let state = Mutex<(code: VerificationCode?, calls: Int)>((nil, 0))

    func record(_ code: VerificationCode) {
        state.withLock { $0 = (code, $0.calls + 1) }
    }

    var code: VerificationCode? { state.withLock { $0.code } }
    var calls: Int { state.withLock { $0.calls } }
}

typealias PairingTask = Task<PairedDevice, any Error>

/// Runs `pair` in its own task so the test can act on the Mac meanwhile.
func startPairing(
    _ client: PairingClient,
    code: PairingCode,
    at endpoint: NWEndpoint,
    hostName: String = "Mac D QA",
    shown: Shown = Shown()
) -> PairingTask {
    Task {
        try await client.pair(code: code, at: endpoint, hostName: hostName) { shown.record($0) }
    }
}

func failure(of task: PairingTask) async -> (any Error)? {
    if case .failure(let error) = await task.result { error } else { nil }
}

func failure(of operation: () async throws -> Void) async -> (any Error)? {
    do {
        try await operation()
        return nil
    } catch {
        return error
    }
}

/// A TLS connection that the test drives by hand, as a client that knows the Mac's identity.
func openRawConnection(
    to endpoint: NWEndpoint,
    expecting host: IdentityFingerprint,
    as identity: DeviceIdentity
) async throws -> PairingConnection {
    let parameters = PairingTLS.clientParameters(identity: identity, expecting: host, recorder: PeerRecorder())
    let connection = PairingConnection(NWConnection(to: endpoint, using: parameters))
    try await connection.start(timeout: 5)
    return connection
}

/// Sends one message and reads the reply.
func exchange(_ connection: PairingConnection, _ message: PairingWire.ClientMessage) async throws -> PairingWire.HostReply {
    try await connection.send(PairingWire.payload(of: message), timeout: 5)
    return try PairingWire.decodeHostReply(try await connection.receiveFrame(timeout: 5))
}

/// Passes when the other side closed the connection, fails when the wait ran out instead.
func expectClosedByPeer(_ connection: PairingConnection, sourceLocation: SourceLocation = #_sourceLocation) async {
    do {
        _ = try await connection.receiveFrame(timeout: 5)
        Issue.record("The connection stayed open and sent data", sourceLocation: sourceLocation)
    } catch TransportError.timedOut {
        Issue.record("The peer did not close the connection", sourceLocation: sourceLocation)
    } catch {
        // Closed, reset or cancelled: all mean the peer is gone.
    }
}

// MARK: - Pairing a phone

/// Pairs `phone` with `mac` through the whole protocol, with a person who approves. Returns the phone's
/// record of the Mac, which the caller stores where the test needs it.
func pair(_ phone: PairingClient, with mac: LoopbackHost, hostName: String = "Mac D QA") async throws -> PairedDevice {
    let seen = mac.log.events.compactMap(\.receivedRequest).count
    let invitation = await mac.host.openInvitation()
    let pairing = startPairing(phone, code: invitation.code, at: mac.endpoint, hostName: hostName)
    let request = try #require(await mac.log.wait { $0.compactMap(\.receivedRequest).dropFirst(seen).first })
    await mac.host.approve(request.id)
    return try await pairing.value
}

extension Identification {
    var trustedDevice: PairedDevice? {
        if case .trusted(let device) = self { device } else { nil }
    }

    var revokedDevice: PairedDevice? {
        if case .revoked(let device) = self { device } else { nil }
    }
}

// MARK: - Channels

/// The error `openChannel` throws. A channel that opens against expectations is closed and reported as no error.
func openingFailure(
    of phone: PairingClient,
    _ kind: ChannelKind = .control,
    to host: PairedDevice,
    at endpoint: NWEndpoint
) async -> (any Error)? {
    do {
        try await phone.openChannel(kind, to: host, at: endpoint).close()
        return nil
    } catch {
        return error
    }
}

/// Collects the channels a host hands out, in order. Close what is left with `closeAll()` when the test ends.
final class ChannelLog: Sendable {
    private let storage = Mutex<[AuthorizedChannel]>([])

    init(_ stream: AsyncStream<AuthorizedChannel>) {
        Task { [self] in
            for await channel in stream {
                storage.withLock { $0.append(channel) }
            }
        }
    }

    var channels: [AuthorizedChannel] { storage.withLock { $0 } }

    /// The `number`th channel (1 for the first), or nil when it does not arrive.
    func wait(for number: Int = 1, timeout: Duration = .seconds(10)) async -> AuthorizedChannel? {
        await eventually(timeout: timeout) { self.channels.count >= number ? self.channels[number - 1] : nil }
    }

    func closeAll() {
        for channel in channels { channel.close() }
    }
}

enum ChannelRead: Equatable, Sendable {
    case data(Data)
    /// The other side closed, or the connection was cancelled or reset.
    case ended
    /// Nothing arrived and nothing ended within the wait: the connection is open and quiet.
    case silent
}

extension AuthorizedChannel {
    /// Waits for bytes, for the end of the connection, or for `seconds` to pass. A test of a broken host
    /// then fails instead of waiting for ever.
    func readOnce(within seconds: TimeInterval = 5, maximumLength: Int = 4096) async -> ChannelRead {
        let connection = connection
        do {
            return try await withTimeout(seconds) {
                let outcome = try? await bridge(cancel: {}) { (finish: @escaping @Sendable (Result<ChannelRead, any Error>) -> Void) in
                    connection.receive(minimumIncompleteLength: 1, maximumLength: maximumLength) { data, _, _, error in
                        if let data, !data.isEmpty, error == nil {
                            finish(.success(.data(data)))
                        } else {
                            finish(.success(.ended))
                        }
                    }
                }
                return outcome ?? .silent
            }
        } catch {
            return .silent
        }
    }

    func sendBytes(_ bytes: Data) async throws {
        let connection = connection
        try await bridge(cancel: {}) { (finish: @escaping @Sendable (Result<Void, any Error>) -> Void) in
            connection.send(content: bytes, completion: .contentProcessed { error in
                finish(error.map { .failure(TransportError.network($0)) } ?? .success(()))
            })
        }
    }

    /// The identity TLS verified for the other end of this channel.
    var peerFingerprint: IdentityFingerprint? {
        PairingConnection(connection).peerFingerprint()
    }
}

/// Counts the bytes that still arrive before closure or the end of the observation window.
func drainByteCount(_ channel: AuthorizedChannel, within seconds: TimeInterval) async -> Int {
    let bytes = Mutex(0)
    let io = AuthorizedChannelIO(channel)
    try? await withTimeout(seconds) {
        while let chunk = try await io.read() {
            bytes.withLock { $0 += chunk.count }
        }
    }
    return bytes.withLock { $0 }
}

/// Passes when the channel ends within `limit`; fails when it stays open, quiet or not.
func expectChannelEnds(
    _ channel: AuthorizedChannel,
    within limit: TimeInterval = 2,
    sourceLocation: SourceLocation = #_sourceLocation
) async {
    let read = await channel.readOnce(within: limit)
    #expect(read == .ended, "The channel did not end within \(limit) seconds: \(read)", sourceLocation: sourceLocation)
}

/// Passes when both ends exchange bytes, which shows the connection is open and not just registered.
func expectChannelWorks(
    mac: AuthorizedChannel,
    phone: AuthorizedChannel,
    sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    try await phone.sendBytes(Data("ping".utf8))
    #expect(await mac.readOnce() == .data(Data("ping".utf8)), sourceLocation: sourceLocation)
    try await mac.sendBytes(Data("pong".utf8))
    #expect(await phone.readOnce() == .data(Data("pong".utf8)), sourceLocation: sourceLocation)
}

// MARK: - Making a race deterministic

/// Holds connections of the host at a checkpoint until the test lets go, so a revocation can land at that
/// exact moment. The host keeps working for everyone else meanwhile. Once released, nothing waits any more.
final class Hold: Sendable {
    private struct State {
        var arrived = false
        var released = false
        var waiting: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    var hasArrived: Bool { state.withLock { $0.arrived } }

    /// Called by the host's checkpoint hook. Returns when the test releases it.
    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let proceed = state.withLock { state -> Bool in
                state.arrived = true
                if state.released { return true }
                state.waiting.append(continuation)
                return false
            }
            if proceed { continuation.resume() }
        }
    }

    func release() {
        let waiting = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.released = true
            defer { state.waiting = [] }
            return state.waiting
        }
        waiting.forEach { $0.resume() }
    }

    func waitForArrival() async -> Bool {
        await eventually { self.hasArrived ? true : nil } == true
    }
}

extension PairingHost {
    /// Holds every connection that reaches `point` until the returned hold is released.
    func hold(at point: HostCheckpoint) -> Hold {
        let hold = Hold()
        setCheckpoint { reached, _ in
            if reached == point { await hold.wait() }
        }
        return hold
    }
}

// MARK: - Lifetimes and addresses

final class WeakReference<Object: AnyObject>: @unchecked Sendable {
    weak var object: Object?

    init(_ object: Object) {
        self.object = object
    }
}

/// Whether this Mac has `::1` on its loopback interface, so a test about IPv6 can tell a missing address
/// from a failure.
func hasIPv6Loopback() -> Bool {
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0, let first = list else { return false }
    defer { freeifaddrs(list) }
    let loopback = [UInt8](repeating: 0, count: 15) + [1]
    var cursor: UnsafeMutablePointer<ifaddrs>? = first
    while let entry = cursor {
        defer { cursor = entry.pointee.ifa_next }
        guard let address = entry.pointee.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET6) else { continue }
        let bytes = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { pointer in
            withUnsafeBytes(of: pointer.pointee.sin6_addr) { Array($0) }
        }
        if bytes == loopback { return true }
    }
    return false
}
