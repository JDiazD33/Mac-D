#if os(iOS)
import CoreGraphics
import Foundation
import Observation

/// Owns the iPhone display and presentation state for the current authenticated connection.
@MainActor
@Observable
public final class RemoteVideoPresentation {
    public private(set) var state = VideoSessionState()
    public var presentationAnchor: VideoPresentationAnchor? { surface.presentationAnchor }
    let surface: RemoteVideoSurface

    /// Send the first-frame acknowledgement on this session's authenticated control channel.
    @ObservationIgnored public var onFirstPresentation: ((UUID) -> Void)?
    @ObservationIgnored private var receiveTask: Task<Void, Never>?

    public init() {
        surface = RemoteVideoSurface(frame: .zero)
        surface.onFirstPresentation = { [weak self] id in
            guard let self, self.state.confirmFirstPresentation(id) else { return }
            self.onFirstPresentation?(id)
        }
    }

    deinit {
        receiveTask?.cancel()
    }

    public func begin(_ id: UUID, diagnostics: VideoSessionDiagnostics? = nil) {
        guard state.begin(id) else { return }
        cancelReceive()
        surface.beginSession(id, diagnostics: diagnostics)
    }

    /// Presents video from one ordered reader for this authenticated session.
    /// `onEnd` reports unexpected EOF (nil) or failure after clearing the surface.
    public func startReceiving(
        _ id: UUID,
        diagnostics: VideoSessionDiagnostics? = nil,
        read: @escaping @Sendable () async throws -> Data?,
        onEnd: @escaping @MainActor (UUID, (any Error)?) -> Void = { _, _ in }
    ) {
        guard state.sessionID != id || receiveTask == nil else { return }
        begin(id, diagnostics: diagnostics)
        receiveTask = Task { [weak self] in
            let failure: (any Error)?
            do {
                try await VideoReceivePipeline.run(diagnostics: diagnostics, read: read) { @MainActor [weak self] frame in
                    guard !Task.isCancelled else { return }
                    self?.show(frame, sessionID: id)
                }
                failure = nil
            } catch {
                failure = error
            }
            guard !Task.isCancelled, let self, self.state.sessionID == id else { return }
            self.receiveTask = nil
            self.end(id, interrupted: true)
            onEnd(id, failure)
        }
    }

    public func show(_ frame: DecodedVideoFrame, sessionID: UUID) {
        guard state.sessionID == sessionID else { return }
        surface.submit(frame.pixelBuffer, sessionID: sessionID, timestamp: frame.presentationTimeStamp)
    }

    public func end(_ id: UUID, interrupted: Bool) {
        guard state.end(id, interrupted: interrupted) else { return }
        cancelReceive()
        surface.endSession(id)
    }

    private func cancelReceive() {
        receiveTask?.cancel()
        receiveTask = nil
    }
}
#endif
