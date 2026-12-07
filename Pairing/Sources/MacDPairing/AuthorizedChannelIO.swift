import Foundation
import Network
import Synchronization

/// Byte-stream I/O for an established authorized channel. Use one adapter for each channel.
/// One read and one write may be in flight at the same time. Overlapping calls in the same
/// direction throw a `UsageError`.
public final class AuthorizedChannelIO: Sendable {
    public enum UsageError: Error, Equatable, Sendable {
        case invalidMaximumLength
        case invalidTimeout
        case readInProgress
        case writeInProgress
    }

    private struct State {
        var reading = false
        var writing = false
        var readEnd: Result<Void, TransportError>?
        var closed = false
    }

    private let channel: AuthorizedChannel
    private let state = Mutex(State())

    public init(_ channel: AuthorizedChannel) {
        self.channel = channel
    }

    /// Returns the next nonempty chunk, up to `maximumLength` bytes, or nil at EOF.
    /// If a chunk arrives with EOF or a transport error, the following read returns nil or throws.
    /// Cancelling a pending read closes the channel.
    public func read(maximumLength: Int = 64 * 1024) async throws -> Data? {
        guard maximumLength > 0, UInt32(exactly: maximumLength) != nil else {
            throw UsageError.invalidMaximumLength
        }
        try Task.checkCancellation()
        let previousEnd = try state.withLock { state in
            guard !state.closed else { throw TransportError.closed }
            guard !state.reading else { throw UsageError.readInProgress }
            state.reading = true
            return state.readEnd
        }
        defer { state.withLock { $0.reading = false } }
        if let previousEnd {
            try previousEnd.get()
            return nil
        }

        while true {
            let (data, end): (Data?, Result<Void, TransportError>?) = try await bridge(cancel: { self.close() }) { finish in
                channel.connection.receive(minimumIncompleteLength: 1, maximumLength: maximumLength) { data, context, isComplete, error in
                    let end: Result<Void, TransportError>?
                    if let error {
                        end = .failure(.network(error))
                    } else {
                        let finishedStream = isComplete && (context?.isFinal ?? true)
                        end = finishedStream ? .success(()) : nil
                    }
                    finish(.success((data, end)))
                }
            }
            try state.withLock { state in
                guard !state.closed else { throw TransportError.closed }
                state.readEnd = end
            }
            if let data, !data.isEmpty {
                return data
            }
            if let end {
                try end.get()
                return nil
            }
        }
    }

    /// A bounded read used by short exchanges on the open channel. A timeout closes the channel.
    public func read(maximumLength: Int = 64 * 1024, timeout: TimeInterval) async throws -> Data? {
        guard timeout >= 0, timeout < TimeInterval(Int64.max) else {
            throw UsageError.invalidTimeout
        }
        return try await withTimeout(timeout) {
            try await self.read(maximumLength: maximumLength)
        }
    }

    /// Waits for the connection to process all bytes. Timing out or cancelling a pending write
    /// closes the channel.
    public func write(_ bytes: Data, timeout: TimeInterval = 10, maximumOutstandingBytes: UInt32? = nil) async throws {
        guard timeout >= 0, timeout < TimeInterval(Int64.max) else {
            throw UsageError.invalidTimeout
        }
        try Task.checkCancellation()
        try state.withLock { state in
            guard !state.closed else { throw TransportError.closed }
            guard !state.writing else { throw UsageError.writeInProgress }
            state.writing = true
        }
        defer { state.withLock { $0.writing = false } }
        guard !bytes.isEmpty else { return }

        try await withTimeout(timeout) {
            try await bridge(cancel: { self.close() }) { finish in
                self.channel.connection.send(content: bytes, completion: .contentProcessed { error in
                    finish(error.map { .failure(TransportError.network($0)) } ?? .success(()))
                })
            }
            // contentProcessed can fire while TCP still holds several hundred kilobytes.
            // Let a live source replace its pending image while the acknowledged bytes catch up.
            if let maximumOutstandingBytes {
                do {
                    while let tcp = self.channel.connection.metadata(definition: NWProtocolTCP.definition) as? NWProtocolTCP.Metadata,
                          tcp.availableSendBuffer > maximumOutstandingBytes {
                        try await Task.sleep(for: .milliseconds(10))
                    }
                    try Task.checkCancellation()
                    if self.state.withLock({ $0.closed }) { throw TransportError.closed }
                } catch {
                    self.close()
                    throw error
                }
            }
        }
    }

    /// Closes the authorized channel and aborts pending I/O immediately.
    public func close() {
        let shouldClose = state.withLock { state in
            guard !state.closed else { return false }
            state.closed = true
            return true
        }
        if shouldClose {
            // Stop queued writes before the channel's close callback unregisters it.
            channel.connection.forceCancel()
            channel.close()
        }
    }
}
