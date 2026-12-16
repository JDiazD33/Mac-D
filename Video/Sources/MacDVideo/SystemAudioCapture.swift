#if os(macOS)
import CoreGraphics
import CoreMedia
import Foundation
import ScreenCaptureKit
import Synchronization

/// A separate ScreenCaptureKit stream lets audio stop or fail independently of the video encoder.
public enum SystemAudioCapture {
    /// How many written bytes TCP may hold unacknowledged: about 100 ms of the Int16 wire format.
    /// Pass it to `AuthorizedChannelIO.write(_:timeout:maximumOutstandingBytes:)` so a slow network
    /// makes the writer wait, and so makes this module replace old audio, instead of filling the send buffer.
    public static let maximumOutstandingBytes = UInt32(SystemAudioPacket.wireBytesPerSecond / 10)

    public static func run(
        displayID: CGDirectDisplayID,
        diagnostics: VideoSessionDiagnostics? = nil,
        write: @escaping @Sendable (Data) async throws -> Void
    ) async throws {
        try Task.checkCancellation()
        guard CGPreflightScreenCaptureAccess() else { throw PrimaryDisplayCapture.CaptureError.screenRecordingPermissionDenied }
        let content = try await SCShareableContent.current
        try Task.checkCancellation()
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw PrimaryDisplayCapture.CaptureError.primaryDisplayUnavailable
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let configuration = SCStreamConfiguration()
        configuration.capturesAudio = true
        configuration.captureMicrophone = false
        configuration.sampleRate = 48_000
        configuration.channelCount = 2
        // There is no screen consumer on this stream. Keep its display resources small.
        configuration.width = 2
        configuration.height = 2
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)

        let output = SystemAudioOutput()
        defer { withExtendedLifetime(output) {} }
        let stream = SCStream(filter: filter, configuration: configuration, delegate: output)
        let queue = DispatchQueue(label: "com.macd.audio.samples", qos: .userInitiated)
        try stream.addStreamOutput(output, type: .audio, sampleHandlerQueue: queue)
        do {
            try Task.checkCancellation()
            guard CGPreflightScreenCaptureAccess() else { throw PrimaryDisplayCapture.CaptureError.screenRecordingPermissionDenied }
            try await stream.startCapture()
            var firstPacket = true
            for try await packet in output.packets {
                try Task.checkCancellation()
                try await write(packet.encoded)
                if firstPacket {
                    diagnostics?.record(.audioSent, timestamp: packet.presentationTimeStamp, bytes: packet.samples.count)
                    firstPacket = false
                }
            }
        } catch {
            output.finish()
            try? await stream.stopCapture()
            throw error
        }
        output.finish()
        try? await stream.stopCapture()
    }
}

/// Hands audio from the capture queue to the network writer without ever making capture wait.
///
/// While a write is pending, new packets pile up here. Only the newest `maximumStagedFrames` stay,
/// older audio is dropped, and what remains is delivered as one packet. A short stall therefore loses
/// nothing and a long one loses only the oldest audio, so a slow network never adds delay.
final class SystemAudioSendQueue: AsyncSequence, Sendable {
    typealias Element = SystemAudioPacket

    /// 80 ms, which also fits one wire packet.
    static let maximumStagedFrames = 3_840

    private struct Staged {
        var packets: [SystemAudioPacket] = []
        var frames = 0
        var finished = false
    }

    private let staged = Mutex(Staged())
    private let wake: AsyncThrowingStream<Void, any Error>
    private let wakeSink: AsyncThrowingStream<Void, any Error>.Continuation

    init() {
        (wake, wakeSink) = AsyncThrowingStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    /// Never blocks. The newest packet is always kept, even when it alone exceeds the limit.
    func push(_ packet: SystemAudioPacket) {
        let accepted = staged.withLock { state in
            guard !state.finished else { return false }
            state.packets.append(packet)
            state.frames += packet.frameCount
            while state.frames > Self.maximumStagedFrames, state.packets.count > 1 {
                state.frames -= state.packets.removeFirst().frameCount
            }
            return true
        }
        if accepted { wakeSink.yield(()) }
    }

    /// Ends the sequence and discards audio nobody has taken yet.
    func finish(throwing error: (any Error)? = nil) {
        staged.withLock { state in
            state.finished = true
            state.packets.removeAll()
            state.frames = 0
        }
        wakeSink.finish(throwing: error)
    }

    fileprivate func take() -> SystemAudioPacket? {
        let packets = staged.withLock { state in
            defer { state.packets.removeAll(keepingCapacity: true); state.frames = 0 }
            return state.packets
        }
        guard let newest = packets.last else { return nil }
        return packets.count == 1 ? newest : SystemAudioPacket.merged(packets) ?? newest
    }

    func makeAsyncIterator() -> Iterator {
        Iterator(queue: self, wake: wake.makeAsyncIterator())
    }

    struct Iterator: AsyncIteratorProtocol {
        fileprivate let queue: SystemAudioSendQueue
        fileprivate var wake: AsyncThrowingStream<Void, any Error>.AsyncIterator

        mutating func next() async throws -> SystemAudioPacket? {
            while true {
                if let packet = queue.take() { return packet }
                guard try await wake.next() != nil else { return nil }
            }
        }
    }
}

final class SystemAudioOutput: NSObject, SCStreamOutput, SCStreamDelegate {
    let packets = SystemAudioSendQueue()

    func finish() { packets.finish() }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio else { return }
        receive(sample)
    }

    func receive(_ sample: CMSampleBuffer) {
        guard CMSampleBufferDataIsReady(sample), CMSampleBufferGetNumSamples(sample) > 0 else { return }
        do {
            packets.push(try SystemAudioPacket(capturing: sample))
        } catch {
            packets.finish(throwing: error)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        packets.finish(throwing: error)
    }
}
#endif
