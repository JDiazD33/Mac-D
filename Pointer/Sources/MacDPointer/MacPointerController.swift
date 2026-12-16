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
        /// The last trackpad click, so that quick taps add up to double and triple clicks.
        var lastTrackpadClick: TouchClick?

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
            guard let cursor = cursorLocation(), cursor.x.isFinite, cursor.y.isFinite else { return nil }
            if input == .click {
                return prepareTrackpadClick(at: cursor, within: bounds, in: session)
            }
            guard let events = mouseEvents(for: input, at: cursor, within: bounds) else { return nil }
            return prepareEvents(events)
        case .directClick(let position):
            guard session.heldTouch == nil else { return nil }
            let location = displayLocation(for: position, within: bounds)
            let move = MouseEvent(type: .mouseMoved, location: location)
            return prepareEvents([move] + clickEvents(at: location, count: 1))
        case .directTouch(let phase, let position):
            return prepareTouch(phase, at: displayLocation(for: position, within: bounds), in: session)
        case .keyboard(let event):
            switch event {
            case .text(let text): guard RemoteKeyboardEvent.acceptsText(text) else { return nil }
            case .shortcut(let modifiers, let key): guard RemoteKeyboardEvent.acceptsShortcut(modifiers, key) else { return nil }
            case .key: break
            }
            return prepareKeyboardEvent(event)
        }
    }

    /// A tap clicks at once. A tap soon after another at the same spot continues it as a double or
    /// triple click, as a Mac trackpad does, so the iPhone never waits to rule out a second tap.
    private func prepareTrackpadClick(at cursor: CGPoint, within bounds: CGRect, in session: Session) -> (() -> Void)? {
        // Local input can put the cursor on a display that the remote user cannot see.
        guard bounds.contains(cursor) else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        var clickState: Int64 = 1
        if let last = session.lastTrackpadClick, last.count < 3,
           now - last.time <= NSEvent.doubleClickInterval,
           hypot(cursor.x - last.location.x, cursor.y - last.location.y) <= 6 {
            clickState = last.count + 1
        }
        lastButtonEventNumber &+= 1
        let events = [
            MouseEvent(type: .leftMouseDown, location: cursor, clickState: clickState, eventNumber: lastButtonEventNumber),
            MouseEvent(type: .leftMouseUp, location: cursor, clickState: clickState, eventNumber: lastButtonEventNumber),
        ]
        guard let post = prepareEvents(events) else { return nil }
        return {
            session.lastTrackpadClick = TouchClick(location: cursor, time: now, count: clickState)
            post()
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
            guard var touch = session.heldTouch else {
                // A finger that moves without pressing points: the cursor follows it and nothing is selected.
                return prepareEvents([MouseEvent(type: .mouseMoved, location: location)])
            }
            guard touch.location != location else { return nil }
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
        // Create every event before posting the first one, so a failure never leaves a modifier held.
        guard let events = makeCoreGraphicsKeyboardEvents(for: action) else { return nil }
        return {
            for event in events {
                event.post(tap: .cghidEventTap)
            }
        }
    }

    /// The events to post, in order, for one keyboard action.
    ///
    /// Text and plain keys are one key down and one key up with no flags. A shortcut presses its modifier
    /// keys first, each with the flags of everything held so far, then presses and releases the key with all
    /// the flags, then releases the modifiers in the opposite order, so no modifier outlives the shortcut.
    static func makeCoreGraphicsKeyboardEvents(for action: RemoteKeyboardEvent) -> [CGEvent]? {
        switch action {
        case .text(let text):
            guard let (down, up) = makeKeyPair(CGKeyCode(kVK_Space), flags: []) else { return nil }
            let units = Array(text.utf16)
            down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            return [down, up]
        case .key(let key):
            guard let (down, up) = makeKeyPair(virtualKeyCode(of: key), flags: []) else { return nil }
            return [down, up]
        case .shortcut(let modifiers, let key):
            guard RemoteKeyboardEvent.acceptsShortcut(modifiers, key), let keyCode = virtualKeyCode(of: key) else { return nil }
            let pressed = modifierKeys.filter { modifiers.contains($0.modifier) }
            var held: CGEventFlags = []
            var events: [CGEvent] = []
            for modifier in pressed {
                held.insert(modifier.flag)
                guard let event = CGEvent(keyboardEventSource: nil, virtualKey: modifier.keyCode, keyDown: true) else { return nil }
                event.flags = held
                events.append(event)
            }
            // App Exposé is Control-Down. Adding Fn can select the window tiling shortcut.
            let flags = action == .appWindows ? held : held.union(intrinsicFlags(of: key))
            guard let (down, up) = makeKeyPair(keyCode, flags: flags) else { return nil }
            events.append(down)
            events.append(up)
            for modifier in pressed.reversed() {
                held.remove(modifier.flag)
                guard let event = CGEvent(keyboardEventSource: nil, virtualKey: modifier.keyCode, keyDown: false) else { return nil }
                event.flags = held
                events.append(event)
            }
            return events
        }
    }

    private static func makeKeyPair(_ keyCode: CGKeyCode, flags: CGEventFlags) -> (down: CGEvent, up: CGEvent)? {
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false) else { return nil }
        down.flags = flags
        up.flags = flags
        return (down, up)
    }

    private static let modifierKeys: [(modifier: RemoteKeyModifiers, keyCode: CGKeyCode, flag: CGEventFlags)] = [
        (.command, CGKeyCode(kVK_Command), .maskCommand),
        (.option, CGKeyCode(kVK_Option), .maskAlternate),
        (.control, CGKeyCode(kVK_Control), .maskControl),
        (.shift, CGKeyCode(kVK_Shift), .maskShift),
    ]

    /// Flags that the keyboard itself sets on these keys. Arrows report the numeric pad and function flags.
    private static func intrinsicFlags(of key: RemoteShortcutKey) -> CGEventFlags {
        guard case .named(let key) = key else { return [] }
        switch key {
        case .up, .down, .left, .right: return [.maskNumericPad, .maskSecondaryFn]
        case .forwardDelete: return .maskSecondaryFn
        default: return []
        }
    }

    private static func virtualKeyCode(of key: RemoteKey) -> CGKeyCode {
        let code: Int = switch key {
        case .return: kVK_Return
        case .delete: kVK_Delete
        case .up: kVK_UpArrow
        case .down: kVK_DownArrow
        case .left: kVK_LeftArrow
        case .right: kVK_RightArrow
        case .tab: kVK_Tab
        case .escape: kVK_Escape
        case .forwardDelete: kVK_ForwardDelete
        case .space: kVK_Space
        }
        return CGKeyCode(code)
    }

    private static func virtualKeyCode(of key: RemoteShortcutKey) -> CGKeyCode? {
        switch key {
        case .named(let key): virtualKeyCode(of: key)
        case .character(let scalar): ansiKeyCodes[scalar].map { CGKeyCode($0) }
        }
    }

    /// The physical keys of a US keyboard, which every shortcut character names.
    static let ansiKeyCodes: [Unicode.Scalar: Int] = [
        "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E,
        "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J,
        "k": kVK_ANSI_K, "l": kVK_ANSI_L, "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O,
        "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T,
        "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X, "y": kVK_ANSI_Y,
        "z": kVK_ANSI_Z,
        "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4,
        "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
        "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket,
        "\\": kVK_ANSI_Backslash, ";": kVK_ANSI_Semicolon, "'": kVK_ANSI_Quote, ",": kVK_ANSI_Comma,
        ".": kVK_ANSI_Period, "/": kVK_ANSI_Slash, "`": kVK_ANSI_Grave,
    ]
}
#endif
