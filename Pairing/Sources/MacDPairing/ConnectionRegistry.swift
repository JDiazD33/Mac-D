import Foundation
import Synchronization

/// The live connections of the Mac, by the identity that TLS revealed for each, so that revoking a device can
/// close every one of them. A connection is here from the moment its peer is known until it ends, or, for a
/// channel, until the consumer closes it.
///
/// It is a plain locked object, not part of the host actor, because a channel's `close()` runs on any thread
/// and must unregister without waiting for the actor. It never calls out while holding its lock.
final class ConnectionRegistry: Sendable {
    private struct Entry {
        let peer: IdentityFingerprint
        let connection: PairingConnection
        var isChannel = false
    }

    enum Promotion: Equatable {
        case promoted
        /// A revocation or a failure already closed the connection.
        case closed
        /// The device already holds as many channels as the policy allows.
        case limitReached
    }

    private let entries = Mutex<[UUID: Entry]>([:])

    /// Tracks a connection whose peer TLS revealed. The returned ID stays with it until it is removed.
    func track(_ connection: PairingConnection, of peer: IdentityFingerprint) -> UUID {
        let id = UUID()
        entries.withLock { $0[id] = Entry(peer: peer, connection: connection) }
        return id
    }

    func isTracked(_ id: UUID) -> Bool {
        entries.withLock { $0[id] != nil }
    }

    /// Turns a tracked connection into an open channel of its peer, unless that peer holds `limit` already.
    /// Counting and marking happen under one lock, so concurrent requests cannot exceed the limit.
    func promote(_ id: UUID, limit: Int) -> Promotion {
        entries.withLock { entries in
            guard let entry = entries[id] else { return .closed }
            let open = entries.values.filter { $0.isChannel && $0.peer == entry.peer }.count
            guard open < limit else { return .limitReached }
            entries[id]?.isChannel = true
            return .promoted
        }
    }

    /// Forgets a connection without closing it. Removing one that is already gone does nothing.
    func untrack(_ id: UUID) {
        entries.withLock { _ = $0.removeValue(forKey: id) }
    }

    /// Forgets and closes every connection of `peer`, whatever it was doing: a pairing waiting for the
    /// person, a verification, an open channel. Returns how many it closed.
    @discardableResult
    func closeAll(of peer: IdentityFingerprint) -> Int {
        let closing = entries.withLock { entries in
            let ids = entries.filter { $0.value.peer == peer }.map(\.key)
            return ids.compactMap { entries.removeValue(forKey: $0)?.connection }
        }
        closing.forEach { $0.forceCancel() }
        return closing.count
    }

    /// Forgets and closes everything. The host does it when it is released.
    func closeAll() {
        let closing = entries.withLock { entries in
            defer { entries.removeAll() }
            return entries.values.map(\.connection)
        }
        closing.forEach { $0.forceCancel() }
    }

    /// Open channels of `peer`.
    func channelCount(of peer: IdentityFingerprint) -> Int {
        entries.withLock { $0.values.filter { $0.isChannel && $0.peer == peer }.count }
    }

    /// Connections of `peer` that are tracked, channels included.
    func connectionCount(of peer: IdentityFingerprint) -> Int {
        entries.withLock { $0.values.filter { $0.peer == peer }.count }
    }
}
