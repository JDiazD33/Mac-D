import Foundation

/// Control messages exchanged within an authenticated pointer session.
public enum PointerControlMessage: Equatable, Sendable {
    case firstPresentation
    case input(TrackpadEvent)
    case directClick(PointerPosition)
    case directTouch(DirectTouchPhase, PointerPosition)
    case keyboard(RemoteKeyboardEvent)

    var requiresExtendedFormat: Bool {
        switch self {
        case .firstPresentation, .input: false
        case .directClick, .directTouch, .keyboard: true
        }
    }
}

public enum DirectTouchPhase: Equatable, Sendable {
    case began, moved, ended, cancelled
}

/// The negotiated encoding of one authenticated control stream. Each case adds to the one before it.
///
/// An iPhone offers the newest control channel kind first and falls back one kind at a time when the
/// Mac closes it, so both ends always settle on the newest format they share.
public enum PointerControlFormat: Equatable, Sendable, CaseIterable {
    /// Fixed 12-byte actions: first presentation, relative movement and clicks.
    case legacy
    /// Framed messages with direct clicks, composed text and the basic keys.
    case extended
    /// Adds direct touch with press, drag and release.
    case continuousTouch
    /// Adds Tab, Escape, forward delete and Space, and keys pressed with modifiers.
    case keyboardShortcuts

    public var supportsExtendedInput: Bool { self != .legacy }
    public var supportsContinuousTouch: Bool { self == .continuousTouch || self == .keyboardShortcuts }
    public var supportsKeyboardShortcuts: Bool { self == .keyboardShortcuts }

    func permits(_ message: PointerControlMessage) -> Bool {
        switch message {
        case .firstPresentation, .input: true
        case .directClick: supportsExtendedInput
        case .directTouch: supportsContinuousTouch
        case .keyboard(let event): supportsExtendedInput && (supportsKeyboardShortcuts || !event.requiresKeyboardShortcuts)
        }
    }
}

/// Allows input after the current authorized session confirms its first presentation.
///
/// Assign a fresh UUID locally to each authenticated and authorized session. For
/// every message, use the UUID bound to the channel that received it. Never use
/// a UUID supplied by a packet as proof of session identity.
public struct PointerSessionGate {
    private struct Session {
        let id: UUID
        var hasPresented = false
    }

    private var session: Session?

    public init() {}

    public mutating func beginAuthorizedSession(_ id: UUID) {
        guard session?.id != id else { return }
        session = Session(id: id)
    }

    /// Returns true when the acknowledgment opens the gate for this session.
    @discardableResult
    public mutating func acknowledgeFirstPresentation(sessionID: UUID) -> Bool {
        guard session?.id == sessionID, session?.hasPresented == false else { return false }
        session?.hasPresented = true
        return true
    }

    public mutating func endSession(_ id: UUID) {
        guard session?.id == id else { return }
        session = nil
    }

    public func allowsInput(sessionID: UUID) -> Bool {
        session?.id == sessionID && session?.hasPresented == true
    }
}
