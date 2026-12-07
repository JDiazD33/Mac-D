import Foundation

/// Wraps complete video packets for an ordered byte stream.
public enum H264FrameStream {
    private static let prefixSize = MemoryLayout<UInt32>.size

    public enum Failure: Error, Equatable {
        case invalidLength
        case incompleteFrame
        case closed
    }

    public static func encode(_ unit: H264AccessUnit) throws -> Data {
        let packet = try H264FramePacket.encode(unit)
        let length = UInt32(packet.count).bigEndian
        var framed = Data(capacity: prefixSize + packet.count)
        withUnsafeBytes(of: length) { framed.append(contentsOf: $0) }
        framed.append(packet)
        return framed
    }

    /// Feed bytes from one authenticated connection. Create a new reader on reconnect.
    public struct Reader {
        private var prefix: UInt32 = 0
        private var prefixCount = 0
        private var packet = Data()
        private var isClosed = false

        public init() {}

        /// Delivers frames in order and retains at most one incomplete packet.
        /// After an error, discard the reader and close the connection.
        public mutating func append(
            _ bytes: Data,
            onFrame: (H264AccessUnit) throws -> Void
        ) throws {
            guard !isClosed else { throw Failure.closed }
            do {
                var index = bytes.startIndex
                while index < bytes.endIndex {
                    if prefixCount < H264FrameStream.prefixSize {
                        prefix = (prefix << 8) | UInt32(bytes[index])
                        prefixCount += 1
                        index += 1
                        if prefixCount == H264FrameStream.prefixSize {
                            guard (H264FramePacket.minimumSize...H264FramePacket.maximumSize).contains(Int(prefix)) else {
                                throw Failure.invalidLength
                            }
                        }
                        continue
                    }

                    let length = Int(prefix)
                    let copied = min(length - packet.count, bytes.endIndex - index)
                    let end = index + copied
                    packet.append(contentsOf: bytes[index..<end])
                    index = end

                    if packet.count == length {
                        let unit = try H264FramePacket.decode(packet)
                        clear()
                        try onFrame(unit)
                    }
                }
            } catch {
                close()
                throw error
            }
        }

        /// Checks that end of stream arrived between frames.
        public mutating func finish() throws {
            guard !isClosed else { throw Failure.closed }
            let hasPartialFrame = prefixCount != 0
            close()
            if hasPartialFrame { throw Failure.incompleteFrame }
        }

        private mutating func clear() {
            prefix = 0
            prefixCount = 0
            packet = Data()
        }

        private mutating func close() {
            isClosed = true
            clear()
        }
    }
}
