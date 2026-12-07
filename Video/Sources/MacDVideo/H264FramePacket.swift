import CoreMedia
import Foundation

/// Encodes one H.264 access unit for delivery as a complete packet.
///
/// Version 1 has a 44-byte header. Integers are big-endian and signed fields use two's complement.
///
/// | Offset | Field |
/// | --- | --- |
/// | 0 | Version (`UInt8`, 1) |
/// | 1 | Flags (`UInt8`). Bits 0, 1 and 2 indicate keyframe, rounded PTS and rounded duration. |
/// | 2 | AVCC length field width (`UInt8`). Zero without parameter sets, otherwise 1, 2 or 4. |
/// | 3 | Reserved (`UInt8`, zero) |
/// | 4 | SPS byte count (`UInt16`) |
/// | 6 | PPS byte count (`UInt16`) |
/// | 8 | AVCC payload byte count (`UInt32`) |
/// | 12 | Presentation timestamp value (`Int64`) |
/// | 20 | Presentation timestamp timescale (`Int32`, positive) |
/// | 24 | Presentation timestamp epoch (`Int64`) |
/// | 32 | Duration value (`Int64`, nonnegative) |
/// | 40 | Duration timescale (`Int32`). Zero with zero value and no rounding flag when absent. |
/// | 44 | SPS, PPS and AVCC payload, in that order |
///
/// The duration has epoch zero. Both parameter sets must be present together on a keyframe,
/// or their counts must both be zero. H264Decoder checks the AVCC payload using the stream's
/// active parameter sets.
public enum H264FramePacket {
    public enum Failure: Swift.Error, Equatable {
        case invalidSize
        case unsupportedVersion(UInt8)
        case invalidHeader
        case invalidLengths
        case invalidParameterSets
        case invalidTiming
    }

    /// Maximum bytes in one packet, including its header and parameter sets.
    public static let maximumSize: Int = 8 * 1024 * 1024

    private static let headerSize = 44
    static let minimumSize = headerSize + 1
    private static let version: UInt8 = 1
    private static let keyFrameFlag: UInt8 = 1 << 0
    private static let roundedTimestampFlag: UInt8 = 1 << 1
    private static let roundedDurationFlag: UInt8 = 1 << 2
    private static let knownFlags = keyFrameFlag | roundedTimestampFlag | roundedDurationFlag

    public static func encode(_ unit: H264AccessUnit) throws -> Data {
        let parameters = unit.parameterSets
        guard let spsLength = UInt16(exactly: parameters?.sps.count ?? 0),
              let ppsLength = UInt16(exactly: parameters?.pps.count ?? 0),
              let nalWidth = UInt8(exactly: parameters?.nalUnitHeaderLength ?? 0),
              parameters == nil || nalWidth != 0 else {
            throw Failure.invalidParameterSets
        }
        try validateParameterSetFields(
            spsLength: Int(spsLength), ppsLength: Int(ppsLength), nalWidth: nalWidth,
            isKeyFrame: unit.isKeyFrame
        )

        let prefixSize = headerSize + Int(spsLength) + Int(ppsLength)
        guard unit.data.count <= maximumSize - prefixSize else { throw Failure.invalidSize }
        guard !unit.data.isEmpty else { throw Failure.invalidLengths }

        let timestamp = unit.presentationTimeStamp
        let duration = unit.duration
        let hasDuration = duration.isValid
        guard timestamp.isNumeric, timestamp.timescale > 0,
              !hasDuration || (duration.isNumeric && duration.timescale > 0 &&
                               duration.value >= 0 && duration.epoch == 0) else {
            throw Failure.invalidTiming
        }

        var flags: UInt8 = unit.isKeyFrame ? keyFrameFlag : 0
        if timestamp.flags.contains(.hasBeenRounded) { flags |= roundedTimestampFlag }
        if hasDuration && duration.flags.contains(.hasBeenRounded) { flags |= roundedDurationFlag }

        var packet = Data(capacity: prefixSize + unit.data.count)
        packet.append(contentsOf: [version, flags, nalWidth, 0])
        append(spsLength, to: &packet)
        append(ppsLength, to: &packet)
        append(UInt32(unit.data.count), to: &packet)
        append(timestamp.value, to: &packet)
        append(timestamp.timescale, to: &packet)
        append(timestamp.epoch, to: &packet)
        append(hasDuration ? duration.value : 0, to: &packet)
        append(hasDuration ? duration.timescale : 0, to: &packet)
        if let parameters {
            packet.append(parameters.sps)
            packet.append(parameters.pps)
        }
        packet.append(unit.data)
        return packet
    }

    public static func decode(_ packet: Data) throws -> H264AccessUnit {
        guard packet.count >= minimumSize, packet.count <= maximumSize else { throw Failure.invalidSize }

        return try packet.withUnsafeBytes { bytes in
            guard bytes[0] == version else { throw Failure.unsupportedVersion(bytes[0]) }
            let flags = bytes[1]
            let nalWidth = bytes[2]
            guard flags & ~knownFlags == 0, bytes[3] == 0 else { throw Failure.invalidHeader }
            let isKeyFrame = flags & keyFrameFlag != 0

            let spsLength = Int(read(UInt16.self, from: bytes, at: 4))
            let ppsLength = Int(read(UInt16.self, from: bytes, at: 6))
            let payloadLength = read(UInt32.self, from: bytes, at: 8)
            let prefixSize = headerSize + spsLength + ppsLength
            guard prefixSize < bytes.count, payloadLength == UInt32(bytes.count - prefixSize) else {
                throw Failure.invalidLengths
            }
            try validateParameterSetFields(
                spsLength: spsLength, ppsLength: ppsLength, nalWidth: nalWidth, isKeyFrame: isKeyFrame
            )

            let timestampScale = read(Int32.self, from: bytes, at: 20)
            let durationScale = read(Int32.self, from: bytes, at: 40)
            let durationValue = read(Int64.self, from: bytes, at: 32)
            let durationRounded = flags & roundedDurationFlag != 0
            guard timestampScale > 0, durationScale >= 0, durationValue >= 0,
                  durationScale != 0 || (durationValue == 0 && !durationRounded) else {
                throw Failure.invalidTiming
            }

            let timestamp = CMTime(
                value: read(Int64.self, from: bytes, at: 12), timescale: timestampScale,
                flags: flags & roundedTimestampFlag != 0 ? [.valid, .hasBeenRounded] : .valid,
                epoch: read(Int64.self, from: bytes, at: 24)
            )
            let duration = durationScale == 0 ? .invalid : CMTime(
                value: durationValue, timescale: durationScale,
                flags: durationRounded ? [.valid, .hasBeenRounded] : .valid, epoch: 0
            )

            let spsStart = packet.startIndex + headerSize
            let ppsStart = spsStart + spsLength
            let payloadStart = ppsStart + ppsLength
            let parameterSets = spsLength == 0 ? nil : H264ParameterSets(
                sps: Data(packet[spsStart..<ppsStart]),
                pps: Data(packet[ppsStart..<payloadStart]),
                nalUnitHeaderLength: Int32(nalWidth)
            )
            return H264AccessUnit(
                data: Data(packet[payloadStart..<packet.endIndex]), presentationTimeStamp: timestamp,
                duration: duration, isKeyFrame: isKeyFrame, parameterSets: parameterSets
            )
        }
    }

    private static func validateParameterSetFields(
        spsLength: Int, ppsLength: Int, nalWidth: UInt8, isKeyFrame: Bool
    ) throws {
        if spsLength == 0 && ppsLength == 0 && nalWidth == 0 { return }
        guard isKeyFrame, spsLength > 0, ppsLength > 0, [1, 2, 4].contains(nalWidth) else {
            throw Failure.invalidParameterSets
        }
    }

    private static func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var bigEndian = value.bigEndian
        withUnsafeBytes(of: &bigEndian) { data.append(contentsOf: $0) }
    }

    private static func read<T: FixedWidthInteger>(
        _ type: T.Type, from bytes: UnsafeRawBufferPointer, at offset: Int
    ) -> T {
        T(bigEndian: bytes.loadUnaligned(fromByteOffset: offset, as: type))
    }
}
