#if os(macOS)
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import Testing
@testable import MacDPointer

@MainActor
struct MacPointerControllerTests {
    @Test func continuousTouchDragsAndReleasesOnDisconnect() throws {
        let system = FakePointerSystem()
        let controller = system.makeController()
        let session = UUID()
        let start = try #require(PointerPosition(x: 0.3, y: 0.3))
        let middle = try #require(PointerPosition(x: 0.45, y: 0.5))
        let end = try #require(PointerPosition(x: 0.8, y: 0.6))
        controller.beginAuthorizedSession(session, format: .continuousTouch)
        #expect(!controller.receive(.directTouch(.began, start), sessionID: session))
        #expect(controller.receive(.firstPresentation, sessionID: session))
        #expect(controller.receive(.directTouch(.began, start), sessionID: session))
        #expect(controller.receive(.directTouch(.moved, middle), sessionID: session))
        #expect(controller.receive(.directTouch(.ended, end), sessionID: session))
        #expect(controller.receive(.directTouch(.began, end), sessionID: session))
        controller.endSession(session)
        #expect(!controller.receive(.directTouch(.moved, start), sessionID: session))

        #expect(system.batches.map { $0.map(\.type) } == [
            [.mouseMoved, .leftMouseDown], [.leftMouseDragged], [.leftMouseDragged, .leftMouseUp],
            [.mouseMoved, .leftMouseDown], [.leftMouseUp],
        ])
        let writes = system.batches.flatMap { $0 }.filter { $0.type != .mouseMoved }
        try #require(writes.count == 6)
        #expect(writes.prefix(4).allSatisfy { $0.eventNumber == writes.first?.eventNumber })
        #expect(writes.last?.location == writes[3].location)
    }

    @Test func continuousTouchMovingWithoutPressPointsWithoutSelecting() throws {
        let system = FakePointerSystem()
        let controller = system.makeController()
        let session = UUID()
        let first = try #require(PointerPosition(x: 0.2, y: 0.4))
        let second = try #require(PointerPosition(x: 0.6, y: 0.5))
        controller.beginAuthorizedSession(session, format: .continuousTouch)
        #expect(controller.receive(.firstPresentation, sessionID: session))
        #expect(controller.receive(.directTouch(.moved, first), sessionID: session))
        #expect(controller.receive(.directTouch(.moved, second), sessionID: session))
        // Lifting a pointing finger posts nothing; a later tap still clicks.
        #expect(!controller.receive(.directTouch(.ended, second), sessionID: session))
        #expect(controller.receive(.directTouch(.began, second), sessionID: session))
        #expect(controller.receive(.directTouch(.ended, second), sessionID: session))

        #expect(system.batches.map { $0.map(\.type) } == [
            [.mouseMoved], [.mouseMoved], [.mouseMoved, .leftMouseDown], [.leftMouseUp],
        ])
    }

    @Test func quickTrackpadClicksBecomeDoubleAndTripleClicks() throws {
        let system = FakePointerSystem()
        let controller = system.makeController()
        let session = UUID()
        controller.beginAuthorizedSession(session)
        #expect(controller.receive(.firstPresentation, sessionID: session))

        for _ in 0..<4 { #expect(controller.receive(.input(.click), sessionID: session)) }
        // Each tap posts one press at once. The fourth starts a new single click after a triple.
        #expect(system.batches.map { $0.map(\.type) } == Array(repeating: [.leftMouseDown, .leftMouseUp], count: 4))
        #expect(system.batches.map { $0.map(\.clickState) } == [[1, 1], [2, 2], [3, 3], [1, 1]])
    }

    @Test func inputRequiresFirstPresentationFromTheActiveSession() {
        let system = FakePointerSystem()
        let controller = system.makeController()
        let session = UUID()
        let other = UUID()

        #expect(!controller.receive(.firstPresentation, sessionID: session))
        #expect(!controller.receive(.input(.click), sessionID: session))
        #expect(system.calls.isEmpty)

        controller.beginAuthorizedSession(session)
        system.calls.removeAll()
        #expect(!controller.receive(.firstPresentation, sessionID: other))
        #expect(!controller.receive(.input(.click), sessionID: session))
        #expect(controller.receive(.firstPresentation, sessionID: session))
        #expect(!controller.receive(.input(.click), sessionID: other))
        #expect(system.calls.isEmpty)

        #expect(controller.receive(.input(.click), sessionID: session))
        #expect(system.calls == [.readDisplay, .readCursor, .prepare, .checkPermission, .post])
    }

    @Test func controlBytesRequirePresentationAndDispatchInStreamOrder() throws {
        let system = FakePointerSystem()
        let controller = system.makeController()
        let session = UUID()
        let click = try PointerControlPacket.encode(.input(.click))
        let presentation = try PointerControlPacket.encode(.firstPresentation)
        let move = try PointerControlPacket.encode(.input(.move(dx: 5, dy: -3)))
        let doubleClick = try PointerControlPacket.encode(.input(.doubleClick))

        #expect(try !controller.receiveControlBytes(presentation, sessionID: session))
        controller.beginAuthorizedSession(session)
        system.calls.removeAll()
        #expect(try !controller.receiveControlBytes(click + presentation.prefix(5), sessionID: session))
        #expect(system.calls.isEmpty)

        #expect(try controller.receiveControlBytes(presentation.dropFirst(5) + move + doubleClick, sessionID: session))
        #expect(try !controller.receiveControlBytes(presentation, sessionID: session))
        let destination = CGPoint(x: system.initialCursor.x + 5, y: system.initialCursor.y - 3)
        #expect(system.batches.map { $0.map(\.type) } == [
            [.mouseMoved],
            [.leftMouseDown, .leftMouseUp, .leftMouseDown, .leftMouseUp],
        ])
        #expect(system.batches.flatMap { $0.map(\.location) } == Array(repeating: destination, count: 5))

        system.hasPermission = false
        try controller.receiveControlBytes(click, sessionID: session)
        #expect(system.batches.count == 2)
    }

    @Test func malformedControlBytesEndTheSessionAfterTheValidPrefix() throws {
        let system = FakePointerSystem()
        let controller = system.makeController()
        let session = UUID()
        let click = try PointerControlPacket.encode(.input(.click))
        let presentation = try PointerControlPacket.encode(.firstPresentation)
        var malformed = click
        malformed[0] = 255
        controller.beginAuthorizedSession(session)

        #expect(throws: PointerControlPacket.Failure.unsupportedVersion(255)) {
            try controller.receiveControlBytes(presentation + click + malformed + click, sessionID: session)
        }
        try controller.receiveControlBytes(presentation + click, sessionID: session)
        #expect(!controller.receive(.firstPresentation, sessionID: session))
        #expect(!controller.receive(.input(.click), sessionID: session))
        #expect(system.batches.map { $0.map(\.type) } == [[.leftMouseDown, .leftMouseUp]])
    }

    @Test(arguments: [false, true])
    func controlStreamEOFEndsTheSession(truncated: Bool) throws {
        let system = FakePointerSystem()
        let controller = system.makeController()
        let session = UUID()
        let click = try PointerControlPacket.encode(.input(.click))
        let presentation = try PointerControlPacket.encode(.firstPresentation)
        controller.beginAuthorizedSession(session)
        try controller.receiveControlBytes(presentation + click, sessionID: session)

        if truncated {
            try controller.receiveControlBytes(click.dropLast(), sessionID: session)
            #expect(throws: PointerControlReader.Failure.incompleteMessage) {
                try controller.finishControlStream(sessionID: session)
            }
        } else {
            try controller.finishControlStream(sessionID: session)
        }

        try controller.finishControlStream(sessionID: session)
        try controller.receiveControlBytes(presentation + click, sessionID: session)
        #expect(!controller.receive(.input(.click), sessionID: session))
        #expect(system.batches.map { $0.map(\.type) } == [[.leftMouseDown, .leftMouseUp]])
    }

    @Test func replacementDiscardsOldPartialPacketsAndIgnoresOldEOF() throws {
        let system = FakePointerSystem()
        let controller = system.makeController()
        let first = UUID()
        let second = UUID()
        let presentation = try PointerControlPacket.encode(.firstPresentation)
        let click = try PointerControlPacket.encode(.input(.click))
        controller.beginAuthorizedSession(first)
        try controller.receiveControlBytes(presentation.prefix(3), sessionID: first)
        controller.beginAuthorizedSession(second)
        try controller.receiveControlBytes(click + presentation.prefix(5), sessionID: second)

        try controller.receiveControlBytes(presentation.dropFirst(3) + click, sessionID: first)
        try controller.finishControlStream(sessionID: first)
        controller.beginAuthorizedSession(second)
        #expect(system.batches.isEmpty)

        try controller.receiveControlBytes(presentation.dropFirst(5) + click, sessionID: second)
        controller.endSession(second)
        try controller.receiveControlBytes(presentation + click, sessionID: second)
        #expect(system.batches.map { $0.map(\.type) } == [[.leftMouseDown, .leftMouseUp]])
    }

    @Test func replacementDuringPreflightStopsTheOldChunkAndAllowsTheNewStream() throws {
        let system = FakePointerSystem()
        let controller = system.makeController()
        let first = UUID()
        let second = UUID()
        let presentation = try PointerControlPacket.encode(.firstPresentation)
        let click = try PointerControlPacket.encode(.input(.click))
        let doubleClick = try PointerControlPacket.encode(.input(.doubleClick))
        var malformed = click
        malformed[0] = 255
        controller.beginAuthorizedSession(first)

        system.onPermissionCheck = {
            system.onPermissionCheck = nil
            controller.endSession(first)
            controller.beginAuthorizedSession(second)
            #expect(throws: Never.self) {
                try controller.receiveControlBytes(presentation + click, sessionID: second)
            }
        }

        #expect(try !controller.receiveControlBytes(presentation + doubleClick + malformed, sessionID: first))
        try controller.receiveControlBytes(click, sessionID: second)
        #expect(system.batches.map { $0.map(\.type) } == [
            [.leftMouseDown, .leftMouseUp],
            [.leftMouseDown, .leftMouseUp],
        ])
    }

    @Test func sameSessionChunksReceivedDuringDispatchWaitForTheCurrentChunk() throws {
        let system = FakePointerSystem()
        let controller = system.makeController()
        let session = UUID()
        let presentation = try PointerControlPacket.encode(.firstPresentation)
        let click = try PointerControlPacket.encode(.input(.click))
        let move = try PointerControlPacket.encode(.input(.move(dx: 5, dy: 0)))
        let doubleClick = try PointerControlPacket.encode(.input(.doubleClick))
        controller.beginAuthorizedSession(session)

        system.onPermissionCheck = {
            system.onPermissionCheck = nil
            #expect(throws: Never.self) {
                try controller.receiveControlBytes(doubleClick, sessionID: session)
            }
        }
        try controller.receiveControlBytes(presentation + click + move, sessionID: session)

        #expect(system.batches.map { $0.map(\.type) } == [
            [.leftMouseDown, .leftMouseUp],
            [.mouseMoved],
            [.leftMouseDown, .leftMouseUp, .leftMouseDown, .leftMouseUp],
        ])
    }

    @Test func EOFReenteredDuringPreflightPreventsThePreparedBatchFromPosting() throws {
        let system = FakePointerSystem()
        let controller = system.makeController()
        let session = UUID()
        let presentation = try PointerControlPacket.encode(.firstPresentation)
        let click = try PointerControlPacket.encode(.input(.click))
        controller.beginAuthorizedSession(session)

        system.onPermissionCheck = {
            system.onPermissionCheck = nil
            #expect(throws: Never.self) { try controller.finishControlStream(sessionID: session) }
        }
        try controller.receiveControlBytes(presentation + click + click, sessionID: session)

        #expect(!controller.receive(.input(.click), sessionID: session))
        #expect(system.batches.isEmpty)
    }

    @Test func clickBatchesContainMatchingDownAndUpEvents() throws {
        let system = FakePointerSystem()
        let controller = system.makeController()
        let session = UUID()
        controller.beginAuthorizedSession(session)
        #expect(controller.receive(.firstPresentation, sessionID: session))

        #expect(controller.receive(.input(.click), sessionID: session))
        #expect(controller.receive(.input(.doubleClick), sessionID: session))
        #expect(system.batches.count == 2)

        let single = try #require(system.batches.first)
        let double = try #require(system.batches.last)
        #expect(single.map(\.type) == [.leftMouseDown, .leftMouseUp])
        #expect(single.map(\.clickState) == [1, 1])
        #expect(double.map(\.type) == [.leftMouseDown, .leftMouseUp, .leftMouseDown, .leftMouseUp])
        #expect(double.map(\.clickState) == [1, 1, 2, 2])
        #expect(single.map(\.location) == [system.initialCursor, system.initialCursor])
        #expect(double.map(\.location) == Array(repeating: system.initialCursor, count: 4))

        let singleNumber = try #require(single.first).eventNumber
        let firstNumber = try #require(double.first).eventNumber
        let secondNumber = try #require(double.last).eventNumber
        #expect(single.map(\.eventNumber) == [singleNumber, singleNumber])
        #expect(double.map(\.eventNumber) == [firstNumber, firstNumber, secondNumber, secondNumber])
        #expect(Set([singleNumber, firstNumber, secondNumber]).count == 3)
    }

    @Test func permissionIsCheckedAfterPreparationAndBeforeEveryPost() {
        let system = FakePointerSystem()
        let controller = system.makeController()
        let session = UUID()
        controller.beginAuthorizedSession(session)
        #expect(controller.receive(.firstPresentation, sessionID: session))

        system.calls.removeAll()
        system.canPrepareEvents = false
        #expect(!controller.receive(.input(.doubleClick), sessionID: session))
        #expect(system.calls == [.readDisplay, .readCursor, .prepare])
        #expect(system.batches.isEmpty)

        system.calls.removeAll()
        system.canPrepareEvents = true
        system.hasPermission = false
        #expect(!controller.receive(.input(.doubleClick), sessionID: session))
        #expect(system.calls == [.readDisplay, .readCursor, .prepare, .checkPermission])
        #expect(system.batches.isEmpty)

        system.hasPermission = true
        #expect(controller.receive(.input(.click), sessionID: session))
        system.hasPermission = false
        #expect(!controller.receive(.input(.doubleClick), sessionID: session))
        #expect(system.batches.map { $0.map(\.type) } == [[.leftMouseDown, .leftMouseUp]])
    }

    @Test func directClickPlacesAndClicksTheCursorInOneBatchInsideDisplayBounds() throws {
        let system = FakePointerSystem()
        let controller = system.makeController()
        let session = UUID()
        let origin = try #require(PointerPosition(x: 0, y: 0))
        let farCorner = try #require(PointerPosition(x: 1, y: 1))
        controller.beginAuthorizedSession(session, format: .extended)
        #expect(!controller.receive(.directClick(origin), sessionID: session))
        #expect(controller.receive(.firstPresentation, sessionID: session))
        system.cursor = nil
        #expect(controller.receive(.directClick(origin), sessionID: session))
        #expect(controller.receive(.directClick(farCorner), sessionID: session))
        #expect(system.batches.map { $0.map(\.type) } == [
            [.mouseMoved, .leftMouseDown, .leftMouseUp],
            [.mouseMoved, .leftMouseDown, .leftMouseUp],
        ])
        #expect(system.batches.map { $0.map(\.location) } == [
            Array(repeating: CGPoint(x: -100, y: -70), count: 3),
            Array(repeating: CGPoint(x: 399, y: 329), count: 3),
        ])
    }

    @Test func keyboardRequiresTheExtendedSessionFirstFrameAndCurrentPermission() {
        let system = FakePointerSystem()
        let controller = system.makeController()
        let legacy = UUID()
        let extended = UUID()
        let text = RemoteKeyboardEvent.text("Mañana ☕")

        controller.beginAuthorizedSession(legacy)
        #expect(controller.receive(.firstPresentation, sessionID: legacy))
        #expect(!controller.receive(.keyboard(text), sessionID: legacy))

        controller.beginAuthorizedSession(extended, format: .extended)
        #expect(!controller.receive(.keyboard(text), sessionID: extended))
        #expect(controller.receive(.firstPresentation, sessionID: extended))
        system.hasPermission = false
        #expect(!controller.receive(.keyboard(text), sessionID: extended))
        #expect(system.keyboardActions.isEmpty)

        system.hasPermission = true
        #expect(controller.receive(.keyboard(text), sessionID: extended))
        #expect(controller.receive(.keyboard(.key(.return)), sessionID: extended))
        system.onPermissionCheck = { controller.endSession(extended) }
        #expect(!controller.receive(.keyboard(.key(.delete)), sessionID: extended))
        #expect(!controller.receive(.keyboard(text), sessionID: extended))
        #expect(system.keyboardActions == [text, .key(.return)])
    }

    @Test func coreGraphicsKeyboardEventsPreserveComposedTextAndEmoji() throws {
        let text = "Mañana, cafe\u{0301} ☕ 👨‍👩‍👧‍👦"
        let expectedUnits = Array(text.utf16)
        let events = try #require(MacPointerController.makeCoreGraphicsKeyboardEvents(for: .text(text)))
        try #require(events.count == 2)
        #expect(events.map(\.type) == [.keyDown, .keyUp])

        for event in events {
            var units = [UInt16](repeating: 0, count: expectedUnits.count)
            var count = 0
            event.keyboardGetUnicodeString(maxStringLength: units.count, actualStringLength: &count, unicodeString: &units)
            #expect(count == expectedUnits.count)
            #expect(units == expectedUnits)
            #expect(event.flags.isEmpty)
        }
    }

    @Test func coreGraphicsKeyboardEventsUseTheExpectedKeyCodes() throws {
        let expected: [(RemoteKey, Int)] = [
            (.return, kVK_Return), (.delete, kVK_Delete),
            (.up, kVK_UpArrow), (.down, kVK_DownArrow),
            (.left, kVK_LeftArrow), (.right, kVK_RightArrow),
            (.tab, kVK_Tab), (.escape, kVK_Escape),
            (.forwardDelete, kVK_ForwardDelete), (.space, kVK_Space),
        ]
        #expect(Set(expected.map(\.0)) == Set(RemoteKey.allCases))
        for (key, code) in expected {
            let events = try #require(MacPointerController.makeCoreGraphicsKeyboardEvents(for: .key(key)))
            try #require(events.count == 2)
            #expect(events.map(\.type) == [.keyDown, .keyUp])
            for event in events {
                #expect(event.getIntegerValueField(.keyboardEventKeycode) == Int64(code))
                #expect(event.flags.isEmpty)
            }
        }
    }

    @Test func shortcutEventsPressModifiersAroundTheKeyAndReleaseThemInReverse() throws {
        let events = try #require(MacPointerController.makeCoreGraphicsKeyboardEvents(for: .shortcut([.command], .character("c"))))
        #expect(events.map(\.type) == [.flagsChanged, .keyDown, .keyUp, .flagsChanged])
        #expect(events.map { $0.getIntegerValueField(.keyboardEventKeycode) } == [
            Int64(kVK_Command), Int64(kVK_ANSI_C), Int64(kVK_ANSI_C), Int64(kVK_Command),
        ])
        #expect(events.map(\.flags) == [.maskCommand, .maskCommand, .maskCommand, []])

        // Every modifier is pressed in a fixed order with the flags of the ones already held,
        // and released in the opposite order, so the last event leaves no flag behind.
        let all = try #require(MacPointerController.makeCoreGraphicsKeyboardEvents(
            for: .shortcut([.shift, .control, .option, .command], .character("z"))
        ))
        let command: CGEventFlags = .maskCommand
        let option = command.union(.maskAlternate)
        let control = option.union(.maskControl)
        let shift = control.union(.maskShift)
        #expect(all.map(\.type) == [
            .flagsChanged, .flagsChanged, .flagsChanged, .flagsChanged, .keyDown, .keyUp,
            .flagsChanged, .flagsChanged, .flagsChanged, .flagsChanged,
        ])
        #expect(all.map { $0.getIntegerValueField(.keyboardEventKeycode) } == [
            Int64(kVK_Command), Int64(kVK_Option), Int64(kVK_Control), Int64(kVK_Shift),
            Int64(kVK_ANSI_Z), Int64(kVK_ANSI_Z),
            Int64(kVK_Shift), Int64(kVK_Control), Int64(kVK_Option), Int64(kVK_Command),
        ])
        #expect(all.map(\.flags) == [command, option, control, shift, shift, shift, control, option, command, []])
        #expect(all.last?.flags.isEmpty == true)
    }

    @Test func appWindowsSendsOnlyControlDownThroughTheAuthorizedStream() throws {
        let system = FakePointerSystem()
        let controller = system.makeController()
        let session = UUID()
        controller.beginAuthorizedSession(session, format: .keyboardShortcuts)
        let messages: [PointerControlMessage] = [.firstPresentation, .keyboard(.appWindows)]
        for message in messages {
            let frame = try PointerControlPacket.encode(message, format: .keyboardShortcuts)
            try controller.receiveControlBytes(frame, sessionID: session)
        }
        #expect(system.keyboardActions == [.shortcut(.control, .named(.down))])
        let events = try #require(MacPointerController.makeCoreGraphicsKeyboardEvents(for: .appWindows))
        #expect(events.map(\.type) == [.flagsChanged, .keyDown, .keyUp, .flagsChanged])
        #expect(events.map { $0.getIntegerValueField(.keyboardEventKeycode) } ==
            [kVK_Control, kVK_DownArrow, kVK_DownArrow, kVK_Control].map(Int64.init))
        #expect(events.map(\.flags) == [.maskControl, .maskControl, .maskControl, []])
    }

    @Test func shortcutKeysUseNamedKeyCodesAndTheFlagsOfAHardwareKeyboard() throws {
        let named: [(RemoteKey, Int, CGEventFlags)] = [
            (.tab, kVK_Tab, []), (.escape, kVK_Escape, []), (.space, kVK_Space, []),
            (.return, kVK_Return, []), (.delete, kVK_Delete, []),
            (.forwardDelete, kVK_ForwardDelete, .maskSecondaryFn),
            (.left, kVK_LeftArrow, [.maskNumericPad, .maskSecondaryFn]),
            (.right, kVK_RightArrow, [.maskNumericPad, .maskSecondaryFn]),
            (.up, kVK_UpArrow, [.maskNumericPad, .maskSecondaryFn]),
            (.down, kVK_DownArrow, [.maskNumericPad, .maskSecondaryFn]),
        ]
        for (key, code, intrinsic) in named {
            let events = try #require(MacPointerController.makeCoreGraphicsKeyboardEvents(
                for: .shortcut([.option], .named(key))
            ))
            try #require(events.count == 4)
            #expect(events[0].flags == .maskAlternate)
            for event in events[1...2] {
                #expect(event.getIntegerValueField(.keyboardEventKeycode) == Int64(code))
                #expect(event.flags == CGEventFlags.maskAlternate.union(intrinsic))
            }
            #expect(events.map(\.type) == [.flagsChanged, .keyDown, .keyUp, .flagsChanged])
            #expect(events[3].flags.isEmpty)
        }
    }

    @Test func everyShortcutCharacterMapsToItsUSKeyCode() throws {
        let expected: [Character: Int] = [
            "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E, "f": kVK_ANSI_F,
            "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L,
            "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R,
            "s": kVK_ANSI_S, "t": kVK_ANSI_T, "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
            "y": kVK_ANSI_Y, "z": kVK_ANSI_Z,
            "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4,
            "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
            "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket,
            "\\": kVK_ANSI_Backslash, ";": kVK_ANSI_Semicolon, "'": kVK_ANSI_Quote, ",": kVK_ANSI_Comma,
            ".": kVK_ANSI_Period, "/": kVK_ANSI_Slash, "`": kVK_ANSI_Grave,
        ]
        #expect(Set(expected.keys.compactMap { $0.unicodeScalars.first }) == RemoteShortcutKey.supportedCharacters)
        #expect(Set(expected.values).count == expected.count)
        for (character, code) in expected {
            let scalar = try #require(character.unicodeScalars.first)
            let events = try #require(MacPointerController.makeCoreGraphicsKeyboardEvents(
                for: .shortcut([.control], .character(scalar))
            ))
            #expect(events[1].getIntegerValueField(.keyboardEventKeycode) == Int64(code), "\(character)")
            #expect(events[1].flags == .maskControl)
        }
        for invalid: RemoteKeyboardEvent in [
            .shortcut([], .character("c")), .shortcut([.command], .character("C")),
            .shortcut([.command], .character("ñ")), .shortcut(RemoteKeyModifiers(rawValue: 0x40), .named(.tab)),
        ] {
            #expect(MacPointerController.makeCoreGraphicsKeyboardEvents(for: invalid) == nil)
        }
    }

    @Test func shortcutsNeedTheShortcutFormatTheFirstFrameAndCurrentPermission() throws {
        let system = FakePointerSystem()
        let controller = system.makeController()
        let copy = RemoteKeyboardEvent.shortcut([.command], .character("c"))
        let tab = RemoteKeyboardEvent.key(.tab)

        for format in [PointerControlFormat.legacy, .extended, .continuousTouch] {
            let session = UUID()
            controller.beginAuthorizedSession(session, format: format)
            #expect(controller.receive(.firstPresentation, sessionID: session))
            #expect(!controller.receive(.keyboard(copy), sessionID: session))
            #expect(!controller.receive(.keyboard(tab), sessionID: session))
        }
        #expect(system.keyboardActions.isEmpty)

        let session = UUID()
        controller.beginAuthorizedSession(session, format: .keyboardShortcuts)
        #expect(!controller.receive(.keyboard(copy), sessionID: session))
        #expect(controller.receive(.firstPresentation, sessionID: session))
        system.hasPermission = false
        #expect(!controller.receive(.keyboard(copy), sessionID: session))
        system.hasPermission = true
        #expect(controller.receive(.keyboard(copy), sessionID: session))
        #expect(controller.receive(.keyboard(tab), sessionID: session))
        #expect(controller.receive(.keyboard(.key(.return)), sessionID: session))
        #expect(controller.receive(.keyboard(.text("ñ")), sessionID: session))
        #expect(!controller.receive(.keyboard(.shortcut([], .character("c"))), sessionID: session))
        #expect(!controller.receive(.keyboard(.shortcut([.command], .character("C"))), sessionID: session))
        system.onPermissionCheck = { controller.endSession(session) }
        #expect(!controller.receive(.keyboard(copy), sessionID: session))
        #expect(system.keyboardActions == [copy, tab, .key(.return), .text("ñ")])
    }

    @Test func versionFourControlBytesDeliverShortcutsInOrderAndOlderSessionsRejectThem() throws {
        let system = FakePointerSystem()
        let controller = system.makeController()
        let session = UUID()
        let messages: [PointerControlMessage] = [
            .firstPresentation, .keyboard(.text("a")), .keyboard(.shortcut([.command], .character("a"))),
            .keyboard(.key(.escape)), .keyboard(.shortcut([.option, .shift], .named(.left))),
            .keyboard(.text("b")),
        ]
        let frames = try messages.map { try PointerControlPacket.encode($0, format: .keyboardShortcuts) }
        let stream = frames.reduce(Data(), +)
        controller.beginAuthorizedSession(session, format: .keyboardShortcuts)
        // Split inside the second shortcut frame, as a network chunk can.
        let cut = frames[..<4].reduce(0) { $0 + $1.count } + 3
        #expect(try controller.receiveControlBytes(stream.prefix(cut), sessionID: session))
        #expect(try !controller.receiveControlBytes(stream.dropFirst(cut), sessionID: session))
        #expect(system.keyboardActions == [
            .text("a"), .shortcut([.command], .character("a")), .key(.escape),
            .shortcut([.option, .shift], .named(.left)), .text("b"),
        ])

        // A session that negotiated version 3 treats a version 4 frame as a protocol error.
        let older = UUID()
        controller.beginAuthorizedSession(older, format: .continuousTouch)
        #expect(throws: PointerControlPacket.Failure.unsupportedVersion(4)) {
            try controller.receiveControlBytes(frames[2], sessionID: older)
        }
        #expect(system.keyboardActions.count == 5)
    }

    @Test func aShortcutWithTwoModifiersBuildsSixEvents() throws {
        let events = try #require(MacPointerController.makeCoreGraphicsKeyboardEvents(
            for: .shortcut([.command, .shift], .character("4"))
        ))
        #expect(events.count == 6)
        #expect(events.filter { $0.type == .keyDown }.count == 1)
        #expect(events.filter { $0.type == .keyUp }.count == 1)
        #expect(events.filter { $0.type == .flagsChanged }.count == 4)
    }

    @Test func endingOrReplacingTheSessionRejectsLateInput() {
        let system = FakePointerSystem()
        let controller = system.makeController()
        let first = UUID()
        let second = UUID()
        let third = UUID()
        controller.beginAuthorizedSession(first)
        #expect(controller.receive(.firstPresentation, sessionID: first))
        #expect(controller.receive(.input(.click), sessionID: first))

        controller.endSession(first)
        system.calls.removeAll()
        #expect(!controller.receive(.firstPresentation, sessionID: first))
        #expect(!controller.receive(.input(.doubleClick), sessionID: first))
        #expect(system.calls.isEmpty)

        controller.beginAuthorizedSession(second)
        #expect(controller.receive(.firstPresentation, sessionID: second))
        controller.beginAuthorizedSession(third)
        controller.endSession(second)
        system.calls.removeAll()
        #expect(!controller.receive(.input(.doubleClick), sessionID: second))
        #expect(!controller.receive(.input(.doubleClick), sessionID: third))
        #expect(system.calls.isEmpty)
        #expect(controller.receive(.firstPresentation, sessionID: third))
        #expect(controller.receive(.input(.click), sessionID: third))
        #expect(system.batches.map { $0.map(\.type) } == [
            [.leftMouseDown, .leftMouseUp],
            [.leftMouseDown, .leftMouseUp],
        ])
    }

    @Test func movementIsBoundedToThePrimaryDisplayAndPerAction() {
        let system = FakePointerSystem()
        let controller = system.makeController()
        let session = UUID()
        controller.beginAuthorizedSession(session)
        #expect(controller.receive(.firstPresentation, sessionID: session))

        #expect(controller.receive(.input(.move(dx: 10.5, dy: -3)), sessionID: session))
        #expect(controller.receive(.input(.move(dx: 4_096, dy: -4_096)), sessionID: session))
        system.cursor = CGPoint(x: 395, y: 325)
        #expect(controller.receive(.input(.move(dx: 50, dy: 50)), sessionID: session))
        #expect(!controller.receive(.input(.move(dx: 50, dy: 50)), sessionID: session))
        system.cursor = CGPoint(x: -95, y: -65)
        #expect(controller.receive(.input(.move(dx: -30, dy: -30)), sessionID: session))
        #expect(system.batches == [
            [.init(type: .mouseMoved, location: CGPoint(x: 110.5, y: 147))],
            [.init(type: .mouseMoved, location: CGPoint(x: 238.5, y: 19))],
            [.init(type: .mouseMoved, location: CGPoint(x: 399, y: 329))],
            [.init(type: .mouseMoved, location: CGPoint(x: -100, y: -70))],
        ])
    }

    @Test func invalidMovesAndClickLocationsCannotBePosted() {
        let system = FakePointerSystem()
        let controller = system.makeController()
        let session = UUID()
        controller.beginAuthorizedSession(session)
        #expect(controller.receive(.firstPresentation, sessionID: session))

        for input in [
            TrackpadEvent.move(dx: .nan, dy: 1), .move(dx: 1, dy: .infinity),
            .move(dx: 4_097, dy: 0), .move(dx: 0, dy: 0),
        ] {
            #expect(!controller.receive(.input(input), sessionID: session))
        }
        for cursor in [
            CGPoint(x: 400, y: 150), CGPoint(x: 100, y: 330), CGPoint(x: -101, y: 150),
            CGPoint(x: CGFloat.nan, y: 150),
        ] {
            system.cursor = cursor
            #expect(!controller.receive(.input(.click), sessionID: session))
        }
        system.cursor = nil
        #expect(!controller.receive(.input(.doubleClick), sessionID: session))
        #expect(system.batches.isEmpty)

        system.cursor = CGPoint(x: 550, y: 100)
        #expect(!controller.receive(.input(.doubleClick), sessionID: session))
        #expect(controller.receive(.input(.move(dx: -10, dy: 0)), sessionID: session))
        #expect(system.batches == [[.init(type: .mouseMoved, location: CGPoint(x: 399, y: 100))]])
    }

    @Test func changingThePrimaryDisplayOrItsBoundsRequiresAFreshSession() throws {
        let system = FakePointerSystem()
        let controller = system.makeController()
        let first = UUID()
        let second = UUID()
        let third = UUID()
        let original = try #require(system.display)
        let replacement = MacPointerController.MainDisplay(id: original.id + 1, bounds: original.bounds)
        controller.beginAuthorizedSession(first)
        #expect(controller.receive(.firstPresentation, sessionID: first))

        system.display = replacement
        #expect(!controller.receive(.input(.doubleClick), sessionID: first))
        system.display = original
        controller.beginAuthorizedSession(first)
        #expect(!controller.receive(.input(.click), sessionID: first))

        system.display = replacement
        controller.beginAuthorizedSession(second)
        #expect(controller.receive(.firstPresentation, sessionID: second))
        system.display = .init(id: replacement.id, bounds: replacement.bounds.insetBy(dx: 5, dy: 5))
        #expect(!controller.receive(.input(.click), sessionID: second))
        #expect(system.batches.isEmpty)

        controller.beginAuthorizedSession(third)
        #expect(!controller.receive(.input(.click), sessionID: third))
        #expect(controller.receive(.firstPresentation, sessionID: third))
        #expect(controller.receive(.input(.click), sessionID: third))
    }

    @Test func endingTheSessionDuringPreflightPreventsThePreparedBatchFromPosting() {
        let system = FakePointerSystem()
        let controller = system.makeController()
        let session = UUID()
        controller.beginAuthorizedSession(session)
        #expect(controller.receive(.firstPresentation, sessionID: session))

        system.calls.removeAll()
        system.onPermissionCheck = { controller.endSession(session) }
        #expect(!controller.receive(.input(.doubleClick), sessionID: session))
        system.onPermissionCheck = nil
        #expect(system.calls == [.readDisplay, .readCursor, .prepare, .checkPermission])
        #expect(system.batches.isEmpty)
    }

    @Test func anOldDisplayLookupCannotOverwriteTheReplacementSessionsDisplay() throws {
        let system = FakePointerSystem()
        let controller = system.makeController()
        let first = UUID()
        let second = UUID()
        let original = try #require(system.display)
        let replacement = MacPointerController.MainDisplay(id: original.id + 1, bounds: original.bounds)

        system.onDisplayRead = {
            system.onDisplayRead = nil
            system.display = replacement
            controller.beginAuthorizedSession(second)
        }
        controller.beginAuthorizedSession(first)

        #expect(!controller.receive(.firstPresentation, sessionID: first))
        #expect(controller.receive(.firstPresentation, sessionID: second))
        #expect(controller.receive(.input(.click), sessionID: second))
    }
}

@MainActor
private final class FakePointerSystem {
    enum Call: Equatable {
        case readDisplay, readCursor, prepare, checkPermission, post
    }

    let initialCursor = CGPoint(x: 100, y: 150)
    var display: MacPointerController.MainDisplay? = .init(
        id: 1, bounds: CGRect(x: -100, y: -70, width: 500, height: 400)
    )
    lazy var cursor: CGPoint? = initialCursor
    var hasPermission = true
    var canPrepareEvents = true
    var onDisplayRead: (() -> Void)?
    var onPermissionCheck: (() -> Void)?
    var calls: [Call] = []
    var batches: [[MacPointerController.MouseEvent]] = []
    var keyboardActions: [RemoteKeyboardEvent] = []

    func makeController() -> MacPointerController {
        MacPointerController(
            mainDisplay: {
                self.calls.append(.readDisplay)
                let display = self.display
                self.onDisplayRead?()
                return display
            },
            cursorLocation: {
                self.calls.append(.readCursor)
                return self.cursor
            },
            canPostEvents: {
                self.calls.append(.checkPermission)
                self.onPermissionCheck?()
                return self.hasPermission
            },
            prepareEvents: { events in
                self.calls.append(.prepare)
                guard self.canPrepareEvents else { return nil }
                return {
                    self.calls.append(.post)
                    self.batches.append(events)
                    self.cursor = events.last?.location
                }
            },
            prepareKeyboardEvent: { event in { self.keyboardActions.append(event) } }
        )
    }
}
#endif
