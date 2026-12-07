import Foundation

/// Reassembles control messages from one authenticated byte stream.
public struct PointerControlReader {
    public enum Failure: Error, Equatable {
        case incompleteMessage
        case closed
    }

    private let format: PointerControlFormat
    private var pending = Data()
    private var isClosed = false

    public init(format: PointerControlFormat = .legacy) {
        self.format = format
    }

    /// Delivers messages in order. After an error, close the connection and discard the reader.
    public mutating func append(
        _ bytes: Data,
        onMessage: (PointerControlMessage) throws -> Void
    ) throws {
        var index = bytes.startIndex
        while let message = try nextMessage(in: bytes, from: &index) {
            do {
                try onMessage(message)
            } catch {
                close()
                throw error
            }
        }
    }

    /// Read one message so a caller can release the reader before dispatching it.
    mutating func nextMessage(in bytes: Data, from index: inout Data.Index) throws -> PointerControlMessage? {
        guard !isClosed else { throw Failure.closed }
        guard index < bytes.endIndex else { return nil }

        do {
            let frameSize: Int
            switch format {
            case .legacy:
                frameSize = PointerControlPacket.size
            case .extended, .continuousTouch:
                appendBytes(bytes, from: &index, upTo: ExtendedPointerControlPacket.headerSize)
                guard pending.count >= ExtendedPointerControlPacket.headerSize else { return nil }
                frameSize = try ExtendedPointerControlPacket.frameSize(from: pending, format: format)
            }

            appendBytes(bytes, from: &index, upTo: frameSize)
            guard pending.count == frameSize else { return nil }
            let message = try PointerControlPacket.decode(pending, format: format)
            pending.removeAll(keepingCapacity: true)
            return message
        } catch {
            close()
            throw error
        }
    }

    private mutating func appendBytes(_ bytes: Data, from index: inout Data.Index, upTo size: Int) {
        guard pending.count < size else { return }
        let count = min(size - pending.count, bytes.endIndex - index)
        let end = index + count
        pending.append(contentsOf: bytes[index..<end])
        index = end
    }

    public mutating func finish() throws {
        guard !isClosed else { throw Failure.closed }
        let hasPartialMessage = !pending.isEmpty
        close()
        if hasPartialMessage { throw Failure.incompleteMessage }
    }

    private mutating func close() {
        isClosed = true
        pending = Data()
    }
}
