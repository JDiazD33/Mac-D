import Foundation

/// Sends control packets over one already authenticated, ordered channel.
/// Create a fresh sender for each session and call `close()` when that session ends.
@MainActor
public final class PointerControlSender {
    public enum Failure: Error, Equatable {
        case firstPresentationRequired
        case acknowledgementInProgress
        case queueFull
        case closed
        case unsupportedMessage
        /// Typing found no room for another key. The channel stays open: the caller drops that key.
        case keyboardBusy
    }

    /// Maximum number of accepted input packets, including a write in progress.
    public static let maximumPendingInputs = 8
    /// Slots that typing leaves free, so a burst of keys never makes a tap or click find the queue full.
    public static let pointerInputReserve = 2

    private enum State {
        case waitingForPresentation
        case acknowledging(Task<Void, any Error>)
        case ready
        case closed
    }

    private struct Input {
        let message: PointerControlMessage
        let packet: Data
    }

    private let format: PointerControlFormat
    private let write: @Sendable (Data) async throws -> Void
    private let onFailure: @MainActor (any Error) -> Void
    private var state: State = .waitingForPresentation
    private var pending: [Input] = []
    private var writingInput = false
    private var sendTask: Task<Void, Never>?

    /// `write` waits for one complete packet to be written and should respect cancellation.
    /// The writer controls how long a write can remain blocked. `onFailure` runs once on a
    /// terminal write error or an action that cannot be queued so the caller can close the channel.
    public init(
        format: PointerControlFormat = .legacy,
        write: @escaping @Sendable (Data) async throws -> Void,
        onFailure: @escaping @MainActor (any Error) -> Void
    ) {
        self.format = format
        self.write = write
        self.onFailure = onFailure
    }

    deinit {
        sendTask?.cancel()
    }

    /// Call after presenting the first video frame. Input opens when the write succeeds.
    /// Calls after a successful acknowledgement return without writing another packet.
    public func acknowledgeFirstPresentation() async throws {
        try Task.checkCancellation()
        switch state {
        case .waitingForPresentation: break
        case .acknowledging: throw Failure.acknowledgementInProgress
        case .ready: return
        case .closed: throw Failure.closed
        }

        let packet = try PointerControlPacket.encode(.firstPresentation, format: format)
        let task = Task { [write] in
            try Task.checkCancellation()
            try await write(packet)
        }
        state = .acknowledging(task)

        do {
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            try Task.checkCancellation()
        } catch {
            guard case .acknowledging = state else { throw Failure.closed }
            if Task.isCancelled {
                close()
                throw CancellationError()
            }
            fail(error)
            throw error
        }

        guard case .acknowledging = state else { throw Failure.closed }
        state = .ready
    }

    /// Accepts input synchronously so `RemoteTrackpad` callbacks retain their order.
    /// A full queue drops additional movement. A click that cannot be queued closes the sender.
    public func enqueue(_ event: TrackpadEvent) throws {
        try enqueueMessage(.input(event))
    }

    /// Enqueues direct touch or keyboard input in the same order as trackpad input.
    ///
    /// Text typed while an earlier text message still waits for the writer joins that message, so a slow
    /// channel receives fewer and longer messages instead of a growing queue. Keys use the queue only up to
    /// `maximumPendingInputs - pointerInputReserve` and are refused with `keyboardBusy` beyond that,
    /// without closing the sender.
    public func enqueueExtended(_ message: PointerControlMessage) throws {
        guard message.requiresExtendedFormat, format.permits(message) else { throw Failure.unsupportedMessage }
        try enqueueMessage(message)
    }

    private func enqueueMessage(_ message: PointerControlMessage) throws {
        switch state {
        case .waitingForPresentation, .acknowledging: throw Failure.firstPresentationRequired
        case .closed: throw Failure.closed
        case .ready: break
        }

        let packet = try PointerControlPacket.encode(message, format: format)
        let input = Input(message: message, packet: packet)
        if case .directTouch(.moved, _) = message,
           case .directTouch(.moved, _)? = pending.last?.message {
            pending[pending.count - 1] = input
            return
        }
        if case .input(.move(let dx, let dy)) = message,
           case .input(.move(let priorX, let priorY))? = pending.last?.message,
           abs(dx + priorX) <= PointerControlPacket.maximumPublishedDelta,
           abs(dy + priorY) <= PointerControlPacket.maximumPublishedDelta {
            let combined = PointerControlMessage.input(.move(dx: dx + priorX, dy: dy + priorY))
            pending[pending.count - 1] = Input(
                message: combined, packet: try PointerControlPacket.encode(combined, format: format)
            )
            return
        }
        if case .keyboard(.text(let text)) = message,
           case .keyboard(.text(let prior))? = pending.last?.message,
           RemoteKeyboardEvent.acceptsText(prior + text) {
            let combined = PointerControlMessage.keyboard(.text(prior + text))
            pending[pending.count - 1] = Input(
                message: combined, packet: try PointerControlPacket.encode(combined, format: format)
            )
            return
        }
        let inputCount = pending.count + (writingInput ? 1 : 0)
        if case .keyboard = message, inputCount >= Self.maximumPendingInputs - Self.pointerInputReserve {
            throw Failure.keyboardBusy
        }
        guard inputCount < Self.maximumPendingInputs else {
            switch message {
            case .input(.move), .directTouch(.moved, _): return
            default: break
            }
            fail(Failure.queueFull)
            throw Failure.queueFull
        }
        pending.append(input)
        guard sendTask == nil else { return }

        sendTask = Task { [weak self, write] in
            while !Task.isCancelled, let packet = self?.beginNextWrite() {
                do {
                    try await write(packet)
                } catch {
                    self?.sendTask = nil
                    self?.fail(error)
                    return
                }

                self?.writingInput = false
            }
            self?.sendTask = nil
        }
    }

    private func beginNextWrite() -> Data? {
        guard !pending.isEmpty else { return nil }
        writingInput = true
        return pending.removeFirst().packet
    }

    /// Drops input that has not started writing. The current write can finish without closing the channel.
    public func discardQueuedInputs(preservingTouchCancellation: Bool = false) {
        let cancellation = preservingTouchCancellation ? pending.last(where: { input in
            if case .directTouch(.cancelled, _) = input.message { return true }
            return false
        }) : nil
        pending.removeAll()
        if let cancellation { pending.append(cancellation) }
    }

    /// Invalidates the sender, discards queued packets and cancels any write in progress.
    public func close() {
        let previousState = state
        state = .closed
        discardQueuedInputs()
        writingInput = false
        if case .acknowledging(let task) = previousState { task.cancel() }
        sendTask?.cancel()
        sendTask = nil
    }

    private func fail(_ error: any Error) {
        if case .closed = state { return }
        close()
        onFailure(error)
    }
}
