import Foundation

/// One message on an ordered control connection already bound to an authenticated session.
///
/// | Offset | Version 1 field |
/// | --- | --- |
/// | 0 | Version (`UInt8`, 1) |
/// | 1 | Kind (`UInt8`). First presentation is 1, move is 2, click is 3, and double click is 4. |
/// | 2 | Reserved (`UInt16`, zero) |
/// | 4 | Horizontal delta (signed, big-endian `Int32`) |
/// | 8 | Vertical delta (signed, big-endian `Int32`) |
///
/// Movement deltas are in units of 1/256 point, rounded to nearest with ties away from zero.
/// Both deltas are zero for all other kinds.
public enum PointerControlPacket {
    public enum Failure: Swift.Error, Equatable {
        case invalidSize
        case unsupportedVersion(UInt8)
        case invalidHeader
        case invalidDelta
        case invalidPosition
        case invalidText
        case unsupportedMessage
    }

    public static let size: Int = 12

    /// Maximum absolute movement in points along either axis in one message.
    public static let maximumDelta: Double = 4_096
    static let maximumPublishedDelta: Double = 128

    private static let version: UInt8 = 1
    private static let unitsPerPoint: Double = 256

    private enum Kind: UInt8 {
        case firstPresentation = 1
        case move = 2
        case click = 3
        case doubleClick = 4
    }

    public static func encode(_ message: PointerControlMessage) throws -> Data {
        let (kind, dx, dy): (Kind, Int32, Int32) = switch message {
        case .firstPresentation: (.firstPresentation, 0, 0)
        case .input(.move(let dx, let dy)): (.move, try encodeDelta(dx), try encodeDelta(dy))
        case .input(.click): (.click, 0, 0)
        case .input(.doubleClick): (.doubleClick, 0, 0)
        case .directClick, .directTouch, .keyboard: throw Failure.unsupportedMessage
        }

        var packet = Data(capacity: size)
        packet.append(contentsOf: [version, kind.rawValue, 0, 0])
        withUnsafeBytes(of: dx.bigEndian) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: dy.bigEndian) { packet.append(contentsOf: $0) }
        return packet
    }

    public static func decode(_ packet: Data) throws -> PointerControlMessage {
        guard packet.count == size else { throw Failure.invalidSize }

        return try packet.withUnsafeBytes { bytes in
            guard bytes[0] == version else { throw Failure.unsupportedVersion(bytes[0]) }
            guard let kind = Kind(rawValue: bytes[1]), bytes[2] == 0, bytes[3] == 0 else {
                throw Failure.invalidHeader
            }

            let dx = Int32(bigEndian: bytes.loadUnaligned(fromByteOffset: 4, as: Int32.self))
            let dy = Int32(bigEndian: bytes.loadUnaligned(fromByteOffset: 8, as: Int32.self))
            guard kind == .move || (dx == 0 && dy == 0) else { throw Failure.invalidHeader }

            switch kind {
            case .firstPresentation: return .firstPresentation
            case .move: return .input(.move(dx: try decodeDelta(dx), dy: try decodeDelta(dy)))
            case .click: return .input(.click)
            case .doubleClick: return .input(.doubleClick)
            }
        }
    }

    public static func encode(_ message: PointerControlMessage, format: PointerControlFormat) throws -> Data {
        switch format {
        case .legacy: try encode(message)
        case .extended, .continuousTouch: try ExtendedPointerControlPacket.encode(message, format: format)
        }
    }

    public static func decode(_ packet: Data, format: PointerControlFormat) throws -> PointerControlMessage {
        switch format {
        case .legacy: try decode(packet)
        case .extended, .continuousTouch: try ExtendedPointerControlPacket.decode(packet, format: format)
        }
    }

    private static func encodeDelta(_ points: Double) throws -> Int32 {
        guard points.isFinite, abs(points) <= maximumDelta else { throw Failure.invalidDelta }
        return Int32((points * unitsPerPoint).rounded(.toNearestOrAwayFromZero))
    }

    private static func decodeDelta(_ units: Int32) throws -> Double {
        let points = Double(units) / unitsPerPoint
        guard abs(points) <= maximumDelta else { throw Failure.invalidDelta }
        return points
    }
}

/// Version 2 and 3 frames start with the version, kind, and a big-endian UInt16 payload size.
/// Existing actions carry their complete version 1 packet as the payload, so their validation stays identical.
enum ExtendedPointerControlPacket {
    static let headerSize = 4

    private enum Kind: UInt8 {
        case legacyAction = 1
        case directClick = 2
        case text = 3
        case key = 4
        case touchBegan = 5
        case touchMoved = 6
        case touchEnded = 7
        case touchCancelled = 8

        var touchPhase: DirectTouchPhase? {
            switch self {
            case .touchBegan: .began
            case .touchMoved: .moved
            case .touchEnded: .ended
            case .touchCancelled: .cancelled
            default: nil
            }
        }

        var payloadSize: ClosedRange<Int> {
            switch self {
            case .legacyAction: PointerControlPacket.size...PointerControlPacket.size
            case .directClick, .touchBegan, .touchMoved, .touchEnded, .touchCancelled: 16...16
            case .text: 1...RemoteKeyboardEvent.maximumTextUTF8Bytes
            case .key: 1...1
            }
        }
    }

    static func encode(_ message: PointerControlMessage, format: PointerControlFormat) throws -> Data {
        guard format.permits(message) else { throw PointerControlPacket.Failure.unsupportedMessage }
        let kind: Kind
        let payload: Data
        switch message {
        case .firstPresentation, .input:
            kind = .legacyAction
            payload = try PointerControlPacket.encode(message)
        case .directClick(let position):
            kind = .directClick
            payload = encodePosition(position)
        case .directTouch(let phase, let position):
            kind = switch phase {
            case .began: .touchBegan
            case .moved: .touchMoved
            case .ended: .touchEnded
            case .cancelled: .touchCancelled
            }
            payload = encodePosition(position)
        case .keyboard(.text(let text)):
            guard RemoteKeyboardEvent.acceptsText(text) else { throw PointerControlPacket.Failure.invalidText }
            kind = .text
            payload = Data(text.utf8)
        case .keyboard(.key(let key)):
            kind = .key
            payload = Data([key.rawValue])
        }
        var packet = Data([version(for: format), kind.rawValue])
        withUnsafeBytes(of: UInt16(payload.count).bigEndian) { packet.append(contentsOf: $0) }
        packet.append(payload)
        return packet
    }

    static func frameSize(from header: Data, format: PointerControlFormat) throws -> Int {
        try readHeader(header, format: format).frameSize
    }

    static func decode(_ packet: Data, format: PointerControlFormat) throws -> PointerControlMessage {
        let header = try readHeader(packet, format: format)
        guard packet.count == header.frameSize else { throw PointerControlPacket.Failure.invalidSize }
        let payload = packet.dropFirst(headerSize)
        switch header.kind {
        case .legacyAction:
            return try PointerControlPacket.decode(payload)
        case .directClick, .touchBegan, .touchMoved, .touchEnded, .touchCancelled:
            let position = try decodePosition(payload)
            return header.kind.touchPhase.map { .directTouch($0, position) } ?? .directClick(position)
        case .text:
            guard let text = String(validating: payload, as: UTF8.self), RemoteKeyboardEvent.acceptsText(text) else {
                throw PointerControlPacket.Failure.invalidText
            }
            return .keyboard(.text(text))
        case .key:
            guard let rawKey = payload.first, let key = RemoteKey(rawValue: rawKey) else {
                throw PointerControlPacket.Failure.invalidHeader
            }
            return .keyboard(.key(key))
        }
    }

    private static func version(for format: PointerControlFormat) -> UInt8 {
        format == .continuousTouch ? 3 : 2
    }

    private static func encodePosition(_ position: PointerPosition) -> Data {
        var payload = Data(capacity: 16)
        withUnsafeBytes(of: position.x.bitPattern.bigEndian) { payload.append(contentsOf: $0) }
        withUnsafeBytes(of: position.y.bitPattern.bigEndian) { payload.append(contentsOf: $0) }
        return payload
    }

    private static func decodePosition(_ payload: Data) throws -> PointerPosition {
        try payload.withUnsafeBytes { bytes in
            let x = Double(bitPattern: UInt64(bigEndian: bytes.loadUnaligned(as: UInt64.self)))
            let y = Double(bitPattern: UInt64(bigEndian: bytes.loadUnaligned(fromByteOffset: 8, as: UInt64.self)))
            guard let position = PointerPosition(x: x, y: y) else { throw PointerControlPacket.Failure.invalidPosition }
            return position
        }
    }

    private static func readHeader(_ packet: Data, format: PointerControlFormat) throws -> (kind: Kind, frameSize: Int) {
        guard packet.count >= headerSize else { throw PointerControlPacket.Failure.invalidSize }
        return try packet.withUnsafeBytes { bytes in
            guard bytes[0] == version(for: format) else { throw PointerControlPacket.Failure.unsupportedVersion(bytes[0]) }
            guard let kind = Kind(rawValue: bytes[1]), kind.touchPhase == nil || format == .continuousTouch else {
                throw PointerControlPacket.Failure.invalidHeader
            }
            let size = Int(UInt16(bigEndian: bytes.loadUnaligned(fromByteOffset: 2, as: UInt16.self)))
            guard kind.payloadSize.contains(size) else { throw PointerControlPacket.Failure.invalidSize }
            return (kind, headerSize + size)
        }
    }
}
