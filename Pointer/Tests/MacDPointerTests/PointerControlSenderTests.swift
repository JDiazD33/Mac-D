import Foundation
import MacDPointer
import Testing

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct PointerControlSenderTests {
    @Test func completesAcknowledgementBeforeSendingInputInCallbackOrder() async throws {
        let writer = SimulatedWriter()
        let sender = PointerControlSender(write: writer.write) { error in
            Issue.record("Unexpected sender failure: \(error)")
        }
        var writes = writer.writes.makeAsyncIterator()

        #expect(throws: PointerControlSender.Failure.firstPresentationRequired) {
            try sender.enqueue(.click)
        }
        let acknowledgement = Task { try await sender.acknowledgeFirstPresentation() }
        let first = try #require(await writes.next(isolation: #isolation))
        #expect(first.message == .firstPresentation)
        #expect(throws: PointerControlSender.Failure.firstPresentationRequired) {
            try sender.enqueue(.doubleClick)
        }
        await #expect(throws: PointerControlSender.Failure.acknowledgementInProgress) {
            try await sender.acknowledgeFirstPresentation()
        }
        first.complete()
        try await acknowledgement.value
        try await sender.acknowledgeFirstPresentation()

        let events: [TrackpadEvent] = [.move(dx: 1.5, dy: -2.25), .click, .move(dx: 4, dy: 3), .doubleClick]
        for event in events { try sender.enqueue(event) }

        for event in events {
            let write = try #require(await writes.next(isolation: #isolation))
            #expect(write.message == .input(event))
            write.complete()
        }
        #expect(writer.maximumConcurrentWrites == 1)
    }

    @Test func extendedSenderOrdersKeyboardAndDirectClicksWithTrackpadInput() async throws {
        let writer = SimulatedWriter(format: .extended)
        let sender = PointerControlSender(format: .extended, write: writer.write) { error in
            Issue.record("Unexpected sender failure: \(error)")
        }
        var writes = writer.writes.makeAsyncIterator()
        let position = try #require(PointerPosition(x: 0.25, y: 0.5))
        let click = PointerControlMessage.directClick(position)
        let text = PointerControlMessage.keyboard(.text("Mañana ☕"))

        #expect(throws: PointerControlSender.Failure.firstPresentationRequired) {
            try sender.enqueueExtended(click)
        }
        #expect(throws: PointerControlSender.Failure.unsupportedMessage) {
            try sender.enqueueExtended(.firstPresentation)
        }
        try await acknowledge(sender, writes: &writes)

        try sender.enqueueExtended(click)
        try sender.enqueue(.move(dx: 1, dy: 2))
        try sender.enqueueExtended(text)
        for expected in [click, .input(.move(dx: 1, dy: 2)), text] {
            let write = try #require(await writes.next(isolation: #isolation))
            #expect(write.message == expected)
            write.complete()
        }
        #expect(writer.maximumConcurrentWrites == 1)
    }

    @Test(arguments: [PointerControlFormat.legacy, .extended])
    func saturatedMovementKeepsTheSenderOpenAndPreservesQueuedClicks(format: PointerControlFormat) async throws {
        let writer = SimulatedWriter(format: format)
        let sender = PointerControlSender(format: format, write: writer.write) { error in
            Issue.record("Unexpected sender failure: \(error)")
        }
        var writes = writer.writes.makeAsyncIterator()
        try await acknowledge(sender, writes: &writes)

        try sender.enqueue(.move(dx: 8, dy: 0))
        let blocked = try #require(await writes.next(isolation: #isolation))
        let queuedClicks = PointerControlSender.maximumPendingInputs - 1
        for _ in 0..<queuedClicks { try sender.enqueue(.click) }
        try sender.enqueue(.move(dx: 12, dy: 4))

        blocked.complete()
        let firstClick = try #require(await writes.next(isolation: #isolation))
        #expect(firstClick.message == .input(.click))
        try sender.enqueue(.doubleClick)
        firstClick.complete()

        for _ in 1..<queuedClicks {
            let write = try #require(await writes.next(isolation: #isolation))
            #expect(write.message == .input(.click))
            write.complete()
        }
        let last = try #require(await writes.next(isolation: #isolation))
        #expect(last.message == .input(.doubleClick))
        last.complete()
        sender.close()
        #expect(writer.maximumConcurrentWrites == 1)
    }

    @Test func discardsWaitingInputsWithoutCancelingTheActiveWrite() async throws {
        let writer = SimulatedWriter(format: .extended)
        let sender = PointerControlSender(format: .extended, write: writer.write) { error in
            Issue.record("Unexpected sender failure: \(error)")
        }
        var writes = writer.writes.makeAsyncIterator()
        try await acknowledge(sender, writes: &writes)

        try sender.enqueue(.click)
        sender.discardQueuedInputs()
        try sender.enqueue(.move(dx: 8, dy: 0))
        let active = try #require(await writes.next(isolation: #isolation))
        #expect(active.message == .input(.move(dx: 8, dy: 0)))

        try sender.enqueueExtended(.keyboard(.text("Mañana")))
        try sender.enqueue(.doubleClick)
        sender.discardQueuedInputs()
        try sender.enqueue(.move(dx: 0, dy: 2))

        active.complete()
        let next = try #require(await writes.next(isolation: #isolation))
        #expect(next.message == .input(.move(dx: 0, dy: 2)))
        next.complete()
        sender.close()
        #expect(writer.maximumConcurrentWrites == 1)
        #expect(writer.messages == [.firstPresentation, .input(.move(dx: 8, dy: 0)), .input(.move(dx: 0, dy: 2))])
    }

    @Test func overflowClosesTheSenderAndCancelsTheActiveWrite() async throws {
        let writer = SimulatedWriter()
        var errors: [PointerControlSender.Failure] = []
        let sender = PointerControlSender(write: writer.write) { error in
            if let failure = error as? PointerControlSender.Failure { errors.append(failure) }
        }
        var writes = writer.writes.makeAsyncIterator()
        var cancellations = writer.cancellations.makeAsyncIterator()
        try await acknowledge(sender, writes: &writes)

        try sender.enqueue(.move(dx: 8, dy: 0))
        let blocked = try #require(await writes.next(isolation: #isolation))
        for _ in 1..<PointerControlSender.maximumPendingInputs { try sender.enqueue(.click) }

        #expect(throws: PointerControlSender.Failure.queueFull) { try sender.enqueue(.doubleClick) }
        #expect(errors == [.queueFull])
        #expect(await cancellations.next(isolation: #isolation) == .input(.move(dx: 8, dy: 0)))
        blocked.complete()

        #expect(throws: PointerControlSender.Failure.closed) { try sender.enqueue(.click) }
        await #expect(throws: PointerControlSender.Failure.closed) {
            try await sender.acknowledgeFirstPresentation()
        }
        sender.close()
        #expect(writer.messages == [.firstPresentation, .input(.move(dx: 8, dy: 0))])
        #expect(errors == [.queueFull])
    }

    @Test(arguments: [false, true])
    func closeOrTaskCancellationInvalidatesAnUnfinishedAcknowledgement(cancelTask: Bool) async throws {
        let writer = SimulatedWriter()
        let sender = PointerControlSender(write: writer.write) { error in
            Issue.record("Unexpected sender failure: \(error)")
        }
        var writes = writer.writes.makeAsyncIterator()
        var cancellations = writer.cancellations.makeAsyncIterator()

        let acknowledgement = Task { try await sender.acknowledgeFirstPresentation() }
        let blocked = try #require(await writes.next(isolation: #isolation))
        if cancelTask {
            acknowledgement.cancel()
        } else {
            sender.close()
        }
        #expect(await cancellations.next(isolation: #isolation) == .firstPresentation)
        blocked.complete()

        if cancelTask {
            await #expect(throws: CancellationError.self) { try await acknowledgement.value }
        } else {
            await #expect(throws: PointerControlSender.Failure.closed) { try await acknowledgement.value }
        }
        #expect(throws: PointerControlSender.Failure.closed) { try sender.enqueue(.click) }
        #expect(writer.messages == [.firstPresentation])
    }

    @Test func writeFailureClosesTheSenderAndDiscardsQueuedInput() async throws {
        let writer = SimulatedWriter()
        let (failures, reportFailure) = AsyncStream<any Error>.makeStream()
        let sender = PointerControlSender(write: writer.write) { error in reportFailure.yield(error) }
        var writes = writer.writes.makeAsyncIterator()
        var observedFailures = failures.makeAsyncIterator()
        try await acknowledge(sender, writes: &writes)

        try sender.enqueue(.click)
        try sender.enqueue(.doubleClick)
        let blocked = try #require(await writes.next(isolation: #isolation))
        #expect(blocked.message == .input(.click))
        blocked.complete(.failure(WriterFailure.disconnected))

        #expect(await observedFailures.next(isolation: #isolation) as? WriterFailure == .disconnected)
        #expect(throws: PointerControlSender.Failure.closed) { try sender.enqueue(.click) }
        #expect(writer.messages == [.firstPresentation, .input(.click)])
    }

    @Test func failedAcknowledgementClosesTheSender() async throws {
        let writer = SimulatedWriter()
        var errors: [WriterFailure] = []
        let sender = PointerControlSender(write: writer.write) { error in
            if let failure = error as? WriterFailure { errors.append(failure) }
        }
        var writes = writer.writes.makeAsyncIterator()
        let acknowledgement = Task { try await sender.acknowledgeFirstPresentation() }
        let blocked = try #require(await writes.next(isolation: #isolation))
        blocked.complete(.failure(WriterFailure.disconnected))

        await #expect(throws: WriterFailure.disconnected) { try await acknowledgement.value }
        #expect(errors == [.disconnected])
        #expect(throws: PointerControlSender.Failure.closed) { try sender.enqueue(.click) }
    }

    private func acknowledge(
        _ sender: PointerControlSender,
        writes: inout AsyncStream<SimulatedWriter.Write>.Iterator
    ) async throws {
        let acknowledgement = Task { try await sender.acknowledgeFirstPresentation() }
        let first = try #require(await writes.next(isolation: #isolation))
        #expect(first.message == .firstPresentation)
        first.complete()
        try await acknowledgement.value
    }
}

private enum WriterFailure: Error {
    case disconnected
}

@MainActor
private final class SimulatedWriter {
    struct Write: Sendable {
        let message: PointerControlMessage
        let completion: CheckedContinuation<Void, any Error>

        func complete(_ result: Result<Void, any Error> = .success(())) {
            completion.resume(with: result)
        }
    }

    let writes: AsyncStream<Write>
    let cancellations: AsyncStream<PointerControlMessage>
    private let reportWrite: AsyncStream<Write>.Continuation
    private let reportCancellation: AsyncStream<PointerControlMessage>.Continuation
    private let format: PointerControlFormat
    private(set) var messages: [PointerControlMessage] = []
    private(set) var maximumConcurrentWrites = 0
    private var concurrentWrites = 0

    init(format: PointerControlFormat = .legacy) {
        self.format = format
        (writes, reportWrite) = AsyncStream.makeStream()
        (cancellations, reportCancellation) = AsyncStream.makeStream()
    }

    func write(_ packet: Data) async throws {
        let message = try PointerControlPacket.decode(packet, format: format)
        messages.append(message)
        concurrentWrites += 1
        maximumConcurrentWrites = max(maximumConcurrentWrites, concurrentWrites)
        defer { concurrentWrites -= 1 }

        // A transport callback can report success after cancellation.
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                reportWrite.yield(Write(message: message, completion: continuation))
            }
        } onCancel: { [reportCancellation] in
            reportCancellation.yield(message)
        }
    }
}
