import CoreMedia
import CoreVideo

/// Adapts capture samples to H.264 on the capture output's serial queue.
final class ScreenFrameEncoder {
    /// Longest time between keyframes. The stream is ordered and reliable, so a keyframe only matters
    /// when the decoder drops a frame, which freezes the picture until the next one. A decode error ends
    /// the session instead, and a new session always starts with a keyframe. A keyframe is far larger than
    /// the median frame and stalls the frames behind it for a few round trips, so they are kept rare.
    static let keyFrameInterval = CMTime(value: 10, timescale: 1)

    private struct ActiveEncoder {
        let width: Int32
        let height: Int32
        let encoder: H264Encoder
    }

    private let framesPerSecond: Int32
    private let defaultDuration: CMTime
    private var activeEncoder: ActiveEncoder?
    private var lastSubmittedTime: CMTime?
    private var lastKeyFrameTime: CMTime?

    init(framesPerSecond: Int32) throws {
        guard framesPerSecond > 0 else { throw H264EncoderError.invalidConfiguration }
        self.framesPerSecond = framesPerSecond
        defaultDuration = CMTime(value: 1, timescale: framesPerSecond)
    }

    func encode(_ sampleBuffer: CMSampleBuffer) throws -> H264AccessUnit? {
        guard CMSampleBufferIsValid(sampleBuffer),
              CMSampleBufferDataIsReady(sampleBuffer),
              CMSampleBufferGetNumSamples(sampleBuffer) == 1,
              let image = CMSampleBufferGetImageBuffer(sampleBuffer),
              let width = Int32(exactly: CVPixelBufferGetWidth(image)),
              let height = Int32(exactly: CVPixelBufferGetHeight(image)) else {
            return nil
        }
        let timestamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard timestamp.isNumeric, timestamp.timescale > 0,
              lastSubmittedTime.map({ timestamp > $0 }) ?? true else {
            return nil
        }

        let encoder: H264Encoder
        if let activeEncoder, activeEncoder.width == width, activeEncoder.height == height {
            encoder = activeEncoder.encoder
        } else {
            encoder = try H264Encoder(width: width, height: height, framesPerSecond: framesPerSecond)
            activeEncoder = ActiveEncoder(width: width, height: height, encoder: encoder)
            lastKeyFrameTime = nil
        }

        // Capture samples can omit their duration. Use the configured frame interval.
        let duration = CMSampleBufferGetDuration(sampleBuffer)
        let frameDuration = duration.isNumeric && duration.timescale > 0 && duration > .zero
            ? duration
            : defaultDuration
        lastSubmittedTime = timestamp
        // The encoder never starts a keyframe by itself. After a decoder drop, the next desktop
        // change must be independently decodable within `keyFrameInterval` of the last keyframe.
        let needsKeyFrame = lastKeyFrameTime.map { CMTimeSubtract(timestamp, $0) >= Self.keyFrameInterval } ?? true
        guard let unit = try encoder.encode(
            image,
            presentationTimeStamp: timestamp,
            duration: frameDuration,
            forceKeyFrame: needsKeyFrame
        ) else { return nil }

        if unit.isKeyFrame, unit.parameterSets != nil { lastKeyFrameTime = timestamp }
        guard lastKeyFrameTime != nil else { return nil }
        return unit
    }
}
