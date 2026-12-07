import CoreMedia
import Foundation
import Testing
@testable import MacDVideo

@Suite
struct H264FrameStreamTests {
    private func delta(at time: Int64) -> H264AccessUnit {
        H264AccessUnit(
            data: Data([0, 0, 0, 2, 0x41, 0x80]),
            presentationTimeStamp: CMTime(value: time, timescale: 60),
            duration: CMTime(value: 1, timescale: 60),
            isKeyFrame: false
        )
    }

    @Test func assemblesFragmentedFramesAndReadsCoalescedFrames() throws {
        let first = try H264FrameStream.encode(delta(at: 1))
        let second = try H264FrameStream.encode(delta(at: 2))
        let third = try H264FrameStream.encode(delta(at: 3))
        var reader = H264FrameStream.Reader()
        var seen: [CMTime] = []
        let record = { (unit: H264AccessUnit) in seen.append(unit.presentationTimeStamp) }

        for byte in first.dropLast() {
            try reader.append(Data([byte]), onFrame: record)
        }
        #expect(seen.isEmpty)

        var coalesced = Data([0xde, 0xad, try #require(first.last)])
        coalesced.append(second)
        coalesced.append(third)
        try reader.append(coalesced.dropFirst(2), onFrame: record)
        try reader.finish()
        #expect(seen == (1...3).map { CMTime(value: $0, timescale: 60) })
    }

    @Test func rejectsInvalidLengthsAndKeepsReaderClosed() throws {
        let valid = try H264FrameStream.encode(delta(at: 1))
        let invalidLengths = [
            Data(repeating: 0, count: 4),
            withUnsafeBytes(of: UInt32(H264FramePacket.minimumSize - 1).bigEndian) { Data($0) },
            withUnsafeBytes(of: UInt32(H264FramePacket.maximumSize + 1).bigEndian) { Data($0) }
        ]
        for length in invalidLengths {
            var reader = H264FrameStream.Reader()
            #expect(throws: H264FrameStream.Failure.invalidLength) {
                try reader.append(length) { _ in Issue.record("Invalid prefix yielded a frame") }
            }
            #expect(throws: H264FrameStream.Failure.closed) {
                try reader.append(valid) { _ in Issue.record("Closed reader yielded a frame") }
            }
        }
    }

    @Test func detectsTruncatedPrefixAndPayloadAtEndOfStream() throws {
        let valid = try H264FrameStream.encode(delta(at: 1))
        for partial in [valid.prefix(3), valid.dropLast()] {
            var reader = H264FrameStream.Reader()
            try reader.append(partial) { _ in Issue.record("A truncated frame was delivered") }
            #expect(throws: H264FrameStream.Failure.incompleteFrame) { try reader.finish() }
        }
    }

    @Test func invalidPacketClosesTheReaderEvenWhenFollowedByAValidFrame() throws {
        let valid = try H264FrameStream.encode(delta(at: 1))
        var bytes = valid
        bytes[4] = 255
        bytes.append(valid)

        var reader = H264FrameStream.Reader()
        #expect(throws: H264FramePacket.Failure.unsupportedVersion(255)) {
            try reader.append(bytes) { _ in Issue.record("A frame followed the invalid packet") }
        }
        #expect(throws: H264FrameStream.Failure.closed) { try reader.finish() }
    }
}
