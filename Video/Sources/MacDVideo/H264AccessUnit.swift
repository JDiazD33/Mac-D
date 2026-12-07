import CoreMedia
import Foundation

public struct H264ParameterSets: Equatable, Sendable {
    public let sps: Data
    public let pps: Data
    public let nalUnitHeaderLength: Int32

    public init(sps: Data, pps: Data, nalUnitHeaderLength: Int32) {
        self.sps = sps
        self.pps = pps
        self.nalUnitHeaderLength = nalUnitHeaderLength
    }
}

/// A complete H.264 frame with AVCC length-prefixed NAL units.
public struct H264AccessUnit: Sendable {
    public let data: Data
    public let presentationTimeStamp: CMTime
    public let duration: CMTime
    public let isKeyFrame: Bool
    public let parameterSets: H264ParameterSets?

    public init(
        data: Data,
        presentationTimeStamp: CMTime,
        duration: CMTime,
        isKeyFrame: Bool,
        parameterSets: H264ParameterSets? = nil
    ) {
        self.data = data
        self.presentationTimeStamp = presentationTimeStamp
        self.duration = duration
        self.isKeyFrame = isKeyFrame
        self.parameterSets = parameterSets
    }
}
