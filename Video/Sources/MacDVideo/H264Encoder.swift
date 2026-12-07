import CoreFoundation
import CoreMedia
import CoreVideo
import Foundation
import Synchronization
import VideoToolbox

public enum H264EncoderError: Error, Equatable, Sendable {
    case invalidConfiguration
    case invalidFrame
    case invalidOutput
    case native(operation: String, status: OSStatus)
}

/// A low-latency H.264 encoder with one frame in flight.
/// Keep each instance on a single serial executor.
public final class H264Encoder {
    private let session: VTCompressionSession
    private let width: Int32
    private let height: Int32
    private var lastPresentationTimeStamp: CMTime?

    public init(
        width: Int32,
        height: Int32,
        framesPerSecond: Int32 = 30,
        bitRate: Int = 3_000_000
    ) throws {
        guard width > 0, height > 0, framesPerSecond > 0, bitRate > 0 else {
            throw H264EncoderError.invalidConfiguration
        }

        var session: VTCompressionSession?
        try Self.check(VTCompressionSessionCreate(
            allocator: nil,
            width: width,
            height: height,
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        ), operation: "create encoder")
        guard let session else { throw H264EncoderError.invalidOutput }

        do {
            let properties = [
                kVTCompressionPropertyKey_RealTime as String: true,
                kVTCompressionPropertyKey_AllowFrameReordering as String: false,
                kVTCompressionPropertyKey_ExpectedFrameRate as String: framesPerSecond,
                kVTCompressionPropertyKey_AverageBitRate as String: bitRate,
            ] as CFDictionary
            try Self.check(VTSessionSetProperties(session, propertyDictionary: properties),
                           operation: "configure encoder")

            // A long-term average alone allows large bursts when the desktop changes.
            // Allow twice the average rate over a short window to limit TCP queuing.
            let burstDuration = 0.25
            let burstBytes = max(1, Int(Double(bitRate) * 2 / 8 * burstDuration))
            let rateLimits = [NSNumber(value: burstBytes), NSNumber(value: burstDuration)] as CFArray
            let rateLimitStatus = VTSessionSetProperty(
                session, key: kVTCompressionPropertyKey_DataRateLimits, value: rateLimits
            )
            if rateLimitStatus != kVTPropertyNotSupportedErr {
                try Self.check(rateLimitStatus, operation: "limit encoder bursts")
            }

            let openGOPStatus = VTSessionSetProperty(
                session, key: kVTCompressionPropertyKey_AllowOpenGOP, value: kCFBooleanFalse
            )
            if openGOPStatus != kVTPropertyNotSupportedErr {
                try Self.check(openGOPStatus, operation: "configure closed GOP")
            }
            try Self.check(VTCompressionSessionPrepareToEncodeFrames(session),
                           operation: "prepare encoder")
        } catch {
            VTCompressionSessionInvalidate(session)
            throw error
        }

        self.session = session
        self.width = width
        self.height = height
    }

    deinit {
        VTCompressionSessionInvalidate(session)
    }

    /// Encodes on the caller's executor. Returns nil if VideoToolbox reports a drop.
    public func encode(
        _ pixelBuffer: CVPixelBuffer,
        presentationTimeStamp: CMTime,
        duration: CMTime,
        forceKeyFrame: Bool = false
    ) throws -> H264AccessUnit? {
        guard CVPixelBufferGetWidth(pixelBuffer) == Int(width),
              CVPixelBufferGetHeight(pixelBuffer) == Int(height),
              presentationTimeStamp.isNumeric,
              duration == .invalid || (duration.isNumeric && duration > .zero),
              lastPresentationTimeStamp.map({ presentationTimeStamp > $0 }) ?? true else {
            throw H264EncoderError.invalidFrame
        }

        let signposter = VideoPerformance.codec
        let interval = signposter.beginInterval("H.264 encode", id: signposter.makeSignpostID())
        defer { signposter.endInterval("H.264 encode", interval) }

        let properties = forceKeyFrame
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame as String: true] as CFDictionary
            : nil
        let output = FrameOutput()
        var flags = VTEncodeInfoFlags()
        try Self.check(VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: presentationTimeStamp,
            duration: duration,
            frameProperties: properties,
            infoFlagsOut: &flags
        ) { status, flags, sample in
            let result = Result<H264AccessUnit?, Error> {
                try Self.check(status, operation: "encode frame")
                if flags.contains(.frameDropped) { return nil }
                guard let sample else { throw H264EncoderError.invalidOutput }
                return try Self.accessUnit(from: sample)
            }
            // VideoToolbox can invoke the output handler on another thread.
            output.result.withLock { $0 = result }
        }, operation: "submit frame")
        lastPresentationTimeStamp = presentationTimeStamp

        // Completing through this timestamp emits every submitted frame before returning.
        try Self.check(VTCompressionSessionCompleteFrames(
            session, untilPresentationTimeStamp: presentationTimeStamp
        ), operation: "complete frame")
        if let result = output.result.withLock({ $0 }) {
            return try result.get()
        }
        if flags.contains(.frameDropped) { return nil }
        throw H264EncoderError.invalidOutput
    }

    private final class FrameOutput: Sendable {
        let result = Mutex<Result<H264AccessUnit?, Error>?>(nil)
    }

    private static func accessUnit(from sample: CMSampleBuffer) throws -> H264AccessUnit {
        guard CMSampleBufferGetNumSamples(sample) == 1,
              let blockBuffer = CMSampleBufferGetDataBuffer(sample) else {
            throw H264EncoderError.invalidOutput
        }
        let length = CMBlockBufferGetDataLength(blockBuffer)
        guard length > 0 else { throw H264EncoderError.invalidOutput }

        var data = Data(count: length)
        try check(data.withUnsafeMutableBytes { destination in
            guard let address = destination.baseAddress else {
                return kCMBlockBufferBadPointerParameterErr
            }
            return CMBlockBufferCopyDataBytes(
                blockBuffer, atOffset: 0, dataLength: length, destination: address
            )
        }, operation: "copy encoded frame")

        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
            as? [[String: Any]]
        let notSync = attachments?.first?[kCMSampleAttachmentKey_NotSync as String] as? Bool
        let isKeyFrame = notSync != true
        return H264AccessUnit(
            data: data,
            presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(sample),
            duration: CMSampleBufferGetDuration(sample),
            isKeyFrame: isKeyFrame,
            parameterSets: isKeyFrame ? try parameterSets(from: sample) : nil
        )
    }

    private static func parameterSets(from sample: CMSampleBuffer) throws -> H264ParameterSets {
        guard let format = CMSampleBufferGetFormatDescription(sample) else {
            throw H264EncoderError.invalidOutput
        }
        var count = 0
        var headerLength: Int32 = 0
        try check(CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            format,
            parameterSetIndex: 0,
            parameterSetPointerOut: nil,
            parameterSetSizeOut: nil,
            parameterSetCountOut: &count,
            nalUnitHeaderLengthOut: &headerLength
        ), operation: "read H.264 configuration")
        guard [1, 2, 4].contains(headerLength) else { throw H264EncoderError.invalidOutput }

        var sps: Data?
        var pps: Data?
        for index in 0..<count {
            let unit = try withExtendedLifetime(format) {
                var address: UnsafePointer<UInt8>?
                var length = 0
                try check(CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format,
                    parameterSetIndex: index,
                    parameterSetPointerOut: &address,
                    parameterSetSizeOut: &length,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil
                ), operation: "read H.264 parameter set")
                guard let address, length > 0 else { throw H264EncoderError.invalidOutput }
                return Data(bytes: address, count: length)
            }
            switch unit[unit.startIndex] & 0x1F {
            case 7:
                guard sps == nil || sps == unit else { throw H264EncoderError.invalidOutput }
                sps = unit
            case 8:
                guard pps == nil || pps == unit else { throw H264EncoderError.invalidOutput }
                pps = unit
            default:
                continue
            }
        }
        guard let sps, let pps else { throw H264EncoderError.invalidOutput }
        return H264ParameterSets(sps: sps, pps: pps, nalUnitHeaderLength: headerLength)
    }

    private static func check(_ status: OSStatus, operation: String) throws {
        guard status == 0 else { throw H264EncoderError.native(operation: operation, status: status) }
    }
}
