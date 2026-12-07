import AVFAudio
import CoreMedia
import Foundation
import QuartzCore

/// Relates one actually displayed Mac PTS to the local monotonic clock.
public struct VideoPresentationAnchor: Sendable {
    let pts: CMTime
    let uptime: Double

    /// Use a short preroll when video is already ahead. An unchanged desktop advances on
    /// the same clock; waiting for another drawable would stall audio on a static screen.
    func audioStartDelay(for audioPTS: CMTime, now: Double) -> Double {
        let lead = CMTimeSubtract(audioPTS, pts).seconds - (now - uptime)
        return min(0.08, max(0.02, lead))
    }
}

/// One instance owns one activation. Stopping it permanently invalidates its scheduled PCM.
@MainActor
public final class SystemAudioPlayback {
    enum Failure: Error { case stopped, invalidOutput, interrupted }

    private static let maximumQueuedFrames = 5760 // 120 ms at 48 kHz.
    private static let maximumQueuedBuffers = 12

    private let engine: AVAudioEngine
    private let player = AVAudioPlayerNode()
    private let format: AVAudioFormat
    private let onFirstRender: @MainActor (SystemAudioPlayback) -> Void
    private let onFailure: @MainActor (SystemAudioPlayback) -> Void
    private var observers: [NSObjectProtocol] = []
    private var started = false
    private var hasRendered = false
    private var stopped = false
    private var generation = 0
    private var previousEnd: CMTime?
    private(set) var queuedFrames = 0
    private(set) var queuedBuffers = 0
    #if os(iOS)
    private var ownsAudioSession = false
    #endif

    public convenience init(
        onFirstRender: @escaping @MainActor (SystemAudioPlayback) -> Void = { _ in },
        onFailure: @escaping @MainActor (SystemAudioPlayback) -> Void
    ) throws {
        try self.init(engine: AVAudioEngine(), onFirstRender: onFirstRender, onFailure: onFailure)
    }

    init(
        engine: AVAudioEngine,
        onFirstRender: @escaping @MainActor (SystemAudioPlayback) -> Void = { _ in },
        onFailure: @escaping @MainActor (SystemAudioPlayback) -> Void
    ) throws {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2) else {
            throw Failure.invalidOutput
        }
        self.format = format
        self.engine = engine
        self.onFirstRender = onFirstRender
        self.onFailure = onFailure
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
    }

    public func enqueue(_ packet: SystemAudioPacket, matching video: VideoPresentationAnchor?) throws {
        guard !stopped else { throw Failure.stopped }
        if !started { try start() }
        guard engine.isRunning else { throw Failure.interrupted }

        let pts = packet.presentationTimeStamp
        let gap = previousEnd.map { CMTimeSubtract(pts, $0).seconds } ?? 0
        // Allow one sample of rounding when ScreenCaptureKit uses a different PTS timescale.
        if gap < -1.0 / 48_000 { return }
        // Capture keeps the newest packet under network pressure. A few missing packets
        // should play back-to-back; repeatedly stopping the node can restart preroll forever.
        let queueDuration = Double(Self.maximumQueuedFrames) / format.sampleRate
        let recovering = queuedFrames + packet.frameCount > Self.maximumQueuedFrames ||
            queuedBuffers >= Self.maximumQueuedBuffers || (queuedBuffers > 0 && gap >= queueDuration)
        if recovering { resetQueue() }

        let buffer = try pcmBuffer(for: packet)
        let frames = packet.frameCount
        let token = generation
        let needsStart = !player.isPlaying
        queuedFrames += frames
        queuedBuffers += 1
        previousEnd = CMTimeAdd(pts, CMTime(value: Int64(frames), timescale: 48_000))
        player.scheduleBuffer(buffer, completionCallbackType: .dataRendered) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.generation == token else { return }
                self.queuedFrames -= frames
                self.queuedBuffers -= 1
                if !self.hasRendered {
                    self.hasRendered = true
                    self.onFirstRender(self)
                }
            }
        }
        if needsStart {
            if recovering || engine.isInManualRenderingMode {
                player.play()
            } else {
                let now = CACurrentMediaTime()
                let delay = video?.audioStartDelay(for: pts, now: now) ?? 0.02
                player.play(at: AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: now + delay)))
            }
        }
    }

    public func stop() {
        guard !stopped else { return }
        stopped = true
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        resetQueue()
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

    private func resetQueue() {
        generation += 1
        player.stop()
        queuedFrames = 0
        queuedBuffers = 0
        previousEnd = nil
    }

    private func pcmBuffer(for packet: SystemAudioPacket) throws -> AVAudioPCMBuffer {
        let frames = packet.frameCount
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let channels = buffer.floatChannelData else { throw Failure.invalidOutput }
        buffer.frameLength = AVAudioFrameCount(frames)
        packet.samples.withUnsafeBytes { bytes in
            if packet.isPlanar {
                for channel in 0..<2 {
                    let plane = UnsafeRawBufferPointer(rebasing: bytes[channel * frames * 4..<(channel + 1) * frames * 4])
                    UnsafeMutableRawBufferPointer(start: channels[channel], count: frames * 4).copyMemory(from: plane)
                }
            } else {
                for frame in 0..<frames {
                    channels[0][frame] = bytes.loadUnaligned(fromByteOffset: frame * 8, as: Float.self)
                    channels[1][frame] = bytes.loadUnaligned(fromByteOffset: frame * 8 + 4, as: Float.self)
                }
            }
        }
        return buffer
    }
}
