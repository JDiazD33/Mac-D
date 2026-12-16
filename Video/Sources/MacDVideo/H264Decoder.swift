import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox
import os

/// Decodes one AVCC access unit at a time. Confine each instance to one serial caller.
public final class H264Decoder {
    public enum Failure: Swift.Error, Equatable {
        case invalidParameterSets
        case invalidTiming
        case malformedAccessUnit
        case keyFrameMetadataMismatch
        case operationFailed(operation: String, status: OSStatus)
        case missingOutput
    }

    private struct DecoderState {
        let parameterSets: H264ParameterSets
        let format: CMVideoFormatDescription
        let session: VTDecompressionSession
    }

    private var state: DecoderState?

    public init() {}

    deinit {
        reset()
    }

    /// Discards decoder references. The next image requires an IDR with SPS and PPS.
    public func reset() {
        if let state {
            VTDecompressionSessionInvalidate(state.session)
            self.state = nil
        }
    }

    /// Returns a read-only 420v image, or nil while waiting for a keyframe or after a drop.
    /// A drop resets the decoder, so the picture stays frozen until the sender's next keyframe, which
    /// arrives within `ScreenFrameEncoder.keyFrameInterval`. A thrown error resets it too, and
    /// `VideoReceivePipeline` then closes the stream.
    public func decode(_ unit: H264AccessUnit) throws -> CVPixelBuffer? {
        do {
            return try decodeFrame(unit)
        } catch {
            reset()
            throw error
        }
    }

    private func decodeFrame(_ unit: H264AccessUnit) throws -> CVPixelBuffer? {
        guard let parameterSets = unit.parameterSets ?? state?.parameterSets else {
            return nil
        }
        guard unit.parameterSets == nil || unit.isKeyFrame else {
            throw Failure.keyFrameMetadataMismatch
        }
        guard unit.presentationTimeStamp.isNumeric,
              !unit.duration.isValid ||
                  (unit.duration.isNumeric && CMTimeCompare(unit.duration, .zero) >= 0) else {
            throw Failure.invalidTiming
        }

        let signposter = VideoPerformance.codec
        let interval = signposter.beginInterval("H.264 decode", id: signposter.makeSignpostID())
        defer { signposter.endInterval("H.264 decode", interval) }

        try Self.validateAccessUnit(unit, headerLength: parameterSets.nalUnitHeaderLength)

        let active: DecoderState
        if let state, state.parameterSets == parameterSets {
            active = state
        } else {
            active = try Self.makeDecoder(parameterSets)
            reset()
            state = active
        }

        let sample = try Self.makeSample(unit, format: active.format)
        let result = OSAllocatedUnfairLock<Result<CVPixelBuffer?, Failure>?>(uncheckedState: nil)
        var infoFlags: VTDecodeInfoFlags = []
        // With asynchronous and temporal decoding disabled, the callback completes
        // before this call returns. A lock allows the callback to run on a decoder thread.
        let status = VTDecompressionSessionDecodeFrame(
            active.session, sampleBuffer: sample, flags: [], infoFlagsOut: &infoFlags
        ) { status, flags, image, _, _ in
            result.withLockUnchecked { output in
                if status != noErr {
                    output = .failure(.operationFailed(operation: "decode output", status: status))
                } else if flags.contains(.frameDropped) {
                    output = .success(nil)
                } else if let image {
                    output = .success(image)
                } else {
                    output = .failure(.missingOutput)
                }
            }
        }
        try Self.check(status, operation: "VTDecompressionSessionDecodeFrame")

        if let output = result.withLockUnchecked({ $0 }) {
            let image = try output.get()
            if let image { return image }
        } else if !infoFlags.contains(.frameDropped) {
            throw Failure.missingOutput
        }

        reset()
        return nil
    }

    private static func validateAccessUnit(_ unit: H264AccessUnit, headerLength: Int32) throws {
        guard [1, 2, 4].contains(headerLength) else {
            throw Failure.invalidParameterSets
        }
        let lengthFieldSize = Int(headerLength)
        let hasIDR = try unit.data.withUnsafeBytes { bytes in
            guard !bytes.isEmpty else { throw Failure.malformedAccessUnit }

            var offset = 0
            var hasIDR = false
            while offset < bytes.count {
                guard bytes.count - offset >= lengthFieldSize else {
                    throw Failure.malformedAccessUnit
                }
                var nalLength = 0
                for index in offset..<(offset + lengthFieldSize) {
                    nalLength = (nalLength << 8) | Int(bytes[index])
                }
                offset += lengthFieldSize
                guard nalLength > 0, nalLength <= bytes.count - offset,
                      bytes[offset] & 0x80 == 0 else {
                    throw Failure.malformedAccessUnit
                }
                hasIDR = hasIDR || bytes[offset] & 0x1f == 5
                offset += nalLength
            }
            return hasIDR
        }
        guard hasIDR == unit.isKeyFrame else {
            throw Failure.keyFrameMetadataMismatch
        }
    }

    private static func makeDecoder(_ parameters: H264ParameterSets) throws -> DecoderState {
        guard let spsHeader = parameters.sps.first, spsHeader & 0x9f == 7,
              let ppsHeader = parameters.pps.first, ppsHeader & 0x9f == 8 else {
            throw Failure.invalidParameterSets
        }
        var format: CMVideoFormatDescription?
        let formatStatus = parameters.sps.withUnsafeBytes { sps in
            parameters.pps.withUnsafeBytes { pps in
                guard let spsAddress = sps.bindMemory(to: UInt8.self).baseAddress,
                      let ppsAddress = pps.bindMemory(to: UInt8.self).baseAddress else {
                    return OSStatus(kCMFormatDescriptionError_InvalidParameter)
                }
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: nil,
                    parameterSetCount: 2,
                    parameterSetPointers: [spsAddress, ppsAddress],
                    parameterSetSizes: [sps.count, pps.count],
                    nalUnitHeaderLength: parameters.nalUnitHeaderLength,
                    formatDescriptionOut: &format
                )
            }
        }
        try check(formatStatus, operation: "CMVideoFormatDescriptionCreateFromH264ParameterSets")
        guard let format else { throw Failure.missingOutput }

        let attributes = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ] as CFDictionary
        var session: VTDecompressionSession?
        let sessionStatus = VTDecompressionSessionCreate(
            allocator: nil,
            formatDescription: format,
            decoderSpecification: nil,
            imageBufferAttributes: attributes,
            outputCallback: nil,
            decompressionSessionOut: &session
        )
        try check(sessionStatus, operation: "VTDecompressionSessionCreate")
        guard let session else { throw Failure.missingOutput }

        return DecoderState(parameterSets: parameters, format: format, session: session)
    }

    private static func makeSample(
        _ unit: H264AccessUnit, format: CMVideoFormatDescription
    ) throws -> CMSampleBuffer {
        var block: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: nil,
            memoryBlock: nil,
            blockLength: unit.data.count,
            blockAllocator: nil,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: unit.data.count,
            flags: 0,
            blockBufferOut: &block
        )
        try check(blockStatus, operation: "CMBlockBufferCreateWithMemoryBlock")
        guard let block else { throw Failure.missingOutput }

        let copyStatus = unit.data.withUnsafeBytes { bytes in
            guard let address = bytes.baseAddress else { return OSStatus(kCMBlockBufferBadLengthParameterErr) }
            return CMBlockBufferReplaceDataBytes(
                with: address, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes.count
            )
        }
        try check(copyStatus, operation: "CMBlockBufferReplaceDataBytes")

        var timing = CMSampleTimingInfo(
            duration: unit.duration,
            presentationTimeStamp: unit.presentationTimeStamp,
            decodeTimeStamp: .invalid
        )
        var size = unit.data.count
        var sample: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: nil,
            dataBuffer: block,
            formatDescription: format,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &size,
            sampleBufferOut: &sample
        )
        try check(sampleStatus, operation: "CMSampleBufferCreateReady")
        guard let sample else { throw Failure.missingOutput }

        if !unit.isKeyFrame {
            guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
                  CFArrayGetCount(attachments) == 1,
                  let attachment = CFArrayGetValueAtIndex(attachments, 0) else {
                throw Failure.missingOutput
            }
            // CoreMedia exposes one mutable attachment dictionary per sample.
            let dictionary = Unmanaged<CFMutableDictionary>.fromOpaque(attachment).takeUnretainedValue()
            CFDictionarySetValue(
                dictionary,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        return sample
    }

    private static func check(_ status: OSStatus, operation: String) throws {
        guard status == noErr else {
            throw Failure.operationFailed(operation: operation, status: status)
        }
    }
}
