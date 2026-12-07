#if os(macOS)
import CoreGraphics
import CoreMedia
import CoreVideo
import Dispatch
import Foundation
import ScreenCaptureKit
import Synchronization
import VideoToolbox

/// Captures the main display and encodes its video as H.264.
@MainActor
public final class PrimaryDisplayCapture {
    public struct Display: Equatable, Sendable {
        public let id: CGDirectDisplayID
        public let bounds: CGRect
    }

    public enum CaptureError: LocalizedError, Sendable {
        case alreadyRunning
        case screenRecordingPermissionDenied
        case primaryDisplayUnavailable
        case invalidDisplaySize

        public var errorDescription: String? {
            switch self {
            case .alreadyRunning:
                "Display capture is already starting, running, or stopping."
            case .screenRecordingPermissionDenied:
                "Screen recording permission must be granted before starting display capture."
            case .primaryDisplayUnavailable:
                "The primary display is unavailable for capture."
            case .invalidDisplaySize:
                "The primary display has an invalid capture size."
            }
        }
    }

    private final class Session {
        enum Phase { case starting, running, stopping }

        let id: UUID
        let output: CaptureOutput
        var phase = Phase.starting
        var display: Display?
        var stream: SCStream?
        var requestedNativeStart = false
        var stopWaiters: [CheckedContinuation<Void, Never>] = []

        init(id: UUID, output: CaptureOutput) {
            self.id = id
            self.output = output
        }
    }

    private var session: Session?

    /// The captured display's ID and desktop geometry, available only while frames can be delivered.
    public var activeDisplay: Display? {
        guard let session, session.output.isDeliveringFrames else { return nil }
        return session.display
    }

    public init() {}

    /// Starts video capture using previously granted screen recording permission.
    /// Startup errors are thrown. A terminal error during capture is delivered to `onFailure`.
    /// Both callbacks run serially on the capture output queue. Return promptly and avoid waiting
    /// synchronously for capture methods from a callback. Keep the capture alive until `stop()` returns.
    public func start(
        framesPerSecond: Int32 = 30,
        showsCursor: Bool = true,
        diagnostics: VideoSessionDiagnostics? = nil,
        onFrame: @escaping @Sendable (H264AccessUnit) -> Void,
        onFailure: @escaping @Sendable (any Error) -> Void
    ) async throws {
        try await start(
            framesPerSecond: framesPerSecond, showsCursor: showsCursor,
            destination: .callback(onFrame), diagnostics: diagnostics, onFailure: onFailure
        )
    }

    /// Starts video capture for an already-authorized connection using stream-framed H.264.
    /// `writeFrame` must complete each write before returning and promptly respond to cancellation.
    /// A write failure is terminal and reaches `onFailure` on the serial capture queue.
    /// The caller owns the connection and must close it when the session ends.
    public func start(
        framesPerSecond: Int32 = 30,
        showsCursor: Bool = true,
        diagnostics: VideoSessionDiagnostics? = nil,
        writeFrame: @escaping @Sendable (Data) async throws -> Void,
        onFailure: @escaping @Sendable (any Error) -> Void
    ) async throws {
        try await start(
            framesPerSecond: framesPerSecond, showsCursor: showsCursor,
            destination: .writer(writeFrame), diagnostics: diagnostics, onFailure: onFailure
        )
    }

    private func start(
        framesPerSecond: Int32,
        showsCursor: Bool,
        destination: CaptureOutput.Destination,
        diagnostics: VideoSessionDiagnostics?,
        onFailure: @escaping @Sendable (any Error) -> Void
    ) async throws {
        guard session == nil else { throw CaptureError.alreadyRunning }
        let id = UUID()
        let output = try CaptureOutput(
            framesPerSecond: framesPerSecond,
            destination: destination,
            diagnostics: diagnostics,
            onFailure: onFailure,
            onTerminalFailure: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.session?.id == id else { return }
                    await self.stop()
                }
            }
        )
        let session = Session(id: id, output: output)
        self.session = session

        do {
            try Task.checkCancellation()
            guard CGPreflightScreenCaptureAccess() else {
                throw CaptureError.screenRecordingPermissionDenied
            }
            let content = try await SCShareableContent.current
            try checkStartup(session)

            let displayID = CGMainDisplayID()
            let bounds = CGDisplayBounds(displayID)
            guard displayID != 0, !bounds.isEmpty, !bounds.isInfinite,
                  let display = content.displays.first(where: { $0.displayID == displayID }) else {
                throw CaptureError.primaryDisplayUnavailable
            }
            session.display = Display(id: displayID, bounds: bounds)
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let pixelScale = Double(filter.pointPixelScale)
            guard let width = Int(exactly: (Double(display.width) * pixelScale).rounded()),
                  let height = Int(exactly: (Double(display.height) * pixelScale).rounded()),
                  let size = Self.outputSize(width: width, height: height) else {
                throw CaptureError.invalidDisplaySize
            }

            let configuration = SCStreamConfiguration()
            configuration.width = size.width
            configuration.height = size.height
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: framesPerSecond)
            configuration.queueDepth = 3
            configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            configuration.captureDynamicRange = .SDR
            configuration.preservesAspectRatio = true
            configuration.showsCursor = showsCursor
            configuration.capturesAudio = false
            configuration.captureMicrophone = false

            let stream = SCStream(filter: filter, configuration: configuration, delegate: output)
            try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: output.queue)
            session.stream = stream
            try checkStartup(session)
            guard CGPreflightScreenCaptureAccess() else {
                throw CaptureError.screenRecordingPermissionDenied
            }

            session.requestedNativeStart = true
            diagnostics?.record(.captureStartRequested)
            try await stream.startCapture()
            try checkStartup(session)
            try output.activate()
            session.phase = .running
            diagnostics?.record(.captureStarted)
        } catch {
            let cancelled = session.phase == .stopping || Task.isCancelled
            if !cancelled {
                if case CaptureError.screenRecordingPermissionDenied? = error as? CaptureError {
                    diagnostics?.end(.permissionLost)
                } else {
                    diagnostics?.end(.captureFailed)
                }
            }
            session.phase = .stopping
            await tearDown(session)
            if cancelled { throw CancellationError() }
            throw error
        }
    }

    /// Stops capture, cancels any outstanding write, and waits for active delivery to finish.
    public func stop() async {
        guard let session else { return }
        switch session.phase {
        case .starting:
            // The startup operation owns teardown until ScreenCaptureKit returns.
            session.phase = .stopping
            session.output.deactivate()
            fallthrough
        case .stopping:
            await withCheckedContinuation { continuation in
                session.stopWaiters.append(continuation)
            }
        case .running:
            session.phase = .stopping
            await tearDown(session)
        }
    }

    nonisolated static func outputSize(width: Int, height: Int) -> (width: Int, height: Int)? {
        guard width >= 2, height >= 2 else { return nil }
        let scale = min(1, 1920 / Double(width), 1080 / Double(height))
        let outputWidth = min(1920, max(2, Int(Double(width) * scale / 2) * 2))
        let outputHeight = min(1080, max(2, Int(Double(height) * scale / 2) * 2))
        return (outputWidth, outputHeight)
    }

    private func checkStartup(_ session: Session) throws {
        guard session.phase == .starting else { throw CancellationError() }
        try Task.checkCancellation()
    }

    private func tearDown(_ session: Session) async {
        session.output.deactivate()
        if let stream = session.stream {
            if session.requestedNativeStart { try? await stream.stopCapture() }
            try? stream.removeStreamOutput(session.output, type: .screen)
            session.stream = nil
        }
        await session.output.drain()
        self.session = nil
        let stopWaiters = session.stopWaiters
        session.stopWaiters.removeAll()
        for waiter in stopWaiters { waiter.resume() }
    }
}

// ScreenCaptureKit calls frame output on `queue`, which also confines the encoder.
// The delegate can report errors from another queue, so delivery state uses a mutex.
final class CaptureOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    enum Destination {
        case callback(@Sendable (H264AccessUnit) -> Void)
        case writer(@Sendable (Data) async throws -> Void)
    }

    private struct Delivery {
        enum Phase {
            case pending
            case active
            case startupFailed(any Error)
            case failureScheduled
            case inactive
        }

        var phase = Phase.pending
        var write: Task<Void, Never>?
    }

    private struct FrameBufferingError: LocalizedError {
        var errorDescription: String? { "Could not buffer the latest display frame." }
    }

    let queue = DispatchQueue(label: "MacDVideo.primary-display-capture")
    private let encoder: ScreenFrameEncoder
    private var pendingFrame: H264AccessUnit?
    private var bufferedSample: CMSampleBuffer?
    private var transferSession: VTPixelTransferSession?
    private let delivery = Mutex(Delivery())
    private let destination: Destination
    private let diagnostics: VideoSessionDiagnostics?
    private let onFailure: @Sendable (any Error) -> Void
    private let onTerminalFailure: @Sendable () -> Void

    init(
        framesPerSecond: Int32,
        destination: Destination,
        diagnostics: VideoSessionDiagnostics? = nil,
        onFailure: @escaping @Sendable (any Error) -> Void,
        onTerminalFailure: @escaping @Sendable () -> Void
    ) throws {
        encoder = try ScreenFrameEncoder(framesPerSecond: framesPerSecond)
        self.destination = destination
        self.diagnostics = diagnostics
        self.onFailure = onFailure
        self.onTerminalFailure = onTerminalFailure
    }

    func activate() throws {
        try delivery.withLock { state in
            switch state.phase {
            case .pending: state.phase = .active
            case .startupFailed(let error): throw error
            case .active, .failureScheduled, .inactive: throw CancellationError()
            }
        }
        queue.async { self.deliverPendingFrame() }
    }

    func deactivate() {
        let write = delivery.withLock { state in
            state.phase = .inactive
            return state.write
        }
        write?.cancel()
    }

    func drain() async {
        let write = delivery.withLock { $0.write }
        await write?.value
        await withCheckedContinuation { continuation in
            queue.async {
                self.pendingFrame = nil
                self.bufferedSample = nil
                if let transferSession = self.transferSession {
                    VTPixelTransferSessionInvalidate(transferSession)
                    self.transferSession = nil
                }
                continuation.resume()
            }
        }
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard type == .screen else { return }
        receiveScreenSample(sampleBuffer)
    }

    func receiveScreenSample(_ sampleBuffer: CMSampleBuffer) {
        guard sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: rawStatus) else { return }
        switch status {
        case .complete:
            receiveCompleteSample(sampleBuffer)
        case .blank, .suspended, .stopped:
            reportFailure(PrimaryDisplayCapture.CaptureError.primaryDisplayUnavailable)
        case .idle, .started:
            break
        @unknown default:
            break
        }
    }

    func receiveCompleteSample(_ sampleBuffer: CMSampleBuffer) {
        dispatchPrecondition(condition: .onQueue(queue))
        deliverPendingFrame()
        guard canEncode else { return }
        diagnostics?.record(.captured, timestamp: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        if pendingFrame != nil || delivery.withLock({ $0.write != nil }) {
            if case .writer = destination { bufferLatestSample(sampleBuffer) }
            return
        }
        encode(sampleBuffer)
    }

    private func encode(_ sampleBuffer: CMSampleBuffer) {
        do {
            guard let unit = try encoder.encode(sampleBuffer) else { return }
            diagnostics?.record(.encoded, timestamp: unit.presentationTimeStamp, bytes: unit.data.count)
            // A complete frame may arrive before native startup completes. Hold the first
            // key frame until delivery is active and keep it ahead of later output.
            pendingFrame = unit
            deliverPendingFrame()
        } catch {
            reportFailure(error, reason: .encodeFailed)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        reportFailure(error)
    }

    private var canEncode: Bool {
        delivery.withLock { state in
            switch state.phase {
            case .pending, .active: return true
            case .startupFailed, .failureScheduled, .inactive: return false
            }
        }
    }

    var isDeliveringFrames: Bool {
        delivery.withLock { state in
            if case .active = state.phase { return true }
            return false
        }
    }

    private func deliverPendingFrame() {
        guard let pendingFrame, isDeliveringFrames else { return }
        self.pendingFrame = nil
        switch destination {
        case .callback(let onFrame):
            onFrame(pendingFrame)
        case .writer(let writeFrame):
            do {
                let packet = try H264FrameStream.encode(pendingFrame)
                let timestamp = pendingFrame.presentationTimeStamp
                let diagnostics = diagnostics
                delivery.withLock { state in
                    guard case .active = state.phase else { return }
                    state.write = Task { [weak self] in
                        let result: Result<Void, any Error>
                        do {
                            try Task.checkCancellation()
                            diagnostics?.record(.sendStarted, timestamp: timestamp, bytes: packet.count)
                            try await writeFrame(packet)
                            diagnostics?.record(.sent, timestamp: timestamp, bytes: packet.count)
                            result = .success(())
                        } catch {
                            result = .failure(error)
                        }
                        self?.queue.async { [weak self] in self?.completeWrite(result) }
                    }
                }
            } catch {
                reportFailure(error, reason: .encodeFailed)
            }
        }
    }

    private func completeWrite(_ result: Result<Void, any Error>) {
        let isActive = delivery.withLock { state in
            state.write = nil
            if case .active = state.phase { return true }
            return false
        }
        let sample = bufferedSample
        bufferedSample = nil
        guard isActive else { return }
        switch result {
        case .success:
            if let sample { encode(sample) }
        case .failure(let error):
            reportFailure(error, reason: .videoWriteFailed)
        }
    }

    private func bufferLatestSample(_ sample: CMSampleBuffer) {
        let timestamp = CMSampleBufferGetPresentationTimeStamp(sample)
        guard sample.isValid, CMSampleBufferDataIsReady(sample),
              let image = CMSampleBufferGetImageBuffer(sample),
              timestamp.isNumeric, timestamp.timescale > 0,
              bufferedSample.map({ timestamp > CMSampleBufferGetPresentationTimeStamp($0) }) ?? true else {
            return
        }

        // A static screen may produce no more complete frames. Keep one private copy of
        // the latest image so a slow connection cannot tie up a ScreenCaptureKit surface.
        do {
            bufferedSample = try copySample(sample, image: image)
        } catch {
            reportFailure(error)
        }
    }

    private func copySample(_ sample: CMSampleBuffer, image: CVPixelBuffer) throws -> CMSampleBuffer {
        if transferSession == nil {
            guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transferSession) == noErr else {
                throw FrameBufferingError()
            }
        }

        // The encoder needs a surface-backed buffer. Allocate our own surface and let
        // VideoToolbox transfer the pixels and their color description into it.
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]] as CFDictionary
        var pixels: CVPixelBuffer?
        guard let transferSession,
              CVPixelBufferCreate(
                nil, CVPixelBufferGetWidth(image), CVPixelBufferGetHeight(image),
                CVPixelBufferGetPixelFormatType(image), attributes, &pixels
              ) == kCVReturnSuccess, let pixels,
              VTPixelTransferSessionTransferImage(transferSession, from: image, to: pixels) == noErr else {
            throw FrameBufferingError()
        }

        var format: CMVideoFormatDescription?
        var copy: CMSampleBuffer?
        var timing = CMSampleTimingInfo(
            duration: CMSampleBufferGetDuration(sample),
            presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(sample),
            decodeTimeStamp: .invalid
        )
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: nil, imageBuffer: pixels, formatDescriptionOut: &format
        ) == noErr, let format,
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil, imageBuffer: pixels, formatDescription: format,
            sampleTiming: &timing, sampleBufferOut: &copy
        ) == noErr, let copy else { throw FrameBufferingError() }
        return copy
    }

    private func reportFailure(_ error: any Error, reason: VideoSessionDiagnostics.EndReason = .captureFailed) {
        let failure = delivery.withLock { state -> (notify: Bool, write: Task<Void, Never>?)? in
            switch state.phase {
            case .pending:
                state.phase = .startupFailed(error)
                return (false, nil)
            case .active:
                state.phase = .failureScheduled
                return (true, state.write)
            case .startupFailed, .failureScheduled, .inactive:
                return nil
            }
        }
        guard let failure else { return }
        diagnostics?.end(reason)
        failure.write?.cancel()
        queue.async {
            self.pendingFrame = nil
            self.bufferedSample = nil
            guard failure.notify else { return }
            let shouldDeliver = self.delivery.withLock { state in
                guard case .failureScheduled = state.phase else { return false }
                state.phase = .inactive
                return true
            }
            guard shouldDeliver else { return }
            self.onTerminalFailure()
            self.onFailure(error)
        }
    }
}
#endif
