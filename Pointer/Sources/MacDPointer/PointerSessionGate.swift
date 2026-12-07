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

/// The negotiated encoding of one authenticated control stream.
public enum PointerControlFormat: Equatable, Sendable {
    case legacy
    case extended
    case continuousTouch

    public var supportsExtendedInput: Bool { self != .legacy }

    func permits(_ message: PointerControlMessage) -> Bool {
        if case .directTouch = message { return self == .continuousTouch }
        return supportsExtendedInput || !message.requiresExtendedFormat
    }
}

/// A complete, unmodified key press on the Mac.
public enum RemoteKey: UInt8, CaseIterable, Sendable {
    case `return` = 1
    case delete = 2
    case up = 3
    case down = 4
    case left = 5
    case right = 6
}

public enum RemoteKeyboardEvent: Equatable, Sendable {
    case text(String)
    case key(RemoteKey)

    public static let maximumTextUTF8Bytes = 1_024

    public static func acceptsText(_ text: String) -> Bool {
        (1...maximumTextUTF8Bytes).contains(text.utf8.count)
            && text.unicodeScalars.allSatisfy { $0.properties.generalCategory != .control }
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
