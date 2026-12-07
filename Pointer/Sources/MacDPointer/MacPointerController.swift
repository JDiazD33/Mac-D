#if os(macOS)
import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Publishes complete input actions for the session authorized by the host.
@MainActor
public final class MacPointerController {
    struct MainDisplay: Equatable {
        let id: CGDirectDisplayID
        let bounds: CGRect
    }

    struct MouseEvent: Equatable {
        let type: CGEventType
        let location: CGPoint
        var clickState: Int64 = 0
        var eventNumber: Int64 = 0
    }

    private struct HeldTouch {
        var location: CGPoint
        let clickState: Int64
        let eventNumber: Int64
        var hasDragged = false

        func event(_ type: CGEventType, at position: CGPoint? = nil) -> MouseEvent {
            MouseEvent(type: type, location: position ?? location, clickState: clickState, eventNumber: eventNumber)
        }
    }

    private struct TouchClick {
        let location: CGPoint
        let time: TimeInterval
        let count: Int64
    }

    private final class Session {
        let id: UUID
        let format: PointerControlFormat
        var display: MainDisplay?
        var controlReader: PointerControlReader
        var pendingChunks: ArraySlice<Data> = []
        var isReceiving = false
        var heldTouch: HeldTouch?
        var lastTouchClick: TouchClick?

        init(id: UUID, format: PointerControlFormat) {
            self.id = id
            self.format = format
            controlReader = PointerControlReader(format: format)
        }
    }

    private let mainDisplay: () -> MainDisplay?
    private let cursorLocation: () -> CGPoint?
    private let canPostEvents: () -> Bool
    private let prepareEvents: ([MouseEvent]) -> (() -> Void)?
    private let prepareKeyboardEvent: (RemoteKeyboardEvent) -> (() -> Void)?

    private var gate = PointerSessionGate()
    private var activeSession: Session?
    private var lastButtonEventNumber: Int64 = 0

    public convenience init() {
        self.init(
            mainDisplay: Self.readMainDisplay,
            cursorLocation: { CGEvent(source: nil)?.location },
            canPostEvents: CGPreflightPostEventAccess,
            prepareEvents: Self.prepareCoreGraphicsEvents,
            prepareKeyboardEvent: Self.prepareCoreGraphicsKeyboardEvent
        )
    }

    init(
        mainDisplay: @escaping () -> MainDisplay?,
        cursorLocation: @escaping () -> CGPoint?,
        canPostEvents: @escaping () -> Bool,
        prepareEvents: @escaping ([MouseEvent]) -> (() -> Void)?,
        prepareKeyboardEvent: @escaping (RemoteKeyboardEvent) -> (() -> Void)? = { _ in nil }
    ) {
        self.mainDisplay = mainDisplay
        self.cursorLocation = cursorLocation
        self.canPostEvents = canPostEvents
        self.prepareEvents = prepareEvents
        self.prepareKeyboardEvent = prepareKeyboardEvent
    }

    /// Bind an authenticated control channel to its capture session using a fresh UUID.
    /// A changed primary display or display bounds require a fresh session.
    public func beginAuthorizedSession(_ id: UUID, format: PointerControlFormat = .legacy) {
        guard activeSession?.id != id else { return }
        if let previous = activeSession { endSession(previous.id) }
        let session = Session(id: id, format: format)
        gate.beginAuthorizedSession(id)
        activeSession = session
        session.display = mainDisplay()
    }

    /// Call when the channel closes, authorization is revoked, or the Mac locks.
    public func endSession(_ id: UUID) {
        guard let session = activeSession, session.id == id else { return }
        gate.endSession(id)
        activeSession = nil
        releaseTouch(in: session)
    }

    public func cancelDirectTouch(sessionID: UUID) {
        guard let session = activeSession, session.id == sessionID else { return }
        releaseTouch(in: session)
    }

    private func releaseTouch(in session: Session) {
        session.lastTouchClick = nil
        guard let touch = session.heldTouch else { return }
        session.heldTouch = nil
        if canPostEvents() { prepareEvents([touch.event(.leftMouseUp)])?() }
    }

    /// Accepts ordered chunks from the authorized channel and ignores obsolete session IDs.
    /// A malformed packet ends the session and throws so the host can close the channel.
    /// Returns true when processing accepted the first-presentation acknowledgement for the current session.
    @discardableResult
    public func receiveControlBytes(_ bytes: Data, sessionID: UUID) throws -> Bool {
        guard let session = activeSession, session.id == sessionID else { return false }
        session.pendingChunks.append(bytes)
        // Event publication can reenter the controller. Finish the current chunk first.
        guard !session.isReceiving else { return false }
        session.isReceiving = true
        defer {
            session.pendingChunks.removeAll()
            session.isReceiving = false
        }

        var acceptedPresentation = false
        do {
            while activeSession === session, let chunk = session.pendingChunks.popFirst() {
                var index = chunk.startIndex
                while activeSession === session,
                      let message = try session.controlReader.nextMessage(in: chunk, from: &index) {
                    let accepted = receive(message, sessionID: sessionID)
                    if accepted, case .firstPresentation = message {
                        acceptedPresentation = true
                    }
                }
            }
        } catch {
            endSession(sessionID)
            throw error
        }
        return acceptedPresentation && activeSession === session
    }

    /// Ends the current control stream at EOF and throws if a partial packet was buffered.
    /// EOF from an obsolete session is ignored.
    public func finishControlStream(sessionID: UUID) throws {
        guard let session = activeSession, session.id == sessionID else { return }
        endSession(sessionID)
        try session.controlReader.finish()
    }

    /// Takes the session ID from the authenticated channel, outside the message payload.
    /// Returns whether the acknowledgement was accepted or an action was posted.
    @discardableResult
    public func receive(_ message: PointerControlMessage, sessionID: UUID) -> Bool {
        guard let session = activeSession, session.id == sessionID else { return false }
        if case .firstPresentation = message {
            return gate.acknowledgeFirstPresentation(sessionID: sessionID)
        }
        guard session.format.permits(message),
              gate.allowsInput(sessionID: sessionID), let display = session.display else { return false }

        let currentDisplay = mainDisplay()
        guard isCurrentSession(session, on: display) else { return false }
        guard currentDisplay == display else {
            session.display = nil
            releaseTouch(in: session)
            return false
        }
        guard let post = preparePost(for: message, in: session, within: display.bounds),
              isCurrentSession(session, on: display), canPostEvents(), isCurrentSession(session, on: display)
        else { return false }

        post()
        return true
    }

    private func preparePost(for message: PointerControlMessage, in session: Session, within bounds: CGRect) -> (() -> Void)? {
        switch message {
        case .firstPresentation:
            return nil
        case .input(let input):
            guard session.heldTouch == nil else { return nil }
            guard let cursor = cursorLocation(), cursor.x.isFinite, cursor.y.isFinite,
                  let events = mouseEvents(for: input, at: cursor, within: bounds) else { return nil }
            return prepareEvents(events)
        case .directClick(let position):
            guard session.heldTouch == nil else { return nil }
            let location = displayLocation(for: position, within: bounds)
            let move = MouseEvent(type: .mouseMoved, location: location)
            return prepareEvents([move] + clickEvents(at: location, count: 1))
        case .directTouch(let phase, let position):
            return prepareTouch(phase, at: displayLocation(for: position, within: bounds), in: session)
        case .keyboard(let event):
            if case .text(let text) = event, !RemoteKeyboardEvent.acceptsText(text) { return nil }
            return prepareKeyboardEvent(event)
        }
    }

    private func prepareTouch(_ phase: DirectTouchPhase, at location: CGPoint, in session: Session) -> (() -> Void)? {
        let now = ProcessInfo.processInfo.systemUptime
        switch phase {
        case .began:
            guard session.heldTouch == nil else { return nil }
            let clickState: Int64
            if let last = session.lastTouchClick, last.count == 1,
               now - last.time <= NSEvent.doubleClickInterval,
               hypot(location.x - last.location.x, location.y - last.location.y) <= 12 {
                clickState = 2
            } else {
                clickState = 1
            }
            lastButtonEventNumber &+= 1
            let touch = HeldTouch(location: location, clickState: clickState, eventNumber: lastButtonEventNumber)
            let move = MouseEvent(type: .mouseMoved, location: location)
            guard let post = prepareEvents([move, touch.event(.leftMouseDown)]) else { return nil }
            return {
                session.heldTouch = touch
                session.lastTouchClick = nil
                post()
            }
        case .moved:
            guard var touch = session.heldTouch, touch.location != location else { return nil }
            touch.location = location
            touch.hasDragged = true
            guard let post = prepareEvents([touch.event(.leftMouseDragged)]) else { return nil }
            return {
                session.heldTouch = touch
                post()
            }
        case .ended, .cancelled:
            guard let touch = session.heldTouch else { return nil }
            let releaseLocation = phase == .ended ? location : touch.location
            let movesOnRelease = releaseLocation != touch.location
            var events: [MouseEvent] = []
            if movesOnRelease { events.append(touch.event(.leftMouseDragged, at: releaseLocation)) }
            events.append(touch.event(.leftMouseUp, at: releaseLocation))
            guard let post = prepareEvents(events) else { return nil }
            return {
                session.heldTouch = nil
                if phase == .ended, !touch.hasDragged, !movesOnRelease {
                    session.lastTouchClick = TouchClick(location: location, time: now, count: touch.clickState)
                }
                post()
            }
        }
    }

    private func displayLocation(for position: PointerPosition, within bounds: CGRect) -> CGPoint {
        insideBounds(x: bounds.minX + CGFloat(position.x) * bounds.width,
                     y: bounds.minY + CGFloat(position.y) * bounds.height, bounds: bounds)
    }

    private func isCurrentSession(_ session: Session, on display: MainDisplay) -> Bool {
        activeSession === session && session.display == display && gate.allowsInput(sessionID: session.id)
    }

    private func mouseEvents(for input: TrackpadEvent, at cursor: CGPoint, within bounds: CGRect) -> [MouseEvent]? {
        switch input {
        case .move(let dx, let dy):
            let maximumDelta = PointerControlPacket.maximumDelta
            guard abs(dx) <= maximumDelta, abs(dy) <= maximumDelta, dx != 0 || dy != 0 else {
                return nil
            }

            let limit = CGFloat(PointerControlPacket.maximumPublishedDelta)
            let x = cursor.x + min(max(CGFloat(dx), -limit), limit)
            let y = cursor.y + min(max(CGFloat(dy), -limit), limit)
            let location = insideBounds(x: x, y: y, bounds: bounds)
            guard location != cursor else { return nil }
            return [MouseEvent(type: .mouseMoved, location: location)]

        case .click, .doubleClick:
            // Local input can put the cursor on a display that the remote user cannot see.
            guard bounds.contains(cursor) else { return nil }
            return clickEvents(at: cursor, count: input == .click ? 1 : 2)
        }
    }

    private func insideBounds(x: CGFloat, y: CGFloat, bounds: CGRect) -> CGPoint {
        // Clamp inside the display's exclusive right and bottom edges.
        CGPoint(
            x: min(max(x, bounds.minX), max(bounds.minX, bounds.maxX - 1)),
            y: min(max(y, bounds.minY), max(bounds.minY, bounds.maxY - 1))
        )
    }

    private func clickEvents(at location: CGPoint, count: Int64) -> [MouseEvent] {
        var events: [MouseEvent] = []
        for clickState in 1...count {
            lastButtonEventNumber &+= 1
            events.append(MouseEvent(type: .leftMouseDown, location: location,
                                     clickState: clickState, eventNumber: lastButtonEventNumber))
            events.append(MouseEvent(type: .leftMouseUp, location: location,
                                     clickState: clickState, eventNumber: lastButtonEventNumber))
        }
        return events
    }

    private static func readMainDisplay() -> MainDisplay? {
        let id = CGMainDisplayID()
        let bounds = CGDisplayBounds(id)
        guard id != 0, !bounds.isEmpty, !bounds.isInfinite,
              bounds.minX.isFinite, bounds.maxX.isFinite, bounds.minY.isFinite, bounds.maxY.isFinite
        else { return nil }
        return MainDisplay(id: id, bounds: bounds)
    }

    private static func prepareCoreGraphicsEvents(_ events: [MouseEvent]) -> (() -> Void)? {
        // Prepare every down/up pair before posting an event from the batch.
        var batch: [CGEvent] = []
        for event in events {
            guard let cgEvent = CGEvent(
                mouseEventSource: nil,
                mouseType: event.type,
                mouseCursorPosition: event.location,
                mouseButton: .left
            ) else { return nil }
            if event.clickState > 0 {
                cgEvent.setIntegerValueField(.mouseEventClickState, value: event.clickState)
                cgEvent.setIntegerValueField(.mouseEventNumber, value: event.eventNumber)
            }
            batch.append(cgEvent)
        }
        return {
            for event in batch {
                event.post(tap: .cghidEventTap)
            }
        }
    }

    private static func prepareCoreGraphicsKeyboardEvent(_ action: RemoteKeyboardEvent) -> (() -> Void)? {
        guard let events = makeCoreGraphicsKeyboardEvents(for: action) else { return nil }
        return {
            events.down.post(tap: .cghidEventTap)
            events.up.post(tap: .cghidEventTap)
        }
    }

    static func makeCoreGraphicsKeyboardEvents(
        for action: RemoteKeyboardEvent
    ) -> (down: CGEvent, up: CGEvent)? {
        let keyCode: CGKeyCode
        switch action {
        case .text: keyCode = CGKeyCode(kVK_Space)
        case .key(.return): keyCode = CGKeyCode(kVK_Return)
        case .key(.delete): keyCode = CGKeyCode(kVK_Delete)
        case .key(.up): keyCode = CGKeyCode(kVK_UpArrow)
        case .key(.down): keyCode = CGKeyCode(kVK_DownArrow)
        case .key(.left): keyCode = CGKeyCode(kVK_LeftArrow)
        case .key(.right): keyCode = CGKeyCode(kVK_RightArrow)
        }
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false) else { return nil }

        down.flags = []
        up.flags = []
        if case .text(let text) = action {
            let units = Array(text.utf16)
            down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        }
        return (down, up)
    }
}
#endif
