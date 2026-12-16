import AVFAudio
import CoreMedia
import Foundation
import QuartzCore
import Synchronization

/// Relates one actually displayed Mac PTS to the local monotonic clock.
public struct VideoPresentationAnchor: Sendable {
    let pts: CMTime
    let uptime: Double

    /// How long after the first audio packet of a start the sound may begin, so it does not run
    /// ahead of the picture. An unchanged desktop advances on the same clock; waiting for another
    /// drawable would stall audio on a static screen.
    ///
    /// The delay is measured from that first arrival and runs while the jitter buffer prebuffers.
    /// At 80 ms at most, below the prebuffer target, it never makes audio wait longer than the target.
    func audioStartDelay(for audioPTS: CMTime, now: Double) -> Double {
        let lead = CMTimeSubtract(audioPTS, pts).seconds - (now - uptime)
        return min(0.08, max(0.02, lead))
    }
}

/// Frames handed to the player and not yet rendered. The player reports each rendered buffer on a
/// thread of its own, so this is the one piece of playback state shared between threads.
private final class RenderAccounting: Sendable {
    private struct State {
        var generation = 0
        var queued = 0
        var dry = false
        var hasRendered = false
    }

    private let state = Mutex(State())

    var generation: Int { state.withLock { $0.generation } }
    var queuedFrames: Int { state.withLock { $0.queued } }

    func scheduled(_ frames: Int) {
        state.withLock { $0.queued += frames }
    }

    /// The queue level, and whether the player ran out of audio since the previous call.
    func takeLevel() -> (queued: Int, dry: Bool) {
        state.withLock { state in
            defer { state.dry = false }
            return (state.queued, state.dry)
        }
    }

    /// Audio is about to play again, so an emptiness that happened before it no longer matters.
    func clearDry() {
        state.withLock { $0.dry = false }
    }

    /// Returns true for the first buffer this activation renders. Reports from before `reset` are ignored.
    func rendered(_ frames: Int, generation: Int) -> Bool {
        state.withLock { state in
            guard state.generation == generation else { return false }
            state.queued = max(0, state.queued - frames)
            if state.queued == 0 { state.dry = true }
            let first = !state.hasRendered
            state.hasRendered = true
            return first
        }
    }

    func reset() {
        state.withLock { state in
            state.generation += 1
            state.queued = 0
            state.dry = false
        }
    }

    /// The player's completion handler for one buffer. It runs on a player thread, so it is built
    /// here, outside any actor, and touches nothing but this object.
    func renderHandler(
        frames: Int, generation: Int, onFirstRender: @escaping @Sendable () -> Void
    ) -> @Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void {
        { [self] _ in
            if rendered(frames, generation: generation) { onFirstRender() }
        }
    }
}

/// One instance owns one activation. Stopping it permanently invalidates its scheduled PCM.
///
/// Wi-Fi delivers audio unevenly, so playback runs a jitter buffer in front of one player node
/// that is never stopped while the activation lives:
///
/// - Prebuffering. Packets wait until `targetFrames` (120 ms) have arrived, then play together.
///   A sender that goes quiet with less than that waiting is flushed after `idleFlush`.
/// - Playing. Packets are scheduled at once, so the player never waits for this actor. The
///   player's own render reports say how much is still queued.
/// - Underrun. When the player renders its last buffer before the next packet arrives, the player
///   keeps running and silent, and the buffer prebuffers again instead of stuttering on a thin queue.
/// - Overflow. Above `maximumFrames` (360 ms) new packets are dropped, never old ones and never
///   the player, until the queue is back near the target. The same happens when the queue stayed
///   well above the target for a whole `surplusWindowFrames`, as after a burst that nothing drained.
///   Dropping whole packets while the queue drains in real time removes exactly the surplus.
///
/// After any discontinuity the first `fadeFrames` ramp up, which removes the click of a restart.
@MainActor
public final class SystemAudioPlayback {
    enum Failure: Error { case stopped, invalidOutput, interrupted }

    enum Phase: Equatable { case prebuffering, playing }

    /// Jitter-buffer sizes in frames at 48 kHz.
    struct Tuning: Sendable {
        /// Audio to collect before starting or resuming, and the level a trim settles at.
        var targetFrames = 5_760
        /// Above this level new audio is dropped until the queue is back near the target.
        var maximumFrames = 17_280
        /// A trim ends when accepting the next packet leaves at most this much above the target.
        var trimExitSlackFrames = 960
        /// The queue level is judged over this much audio.
        var surplusWindowFrames = 96_000
        /// A window whose lowest level stayed this far above the target is trimmed.
        var surplusSlackFrames = 2_880
        /// How long a prebuffer below the target waits for more audio before playing what it has.
        var idleFlush = Duration.milliseconds(100)
        /// Length of the ramp after a start or a trim, 3 ms.
        var fadeFrames = 144
    }

    private let engine: AVAudioEngine
    private let player = AVAudioPlayerNode()
    private let format: AVAudioFormat
    private let tuning: Tuning
    private let accounting = RenderAccounting()
    private let onFirstRender: @MainActor (SystemAudioPlayback) -> Void
    private let onFailure: @MainActor (SystemAudioPlayback) -> Void
    private var observers: [NSObjectProtocol] = []
    private var started = false
    private var stopped = false
    private var held: [AVAudioPCMBuffer] = []
    private var trimming = false
    private var surplusWindowMin = Int.max
    private var surplusWindowFrames = 0
    private var fadeInRemaining = 0
    private var idleFlushTask: Task<Void, Never>?
    private var startNotBefore = 0.0
    private(set) var phase = Phase.prebuffering
    /// Frames waiting for the prebuffer to fill.
    private(set) var heldFrames = 0
    /// Frames of new audio dropped to keep the queue bounded.
    private(set) var droppedFrames = 0
    /// Times the player ran out of audio after it had started.
    private(set) var underruns = 0
    #if os(iOS)
    private var ownsAudioSession = false
    #endif

    /// Frames scheduled on the player and not yet rendered.
    var queuedFrames: Int { accounting.queuedFrames }
    var isPlayerRunning: Bool { player.isPlaying }

    public convenience init(
        onFirstRender: @escaping @MainActor (SystemAudioPlayback) -> Void = { _ in },
        onFailure: @escaping @MainActor (SystemAudioPlayback) -> Void
    ) throws {
        try self.init(engine: AVAudioEngine(), onFirstRender: onFirstRender, onFailure: onFailure)
    }

    init(
        engine: AVAudioEngine,
        tuning: Tuning = Tuning(),
        onFirstRender: @escaping @MainActor (SystemAudioPlayback) -> Void = { _ in },
        onFailure: @escaping @MainActor (SystemAudioPlayback) -> Void
    ) throws {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2) else {
            throw Failure.invalidOutput
        }
        self.format = format
        self.engine = engine
        self.tuning = tuning
        self.onFirstRender = onFirstRender
        self.onFailure = onFailure
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
    }

    public func enqueue(_ packet: SystemAudioPacket, matching video: VideoPresentationAnchor?) throws {
        guard !stopped else { throw Failure.stopped }
        if !started { try start() }
        guard engine.isRunning else { throw Failure.interrupted }

        if phase == .playing, try appendWhilePlaying(packet) { return }
        try prebuffer(packet, matching: video)
    }

    public func stop() {
        guard !stopped else { return }
        stopped = true
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        idleFlushTask?.cancel()
        idleFlushTask = nil
        held.removeAll()
        heldFrames = 0
        accounting.reset()
        player.stop()
        engine.stop()
        #if os(iOS)
        if ownsAudioSession {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            ownsAudioSession = false
        }
        #endif
    }

    private func start() throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default)
        try session.setActive(true)
        ownsAudioSession = true
        let output = engine.outputNode.outputFormat(forBus: 0)
        guard output.channelCount > 0, output.sampleRate > 0 else { throw Failure.invalidOutput }
        #endif
        engine.prepare()
        try engine.start()
        started = true
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.stopped, !self.engine.isRunning else { return }
                self.onFailure(self)
            }
        })
        #if os(iOS)
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
            Task { @MainActor in
                guard let self, !self.stopped else { return }
                self.onFailure(self)
            }
        })
        #endif
    }

    // MARK: Jitter buffer

    /// Schedules `packet` behind what is queued, or drops it while the queue is being trimmed.
    /// Returns false, leaving the packet unhandled, when the player ran out of audio: that is an underrun.
    private func appendWhilePlaying(_ packet: SystemAudioPacket) throws -> Bool {
        let level = accounting.takeLevel()
        if level.dry {
            phase = .prebuffering
            underruns += 1
            trimming = false
            return false
        }
        let frames = packet.frameCount
        let after = level.queued + frames
        if !trimming { watchSurplus(after: after, frames: frames) }
        if !trimming, after > tuning.maximumFrames { trimming = true }
        if trimming {
            guard after <= tuning.targetFrames + tuning.trimExitSlackFrames else {
                droppedFrames += frames
                return true
            }
            trimming = false
            fadeInRemaining = tuning.fadeFrames
        }
        schedule(try pcmBuffer(for: packet))
        return true
    }

    /// Tracks the lowest level the queue reached just after a packet. If it never came near the
    /// target for a whole window, the audio above the target only adds delay and is trimmed.
    private func watchSurplus(after: Int, frames: Int) {
        surplusWindowMin = min(surplusWindowMin, after)
        surplusWindowFrames += frames
        guard surplusWindowFrames >= tuning.surplusWindowFrames else { return }
        if surplusWindowMin > tuning.targetFrames + tuning.surplusSlackFrames { trimming = true }
        surplusWindowMin = .max
        surplusWindowFrames = 0
    }

    private func prebuffer(_ packet: SystemAudioPacket, matching video: VideoPresentationAnchor?) throws {
        let buffer = try pcmBuffer(for: packet)
        if held.isEmpty, !player.isPlaying {
            // Only the first start can be aligned to the picture. The delay counts from this arrival,
            // so it overlaps the prebuffer instead of adding to it.
            let now = CACurrentMediaTime()
            startNotBefore = now + (video?.audioStartDelay(for: packet.presentationTimeStamp, now: now) ?? 0.02)
        }
        held.append(buffer)
        heldFrames += packet.frameCount
        if heldFrames >= tuning.targetFrames {
            release()
        } else {
            armIdleFlush()
        }
    }

    /// Hands everything collected to the player. The player node keeps running across underruns,
    /// so only the very first release has to start it.
    private func release() {
        idleFlushTask?.cancel()
        idleFlushTask = nil
        phase = .playing
        trimming = false
        surplusWindowMin = .max
        surplusWindowFrames = 0
        fadeInRemaining = tuning.fadeFrames
        let buffers = held
        held.removeAll()
        heldFrames = 0
        accounting.clearDry()
        for buffer in buffers { schedule(buffer) }
        guard !player.isPlaying else { return }
        if engine.isInManualRenderingMode {
            player.play()
        } else {
            let start = max(CACurrentMediaTime(), startNotBefore)
            player.play(at: AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: start)))
        }
    }

    /// If the sender goes quiet with less than the target collected, play that audio instead of
    /// holding the end of a sound until the next one arrives.
    private func armIdleFlush() {
        idleFlushTask?.cancel()
        let delay = tuning.idleFlush
        idleFlushTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            self?.flushIdle()
        }
    }

    private func flushIdle() {
        idleFlushTask = nil
        guard !stopped, phase == .prebuffering, heldFrames > 0, engine.isRunning else { return }
        release()
    }

    private func schedule(_ buffer: AVAudioPCMBuffer) {
        let frames = Int(buffer.frameLength)
        applyFadeIn(to: buffer)
        accounting.scheduled(frames)
        let notify: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in self?.didRenderFirstBuffer() }
        }
        player.scheduleBuffer(
            buffer, completionCallbackType: .dataRendered,
            completionHandler: accounting.renderHandler(frames: frames, generation: accounting.generation, onFirstRender: notify)
        )
    }

    private func didRenderFirstBuffer() {
        guard !stopped else { return }
        onFirstRender(self)
    }

    private func applyFadeIn(to buffer: AVAudioPCMBuffer) {
        guard fadeInRemaining > 0, let channels = buffer.floatChannelData else { return }
        let ramp = tuning.fadeFrames
        let done = ramp - fadeInRemaining
        let count = min(Int(buffer.frameLength), fadeInRemaining)
        for n in 0..<count {
            let gain = Float(done + n + 1) / Float(ramp)
            channels[0][n] *= gain
            channels[1][n] *= gain
        }
        fadeInRemaining -= count
    }

    private func pcmBuffer(for packet: SystemAudioPacket) throws -> AVAudioPCMBuffer {
        let frames = packet.frameCount
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let channels = buffer.floatChannelData else { throw Failure.invalidOutput }
        buffer.frameLength = AVAudioFrameCount(frames)
        packet.copyPlanarFloat32(left: channels[0], right: channels[1])
        return buffer
    }
}
