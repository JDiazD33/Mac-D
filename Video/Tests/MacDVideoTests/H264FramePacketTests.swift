import CoreMedia
import Foundation
import Testing
@testable import MacDVideo

struct H264FramePacketTests {
    private let parameterSets = H264ParameterSets(
        sps: Data([0x67, 0x42]), pps: Data([0x68]), nalUnitHeaderLength: 4
    )
    private let keyFrameData = Data([0, 0, 0, 1, 0x65])
    private let deltaFrameData = Data([0, 0, 0, 1, 0x41])

    @Test func keyFrameMatchesVersionOneBytesAndDecodesFromSlice() throws {
        let timestamp = CMTime(
            value: -2, timescale: 60_000, flags: [.valid, .hasBeenRounded], epoch: 0x0102030405060708
        )
        let duration = CMTime(value: 1_001, timescale: 30_000, flags: [.valid, .hasBeenRounded], epoch: 0)
        let packet = try H264FramePacket.encode(H264AccessUnit(
            data: keyFrameData, presentationTimeStamp: timestamp, duration: duration,
            isKeyFrame: true, parameterSets: parameterSets
        ))
        #expect(packet == Data([
            1, 7, 4, 0,
            0, 2, 0, 1, 0, 0, 0, 5,
            0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xfe,
            0, 0, 0xea, 0x60,
            1, 2, 3, 4, 5, 6, 7, 8,
            0, 0, 0, 0, 0, 0, 0x03, 0xe9,
            0, 0, 0x75, 0x30,
            0x67, 0x42, 0x68, 0, 0, 0, 1, 0x65,
        ]))

        let storage = Data([0x12, 0x34, 0x56]) + packet + Data([0xff])
        let slice = storage[3..<(3 + packet.count)]
        #expect(slice.startIndex == 3)
        let decoded = try H264FramePacket.decode(slice)
        #expect(decoded.isKeyFrame)
        #expect(decoded.parameterSets == parameterSets)
        #expect(decoded.data == keyFrameData)
        #expect(decoded.data.startIndex == 0)
        #expect(decoded.presentationTimeStamp == timestamp)
        #expect(decoded.presentationTimeStamp.timescale == timestamp.timescale)
        #expect(decoded.presentationTimeStamp.flags == timestamp.flags)
        #expect(decoded.duration == duration)
        #expect(decoded.duration.flags == duration.flags)
    }

    @Test func deltaFrameRoundTripsWithAbsentOrZeroDuration() throws {
        for duration in [CMTime.invalid, .zero] {
            let timestamp = CMTime(value: .max, timescale: 90_000)
            let packet = try H264FramePacket.encode(H264AccessUnit(
                data: deltaFrameData, presentationTimeStamp: timestamp, duration: duration, isKeyFrame: false
            ))
            let decoded = try H264FramePacket.decode(packet)
            #expect(!decoded.isKeyFrame)
            #expect(decoded.parameterSets == nil)
            #expect(decoded.data == deltaFrameData)
            #expect(decoded.presentationTimeStamp == timestamp)
            #expect(decoded.duration == duration)
            #expect(decoded.duration.isValid == duration.isValid)
        }
    }

    @Test func rejectsInvalidVersionFlagsAndPacketLengths() throws {
        let packet = try H264FramePacket.encode(deltaFrame())
        #expect(throws: H264FramePacket.Failure.unsupportedVersion(2)) {
            _ = try H264FramePacket.decode(replacingByte(in: packet, at: 0, with: 2))
        }
        #expect(throws: H264FramePacket.Failure.invalidHeader) {
            _ = try H264FramePacket.decode(replacingByte(in: packet, at: 1, with: 0x80))
        }
        #expect(throws: H264FramePacket.Failure.invalidHeader) {
            _ = try H264FramePacket.decode(replacingByte(in: packet, at: 3, with: 1))
        }
        #expect(throws: H264FramePacket.Failure.invalidSize) {
            _ = try H264FramePacket.decode(packet.prefix(44))
        }
        for malformed in [
            packet.dropLast(), packet + Data([0xff]), replacingByte(in: packet, at: 8, with: 0xff),
            replacingByte(in: packet, at: 4, with: 0xff),
        ] {
            #expect(throws: H264FramePacket.Failure.invalidLengths) {
                _ = try H264FramePacket.decode(malformed)
            }
        }
    }

    @Test func rejectsInvalidParameterSetMetadata() throws {
        let packet = try H264FramePacket.encode(H264AccessUnit(
            data: keyFrameData, presentationTimeStamp: .zero, duration: .invalid,
            isKeyFrame: true, parameterSets: parameterSets
        ))
        for malformed in [
            replacingByte(in: packet, at: 1, with: 0),
            replacingByte(in: packet, at: 2, with: 3),
            replacingByte(in: packet, at: 2, with: 0),
        ] {
            #expect(throws: H264FramePacket.Failure.invalidParameterSets) {
                _ = try H264FramePacket.decode(malformed)
            }
        }

        let oversizedSets = H264ParameterSets(
            sps: Data(count: Int(UInt16.max) + 1), pps: parameterSets.pps, nalUnitHeaderLength: 4
        )
        #expect(throws: H264FramePacket.Failure.invalidParameterSets) {
            _ = try H264FramePacket.encode(H264AccessUnit(
                data: keyFrameData, presentationTimeStamp: .zero, duration: .invalid,
                isKeyFrame: true, parameterSets: oversizedSets
            ))
        }
    }

    @Test func rejectsInvalidTiming() throws {
        for frame in [
            deltaFrame(timestamp: .indefinite),
            deltaFrame(duration: .positiveInfinity),
            deltaFrame(duration: CMTime(value: -1, timescale: 30)),
            deltaFrame(duration: CMTime(value: 1, timescale: 30, flags: .valid, epoch: 1)),
        ] {
            #expect(throws: H264FramePacket.Failure.invalidTiming) {
                _ = try H264FramePacket.encode(frame)
            }
        }

        let packet = try H264FramePacket.encode(deltaFrame())
        for malformed in [
            replacingByte(in: packet, at: 1, with: 4),
            replacingByte(in: packet, at: 23, with: 0),
            replacingByte(in: packet, at: 39, with: 1),
            replacingByte(in: packet, at: 40, with: 0x80),
        ] {
            #expect(throws: H264FramePacket.Failure.invalidTiming) {
                _ = try H264FramePacket.decode(malformed)
            }
        }
    }

    @Test func enforcesInclusiveMaximumPacketSize() throws {
        let headerSize = H264FramePacket.minimumSize - 1
        var frameData = Data(count: H264FramePacket.maximumSize - headerSize)
        let nalLength = UInt32(frameData.count - 4)
        frameData.replaceSubrange(0..<5, with: [
            UInt8(truncatingIfNeeded: nalLength >> 24), UInt8(truncatingIfNeeded: nalLength >> 16),
            UInt8(truncatingIfNeeded: nalLength >> 8), UInt8(truncatingIfNeeded: nalLength), 0x41,
        ])
        let packet = try H264FramePacket.encode(H264AccessUnit(
            data: frameData, presentationTimeStamp: .zero, duration: .invalid, isKeyFrame: false
        ))
        #expect(packet.count == H264FramePacket.maximumSize)
        #expect(try H264FramePacket.decode(packet).data == frameData)
        #expect(throws: H264FramePacket.Failure.invalidSize) {
            _ = try H264FramePacket.decode(packet + Data([0]))
        }
        #expect(throws: H264FramePacket.Failure.invalidSize) {
            _ = try H264FramePacket.encode(H264AccessUnit(
                data: frameData + Data([0]), presentationTimeStamp: .zero, duration: .invalid, isKeyFrame: false
            ))
        }
    }

    private func deltaFrame(timestamp: CMTime = .zero, duration: CMTime = .invalid) -> H264AccessUnit {
        H264AccessUnit(
            data: deltaFrameData, presentationTimeStamp: timestamp, duration: duration, isKeyFrame: false
        )
    }

    private func replacingByte(in packet: Data, at offset: Int, with byte: UInt8) -> Data {
        var copy = packet
        copy[copy.startIndex + offset] = byte
        return copy
    }
}
