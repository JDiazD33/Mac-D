import Foundation

/// Tracks presentation for the current authenticated video session.
public struct VideoSessionState: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case idle
        case waitingForFirstFrame
        case live
        case interrupted
    }

    public private(set) var phase: Phase = .idle
    public private(set) var sessionID: UUID?

    public init() {}

    /// Starts waiting for video. Use a fresh identifier for each new authenticated session.
    @discardableResult
    public mutating func begin(_ id: UUID) -> Bool {
        guard sessionID != id else { return false }
        sessionID = id
        phase = .waitingForFirstFrame
        return true
    }

    /// Call only after the first frame has been presented on screen.
    @discardableResult
    public mutating func confirmFirstPresentation(_ id: UUID) -> Bool {
        guard sessionID == id, phase == .waitingForFirstFrame else { return false }
        phase = .live
        return true
    }

    /// Clears the session on disconnect or interruption. Returns whether the active session ended.
    @discardableResult
    public mutating func end(_ id: UUID, interrupted: Bool) -> Bool {
        guard sessionID == id else { return false }
        sessionID = nil
        phase = interrupted ? .interrupted : .idle
        return true
    }
}
