import CoreMedia
import Dispatch
import Foundation
import Synchronization
import os

/// An opt-in, local trace of timing and transport metadata for one authenticated session.
public final class VideoSessionDiagnostics: Sendable {
    public enum Side: String, Sendable {
        case host, client
    }

    public enum Stage: String, Sendable {
        case sessionStarted, firstFrameAcknowledged
        case captureStartRequested, captureStarted, captured, encoded, sendStarted, sent
        case read, received, decoded, presented
        case audioRequested, audioBound, audioSent, audioReceived, audioRendered, audioFailed
    }

    public enum EndReason: String, Sendable {
        case userDisconnected, screenLocked, permissionLost, revoked, displayChanged, hostUnavailable
        case captureFailed, encodeFailed, videoEOF, videoReadFailed, videoWriteFailed, malformedVideo, decodeFailed
        case controlEOF, controlReadFailed, controlWriteFailed, controlQueueFull, invalidControl
        case backgrounded, cancelled, interrupted
    }

    struct Record: Equatable, Sendable {
        let stage: Stage?
        let endReason: EndReason?
        let uptimeNanoseconds: UInt64
        let timestamp: CMTime?
        let bytes: Int?
    }

    private struct State: Sendable {
        var records: [Record] = []
        var nextIndex = 0
        var ended = false
        var sessionStart: UInt64?
        var firstPresentation: UInt64?

        mutating func append(_ record: Record) {
            if record.stage == .sessionStarted, sessionStart == nil {
                sessionStart = record.uptimeNanoseconds
            }
            if record.stage == .presented {
                let uptime = record.uptimeNanoseconds
                firstPresentation = min(firstPresentation ?? uptime, uptime)
            }
            if records.count < VideoSessionDiagnostics.capacity {
                records.append(record)
            } else {
                records[nextIndex] = record
                nextIndex = (nextIndex + 1) % VideoSessionDiagnostics.capacity
            }
        }

        var orderedRecords: [Record] {
            if nextIndex == 0 { return records }
            return Array(records[nextIndex...] + records[..<nextIndex])
        }

        var firstFrameNanoseconds: UInt64? {
            guard let sessionStart, let firstPresentation, firstPresentation >= sessionStart else { return nil }
            return firstPresentation - sessionStart
        }
    }

    static let capacity = 4_096
    static let traceWrites = DispatchQueue(label: "MacDVideo.SessionTrace", qos: .utility)
    private static let logger = Logger(subsystem: "com.macd.video", category: "Session")
    private let state = Mutex(State())
    private let sessionID: String
    private let side: Side
    private let traceURL: URL?

    /// Supply the nonsecret hex correlation identifier from the authenticated session binding.
    public convenience init?(sessionID: String, side: Side) {
        self.init(sessionID: sessionID, side: side, traceURL: nil)
    }

    init?(sessionID: String, side: Side, traceURL: URL?) {
        guard (16...64).contains(sessionID.utf8.count), sessionID.utf8.allSatisfy({
            (48...57).contains($0) || (97...102).contains($0)
        }) else { return nil }
        self.sessionID = sessionID
        self.side = side
        self.traceURL = traceURL
    }

    public static func configured(sessionID: String, side: Side) -> VideoSessionDiagnostics? {
        #if DEBUG
        // One launch with the argument keeps diagnostics on, so later launches from the Home Screen
        // or the Dock, without the debugger and its overhead, also record their sessions.
        if CommandLine.arguments.contains("--session-diagnostics") {
            UserDefaults.standard.set(true, forKey: "SessionDiagnostics")
        }
        if UserDefaults.standard.bool(forKey: "SessionDiagnostics") {
            #if os(iOS)
            let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            #else
            let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            #endif
            let traceURL = directory?
                .appendingPathComponent("MacD-Diagnostics", isDirectory: true)
                .appendingPathComponent("last-session.log")
            return VideoSessionDiagnostics(sessionID: sessionID, side: side, traceURL: traceURL)
        }
        #endif
        return nil
    }

    public func record(
        _ stage: Stage,
        timestamp: CMTime? = nil,
        bytes: Int? = nil,
        atUptimeNanoseconds: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) {
        let frameTime = timestamp.flatMap { $0.isNumeric && $0.timescale > 0 ? $0 : nil }
        let record = Record(stage: stage, endReason: nil, uptimeNanoseconds: atUptimeNanoseconds,
                            timestamp: frameTime, bytes: bytes)
        let accepted = state.withLock { state in
            guard !state.ended else { return false }
            state.append(record)
            return true
        }
        guard accepted else { return }
        let timeValue = frameTime?.value ?? 0
        let timeScale = frameTime?.timescale ?? 0
        let timeEpoch = frameTime?.epoch ?? 0
        Self.logger.debug("session=\(self.sessionID, privacy: .public) side=\(self.side.rawValue, privacy: .public) stage=\(stage.rawValue, privacy: .public) uptime_ns=\(atUptimeNanoseconds, privacy: .public) pts=\(timeValue, privacy: .public)/\(timeScale, privacy: .public) epoch=\(timeEpoch, privacy: .public) bytes=\(bytes ?? -1, privacy: .public)")
    }

    /// Keeps the first shutdown cause when both stream tasks observe the closure.
    public func end(_ reason: EndReason) {
        let now = DispatchTime.now().uptimeNanoseconds
        let accepted = state.withLock { state in
            guard !state.ended else { return false }
            state.ended = true
            state.append(Record(stage: nil, endReason: reason, uptimeNanoseconds: now, timestamp: nil, bytes: nil))
            if let traceURL {
                let records = state.orderedRecords
                let firstFrame = state.firstFrameNanoseconds
                Self.traceWrites.async { [sessionID, side] in
                    Self.saveTrace(records, firstFrameNanoseconds: firstFrame, sessionID: sessionID, side: side, at: traceURL)
                }
            }
            return true
        }
        guard accepted else { return }
        Self.logger.debug("session=\(self.sessionID, privacy: .public) side=\(self.side.rawValue, privacy: .public) end=\(reason.rawValue, privacy: .public) uptime_ns=\(now, privacy: .public)")
    }

    private static func saveTrace(
        _ records: [Record], firstFrameNanoseconds: UInt64?, sessionID: String, side: Side, at url: URL
    ) {
        let prefix = "session=\(sessionID) side=\(side.rawValue)"
        let lines = records.compactMap { record -> String? in
            if let reason = record.endReason {
                // The startup events can roll out of the recent window before a session ends.
                let firstFrame = firstFrameNanoseconds.map { " first_frame_ns=\($0)" } ?? ""
                return "\(prefix) end=\(reason.rawValue) uptime_ns=\(record.uptimeNanoseconds)\(firstFrame)"
            }
            guard let stage = record.stage else { return nil }
            let timestamp = record.timestamp
            return "\(prefix) stage=\(stage.rawValue) uptime_ns=\(record.uptimeNanoseconds) pts=\(timestamp?.value ?? 0)/\(timestamp?.timescale ?? 0) epoch=\(timestamp?.epoch ?? 0) bytes=\(record.bytes ?? -1)"
        }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url, options: .atomic)
        } catch {
            logger.error("Could not write the local session trace.")
        }
    }

    func snapshot() -> [Record] {
        state.withLock { $0.orderedRecords }
    }
}
