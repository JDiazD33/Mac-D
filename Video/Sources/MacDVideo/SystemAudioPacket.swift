import AudioToolbox
import CoreMedia
import Foundation

/// system-audio carries stereo 48 kHz PCM in little endian. Its 15-byte big-endian header holds
/// the frame count, a sample-format code, the PTS value and the PTS timescale:
///
///     offset  size  field
///     0       2     frame count, 1...4096
///     2       1     sample format: 0 Float32 interleaved, 1 Float32 planar (left plane, then right plane),
///                   2 Int16 interleaved
///     3       8     PTS value
///     11      4     PTS timescale
///     15      n     samples, frame count x 8 bytes (Float32) or x 4 bytes (Int16)
///
/// The Mac sends Int16 (code 2), half the bytes of the Float32 layouts that earlier builds sent.
/// The iPhone still decodes codes 0 and 1. A build that predates code 2 rejects the first packet
/// as invalid, so a mismatched pair ends the optional audio stream instead of playing noise.
public struct SystemAudioPacket: Sendable {
    public enum Failure: Error {
        case invalidFormat, invalidPacket, truncated
    }

    /// How the samples are laid out on the wire. The raw value is the header's format code.
    public enum SampleFormat: UInt8, Sendable {
        case float32Interleaved = 0
        case float32Planar = 1
        case int16Interleaved = 2

        var bytesPerFrame: Int {
            switch self {
            case .float32Interleaved, .float32Planar: 8
            case .int16Interleaved: 4
            }
        }
    }

    static let maximumFrames = 4096
    static let headerSize = 15
    static let sampleRate = 48_000
    /// Payload rate of the format the Mac sends, without the 15 header bytes of each packet.
    static let wireBytesPerSecond = sampleRate * SampleFormat.int16Interleaved.bytesPerFrame

    public let frameCount: Int
    public let sampleFormat: SampleFormat
    public let presentationTimeStamp: CMTime
    public let samples: Data

    public var isPlanar: Bool { sampleFormat == .float32Planar }

    /// Converts a ScreenCaptureKit buffer, planar or interleaved Float32, into Int16 interleaved PCM.
    init(capturing sample: CMSampleBuffer) throws {
        let frames = CMSampleBufferGetNumSamples(sample)
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        guard sample.isValid, CMSampleBufferDataIsReady(sample), (1...Self.maximumFrames).contains(frames),
              pts.isNumeric, pts.timescale > 0, pts.epoch == 0,
              let description = CMSampleBufferGetFormatDescription(sample),
              let format = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
              format.mFormatID == kAudioFormatLinearPCM, format.mChannelsPerFrame == 2,
              format.mSampleRate == 48_000, format.mBitsPerChannel == 32,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0 else { throw Failure.invalidFormat }
        let planar = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let bytesPerBuffer = frames * (planar ? 4 : 8)
        guard format.mBytesPerFrame == (planar ? 4 : 8) else { throw Failure.invalidFormat }

        samples = try sample.withAudioBufferList { buffers, _ in
            guard buffers.count == (planar ? 2 : 1) else { throw Failure.invalidFormat }
            var sources: [UnsafeRawPointer] = []
            for buffer in buffers {
                guard let bytes = buffer.mData, buffer.mNumberChannels == (planar ? 1 : 2),
                      Int(buffer.mDataByteSize) == bytesPerBuffer else { throw Failure.invalidFormat }
                sources.append(UnsafeRawPointer(bytes))
            }
            var data = Data(count: frames * SampleFormat.int16Interleaved.bytesPerFrame)
            data.withUnsafeMutableBytes { output in
                for frame in 0..<frames {
                    let left, right: Float
                    if planar {
                        left = sources[0].loadUnaligned(fromByteOffset: frame * 4, as: Float.self)
                        right = sources[1].loadUnaligned(fromByteOffset: frame * 4, as: Float.self)
                    } else {
                        left = sources[0].loadUnaligned(fromByteOffset: frame * 8, as: Float.self)
                        right = sources[0].loadUnaligned(fromByteOffset: frame * 8 + 4, as: Float.self)
                    }
                    output.storeBytes(of: Self.int16(from: left).littleEndian, toByteOffset: frame * 4, as: Int16.self)
                    output.storeBytes(of: Self.int16(from: right).littleEndian, toByteOffset: frame * 4 + 2, as: Int16.self)
                }
            }
            return data
        }
        frameCount = frames
        sampleFormat = .int16Interleaved
        presentationTimeStamp = pts
    }

    init(frameCount: Int, sampleFormat: SampleFormat, presentationTimeStamp: CMTime, samples: Data) {
        self.frameCount = frameCount
        self.sampleFormat = sampleFormat
        self.presentationTimeStamp = presentationTimeStamp
        self.samples = samples
    }

    /// Joins consecutive Int16 packets into one that starts at the first packet's PTS.
    /// Returns nil when there is nothing to join, the formats differ, or the result is too large.
    static func merged(_ packets: [SystemAudioPacket]) -> SystemAudioPacket? {
        guard let first = packets.first, first.sampleFormat == .int16Interleaved,
              packets.allSatisfy({ $0.sampleFormat == first.sampleFormat }) else { return nil }
        let frames = packets.reduce(0) { $0 + $1.frameCount }
        guard frames <= maximumFrames else { return nil }
        var samples = Data(capacity: frames * first.sampleFormat.bytesPerFrame)
        for packet in packets { samples.append(packet.samples) }
        return SystemAudioPacket(frameCount: frames, sampleFormat: first.sampleFormat,
                                 presentationTimeStamp: first.presentationTimeStamp, samples: samples)
    }

    var encoded: Data {
        var bytes = Data(capacity: Self.headerSize + samples.count)
        withUnsafeBytes(of: UInt16(frameCount).bigEndian) { bytes.append(contentsOf: $0) }
        bytes.append(sampleFormat.rawValue)
        withUnsafeBytes(of: presentationTimeStamp.value.bigEndian) { bytes.append(contentsOf: $0) }
        withUnsafeBytes(of: presentationTimeStamp.timescale.bigEndian) { bytes.append(contentsOf: $0) }
        bytes.append(samples)
        return bytes
    }

    /// Writes the samples as two Float32 planes of `frameCount` values, whatever the wire format.
    func copyPlanarFloat32(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>) {
        samples.withUnsafeBytes { bytes in
            switch sampleFormat {
            case .int16Interleaved:
                for frame in 0..<frameCount {
                    left[frame] = Self.float(from: bytes.loadUnaligned(fromByteOffset: frame * 4, as: Int16.self))
                    right[frame] = Self.float(from: bytes.loadUnaligned(fromByteOffset: frame * 4 + 2, as: Int16.self))
                }
            case .float32Interleaved:
                for frame in 0..<frameCount {
                    left[frame] = Self.float(bits: bytes.loadUnaligned(fromByteOffset: frame * 8, as: UInt32.self))
                    right[frame] = Self.float(bits: bytes.loadUnaligned(fromByteOffset: frame * 8 + 4, as: UInt32.self))
                }
            case .float32Planar:
                for frame in 0..<frameCount {
                    left[frame] = Self.float(bits: bytes.loadUnaligned(fromByteOffset: frame * 4, as: UInt32.self))
                    right[frame] = Self.float(bits: bytes.loadUnaligned(fromByteOffset: (frameCount + frame) * 4, as: UInt32.self))
                }
            }
        }
    }

    /// Full scale is 32767 in both directions, so +1.0 and -1.0 survive a round trip.
    static func int16(from value: Float) -> Int16 {
        if value.isNaN { return 0 }
        return Int16((min(max(value, -1), 1) * 32767).rounded())
    }

    /// `bits` is a little-endian Float32 as it sits in memory on the wire.
    private static func float(bits: UInt32) -> Float {
        Float(bitPattern: UInt32(littleEndian: bits))
    }

    private static func float(from sample: Int16) -> Float {
        max(-1, Float(Int16(littleEndian: sample)) / 32767)
    }

    /// Reads exactly one packet, limiting allocations before reading any sample data.
    public static func read(from read: @Sendable (Int) async throws -> Data?) async throws -> Self? {
        func collect(_ count: Int, allowEOF: Bool = false) async throws -> Data? {
            var bytes = Data(capacity: count)
            while bytes.count < count {
                try Task.checkCancellation()
                let remaining = count - bytes.count
                guard let next = try await read(remaining) else {
                    if allowEOF && bytes.isEmpty { return nil }
                    throw Failure.truncated
                }
                guard !next.isEmpty, next.count <= remaining else { throw Failure.invalidPacket }
                bytes.append(next)
            }
            return bytes
        }

        guard let header = try await collect(headerSize, allowEOF: true) else { return nil }
        let (frames, code, pts) = header.withUnsafeBytes { bytes in
            let frames = Int(UInt16(bigEndian: bytes.loadUnaligned(as: UInt16.self)))
            let value = Int64(bigEndian: bytes.loadUnaligned(fromByteOffset: 3, as: Int64.self))
            let scale = Int32(bigEndian: bytes.loadUnaligned(fromByteOffset: 11, as: Int32.self))
            return (frames, bytes[2], CMTime(value: value, timescale: scale))
        }
        // An unknown format code comes from a newer sender. Stop before reading samples we cannot decode.
        guard (1...maximumFrames).contains(frames), let format = SampleFormat(rawValue: code), pts.timescale > 0,
              let samples = try await collect(frames * format.bytesPerFrame) else { throw Failure.invalidPacket }
        return Self(frameCount: frames, sampleFormat: format, presentationTimeStamp: pts, samples: samples)
    }
}
