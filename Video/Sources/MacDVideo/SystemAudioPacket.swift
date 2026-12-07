import AudioToolbox
import CoreMedia
import Foundation

/// system-audio-v1 carries stereo 48 kHz Float32 PCM in little endian. Its 15-byte
/// big-endian header carries frame count, layout (0 interleaved, 1 planar), PTS value and timescale.
public struct SystemAudioPacket: Sendable {
    public enum Failure: Error {
        case invalidFormat, invalidPacket, truncated
    }

    static let maximumFrames = 4096
    public let frameCount: Int
    public let isPlanar: Bool
    public let presentationTimeStamp: CMTime
    public let samples: Data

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
            var data = Data(capacity: frames * 8)
            for buffer in buffers {
                guard let bytes = buffer.mData, buffer.mNumberChannels == (planar ? 1 : 2),
                      Int(buffer.mDataByteSize) == bytesPerBuffer else { throw Failure.invalidFormat }
                data.append(bytes.assumingMemoryBound(to: UInt8.self), count: bytesPerBuffer)
            }
            return data
        }
        frameCount = frames
        isPlanar = planar
        presentationTimeStamp = pts
    }

    var encoded: Data {
        var bytes = Data(capacity: 15 + samples.count)
        withUnsafeBytes(of: UInt16(frameCount).bigEndian) { bytes.append(contentsOf: $0) }
        bytes.append(isPlanar ? 1 : 0)
        withUnsafeBytes(of: presentationTimeStamp.value.bigEndian) { bytes.append(contentsOf: $0) }
        withUnsafeBytes(of: presentationTimeStamp.timescale.bigEndian) { bytes.append(contentsOf: $0) }
        bytes.append(samples)
        return bytes
    }

    private init(frameCount: Int, isPlanar: Bool, pts: CMTime, samples: Data) {
        self.frameCount = frameCount
        self.isPlanar = isPlanar
        presentationTimeStamp = pts
        self.samples = samples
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

        guard let header = try await collect(15, allowEOF: true) else { return nil }
        let (frames, layout, pts) = header.withUnsafeBytes { bytes in
            let frames = Int(UInt16(bigEndian: bytes.loadUnaligned(as: UInt16.self)))
            let value = Int64(bigEndian: bytes.loadUnaligned(fromByteOffset: 3, as: Int64.self))
            let scale = Int32(bigEndian: bytes.loadUnaligned(fromByteOffset: 11, as: Int32.self))
            return (frames, bytes[2], CMTime(value: value, timescale: scale))
        }
        guard (1...maximumFrames).contains(frames), layout <= 1, pts.timescale > 0,
              let samples = try await collect(frames * 8) else { throw Failure.invalidPacket }
        return Self(frameCount: frames, isPlanar: layout == 1, pts: pts, samples: samples)
    }
}
