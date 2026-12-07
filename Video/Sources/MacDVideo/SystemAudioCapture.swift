#if os(macOS)
import CoreGraphics
import CoreMedia
import Foundation
import ScreenCaptureKit

/// A separate ScreenCaptureKit stream lets audio stop or fail independently of the video encoder.
public enum SystemAudioCapture {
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
        let queue = DispatchQueue(label: "com.macd.audio.samples")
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

final class SystemAudioOutput: NSObject, SCStreamOutput, SCStreamDelegate {
    let packets: AsyncThrowingStream<SystemAudioPacket, any Error>
    private let sink: AsyncThrowingStream<SystemAudioPacket, any Error>.Continuation

    override init() {
        (packets, sink) = AsyncThrowingStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    func finish() { sink.finish() }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio else { return }
        receive(sample)
    }

    func receive(_ sample: CMSampleBuffer) {
        guard CMSampleBufferDataIsReady(sample), CMSampleBufferGetNumSamples(sample) > 0 else { return }
        do {
            sink.yield(try SystemAudioPacket(capturing: sample))
        } catch {
            sink.finish(throwing: error)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        sink.finish(throwing: error)
    }
}
#endif
