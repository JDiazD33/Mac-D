import Foundation
import Network

/// A TLS 1.3 connection whose two identities were verified and that the Mac authorized for a paired
/// device. Video and control run their own protocol on `connection` once they receive the channel.
public final class AuthorizedChannel: Sendable, Identifiable {
    /// Fresh for every channel, on each side. Bind session state to it, never to message contents.
    public let id: UUID
    /// The paired device at the other end: the iPhone on the Mac, the Mac on the iPhone.
    public let peer: PairedDevice
    public let kind: ChannelKind
    /// Already established. Its callbacks run on `queue`.
    public let connection: NWConnection
    public let queue: DispatchQueue
    private let onClose: @Sendable () -> Void

    init(
        id: UUID = UUID(),
        peer: PairedDevice,
        kind: ChannelKind,
        connection: NWConnection,
        queue: DispatchQueue,
        onClose: @escaping @Sendable () -> Void = {}
    ) {
        self.id = id
        self.peer = peer
        self.kind = kind
        self.connection = connection
        self.queue = queue
        self.onClose = onClose
    }

    /// Closes the connection. Call it when the channel's work ends. Revocation also closes it.
    public func close() {
        connection.cancel()
        onClose()
    }
}
