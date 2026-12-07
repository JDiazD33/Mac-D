import CoreMedia
import Foundation
import Testing
@testable import MacDVideo

struct VideoSessionDiagnosticsTests {
    @Test func keepsRecentMetadataAndFirstEndCause() throws {
        let diagnostics = try #require(VideoSessionDiagnostics(sessionID: "0123456789abcdef", side: .host))
        let timestamp = CMTime(value: 3, timescale: 30)
        for index in 0...VideoSessionDiagnostics.capacity {
            diagnostics.record(.sent, timestamp: timestamp, bytes: index, atUptimeNanoseconds: UInt64(index))
        }
        diagnostics.end(.revoked)
        diagnostics.end(.videoWriteFailed)
        diagnostics.record(.sent)

        let records = diagnostics.snapshot()
        #expect(records.count == VideoSessionDiagnostics.capacity)
        #expect(records.first?.bytes == 2)
        #expect(records.first?.uptimeNanoseconds == 2)
        #expect(records.first?.timestamp == timestamp)
        #expect(records.last?.endReason == .revoked)
    }

    @Test func acceptsOnlyAHexCorrelationIdentifier() {
        #expect(VideoSessionDiagnostics(sessionID: "12", side: .client) == nil)
        #expect(VideoSessionDiagnostics(sessionID: String(repeating: "a", count: 65), side: .client) == nil)
        #expect(VideoSessionDiagnostics(sessionID: "invalid identifier!", side: .client) == nil)
    }

    @Test func persistsOnlyTheLatestCompletedTrace() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let trace = directory.appendingPathComponent("last-session.log")
        let first = try #require(VideoSessionDiagnostics(sessionID: "0123456789abcdef", side: .client, traceURL: trace))
        first.end(.userDisconnected)

        let latest = try #require(VideoSessionDiagnostics(sessionID: "fedcba9876543210", side: .client, traceURL: trace))
        latest.record(.received, timestamp: CMTime(value: 3, timescale: 30), bytes: 128, atUptimeNanoseconds: 42)
        latest.end(.videoReadFailed)
        latest.end(.controlEOF)
        await withCheckedContinuation { continuation in
            VideoSessionDiagnostics.traceWrites.async { continuation.resume() }
        }

        let lines = try String(contentsOf: trace, encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 2)
        #expect(lines.first == "session=fedcba9876543210 side=client stage=received uptime_ns=42 pts=3/30 epoch=0 bytes=128")
        #expect(lines.last?.hasPrefix("session=fedcba9876543210 side=client end=videoReadFailed uptime_ns=") == true)
    }

    @Test func persistsStartupMeasurementAfterItsEventsRollOut() async throws {
        let trace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: trace) }
        let diagnostics = try #require(VideoSessionDiagnostics(sessionID: "0123456789abcdef", side: .client, traceURL: trace))
        diagnostics.record(.sessionStarted, atUptimeNanoseconds: 100)
        diagnostics.record(.presented, atUptimeNanoseconds: 300)
        diagnostics.record(.presented, atUptimeNanoseconds: 250)
        for index in 0..<VideoSessionDiagnostics.capacity {
            diagnostics.record(.received, atUptimeNanoseconds: 400 + UInt64(index))
        }
        diagnostics.end(.controlEOF)
        await withCheckedContinuation { continuation in
            VideoSessionDiagnostics.traceWrites.async { continuation.resume() }
        }

        let lines = try String(contentsOf: trace, encoding: .utf8).split(separator: "\n")
        #expect(lines.count == VideoSessionDiagnostics.capacity)
        #expect(lines.last?.hasSuffix(" first_frame_ns=150") == true)
        #expect(!lines.contains { $0.contains(" stage=presented ") || $0.contains(" stage=sessionStarted ") })
    }
}
