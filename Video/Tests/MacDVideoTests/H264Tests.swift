#if os(macOS)
import CoreFoundation
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import Synchronization
import Testing
import VideoToolbox
@testable import MacDVideo

@Suite(.serialized)
struct H264Tests {
    private let duration = CMTime(value: 1, timescale: 30)

    @Test(arguments: [true, false])
    func roundTripIncludesParameterSetsAndDecodesAFrame(prefersLowLatency: Bool) throws {
        let encoder = try H264Encoder(
            width: 128, height: 96, framesPerSecond: 30, bitRate: 3_000_000, prefersLowLatency: prefersLowLatency
        )
        #expect(!encoder.usesLowLatencyRateControl || prefersLowLatency)
        let frame = try syntheticFrame(width: 128, height: 96, gray: 24)
        let accessUnit = try #require(try encoder.encode(
            frame,
            presentationTimeStamp: .zero,
            duration: duration,
            forceKeyFrame: true
        ))
        let sets = try #require(accessUnit.parameterSets)
        #expect(accessUnit.isKeyFrame)
        #expect(accessUnit.presentationTimeStamp == .zero)
        #expect(!accessUnit.data.isEmpty)
        #expect(!sets.sps.isEmpty)
        #expect(!sets.pps.isEmpty)

        let decoder = H264Decoder()
        let image = try #require(try decoder.decode(accessUnit))
        #expect(CVPixelBufferGetWidth(image) == 128)
        #expect(CVPixelBufferGetHeight(image) == 96)

        let brightFrame = try syntheticFrame(width: 128, height: 96, gray: 220)
        let next = try #require(try encoder.encode(
            brightFrame,
            presentationTimeStamp: duration,
            duration: duration
        ))
        #expect(next.presentationTimeStamp == duration)
        let brightImage = try #require(try decoder.decode(next))
        let darkLuma = try centerLuma(of: image)
        let brightLuma = try centerLuma(of: brightImage)
        #expect(brightLuma >= darkLuma + 100)
    }

    @Test func lowLatencyRateControlIsUsedWhereTheMachineOffersIt() throws {
        // A bare session with the same specification says what this machine can do. The encoder must
        // not fall back silently when it can: that would undo the smaller keyframes and faster encodes.
        let specification = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl as String: true] as CFDictionary
        var probe: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: 1_920, height: 1_080, codecType: kCMVideoCodecType_H264,
            encoderSpecification: specification, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &probe
        )
        if let probe { VTCompressionSessionInvalidate(probe) }

        let encoder = try H264Encoder(width: 1_920, height: 1_080)
        #expect(encoder.usesLowLatencyRateControl == (status == noErr))
        let fallback = try H264Encoder(
            width: 1_920, height: 1_080, framesPerSecond: 30, bitRate: 3_000_000, prefersLowLatency: false
        )
        #expect(!fallback.usesLowLatencyRateControl)
    }

    @Test(arguments: [true, false])
    func encoderNeverStartsKeyFramesOnItsOwn(prefersLowLatency: Bool) throws {
        let encoder = try H264Encoder(
            width: 128, height: 96, framesPerSecond: 30, bitRate: 3_000_000, prefersLowLatency: prefersLowLatency
        )
        let dark = try syntheticFrame(width: 128, height: 96, gray: 24)
        let bright = try syntheticFrame(width: 128, height: 96, gray: 220)
        var keyFrames = 0
        // Longer than the 120 frames after which the generic hardware encoder starts a GOP unless told not to.
        for index in 0..<300 {
            let unit = try encoder.encode(
                index.isMultiple(of: 2) ? dark : bright,
                presentationTimeStamp: CMTime(value: Int64(index), timescale: 30),
                duration: duration,
                forceKeyFrame: index == 0
            )
            if unit?.isKeyFrame == true { keyFrames += 1 }
        }
        #expect(keyFrames == 1)
    }

    @Test func decoderWaitsForSyncAndAcceptsDifferentDimensions() throws {
        let first = try keyFrame(width: 128, height: 96)
        let decoder = H264Decoder()
        let beforeSync = H264AccessUnit(
            data: first.data,
            presentationTimeStamp: first.presentationTimeStamp,
            duration: first.duration,
            isKeyFrame: false
        )
        #expect(try decoder.decode(beforeSync) == nil)

        let inconsistentMetadata = H264AccessUnit(
            data: first.data,
            presentationTimeStamp: first.presentationTimeStamp,
            duration: first.duration,
            isKeyFrame: false,
            parameterSets: first.parameterSets
        )
        #expect(throws: H264Decoder.Failure.keyFrameMetadataMismatch) {
            _ = try decoder.decode(inconsistentMetadata)
        }

        let original = try #require(try decoder.decode(first))
        #expect(CVPixelBufferGetWidth(original) == 128)

        let larger = try keyFrame(width: 160, height: 120, timestamp: duration)
        let resized = try #require(try decoder.decode(larger))
        #expect(CVPixelBufferGetWidth(resized) == 160)
        #expect(CVPixelBufferGetHeight(resized) == 120)

        decoder.reset()
        #expect(try decoder.decode(beforeSync) == nil)
        #expect(try decoder.decode(larger) != nil)
    }

    @Test func malformedFrameFailsWithoutProducingAnImage() throws {
        let clean = try keyFrame(width: 128, height: 96)
        let malformed = H264AccessUnit(
            data: Data([0xff, 0xff, 0xff, 0xff, 0x65]),
            presentationTimeStamp: .zero,
            duration: duration,
            isKeyFrame: true,
            parameterSets: clean.parameterSets
        )
        let decoder = H264Decoder()
        #expect(throws: H264Decoder.Failure.malformedAccessUnit) {
            _ = try decoder.decode(malformed)
        }
        #expect(try decoder.decode(clean) != nil)
    }

    @Test func captureBridgeKeepsTimingAndSkipsStaleFrames() throws {
        let bridge = try ScreenFrameEncoder(framesPerSecond: 30)
        let frame = try syntheticFrame(width: 128, height: 96, gray: 24)
        let first = try screenSample(image: frame, timestamp: duration, frameDuration: .invalid)
        let start = try #require(try bridge.encode(first))
        #expect(start.isKeyFrame)
        #expect(start.parameterSets != nil)
        #expect(start.presentationTimeStamp == duration)
        #expect(start.duration == duration)

        #expect(try bridge.encode(first) == nil)
        let stale = try screenSample(image: frame, timestamp: .zero, frameDuration: duration)
        #expect(try bridge.encode(stale) == nil)

        let bright = try syntheticFrame(width: 128, height: 96, gray: 220)
        let nextTime = CMTime(value: 2, timescale: 30)
        let suppliedDuration = CMTime(value: 1, timescale: 24)
        let next = try screenSample(image: bright, timestamp: nextTime, frameDuration: suppliedDuration)
        let update = try #require(try bridge.encode(next))
        #expect(update.presentationTimeStamp == nextTime)
        #expect(update.duration == suppliedDuration)

        let decoder = H264Decoder()
        let initialImage = try #require(try decoder.decode(start))
        let updatedImage = try #require(try decoder.decode(update))
        #expect(try centerLuma(of: updatedImage) >= centerLuma(of: initialImage) + 100)
    }

    @Test func captureBridgeStartsNewDimensionsWithAKeyframe() throws {
        let bridge = try ScreenFrameEncoder(framesPerSecond: 30)
        let firstBuffer = try syntheticFrame(width: 128, height: 96)
        let first = try screenSample(image: firstBuffer, timestamp: .zero, frameDuration: duration)
        let initial = try #require(try bridge.encode(first))

        let replacement = try syntheticFrame(width: 160, height: 120)
        let resized = try screenSample(image: replacement, timestamp: duration, frameDuration: duration)
        let renewed = try #require(try bridge.encode(resized))
        #expect(renewed.isKeyFrame)
        #expect(renewed.parameterSets != nil)

        let decoder = H264Decoder()
        let before = try #require(try decoder.decode(initial))
        let after = try #require(try decoder.decode(renewed))
        #expect(CVPixelBufferGetWidth(before) == 128)
        #expect(CVPixelBufferGetWidth(after) == 160)
        #expect(CVPixelBufferGetHeight(after) == 120)
    }

    @Test func firstDesktopChangeAfterAnIdleIntervalResynchronizesDecoder() throws {
        let bridge = try ScreenFrameEncoder(framesPerSecond: 30)
        let first = try syntheticFrame(width: 128, height: 96, gray: 24)
        let next = try syntheticFrame(width: 128, height: 96, gray: 208)
        _ = try #require(try bridge.encode(screenSample(image: first, timestamp: .zero, frameDuration: duration)))
        let changed = try screenSample(
            image: next, timestamp: ScreenFrameEncoder.keyFrameInterval, frameDuration: duration
        )
        let refresh = try #require(try bridge.encode(changed))
        #expect(refresh.isKeyFrame)
        let image = try #require(try H264Decoder().decode(refresh))
        #expect(try centerLuma(of: image) > 140)
    }

    @Test func keyFramesRepeatOnlyOncePerInterval() throws {
        let bridge = try ScreenFrameEncoder(framesPerSecond: 30)
        let dark = try syntheticFrame(width: 128, height: 96, gray: 24)
        let bright = try syntheticFrame(width: 128, height: 96, gray: 220)
        let decoder = H264Decoder()
        var keyFrameSeconds: [Double] = []
        // Eleven seconds of a changing desktop. The old two-second schedule would give six keyframes.
        for index in 0...330 {
            let sample = try screenSample(
                image: index.isMultiple(of: 2) ? dark : bright,
                timestamp: CMTime(value: Int64(index), timescale: 30),
                frameDuration: duration
            )
            guard let unit = try bridge.encode(sample) else { continue }
            if unit.isKeyFrame { keyFrameSeconds.append(unit.presentationTimeStamp.seconds) }
            // The long GOP must stay decodable from its keyframe to the end.
            #expect(try decoder.decode(unit) != nil)
        }
        #expect(keyFrameSeconds == [0, ScreenFrameEncoder.keyFrameInterval.seconds])
    }

    @Test func earlyCaptureFrameIsDeliveredFirstAfterActivation() throws {
        let received = Mutex<[H264AccessUnit]>([])
        let output = try CaptureOutput(
            framesPerSecond: 30,
            destination: .callback { unit in received.withLock { $0.append(unit) } },
            onFailure: { error in Issue.record("Capture failed: \(error)") },
            onTerminalFailure: {}
        )
        let image = try syntheticFrame(width: 128, height: 96)
        let started = try screenSample(image: image, timestamp: .zero, frameDuration: duration, status: .started)
        let first = try screenSample(image: image, timestamp: duration, frameDuration: duration, status: .complete)
        let startupTime = CMTime(value: 2, timescale: 30)
        let duringStartup = try screenSample(
            image: image, timestamp: startupTime, frameDuration: duration, status: .complete
        )
        let idle = try screenSample(image: image, timestamp: startupTime, frameDuration: duration, status: .idle)
        let liveTime = CMTime(value: 3, timescale: 30)
        let live = try screenSample(image: image, timestamp: liveTime, frameDuration: duration, status: .complete)

        output.queue.sync {
            output.receiveScreenSample(started)
            output.receiveScreenSample(first)
            output.receiveScreenSample(duringStartup)
        }
        #expect(received.withLock { $0.isEmpty })

        try output.activate()
        output.queue.sync {
            output.receiveScreenSample(idle)
            output.receiveScreenSample(live)
        }
        let frames = received.withLock { $0 }
        #expect(frames.map(\.presentationTimeStamp) == [duration, liveTime])
        #expect(frames.first?.isKeyFrame == true)

        output.deactivate()
        let late = try screenSample(
            image: image, timestamp: CMTime(value: 4, timescale: 30), frameDuration: duration, status: .complete
        )
        output.queue.sync { output.receiveScreenSample(late) }
        #expect(received.withLock { $0.count } == 2)
    }

    @Test func unavailableFrameBeforeActivationFailsStartup() async throws {
        let output = try CaptureOutput(
            framesPerSecond: 30,
            destination: .callback { _ in Issue.record("Unavailable capture produced a frame") },
            onFailure: { _ in Issue.record("Startup failure was delivered as an active capture failure") },
            onTerminalFailure: { Issue.record("Startup failure scheduled active capture teardown") }
        )
        defer { output.deactivate() }

        let image = try capturePixelBuffer(gray: 30)
        let first = try screenSample(image: image, timestamp: .zero, frameDuration: duration, status: .complete)
        let blank = try screenSample(image: image, timestamp: duration, frameDuration: duration, status: .blank)
        output.queue.sync {
            output.receiveScreenSample(first)
            output.receiveScreenSample(blank)
        }

        #expect(throws: PrimaryDisplayCapture.CaptureError.primaryDisplayUnavailable) { try output.activate() }
        output.queue.sync { output.receiveScreenSample(first) }
        await output.drain()
    }

    @Test(.timeLimit(.minutes(1)), arguments: [SCFrameStatus.blank, .suspended, .stopped])
    func unavailableFrameCancelsWriteAndStopsDelivery(status: SCFrameStatus) async throws {
        let writer = SuspendedWriter()
        let failures = Mutex<[PrimaryDisplayCapture.CaptureError]>([])
        let terminalCount = Mutex(0)
        let output = try CaptureOutput(
            framesPerSecond: 30,
            destination: .writer(writer.write),
            onFailure: { error in
                guard let captureError = error as? PrimaryDisplayCapture.CaptureError else {
                    Issue.record("Unexpected capture error: \(error)")
                    return
                }
                failures.withLock { $0.append(captureError) }
            },
            onTerminalFailure: { terminalCount.withLock { $0 += 1 } }
        )
        defer { output.deactivate() }

        let image = try capturePixelBuffer(gray: 30)
        let first = try screenSample(image: image, timestamp: .zero, frameDuration: duration, status: .complete)
        let pending = try screenSample(image: image, timestamp: duration, frameDuration: duration, status: .complete)
        let unavailableTime = CMTime(value: 2, timescale: 30)
        let unavailable = try screenSample(
            image: image, timestamp: unavailableTime, frameDuration: duration, status: status
        )
        let later = try screenSample(
            image: image, timestamp: CMTime(value: 3, timescale: 30), frameDuration: duration, status: .complete
        )
        try output.activate()
        #expect(output.isDeliveringFrames)
        output.queue.sync { output.receiveScreenSample(first) }
        var packets = writer.packets.makeAsyncIterator()
        _ = try #require(await packets.next())

        output.queue.sync {
            output.receiveScreenSample(pending)
            output.receiveScreenSample(unavailable)
            #expect(!output.isDeliveringFrames)
            output.receiveScreenSample(later)
            output.receiveScreenSample(unavailable)
        }
        output.queue.sync {}
        writer.end()
        await output.drain()
        #expect(writer.wasCancelled)
        #expect(writer.attemptCount == 1)
        #expect(terminalCount.withLock { $0 } == 1)
        #expect(failures.withLock { $0 } == [.primaryDisplayUnavailable])
    }

    @Test(.timeLimit(.minutes(1)))
    func slowWriterSendsFirstKeyFrameThenLatestCopiedSample() async throws {
        let writer = SuspendedWriter()
        let output = try CaptureOutput(
            framesPerSecond: 30,
            destination: .writer(writer.write),
            onFailure: {
                Issue.record("Capture failed: \($0)")
                writer.end()
            },
            onTerminalFailure: {}
        )
        defer { output.deactivate() }

        let dark = try capturePixelBuffer(gray: 30)
        let bright = try capturePixelBuffer(gray: 220)
        let initial = try screenSample(image: dark, timestamp: .zero, frameDuration: duration)
        let duringStartup = try screenSample(image: dark, timestamp: duration, frameDuration: duration)
        let middleTime = CMTime(value: 2, timescale: 30)
        let skipped = try screenSample(image: dark, timestamp: middleTime, frameDuration: duration)
        let latestTime = CMTime(value: 3, timescale: 30)
        let latest = try screenSample(image: bright, timestamp: latestTime, frameDuration: duration)

        output.queue.sync {
            output.receiveCompleteSample(initial)
            output.receiveCompleteSample(duringStartup)
        }
        #expect(writer.attemptCount == 0)
        try output.activate()

        var packets = writer.packets.makeAsyncIterator()
        let firstPacket = try #require(await packets.next())
        output.queue.sync {
            output.receiveCompleteSample(skipped)
            output.receiveCompleteSample(latest)
        }
        #expect(writer.attemptCount == 1)
        try fillCapturePixelBuffer(bright, gray: 30)
        writer.completeWrite()
        let latestPacket = try #require(await packets.next())

        let decoder = H264Decoder()
        var reader = H264FrameStream.Reader()
        var frames: [H264AccessUnit] = []
        try reader.append(firstPacket + latestPacket) { frames.append($0) }
        try reader.finish()
        #expect(frames.map(\.presentationTimeStamp) == [.zero, latestTime])
        let first = try #require(frames.first)
        let last = try #require(frames.last)
        #expect(first.isKeyFrame)
        #expect(first.parameterSets != nil)
        let firstImage = try #require(try decoder.decode(first))
        let lastImage = try #require(try decoder.decode(last))
        #expect(try centerLuma(of: lastImage) > centerLuma(of: firstImage) + 100)

        writer.completeWrite()
        output.deactivate()
        await output.drain()
        #expect(writer.attemptCount == 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func writerFailureStopsDeliveryAndReportsOnce() async throws {
        let writer = SuspendedWriter()
        let failures = AsyncStream<any Error>.makeStream()
        let terminalCount = Mutex(0)
        let output = try CaptureOutput(
            framesPerSecond: 30,
            destination: .writer(writer.write),
            onFailure: {
                failures.continuation.yield($0)
                writer.end()
            },
            onTerminalFailure: { terminalCount.withLock { $0 += 1 } }
        )
        defer { output.deactivate() }

        let image = try capturePixelBuffer(gray: 30)
        let first = try screenSample(image: image, timestamp: .zero, frameDuration: duration)
        let pending = try screenSample(image: image, timestamp: duration, frameDuration: duration)
        try output.activate()
        output.queue.sync { output.receiveCompleteSample(first) }
        var packets = writer.packets.makeAsyncIterator()
        _ = try #require(await packets.next())
        output.queue.sync { output.receiveCompleteSample(pending) }

        writer.completeWrite(.failure(.disconnected))
        var errors = failures.stream.makeAsyncIterator()
        let failure = try #require(await errors.next())
        #expect(failure as? SuspendedWriter.Failure == .disconnected)
        output.queue.sync { output.receiveCompleteSample(pending) }
        output.deactivate()
        await output.drain()
        #expect(terminalCount.withLock { $0 } == 1)
        #expect(writer.attemptCount == 1)
        failures.continuation.finish()
        #expect(await errors.next() == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func deactivationCancelsOutstandingWriteAndDropsPendingSample() async throws {
        let writer = SuspendedWriter()
        let output = try CaptureOutput(
            framesPerSecond: 30,
            destination: .writer(writer.write),
            onFailure: {
                Issue.record("Stopping reported a failure: \($0)")
                writer.end()
            },
            onTerminalFailure: { Issue.record("Stopping reported terminal failure") }
        )
        defer { output.deactivate() }

        let image = try capturePixelBuffer(gray: 30)
        let first = try screenSample(image: image, timestamp: .zero, frameDuration: duration)
        let pending = try screenSample(image: image, timestamp: duration, frameDuration: duration)
        try output.activate()
        output.queue.sync { output.receiveCompleteSample(first) }
        var packets = writer.packets.makeAsyncIterator()
        _ = try #require(await packets.next())
        output.queue.sync { output.receiveCompleteSample(pending) }

        output.deactivate()
        await output.drain()
        output.queue.sync { output.receiveCompleteSample(pending) }
        #expect(writer.wasCancelled)
        #expect(writer.attemptCount == 1)
    }

    @Test func capturedSamplesSurviveFramingAndDecodeInOrder() throws {
        let encoder = try ScreenFrameEncoder(framesPerSecond: 30)
        let darkImage = try syntheticFrame(width: 128, height: 96, gray: 24)
        let brightImage = try syntheticFrame(width: 128, height: 96, gray: 220)
        let start = try screenSample(image: darkImage, timestamp: .zero, frameDuration: duration)
        let update = try screenSample(image: brightImage, timestamp: duration, frameDuration: duration)
        let firstUnit = try #require(try encoder.encode(start))
        let secondUnit = try #require(try encoder.encode(update))
        let bytes = try H264FrameStream.encode(firstUnit) + H264FrameStream.encode(secondUnit)

        let decoder = H264Decoder()
        var reader = H264FrameStream.Reader()
        var output: [(time: CMTime, luma: Int)] = []
        let collect = { (unit: H264AccessUnit) throws in
            let image = try #require(try decoder.decode(unit))
            output.append((unit.presentationTimeStamp, try centerLuma(of: image)))
        }
        let split = bytes.count / 2
        try reader.append(bytes.prefix(split), onFrame: collect)
        try reader.append(bytes.dropFirst(split), onFrame: collect)
        try reader.finish()

        #expect(output.map(\.time) == [.zero, duration])
        let first = try #require(output.first)
        let last = try #require(output.last)
        #expect(last.luma >= first.luma + 100)
    }

    @Test func receiverDecodesCoalescedPacketsAndReturnsNewestImage() throws {
        let encoder = try H264Encoder(width: 128, height: 96)
        let darkImage = try syntheticFrame(width: 128, height: 96, gray: 24)
        let brightImage = try syntheticFrame(width: 128, height: 96, gray: 220)
        let first = try #require(try encoder.encode(
            darkImage, presentationTimeStamp: .zero, duration: duration, forceKeyFrame: true
        ))
        let second = try #require(try encoder.encode(
            brightImage, presentationTimeStamp: duration, duration: duration
        ))
        let framed = try H264FrameStream.encode(first) + H264FrameStream.encode(second)

        let receiver = VideoReceivePipeline()
        let sessionID = UUID()
        var state = VideoSessionState()
        let started = state.begin(sessionID)
        #expect(started)
        #expect(try receiver.receive(framed.prefix(3)) == nil)
        let latest = try #require(try receiver.receive(framed.dropFirst(3)))
        #expect(try centerLuma(of: latest.pixelBuffer) > 150)
        #expect(state.phase == .waitingForFirstFrame)

        let confirmed = state.confirmFirstPresentation(sessionID)
        #expect(confirmed)
        #expect(state.phase == .live)

        try receiver.finish()
        let ended = state.end(sessionID, interrupted: false)
        #expect(ended)
        #expect(state.phase == .idle)
        #expect(throws: VideoReceivePipeline.Failure.closed) {
            _ = try receiver.receive(framed)
        }
    }

    @Test func malformedOrTruncatedStreamClosesReceiver() throws {
        let malformed = VideoReceivePipeline()
        #expect(throws: H264FrameStream.Failure.invalidLength) {
            _ = try malformed.receive(Data(repeating: 0, count: 4))
        }
        #expect(throws: VideoReceivePipeline.Failure.closed) {
            _ = try malformed.receive(Data())
        }

        let truncated = VideoReceivePipeline()
        #expect(try truncated.receive(Data([0, 0])) == nil)
        #expect(throws: H264FrameStream.Failure.incompleteFrame) {
            try truncated.finish()
        }
        #expect(throws: VideoReceivePipeline.Failure.closed) {
            _ = try truncated.receive(Data())
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func receiveLoopWaitsForDelivery(cancelDuringDelivery: Bool) async throws {
        let packet = try H264FrameStream.encode(keyFrame(width: 128, height: 96))
        let firstChunk = packet.prefix(3)
        let remainingBytes = packet.dropFirst(3)
        let readCount = Mutex(0)
        let delivery = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        let task = Task {
            defer { delivery.continuation.finish() }
            try await VideoReceivePipeline.run(read: {
                readCount.withLock { count -> Data? in
                    count += 1
                    switch count {
                    case 1: return firstChunk
                    case 2: return remainingBytes
                    default: return nil
                    }
                }
            }, onFrame: { frame in
                #expect(CVPixelBufferGetWidth(frame.pixelBuffer) == 128)
                await withCheckedContinuation { continuation in
                    delivery.continuation.yield(continuation)
                }
            })
        }
        var deliveries = delivery.stream.makeAsyncIterator()
        let pending = try #require(await deliveries.next())
        #expect(readCount.withLock { $0 } == 2)
        if cancelDuringDelivery { task.cancel() }
        pending.resume()

        if cancelDuringDelivery {
            await #expect(throws: CancellationError.self) { try await task.value }
            #expect(readCount.withLock { $0 } == 2)
        } else {
            try await task.value
            #expect(readCount.withLock { $0 } == 3)
        }
    }

    @Test func receiveLoopRejectsTruncatedEOF() async {
        let chunks = Mutex([Data([0, 0])])
        await #expect(throws: H264FrameStream.Failure.incompleteFrame) {
            try await VideoReceivePipeline.run(read: {
                chunks.withLock { $0.isEmpty ? nil : $0.removeFirst() }
            }, onFrame: { _ in Issue.record("A partial prefix produced a frame") })
        }
    }

    @Test func receiveDiagnosticsCorrelateFragmentedFramesAndCleanEOF() async throws {
        let timestamp = CMTime(value: 79, timescale: 30)
        let unit = try keyFrame(width: 128, height: 96, timestamp: timestamp)
        let packet = try H264FrameStream.encode(unit)
        let chunks = Mutex([packet.prefix(3), packet.dropFirst(3)])
        let diagnostics = try #require(VideoSessionDiagnostics(sessionID: "0123456789abcdef", side: .client))

        try await VideoReceivePipeline.run(diagnostics: diagnostics, read: {
            chunks.withLock { $0.isEmpty ? nil : $0.removeFirst() }
        }, onFrame: { frame in
            #expect(frame.presentationTimeStamp == timestamp)
        })

        let records = diagnostics.snapshot()
        #expect(records.compactMap(\.stage) == [.read, .read, .received, .decoded])
        #expect(records.compactMap(\.timestamp) == [timestamp, timestamp])
        #expect(records.last?.endReason == .videoEOF)
    }

    @Test(.timeLimit(.minutes(1)))
    func receiveLoopIgnoresLateBytesAfterCancellation() async throws {
        let packet = try H264FrameStream.encode(keyFrame(width: 128, height: 96))
        let readCount = Mutex(0)
        let reads = AsyncStream<CheckedContinuation<Data?, Never>>.makeStream()
        let task = Task {
            defer { reads.continuation.finish() }
            try await VideoReceivePipeline.run(read: {
                let count = readCount.withLock { count in
                    count += 1
                    return count
                }
                guard count == 1 else { return nil }
                return await withCheckedContinuation { continuation in
                    reads.continuation.yield(continuation)
                }
            }, onFrame: { _ in Issue.record("A cancelled read produced a frame") })
        }
        var pendingReads = reads.stream.makeAsyncIterator()
        let pending = try #require(await pendingReads.next())
        task.cancel()
        pending.resume(returning: packet)

        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(readCount.withLock { $0 } == 1)
    }

    private func screenSample(
        image: CVPixelBuffer,
        timestamp: CMTime,
        frameDuration: CMTime,
        status: SCFrameStatus? = nil
    ) throws -> CMSampleBuffer {
        var description: CMVideoFormatDescription?
        let formatStatus = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: nil, imageBuffer: image, formatDescriptionOut: &description
        )
        try #require(formatStatus == 0)
        let format = try #require(description)
        var timing = CMSampleTimingInfo(
            duration: frameDuration,
            presentationTimeStamp: timestamp,
            decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil,
            imageBuffer: image,
            formatDescription: format,
            sampleTiming: &timing,
            sampleBufferOut: &sample
        )
        try #require(sampleStatus == 0)
        let buffer = try #require(sample)
        if let status {
            let attachments = try #require(
                CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: true) as? [NSMutableDictionary]
            )
            let frame = try #require(attachments.first)
            frame[SCStreamFrameInfo.status.rawValue] = status.rawValue
        }
        return buffer
    }

    private func keyFrame(width: Int, height: Int, timestamp: CMTime = .zero) throws -> H264AccessUnit {
        let encoder = try H264Encoder(width: Int32(width), height: Int32(height))
        let frame = try syntheticFrame(width: width, height: height)
        return try #require(try encoder.encode(
            frame,
            presentationTimeStamp: timestamp,
            duration: duration,
            forceKeyFrame: true
        ))
    }

    private func syntheticFrame(width: Int, height: Int, gray: UInt8 = 128) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]] as CFDictionary
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attributes, &buffer
        )
        try #require(status == kCVReturnSuccess)
        let pixelBuffer = try #require(buffer)
        try #require(CVPixelBufferLockBaseAddress(pixelBuffer, []) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        let base = try #require(CVPixelBufferGetBaseAddress(pixelBuffer)).assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(pixelBuffer)
        for y in 0..<height {
            let row = base.advanced(by: y * stride)
            for x in 0..<width {
                let pixel = row.advanced(by: x * 4)
                pixel[0] = gray
                pixel[1] = gray
                pixel[2] = gray
                pixel[3] = 255
            }
        }
        return pixelBuffer
    }

    private func capturePixelBuffer(gray: UInt8) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]] as CFDictionary
        let status = CVPixelBufferCreate(
            nil, 128, 96, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attributes, &buffer
        )
        try #require(status == kCVReturnSuccess)
        let pixelBuffer = try #require(buffer)
        try fillCapturePixelBuffer(pixelBuffer, gray: gray)
        return pixelBuffer
    }

    private func fillCapturePixelBuffer(_ pixelBuffer: CVPixelBuffer, gray: UInt8) throws {
        try #require(CVPixelBufferLockBaseAddress(pixelBuffer, []) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        for (plane, value) in [gray, 128].enumerated() {
            let base = try #require(CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, plane))
            let size = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, plane)
                * CVPixelBufferGetHeightOfPlane(pixelBuffer, plane)
            base.initializeMemory(as: UInt8.self, repeating: value, count: size)
        }
    }

    private func centerLuma(of pixelBuffer: CVPixelBuffer) throws -> Int {
        try #require(CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        try #require(CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let base = try #require(CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0))
        let x = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0) / 2
        let y = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0) / 2
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        return Int(base.load(fromByteOffset: y * stride + x, as: UInt8.self))
    }
}

private final class SuspendedWriter: Sendable {
    enum Failure: Error { case disconnected }

    private struct State {
        var attemptCount = 0
        var wasCancelled = false
    }

    private let state = Mutex(State())
    private let attempts = AsyncStream<Data>.makeStream()
    private let completions = AsyncStream<Result<Void, Failure>>.makeStream()

    var packets: AsyncStream<Data> { attempts.stream }
    var attemptCount: Int { state.withLock { $0.attemptCount } }
    var wasCancelled: Bool { state.withLock { $0.wasCancelled } }

    func write(_ bytes: Data) async throws {
        state.withLock { $0.attemptCount += 1 }
        attempts.continuation.yield(bytes)
        var results = completions.stream.makeAsyncIterator()
        guard let result = await results.next() else {
            state.withLock { $0.wasCancelled = Task.isCancelled }
            throw CancellationError()
        }
        try result.get()
    }

    func completeWrite(_ result: Result<Void, Failure> = .success(())) {
        completions.continuation.yield(result)
    }

    func end() {
        attempts.continuation.finish()
        completions.continuation.finish()
    }
}
#endif
