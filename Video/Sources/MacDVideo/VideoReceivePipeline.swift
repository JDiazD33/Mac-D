import CoreMedia
import CoreVideo
import Foundation

/// A read-only decoder output that can be handed to the presentation actor.
public struct DecodedVideoFrame: @unchecked Sendable {
    // The decoder leases the buffer for the lifetime of this frame. Only presentation reads it.
    let pixelBuffer: CVPixelBuffer
    let presentationTimeStamp: CMTime
}

/// Decodes one authenticated video stream. Confine an instance to a serial caller.
public final class VideoReceivePipeline {
    public enum Failure: Error, Equatable {
        case closed
    }

    private var reader = H264FrameStream.Reader()
    private let decoder = H264Decoder()
    private let diagnostics: VideoSessionDiagnostics?
    private var isClosed = false

    public init(diagnostics: VideoSessionDiagnostics? = nil) {
        self.diagnostics = diagnostics
    }

    /// Reads one ordered stream and awaits delivery of the newest decoded image from each chunk.
    /// Return nil from `read` at EOF. The reader must unblock its pending read when cancelled.
    #if compiler(>=6.2)
    @concurrent
    #endif
    public static func run(
        diagnostics: VideoSessionDiagnostics? = nil,
        read: @Sendable () async throws -> Data?,
        onFrame: @Sendable (DecodedVideoFrame) async -> Void
    ) async throws {
        let pipeline = VideoReceivePipeline(diagnostics: diagnostics)
        defer { pipeline.cancel() }

        do {
            while true {
                try Task.checkCancellation()
                let bytes: Data?
                do {
                    bytes = try await read()
                } catch {
                    try Task.checkCancellation()
                    diagnostics?.end(.videoReadFailed)
                    throw error
                }
                try Task.checkCancellation()
                guard let bytes else {
                    try pipeline.finish()
                    diagnostics?.end(.videoEOF)
                    return
                }
                diagnostics?.record(.read, bytes: bytes.count)
                if let frame = try pipeline.receive(bytes) {
                    try Task.checkCancellation()
                    await onFrame(frame)
                }
            }
        } catch {
            try Task.checkCancellation()
            throw error
        }
    }

    /// Decodes every complete access unit in order and returns the newest image in this chunk.
    /// A partial packet or a stream still waiting for a keyframe may produce no image.
    public func receive(_ bytes: Data) throws -> DecodedVideoFrame? {
        guard !isClosed else { throw Failure.closed }
        var latest: DecodedVideoFrame?
        do {
            try reader.append(bytes) { [decoder, diagnostics] unit in
                let timestamp = unit.presentationTimeStamp
                diagnostics?.record(.received, timestamp: timestamp, bytes: unit.data.count)
                do {
                    if let image = try decoder.decode(unit) {
                        diagnostics?.record(.decoded, timestamp: timestamp)
                        latest = DecodedVideoFrame(pixelBuffer: image, presentationTimeStamp: timestamp)
                    }
                } catch {
                    diagnostics?.end(.decodeFailed)
                    throw error
                }
            }
            return latest
        } catch {
            diagnostics?.end(.malformedVideo)
            cancel()
            throw error
        }
    }

    /// Closes the pipeline and checks that the connection ended between complete packets.
    public func finish() throws {
        guard !isClosed else { throw Failure.closed }
        defer { cancel() }
        do {
            try reader.finish()
        } catch {
            diagnostics?.end(.malformedVideo)
            throw error
        }
    }

    /// Discards buffered bytes and decoded references when the session is no longer active.
    public func cancel() {
        guard !isClosed else { return }
        isClosed = true
        reader = H264FrameStream.Reader()
        decoder.reset()
    }
}
