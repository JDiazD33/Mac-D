#if os(macOS)
import AVFAudio
import CoreMedia
import Foundation
import Testing
@testable import MacDVideo

struct SystemAudioPacketTests {
    @Test("ScreenCaptureKit PCM layouts become Int16 on the wire and keep their samples and capture PTS over fragmented reads",
          arguments: [true, false])
    func roundTrip(interleaved: Bool) async throws {
        let sample = try AudioFixtures.sample(at: 123, interleaved: interleaved)
        let packet = try SystemAudioPacket(capturing: sample)
        #expect(packet.sampleFormat == .int16Interleaved)
        #expect(!packet.isPlanar)
        #expect(packet.frameCount == 8)
        #expect(packet.samples.count == 32)
        #expect(packet.encoded.count == 15 + 32)
        let source = AudioFixtures.Fragments(packet.encoded)
        let decoded = try #require(try await SystemAudioPacket.read { await source.read($0) })
        #expect(decoded.sampleFormat == .int16Interleaved)
        #expect(decoded.presentationTimeStamp == CMTime(value: 123, timescale: 48_000))
        #expect(decoded.samples == packet.samples)
        #expect(decoded.samples.contains { $0 != 0 })
        #expect(try await SystemAudioPacket.read { await source.read($0) } == nil)

        // Left and right come out of both Float32 layouts in the right planes, to within one Int16 step.
        let (left, right) = AudioFixtures.planes(of: decoded)
        for n in 0..<8 {
            #expect(abs(left[n] - Float(interleaved ? n * 2 : n) / 16) < 1.0 / 32767)
            #expect(abs(right[n] - Float(interleaved ? n * 2 + 1 : n + 8) / 16) < 1.0 / 32767)
        }
    }

    @Test("Int16 halves the audio bytes of the Float32 layouts and its bound is about 100 ms")
    func bandwidth() throws {
        let packet = try SystemAudioPacket(capturing: AudioFixtures.sample(at: 0, frames: 960))
        let float32Size = 15 + 960 * 8
        #expect(packet.encoded.count == 15 + 960 * 4)
        #expect(Double(packet.encoded.count) / Double(float32Size) < 0.51)
        // One second of 20 ms packets: 192 kB of audio plus 50 headers.
        #expect(50 * packet.encoded.count == 192_000 + 50 * 15)
        let bound = Double(SystemAudioCapture.maximumOutstandingBytes) / Double(SystemAudioPacket.wireBytesPerSecond)
        #expect((0.08...0.1).contains(bound))
    }

    @Test("Float32 samples clip at full scale, round to the nearest step and never trap on NaN")
    func conversion() {
        let values: [Float] = [-3, -1, -0.5, -0.25, 0, 0.25, 0.5, 1, 3, .infinity, -.infinity, .nan]
        let expected: [Int16] = [-32767, -32767, -16384, -8192, 0, 8192, 16384, 32767, 32767, 32767, -32767, 0]
        #expect(values.map(SystemAudioPacket.int16(from:)) == expected)
    }

    @Test("Full-scale Int16 samples stay in range after the trip back to Float32")
    func fullScaleRoundTrip() throws {
        let packet = AudioFixtures.packet(frames: 4, left: .max, right: .min)
        let (left, right) = AudioFixtures.planes(of: packet)
        #expect(left == [1, 1, 1, 1])
        #expect(right == [-1, -1, -1, -1])
    }

    @Test("Float32 packets from earlier builds still decode", arguments: [SystemAudioPacket.SampleFormat.float32Interleaved, .float32Planar])
    func legacyFloat32(format: SystemAudioPacket.SampleFormat) async throws {
        let frames = 5
        let left = (0..<frames).map { Float($0) / 8 }
        let right = (0..<frames).map { -Float($0 + 1) / 8 }
        let packet = AudioFixtures.packet(format: format, frames: frames, pts: 4800) { frame, channel in
            channel == 0 ? left[frame] : right[frame]
        }
        #expect(packet.isPlanar == (format == .float32Planar))
        #expect(packet.samples.count == frames * 8)
        let source = AudioFixtures.Fragments(packet.encoded)
        let decoded = try #require(try await SystemAudioPacket.read { await source.read($0) })
        #expect(decoded.sampleFormat == format)
        #expect(decoded.presentationTimeStamp == CMTime(value: 4800, timescale: 48_000))
        let planes = AudioFixtures.planes(of: decoded)
        #expect(planes.left == left)
        #expect(planes.right == right)
        // The header carries the layout in the byte the first release called "layout".
        #expect(packet.encoded[2] == (format == .float32Planar ? 1 : 0))
    }

    @Test("Invalid sizes, formats, timestamps and truncated payloads fail the audio reader")
    func rejectsMalformedAudio() async throws {
        let data = try SystemAudioPacket(capturing: AudioFixtures.sample(at: 1)).encoded
        var tooLarge = data
        tooLarge[0] = 0xff
        var noFrames = data
        noFrames.replaceSubrange(0..<2, with: [0, 0])
        var unknownFormat = data
        unknownFormat[2] = 3
        var noTimescale = data
        noTimescale.replaceSubrange(11..<15, with: [0, 0, 0, 0])
        for invalid in [tooLarge, noFrames, unknownFormat, noTimescale, Data(data.prefix(3)), Data(data.dropLast())] {
            let source = AudioFixtures.Fragments(invalid)
            await #expect(throws: SystemAudioPacket.Failure.self) {
                try await SystemAudioPacket.read { await source.read($0) }
            }
        }
    }

    @Test("A format from a newer sender is refused after its header, before any samples are read")
    func unknownFormatFailsGracefully() async throws {
        var data = try SystemAudioPacket(capturing: AudioFixtures.sample(at: 1)).encoded
        data[2] = 9
        let source = AudioFixtures.Fragments(data)
        await #expect(throws: SystemAudioPacket.Failure.invalidPacket) {
            try await SystemAudioPacket.read { await source.read($0) }
        }
        #expect(await source.delivered == 15)
    }

    @Test("An earlier build's reader refuses the new format instead of playing noise, and ours still reads its layouts")
    func compatibilityWithEarlierBuilds() throws {
        // What the first release checked in a header: a frame count in range and a layout byte of 0 or 1.
        func earlierBuildAccepts(_ packet: SystemAudioPacket) -> Bool {
            let header = packet.encoded
            let frames = Int(UInt16(bigEndian: header.withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) }))
            return (1...4096).contains(frames) && header[2] <= 1
        }
        let int16 = AudioFixtures.packet(frames: 8, left: 1, right: 2)
        #expect(!earlierBuildAccepts(int16))
        for format in [SystemAudioPacket.SampleFormat.float32Interleaved, .float32Planar] {
            #expect(earlierBuildAccepts(AudioFixtures.packet(format: format, frames: 8, pts: 0) { _, _ in 0 }))
        }
    }

    @Test("Joined packets keep their order and start at the first PTS, and cannot exceed one wire packet")
    func merging() throws {
        let first = AudioFixtures.packet(frames: 3, pts: 100, left: 1, right: -1)
        let second = AudioFixtures.packet(frames: 2, pts: 103, left: 2, right: -2)
        let merged = try #require(SystemAudioPacket.merged([first, second]))
        #expect(merged.frameCount == 5)
        #expect(merged.presentationTimeStamp == first.presentationTimeStamp)
        #expect(merged.samples == first.samples + second.samples)
        #expect(SystemAudioPacket.merged([]) == nil)
        let big = AudioFixtures.packet(frames: 4000, left: 0, right: 0)
        #expect(SystemAudioPacket.merged([big, big]) == nil)
    }

    @Test("Video PTS bounds the startup wait, which stays below the prebuffer target, and advances on a static screen")
    func audioStartTime() {
        let anchor = VideoPresentationAnchor(pts: CMTime(value: 4000, timescale: 1000), uptime: 10)
        func delay(pts: Int64, now: Double) -> Double {
            anchor.audioStartDelay(for: CMTime(value: pts, timescale: 1000), now: now)
        }
        #expect(abs(delay(pts: 4060, now: 10) - 0.06) < 0.0001)
        #expect(delay(pts: 8000, now: 10) == 0.08)
        #expect(delay(pts: 3900, now: 10) == 0.02)
        #expect(abs(delay(pts: 34_060, now: 40) - 0.06) < 0.0001)
        // The sync wait overlaps the prebuffer, so even its maximum cannot make audio wait past the target.
        #expect(delay(pts: 100_000, now: 10) < Double(SystemAudioPlayback.Tuning().targetFrames) / 48_000)
    }
}

// MARK: - Sender staging queue

struct SystemAudioSendQueueTests {
    @Test("A stalled writer gets the newest audio as one packet, in order, starting at its first PTS")
    func stalledWriterKeepsNewestAudio() async throws {
        let output = SystemAudioOutput()
        var staged: [SystemAudioPacket] = []
        for pts in 1...20 {
            let sample = try AudioFixtures.sample(at: Int64(pts))
            output.receive(sample)
            staged.append(try SystemAudioPacket(capturing: sample))
        }
        var packets = output.packets.makeAsyncIterator()
        let merged = try #require(try await packets.next())
        #expect(merged.frameCount == 20 * 8)
        #expect(merged.presentationTimeStamp.value == 1)
        #expect(merged.sampleFormat == .int16Interleaved)
        #expect(merged.samples == staged.reduce(Data()) { $0 + $1.samples })
        output.finish()
        #expect(try await packets.next() == nil)
    }

    @Test("Audio older than 80 ms is dropped while a write is pending, so the writer never falls behind")
    func stagedAudioIsBounded() async throws {
        let output = SystemAudioOutput()
        // Ten 20 ms packets, 200 ms of audio, arrive while the writer is busy.
        for index in 0..<10 { output.receive(try AudioFixtures.sample(at: Int64(index * 960), frames: 960)) }
        var packets = output.packets.makeAsyncIterator()
        let newest = try #require(try await packets.next())
        #expect(newest.frameCount == SystemAudioSendQueue.maximumStagedFrames)
        #expect(newest.frameCount == 3_840)
        #expect(newest.presentationTimeStamp.value == 6 * 960)
        #expect(newest.samples.count == 3_840 * 4)
        output.finish()
        #expect(try await packets.next() == nil)
    }

    @Test("A single packet larger than the limit is still delivered whole")
    func newestPacketAlwaysSurvives() async throws {
        let output = SystemAudioOutput()
        output.receive(try AudioFixtures.sample(at: 0, frames: 960))
        output.receive(try AudioFixtures.sample(at: 960, frames: 4096))
        var packets = output.packets.makeAsyncIterator()
        let newest = try #require(try await packets.next())
        #expect(newest.frameCount == 4096)
        #expect(newest.presentationTimeStamp.value == 960)
    }

    @Test("A waiting writer is woken by each new packet and receives all the audio in order")
    func idleWriterIsWoken() async throws {
        let output = SystemAudioOutput()
        let queue = output.packets
        let received = Task { () -> [Int64] in
            var starts: [Int64] = []
            var frames = 0
            var packets = queue.makeAsyncIterator()
            while frames < 24, let packet = try await packets.next() {
                starts.append(packet.presentationTimeStamp.value)
                frames += packet.frameCount
            }
            return starts
        }
        for pts in [10, 20, 30] as [Int64] {
            output.receive(try AudioFixtures.sample(at: pts))
            // Give the writer time to take this packet, which a loaded machine may or may not do.
            try await Task.sleep(for: .milliseconds(20))
        }
        let starts = try await received.value
        #expect(starts.first == 10)
        #expect(starts == starts.sorted())
        output.finish()
    }

    @Test("Finishing wakes a waiting writer, discards what it never took and ignores later audio")
    func finish() async throws {
        let output = SystemAudioOutput()
        let queue = output.packets
        let waiting = Task { () -> SystemAudioPacket? in
            var packets = queue.makeAsyncIterator()
            return try await packets.next()
        }
        try await Task.sleep(for: .milliseconds(20))
        output.finish()
        #expect(try await waiting.value == nil)

        let other = SystemAudioOutput()
        other.receive(try AudioFixtures.sample(at: 1))
        other.finish()
        other.receive(try AudioFixtures.sample(at: 2))
        var packets = other.packets.makeAsyncIterator()
        #expect(try await packets.next() == nil)
    }

    @Test("A capture failure ends the sequence with its error")
    func failure() async throws {
        struct CaptureFailure: Error {}
        let output = SystemAudioOutput()
        output.packets.finish(throwing: CaptureFailure())
        var packets = output.packets.makeAsyncIterator()
        await #expect(throws: CaptureFailure.self) { try await packets.next() }
    }
}

// MARK: - Shared fixtures

enum AudioFixtures {
    /// A buffer shaped like what ScreenCaptureKit delivers: 48 kHz stereo Float32, planar or interleaved.
    static func sample(at pts: Int64, interleaved: Bool = false, frames: Int = 8) throws -> CMSampleBuffer {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                                 channels: 2, interleaved: interleaved))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        let buffers = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        for (index, item) in buffers.enumerated() {
            let floats = try #require(item.mData?.assumingMemoryBound(to: Float.self))
            for n in 0..<(Int(item.mDataByteSize) / 4) { floats[n] = Float(index * 8 + n) / 16 }
        }
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000),
                                        presentationTimeStamp: CMTime(value: pts, timescale: 48_000),
                                        decodeTimeStamp: .invalid)
        let status = CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false,
                                          makeDataReadyCallback: nil, refcon: nil, formatDescription: format.formatDescription,
                                          sampleCount: frames, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                          sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample)
        try #require(status == noErr)
        let ready = try #require(sample)
        try #require(CMSampleBufferSetDataBufferFromAudioBufferList(ready, blockBufferAllocator: nil,
                     blockBufferMemoryAllocator: nil, flags: 0, bufferList: buffer.audioBufferList) == noErr)
        try #require(CMSampleBufferSetDataReady(ready) == noErr)
        return ready
    }

    /// An Int16 packet whose frames all carry the same raw left and right sample.
    static func packet(frames: Int = 960, pts: Int64 = 0, left: Int16, right: Int16) -> SystemAudioPacket {
        var data = Data(count: frames * 4)
        data.withUnsafeMutableBytes { raw in
            for frame in 0..<frames {
                raw.storeBytes(of: left.littleEndian, toByteOffset: frame * 4, as: Int16.self)
                raw.storeBytes(of: right.littleEndian, toByteOffset: frame * 4 + 2, as: Int16.self)
            }
        }
        return SystemAudioPacket(frameCount: frames, sampleFormat: .int16Interleaved,
                                 presentationTimeStamp: CMTime(value: pts, timescale: 48_000), samples: data)
    }

    /// A packet in any wire format whose samples are `value(frame, channel)`, with channel 0 on the left.
    static func packet(
        format: SystemAudioPacket.SampleFormat, frames: Int, pts: Int64, value: (_ frame: Int, _ channel: Int) -> Float
    ) -> SystemAudioPacket {
        var data = Data(count: frames * format.bytesPerFrame)
        data.withUnsafeMutableBytes { raw in
            for frame in 0..<frames {
                for channel in 0..<2 {
                    switch format {
                    case .int16Interleaved:
                        raw.storeBytes(of: SystemAudioPacket.int16(from: value(frame, channel)).littleEndian,
                                       toByteOffset: frame * 4 + channel * 2, as: Int16.self)
                    case .float32Interleaved:
                        raw.storeBytes(of: value(frame, channel).bitPattern.littleEndian,
                                       toByteOffset: frame * 8 + channel * 4, as: UInt32.self)
                    case .float32Planar:
                        raw.storeBytes(of: value(frame, channel).bitPattern.littleEndian,
                                       toByteOffset: (channel * frames + frame) * 4, as: UInt32.self)
                    }
                }
            }
        }
        return SystemAudioPacket(frameCount: frames, sampleFormat: format,
                                 presentationTimeStamp: CMTime(value: pts, timescale: 48_000), samples: data)
    }

    /// The Float32 left and right planes a receiver plays for `packet`.
    static func planes(of packet: SystemAudioPacket) -> (left: [Float], right: [Float]) {
        var left = [Float](repeating: .nan, count: packet.frameCount)
        var right = left
        left.withUnsafeMutableBufferPointer { l in
            right.withUnsafeMutableBufferPointer { r in
                packet.copyPlanarFloat32(left: l.baseAddress!, right: r.baseAddress!)
            }
        }
        return (left, right)
    }

    /// Reads in 3-byte pieces so every header and payload boundary is split.
    actor Fragments {
        private var bytes: Data
        private(set) var delivered = 0

        init(_ bytes: Data) { self.bytes = bytes }

        func read(_ limit: Int) -> Data? {
            guard !bytes.isEmpty else { return nil }
            let count = min(3, limit, bytes.count)
            delivered += count
            defer { bytes.removeFirst(count) }
            return bytes.prefix(count)
        }
    }
}
#endif
