#if os(macOS)
import AVFAudio
import CoreMedia
import Foundation
import Testing
@testable import MacDVideo

struct SystemAudioPacketTests {
    @Test("ScreenCaptureKit PCM layouts retain their samples and capture PTS over fragmented reads",
          arguments: [true, false])
    func roundTrip(interleaved: Bool) async throws {
        let sample = try makeSample(at: 123, interleaved: interleaved)
        let packet = try SystemAudioPacket(capturing: sample)
        #expect(packet.isPlanar == !interleaved)
        #expect(packet.frameCount == 8)
        #expect(packet.samples.count == 64)
        let source = Fragments(packet.encoded)
        let decoded = try #require(try await SystemAudioPacket.read { await source.read($0) })
        #expect(decoded.isPlanar == packet.isPlanar)
        #expect(decoded.presentationTimeStamp == CMTime(value: 123, timescale: 48_000))
        #expect(decoded.samples == packet.samples)
        #expect(decoded.samples.contains { $0 != 0 })
        #expect(try await SystemAudioPacket.read { await source.read($0) } == nil)
    }

    @Test("Invalid sizes, layouts, timestamps and truncated payloads fail the audio reader")
    func rejectsMalformedAudio() async throws {
        let data = try SystemAudioPacket(capturing: makeSample(at: 1)).encoded
        var tooLarge = data
        tooLarge[0] = 0xff
        var invalidLayout = data
        invalidLayout[2] = 2
        var noTimescale = data
        noTimescale.replaceSubrange(11..<15, with: [0, 0, 0, 0])
        for invalid in [tooLarge, invalidLayout, noTimescale, Data(data.prefix(3)), Data(data.dropLast())] {
            let source = Fragments(invalid)
            await #expect(throws: SystemAudioPacket.Failure.self) {
                try await SystemAudioPacket.read { await source.read($0) }
            }
        }
    }

    @Test("A stalled audio writer keeps only the newest pending sample")
    func captureBackpressure() async throws {
        let output = SystemAudioOutput()
        for pts in 1...20 { output.receive(try makeSample(at: Int64(pts))) }
        output.finish()
        var packets = output.packets.makeAsyncIterator()
        let newest = try #require(try await packets.next())
        #expect(newest.presentationTimeStamp.value == 20)
        #expect(try await packets.next() == nil)
    }

    @MainActor
    @Test("Offline playback renders the wire PCM into the correct left and right channels", arguments: [true, false])
    func renderPlayback(interleaved: Bool) async throws {
        let engine = AVAudioEngine()
        let playback = try SystemAudioPlayback(engine: engine) { _ in Issue.record("Unexpected playback failure") }
        defer { playback.stop() }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 256)
        let source = try Fragments(SystemAudioPacket(capturing: makeSample(at: 100, interleaved: interleaved)).encoded)
        let packet = try #require(try await SystemAudioPacket.read { await source.read($0) })
        try playback.enqueue(packet, matching: nil)
        let result = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 256))
        let status = try engine.renderOffline(256, to: result)
        #expect(status == .success)
        let channels = try #require(result.floatChannelData)
        for n in 0..<8 {
            #expect(abs(channels[0][n] - Float(interleaved ? n * 2 : n) / 16) < 0.0001)
            #expect(abs(channels[1][n] - Float(interleaved ? n * 2 + 1 : n + 8) / 16) < 0.0001)
        }
        engine.stop()
        #expect(throws: SystemAudioPlayback.Failure.interrupted) { try playback.enqueue(packet, matching: nil) }
    }

    @MainActor
    @Test("Short capture gaps preserve preroll and the playing callback follows rendered samples", .timeLimit(.minutes(1)))
    func shortGapsPreserveAudio() async throws {
        let engine = AVAudioEngine()
        let rendered = AsyncStream<Void>.makeStream()
        let player = try SystemAudioPlayback(engine: engine, onFirstRender: { _ in
            rendered.continuation.yield(())
            rendered.continuation.finish()
        }, onFailure: { _ in Issue.record("Unexpected playback failure") })
        defer { player.stop() }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 2048)
        // ScreenCaptureKit's 20 ms packets, with two packets lost before the second one.
        try player.enqueue(SystemAudioPacket(capturing: makeSample(at: 0, frames: 960)), matching: nil)
        try player.enqueue(SystemAudioPacket(capturing: makeSample(at: 2880, frames: 960)), matching: nil)
        #expect(player.queuedFrames == 1920)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2048))
        #expect(try engine.renderOffline(2048, to: buffer) == .success)
        var events = rendered.stream.makeAsyncIterator()
        #expect(await events.next() != nil)
    }

    @MainActor
    @Test("Playback replaces a full queue, bounds scheduled samples and ignores stale work after mute")
    func playbackQueueAndMute() async throws {
        let engine = AVAudioEngine()
        let playback = try SystemAudioPlayback(engine: engine) { _ in Issue.record("Unexpected playback failure") }
        defer { playback.stop() }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        let first = try SystemAudioPacket(capturing: makeSample(at: 0, frames: 4096))
        let second = try SystemAudioPacket(capturing: makeSample(at: 4096, frames: 4096))
        try playback.enqueue(first, matching: nil)
        try playback.enqueue(second, matching: nil)
        try playback.enqueue(first, matching: nil)
        #expect(playback.queuedFrames == 4096)
        #expect(playback.queuedBuffers == 1)
        for n in 0..<20 {
            try playback.enqueue(SystemAudioPacket(capturing: makeSample(at: 8192 + Int64(n * 8))), matching: nil)
            #expect(playback.queuedBuffers <= 12)
            #expect(playback.queuedFrames <= 5760)
        }
        playback.stop()
        await Task.yield()
        #expect(playback.queuedFrames == 0)
        #expect(playback.queuedBuffers == 0)
        #expect(!engine.isRunning)
        #expect(throws: SystemAudioPlayback.Failure.stopped) { try playback.enqueue(second, matching: nil) }
    }

    @Test("Video PTS bounds the startup wait and continues to advance on a static screen")
    func audioStartTime() {
        let anchor = VideoPresentationAnchor(pts: CMTime(value: 4000, timescale: 1000), uptime: 10)
        func delay(pts: Int64, now: Double) -> Double {
            anchor.audioStartDelay(for: CMTime(value: pts, timescale: 1000), now: now)
        }
        #expect(abs(delay(pts: 4060, now: 10) - 0.06) < 0.0001)
        #expect(delay(pts: 8000, now: 10) == 0.08)
        #expect(delay(pts: 3900, now: 10) == 0.02)
        #expect(abs(delay(pts: 34_060, now: 40) - 0.06) < 0.0001)
    }

    private func makeSample(at pts: Int64, interleaved: Bool = false, frames: Int = 8) throws -> CMSampleBuffer {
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

    private actor Fragments {
        private var bytes: Data

        init(_ bytes: Data) { self.bytes = bytes }

        func read(_ limit: Int) -> Data? {
            guard !bytes.isEmpty else { return nil }
            let count = min(3, limit, bytes.count)
            defer { bytes.removeFirst(count) }
            return bytes.prefix(count)
        }
    }
}
#endif
