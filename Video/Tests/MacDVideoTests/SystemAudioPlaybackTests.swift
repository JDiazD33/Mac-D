#if os(macOS)
import AVFAudio
import CoreMedia
import Foundation
import Testing
@testable import MacDVideo

/// These tests play through an offline engine, so rendering is the only clock: each `render` call
/// stands for the hardware pulling that many frames. The player reports rendered buffers on a thread
/// of its own, so tests wait for the queue level to follow before they feed the next packet.
/// A player that ran dry may start buffers scheduled just before a render one cycle (4,096 frames)
/// late, so tests that resume after an underrun render one cycle more than the audio they expect.
@MainActor
struct SystemAudioPlaybackTests {
    // MARK: Prebuffering and format

    @Test("Playback holds audio until the target has arrived, then plays it in order from a soft start")
    func prebuffersBeforeStarting() async throws {
        let rig = try PlaybackRig()
        defer { rig.playback.stop() }
        // 20 ms packets, five of them 100 ms: short of the 120 ms target.
        for k in 0..<5 { try rig.enqueue(k) }
        #expect(rig.playback.phase == .prebuffering)
        #expect(rig.playback.heldFrames == 4_800)
        #expect(rig.playback.queuedFrames == 0)
        #expect(!rig.playback.isPlayerRunning)
        #expect(try rig.render(960).left.allSatisfy { $0 == 0 })

        try rig.enqueue(5)
        #expect(rig.playback.phase == .playing)
        #expect(rig.playback.heldFrames == 0)
        #expect(rig.playback.queuedFrames == 5_760)
        #expect(rig.playback.isPlayerRunning)

        let audio = try rig.render(5_760)
        // The first 3 ms ramp up from silence to the first packet's level.
        #expect(abs(audio.left[0] - PlaybackRig.level(0) / 144) < 1e-5)
        #expect(abs(audio.left[143] - PlaybackRig.level(0)) < 1e-5)
        for k in 0..<6 {
            #expect(abs(audio.left[k * 960 + 500] - PlaybackRig.level(k)) < 1e-5)
            #expect(abs(audio.right[k * 960 + 500] + PlaybackRig.level(k)) < 1e-5)
        }
        #expect(await waitUntil { rig.playback.queuedFrames == 0 })
        #expect(await waitUntil { rig.events.firstRenders == 1 })
        #expect(rig.playback.droppedFrames == 0)
    }

    @Test("Every wire format reaches the correct channels, and a stopped engine is reported",
          arguments: [SystemAudioPacket.SampleFormat.int16Interleaved, .float32Interleaved, .float32Planar])
    func formatsPlayOnTheirChannels(format: SystemAudioPacket.SampleFormat) async throws {
        var tuning = SystemAudioPlayback.Tuning.steady
        tuning.targetFrames = 8
        tuning.fadeFrames = 0
        let rig = try PlaybackRig(tuning: tuning)
        defer { rig.playback.stop() }
        let packet = AudioFixtures.packet(format: format, frames: 8, pts: 100) { frame, channel in
            Float(channel * 8 + frame) / 16
        }
        try rig.playback.enqueue(packet, matching: nil)
        let audio = try rig.render(256)
        for n in 0..<8 {
            #expect(abs(audio.left[n] - Float(n) / 16) < 1.0 / 32767)
            #expect(abs(audio.right[n] - Float(n + 8) / 16) < 1.0 / 32767)
        }
        #expect(audio.left[8...].allSatisfy { $0 == 0 })
        rig.engine.stop()
        #expect(throws: SystemAudioPlayback.Failure.interrupted) { try rig.playback.enqueue(packet, matching: nil) }
    }

    @Test("The capture path reaches the speaker end to end: Float32 from ScreenCaptureKit, Int16 on the wire")
    func captureToPlayback() async throws {
        var tuning = SystemAudioPlayback.Tuning.steady
        tuning.targetFrames = 8
        tuning.fadeFrames = 0
        let rig = try PlaybackRig(tuning: tuning)
        defer { rig.playback.stop() }
        let sent = try SystemAudioPacket(capturing: AudioFixtures.sample(at: 100, interleaved: true)).encoded
        let source = AudioFixtures.Fragments(sent)
        let packet = try #require(try await SystemAudioPacket.read { await source.read($0) })
        try rig.playback.enqueue(packet, matching: nil)
        let audio = try rig.render(8)
        for n in 0..<8 {
            #expect(abs(audio.left[n] - Float(n * 2) / 16) < 1.0 / 32767)
            #expect(abs(audio.right[n] - Float(n * 2 + 1) / 16) < 1.0 / 32767)
        }
    }

    @Test("A sender that falls silent with less than the target waiting is flushed instead of held")
    func quietSenderIsFlushed() async throws {
        var tuning = SystemAudioPlayback.Tuning.steady
        tuning.idleFlush = .milliseconds(40)
        let rig = try PlaybackRig(tuning: tuning)
        defer { rig.playback.stop() }
        try rig.enqueue(0)
        try rig.enqueue(1)
        #expect(rig.playback.phase == .prebuffering)
        #expect(await waitUntil { rig.playback.phase == .playing })
        #expect(rig.playback.queuedFrames == 1_920)
        let audio = try rig.render(1_920)
        #expect(abs(audio.left[1_500] - PlaybackRig.level(1)) < 1e-5)
    }

    @Test("Timestamps never discard audio: gaps play back to back and overlaps are kept")
    func timestampsAreOnlyAHint() async throws {
        var tuning = SystemAudioPlayback.Tuning.steady
        tuning.targetFrames = 1_920
        let rig = try PlaybackRig(tuning: tuning)
        defer { rig.playback.stop() }
        // Two 20 ms packets with two lost between them, then one that starts 1 ms before the previous ended.
        try rig.playback.enqueue(AudioFixtures.packet(pts: 0, left: 100, right: 100), matching: nil)
        try rig.playback.enqueue(AudioFixtures.packet(pts: 2_880, left: 200, right: 200), matching: nil)
        #expect(rig.playback.queuedFrames == 1_920)
        try rig.playback.enqueue(AudioFixtures.packet(pts: 3_792, left: 300, right: 300), matching: nil)
        #expect(rig.playback.queuedFrames == 2_880)
        #expect(rig.playback.droppedFrames == 0)
    }

    // MARK: Overflow

    @Test("Above the cap new audio is dropped while the player keeps playing what it had, and acceptance resumes near the target")
    func overflowDropsNewAudioWithoutStopping() async throws {
        let rig = try PlaybackRig()
        defer { rig.playback.stop() }
        for k in 0..<6 { try rig.enqueue(k) }
        // 12 more packets fill the queue to its 360 ms cap exactly.
        for k in 6..<18 { try rig.enqueue(k) }
        #expect(rig.playback.queuedFrames == 17_280)
        #expect(rig.playback.droppedFrames == 0)
        // Twenty more arrive before the player renders anything: all are dropped.
        for k in 18..<38 { try rig.enqueue(k) }
        #expect(rig.playback.queuedFrames == 17_280)
        #expect(rig.playback.droppedFrames == 20 * 960)
        #expect(rig.playback.isPlayerRunning)
        #expect(rig.playback.underruns == 0)

        // The audio that was already queued plays on, from its first packet, without a restart.
        let audio = try rig.render(12 * 960)
        #expect(await waitUntil { rig.playback.queuedFrames == 5_760 })
        for k in 0..<12 {
            #expect(abs(audio.left[k * 960 + 500] - PlaybackRig.level(k)) < 1e-5, "packet \(k)")
        }
        #expect(rig.playback.isPlayerRunning)

        // The queue is back at the target, so the next packet is accepted again and fades in.
        try rig.enqueue(40)
        #expect(rig.playback.queuedFrames == 6_720)
        #expect(rig.playback.droppedFrames == 20 * 960)
        let rest = try rig.render(6_720)
        for (index, k) in (12..<18).enumerated() {
            #expect(abs(rest.left[index * 960 + 500] - PlaybackRig.level(k)) < 1e-5, "packet \(k)")
        }
        #expect(abs(rest.left[5_760 + 500] - PlaybackRig.level(40)) < 1e-5)
        #expect(abs(rest.left[5_760] - PlaybackRig.level(40) / 144) < 1e-5)
        #expect(rig.playback.underruns == 0)
    }

    @Test("A queue held far above the target for a whole window is trimmed back to it, and no further")
    func surplusIsTrimmed() async throws {
        var tuning = SystemAudioPlayback.Tuning.steady
        tuning.surplusWindowFrames = 9_600
        let rig = try PlaybackRig(tuning: tuning)
        defer { rig.playback.stop() }
        // A burst leaves 240 ms queued, and from then on the player drains one packet per packet that arrives.
        for k in 0..<12 { try rig.enqueue(k) }
        #expect(rig.playback.queuedFrames == 11_520)
        for k in 12..<60 { try await rig.tick(k) }
        // The queue sat at 11,520 frames, 4,800 above where a trim settles (target + 20 ms): exactly what was dropped.
        #expect(rig.playback.droppedFrames == 5 * 960)
        #expect(rig.playback.queuedFrames == 6_720)
        #expect(rig.playback.phase == .playing)
        #expect(rig.playback.underruns == 0)
        #expect(rig.playback.isPlayerRunning)
    }

    @Test("A queue that stays near the target is left alone")
    func steadyQueueIsNotTrimmed() async throws {
        var tuning = SystemAudioPlayback.Tuning.steady
        tuning.surplusWindowFrames = 9_600
        let rig = try PlaybackRig(tuning: tuning)
        defer { rig.playback.stop() }
        for k in 0..<6 { try rig.enqueue(k) }
        for k in 6..<80 { try await rig.tick(k) }
        #expect(rig.playback.droppedFrames == 0)
        #expect(rig.playback.underruns == 0)
        #expect(rig.playback.queuedFrames == 5_760)
    }

    // MARK: Underrun

    @Test("After an underrun playback prebuffers again, silently, with the player still running")
    func underrunPrebuffersAgain() async throws {
        let rig = try PlaybackRig()
        defer { rig.playback.stop() }
        for k in 0..<6 { try rig.enqueue(k) }
        _ = try rig.render(5_760)
        #expect(await waitUntil { rig.playback.queuedFrames == 0 })
        #expect(rig.playback.isPlayerRunning)
        #expect(rig.playback.phase == .playing)

        // The next packet finds the player dry. It is held, not played onto a thin queue.
        try rig.enqueue(6)
        #expect(rig.playback.phase == .prebuffering)
        #expect(rig.playback.underruns == 1)
        #expect(rig.playback.heldFrames == 960)
        #expect(rig.playback.queuedFrames == 0)
        #expect(rig.playback.isPlayerRunning)
        #expect(try rig.render(960).left.allSatisfy { $0 == 0 })
        for k in 7..<11 { try rig.enqueue(k) }
        #expect(rig.playback.phase == .prebuffering)
        #expect(try rig.render(960).left.allSatisfy { $0 == 0 })

        try rig.enqueue(11)
        #expect(rig.playback.phase == .playing)
        #expect(rig.playback.queuedFrames == 5_760)
        #expect(rig.playback.isPlayerRunning)
        let audio = try rig.renderFromFirstSound(5_760)
        #expect(abs(audio.left[0] - PlaybackRig.level(6) / 144) < 1e-5)
        for k in 6..<12 {
            #expect(abs(audio.left[(k - 6) * 960 + 500] - PlaybackRig.level(k)) < 1e-5, "packet \(k)")
        }
        #expect(rig.playback.underruns == 1)
        #expect(rig.playback.droppedFrames == 0)
    }

    @Test("A queue that is low but not empty is not an underrun")
    func thinQueueKeepsPlaying() async throws {
        let rig = try PlaybackRig()
        defer { rig.playback.stop() }
        for k in 0..<6 { try rig.enqueue(k) }
        _ = try rig.render(2_880)
        #expect(await waitUntil { rig.playback.queuedFrames == 2_880 })
        try rig.enqueue(6)
        #expect(rig.playback.phase == .playing)
        #expect(rig.playback.underruns == 0)
        #expect(rig.playback.queuedFrames == 3_840)
    }

    @Test("Several underruns in a row each rebuild the target and never restart the player")
    func repeatedUnderruns() async throws {
        let rig = try PlaybackRig()
        defer { rig.playback.stop() }
        var next = 0
        func feed(_ count: Int) throws {
            for _ in 0..<count {
                try rig.enqueue(next)
                next += 1
            }
        }
        try feed(6)
        for round in 1...3 {
            #expect(rig.playback.phase == .playing)
            #expect(rig.playback.underruns == round - 1)
            _ = try rig.render(5_760 + 4_096)
            #expect(await waitUntil { rig.playback.queuedFrames == 0 })
            // The first packet after the gap is the one that notices it, and is held.
            try feed(1)
            #expect(rig.playback.phase == .prebuffering)
            #expect(rig.playback.underruns == round)
            #expect(rig.playback.heldFrames == 960)
            try feed(4)
            #expect(rig.playback.phase == .prebuffering)
            try feed(1)
            #expect(rig.playback.queuedFrames == 5_760)
            #expect(rig.playback.isPlayerRunning)
        }
        #expect(rig.playback.underruns == 3)
        #expect(rig.playback.droppedFrames == 0)
    }

    // MARK: Lifetime

    @Test("Stopping empties the buffers, ignores late render reports and refuses more audio")
    func stopAndLateReports() async throws {
        let rig = try PlaybackRig()
        for k in 0..<6 { try rig.enqueue(k) }
        for k in 6..<8 { try rig.enqueue(k) }
        #expect(rig.playback.queuedFrames == 7_680)
        rig.playback.stop()
        // Stopping the player reports its unplayed buffers. None of that may count.
        try await Task.sleep(for: .milliseconds(50))
        #expect(rig.playback.queuedFrames == 0)
        #expect(rig.playback.heldFrames == 0)
        #expect(!rig.engine.isRunning)
        #expect(rig.events.firstRenders == 0)
        #expect(throws: SystemAudioPlayback.Failure.stopped) {
            try rig.playback.enqueue(AudioFixtures.packet(left: 1, right: 1), matching: nil)
        }
        rig.playback.stop()
    }

    @Test("The first rendered audio is reported once, however long playback lasts")
    func firstRenderReportedOnce() async throws {
        let rig = try PlaybackRig()
        defer { rig.playback.stop() }
        for k in 0..<6 { try rig.enqueue(k) }
        _ = try rig.render(5_760)
        #expect(await waitUntil { rig.events.firstRenders == 1 })
        for k in 6..<12 { try rig.enqueue(k) }
        _ = try rig.render(5_760 + 4_096)
        #expect(await waitUntil { rig.playback.queuedFrames == 0 })
        try await Task.sleep(for: .milliseconds(20))
        #expect(rig.events.firstRenders == 1)
    }

    @Test("The jitter buffer targets 120 ms and caps at 360 ms, above the 100 ms jitter it must absorb")
    func defaults() {
        let tuning = SystemAudioPlayback.Tuning()
        #expect(tuning.targetFrames == 5_760)
        #expect(Double(tuning.targetFrames) / 48_000 == 0.12)
        #expect(Double(tuning.maximumFrames) / 48_000 == 0.36)
        #expect(tuning.maximumFrames >= 2 * tuning.targetFrames)
        #expect(tuning.maximumFrames < 32_768)
    }
}

// MARK: - Harness

@MainActor
final class PlaybackEvents {
    var firstRenders = 0
    var failures = 0
}

/// An offline engine around a playback. Rendering is its clock.
@MainActor
struct PlaybackRig {
    let engine = AVAudioEngine()
    let playback: SystemAudioPlayback
    let events = PlaybackEvents()
    private let output: AVAudioPCMBuffer

    init(tuning: SystemAudioPlayback.Tuning = .steady) throws {
        let events = events
        playback = try SystemAudioPlayback(engine: engine, tuning: tuning, onFirstRender: { _ in
            events.firstRenders += 1
        }, onFailure: { _ in
            events.failures += 1
        })
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4_096)
        output = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_096))
    }

    /// The sample every frame of packet `k` carries on the left, and minus that on the right.
    static func level(_ k: Int) -> Float { Float(raw(k)) / 32767 }
    private static func raw(_ k: Int) -> Int16 { Int16((k + 1) * 400) }

    /// Plays packet `k` of a 20 ms-per-packet stream.
    func enqueue(_ k: Int) throws {
        try playback.enqueue(AudioFixtures.packet(pts: Int64(k) * 960, left: Self.raw(k), right: -Self.raw(k)), matching: nil)
    }

    /// Renders `frames` frames the way the hardware would pull them.
    func render(_ frames: Int) throws -> (left: [Float], right: [Float]) {
        var left: [Float] = [], right: [Float] = []
        var remaining = frames
        while remaining > 0 {
            let count = min(remaining, 4_096)
            #expect(try engine.renderOffline(AVAudioFrameCount(count), to: output) == .success)
            let channels = try #require(output.floatChannelData)
            left += UnsafeBufferPointer(start: channels[0], count: count)
            right += UnsafeBufferPointer(start: channels[1], count: count)
            remaining -= count
        }
        return (left, right)
    }

    /// Like `render`, but starts at the first audible sample. A node that is already running may pick up
    /// buffers scheduled just before a render one cycle late, which moves the start, never the content.
    func renderFromFirstSound(_ frames: Int) throws -> (left: [Float], right: [Float]) {
        let all = try render(frames + 4_096)
        let start = try #require(all.left.firstIndex { $0 != 0 })
        #expect(start <= 4_096)
        return (Array(all.left[start..<start + frames]), Array(all.right[start..<start + frames]))
    }

    /// One 20 ms step of a live stream: the player renders a packet's worth, then the next packet arrives.
    func tick(_ k: Int) async throws {
        let before = playback.queuedFrames
        _ = try render(960)
        #expect(await waitUntil { playback.queuedFrames == max(0, before - 960) })
        try enqueue(k)
    }
}

extension SystemAudioPlayback.Tuning {
    /// The production sizes, with the idle flush out of the way of tests that wait for render reports.
    static var steady: Self {
        var tuning = Self()
        tuning.idleFlush = .seconds(60)
        return tuning
    }
}

@MainActor
func waitUntil(timeout: Duration = .seconds(5), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while !condition() {
        if ContinuousClock.now >= deadline { return false }
        try? await Task.sleep(for: .milliseconds(1))
    }
    return true
}
#endif
