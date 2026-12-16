import Foundation
import MacDPointer
import Testing

struct PointerControlPacketTests {
    @Test func matchesVersionOneBytesAndRoundTripsAllKinds() throws {
        let messages: [(PointerControlMessage, Data)] = [
            (.firstPresentation, Data([1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])),
            (.input(.move(dx: 1.5, dy: -2.25)), Data([
                1, 2, 0, 0, 0, 0, 0x01, 0x80, 0xff, 0xff, 0xfd, 0xc0,
            ])),
            (.input(.click), Data([1, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])),
            (.input(.doubleClick), Data([1, 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])),
        ]

        for (message, expected) in messages {
            let packet = try PointerControlPacket.encode(message)
            #expect(packet.count == PointerControlPacket.size)
            #expect(packet == expected)

            let storage = Data([0xaa, 0xbb, 0xcc]) + packet + Data([0xdd])
            let slice = storage[3..<(3 + packet.count)]
            #expect(slice.startIndex == 3)
            #expect(try PointerControlPacket.decode(slice) == message)
        }
    }

    @Test func roundsMotionAndAcceptsTheInclusiveLimit() throws {
        let fractional = try PointerControlPacket.encode(.input(.move(dx: 1 / 512, dy: -1 / 512)))
        #expect(try PointerControlPacket.decode(fractional) == .input(.move(dx: 1 / 256, dy: -1 / 256)))

        let limit = PointerControlPacket.maximumDelta
        let extreme = PointerControlMessage.input(.move(dx: -limit, dy: limit))
        let packet = try PointerControlPacket.encode(extreme)
        #expect(try PointerControlPacket.decode(packet) == extreme)
    }

    @Test func rejectsNonfiniteAndOutOfRangeMotion() throws {
        let limit = PointerControlPacket.maximumDelta
        for value in [Double.nan, Double.infinity, -Double.infinity, limit.nextUp, -limit.nextUp] {
            #expect(throws: PointerControlPacket.Failure.invalidDelta) {
                _ = try PointerControlPacket.encode(.input(.move(dx: value, dy: 0)))
            }
            #expect(throws: PointerControlPacket.Failure.invalidDelta) {
                _ = try PointerControlPacket.encode(.input(.move(dx: 0, dy: value)))
            }
        }

        for invalid in [
            Data([1, 2, 0, 0, 0, 0x10, 0, 1, 0, 0, 0, 0]),
            Data([1, 2, 0, 0, 0, 0, 0, 0, 0xff, 0xef, 0xff, 0xff]),
            Data([1, 2, 0, 0, 0x80, 0, 0, 0, 0, 0, 0, 0]),
        ] {
            #expect(throws: PointerControlPacket.Failure.invalidDelta) {
                _ = try PointerControlPacket.decode(invalid)
            }
        }
    }

    @Test func rejectsInvalidLengthAndVersion() throws {
        let packet = try PointerControlPacket.encode(.firstPresentation)
        for invalid in [Data(), packet.dropLast(), packet + Data([0])] {
            #expect(throws: PointerControlPacket.Failure.invalidSize) {
                _ = try PointerControlPacket.decode(invalid)
            }
        }

        var unsupported = packet
        unsupported[0] = 2
        #expect(throws: PointerControlPacket.Failure.unsupportedVersion(2)) {
            _ = try PointerControlPacket.decode(unsupported)
        }
    }

    @Test func rejectsUnknownKindsAndNonzeroUnusedFields() throws {
        let packet = try PointerControlPacket.encode(.firstPresentation)
        for (offset, value): (Int, UInt8) in [(1, 0), (1, 0x81), (2, 1), (3, 1)] {
            var invalid = packet
            invalid[offset] = value
            #expect(throws: PointerControlPacket.Failure.invalidHeader) {
                _ = try PointerControlPacket.decode(invalid)
            }
        }

        for message in [PointerControlMessage.firstPresentation, .input(.click), .input(.doubleClick)] {
            let packet = try PointerControlPacket.encode(message)
            for offset in [7, 11] {
                var invalid = packet
                invalid[offset] = 1
                #expect(throws: PointerControlPacket.Failure.invalidHeader) {
                    _ = try PointerControlPacket.decode(invalid)
                }
            }
        }
    }

    @Test func extendedFramesRoundTripCoordinatesAndComposedText() throws {
        let position = try #require(PointerPosition(x: 0.25, y: 1))
        let messages: [PointerControlMessage] = [
            .firstPresentation,
            .input(.move(dx: 1.5, dy: -2.25)),
            .input(.doubleClick),
            .directClick(position),
            .keyboard(.text("\u{FEFF}Mañana, café ☕ 👨‍👩‍👧‍👦")),
            .keyboard(.text(String(repeating: "x", count: RemoteKeyboardEvent.maximumTextUTF8Bytes))),
        ] + RemoteKey.allCases.filter { !$0.requiresKeyboardShortcuts }.map { .keyboard(.key($0)) }

        for message in messages {
            let frame = try PointerControlPacket.encode(message, format: .extended)
            let storage = Data([0xaa]) + frame + Data([0xbb])
            let decoded = try PointerControlPacket.decode(storage[1...frame.count], format: .extended)
            #expect(decoded == message)
            if case .keyboard(.text(let actual)) = decoded, case .keyboard(.text(let original)) = message {
                #expect(Data(actual.utf8) == Data(original.utf8))
            }
        }

        #expect(throws: PointerControlPacket.Failure.unsupportedMessage) {
            _ = try PointerControlPacket.encode(.directClick(position))
        }
    }

    @Test func extendedFramesRejectInvalidCoordinatesKeysAndText() throws {
        var invalidPosition = Data([2, 2, 0, 16])
        withUnsafeBytes(of: Double.nan.bitPattern.bigEndian) { invalidPosition.append(contentsOf: $0) }
        invalidPosition.append(Data(repeating: 0, count: 8))
        #expect(throws: PointerControlPacket.Failure.invalidPosition) {
            _ = try PointerControlPacket.decode(invalidPosition, format: .extended)
        }
        #expect(throws: PointerControlPacket.Failure.invalidHeader) {
            _ = try PointerControlPacket.decode(Data([2, 4, 0, 1, 255]), format: .extended)
        }
        #expect(throws: PointerControlPacket.Failure.invalidText) {
            _ = try PointerControlPacket.decode(Data([2, 3, 0, 1, 255]), format: .extended)
        }

        for text in ["", "un salto\nde línea", String(repeating: "é", count: 513)] {
            #expect(throws: PointerControlPacket.Failure.invalidText) {
                _ = try PointerControlPacket.encode(.keyboard(.text(text)), format: .extended)
            }
        }
    }

    @Test func keyboardShortcutFramesMatchTheDocumentedBytes() throws {
        let frames: [(PointerControlMessage, [UInt8])] = [
            // Version 4, kind 4 (key), two-byte size 1, then the key code.
            (.keyboard(.key(.tab)), [4, 4, 0, 1, 7]),
            (.keyboard(.key(.escape)), [4, 4, 0, 1, 8]),
            (.keyboard(.key(.forwardDelete)), [4, 4, 0, 1, 9]),
            (.keyboard(.key(.space)), [4, 4, 0, 1, 10]),
            (.keyboard(.key(.return)), [4, 4, 0, 1, 1]),
            // Version 4, kind 9 (shortcut), size 2, modifier bits (⌘ 1, ⌥ 2, ⌃ 4, ⇧ 8), then the key code.
            (.keyboard(.shortcut([.command], .character("c"))), [4, 9, 0, 2, 0b0001, 0x63]),
            (.keyboard(.shortcut([.command, .shift], .character("z"))), [4, 9, 0, 2, 0b1001, 0x7a]),
            (.keyboard(.shortcut([.option], .named(.left))), [4, 9, 0, 2, 0b0010, 5]),
            (.keyboard(.shortcut([.control, .option, .shift, .command], .named(.tab))), [4, 9, 0, 2, 0b1111, 7]),
            (.keyboard(.shortcut([.command], .character("`"))), [4, 9, 0, 2, 0b0001, 0x60]),
            (.keyboard(.text("é")), [4, 3, 0, 2, 0xc3, 0xa9]),
            (.firstPresentation, [4, 1, 0, 12, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]),
        ]
        for (message, bytes) in frames {
            let frame = try PointerControlPacket.encode(message, format: .keyboardShortcuts)
            #expect(Array(frame) == bytes)
            let storage = Data([0xaa, 0xbb]) + frame + Data([0xcc])
            #expect(try PointerControlPacket.decode(storage[2..<(2 + frame.count)], format: .keyboardShortcuts) == message)
        }
    }

    @Test func shortcutFramesRoundTripEveryModifierCombinationAndKey() throws {
        let keys: [RemoteShortcutKey] = RemoteKey.allCases.map { .named($0) }
            + RemoteShortcutKey.supportedCharacters.sorted().map { .character($0) }
        #expect(keys.count == RemoteKey.allCases.count + 26 + 10 + 11)
        for bits in UInt8(1)...15 {
            let modifiers = RemoteKeyModifiers(rawValue: bits)
            for key in keys {
                let message = PointerControlMessage.keyboard(.shortcut(modifiers, key))
                let frame = try PointerControlPacket.encode(message, format: .keyboardShortcuts)
                #expect(frame.count == 6)
                #expect(try PointerControlPacket.decode(frame, format: .keyboardShortcuts) == message)
            }
        }
    }

    @Test func shortcutsWithoutModifiersOrWithUnsupportedKeysAreInvalid() throws {
        let invalid: [RemoteKeyboardEvent] = [
            .shortcut([], .character("c")),
            .shortcut([], .named(.left)),
            .shortcut(RemoteKeyModifiers(rawValue: 0b1_0001), .character("c")),
            .shortcut(RemoteKeyModifiers(rawValue: 0x80), .named(.tab)),
            .shortcut([.command], .character("C")),
            .shortcut([.command], .character("ñ")),
            .shortcut([.command], .character(" ")),
            .shortcut([.command], .character("\u{7f}")),
            .shortcut([.command], .character("\n")),
        ]
        for event in invalid {
            guard case .shortcut(let modifiers, let key) = event else { continue }
            #expect(!RemoteKeyboardEvent.acceptsShortcut(modifiers, key))
            #expect(throws: PointerControlPacket.Failure.invalidShortcut) {
                _ = try PointerControlPacket.encode(.keyboard(event), format: .keyboardShortcuts)
            }
        }

        // Modifier byte then key byte. Zero or reserved modifier bits, and key codes that name nothing.
        let payloads: [[UInt8]] = [
            [0, 0x63], [0b1_0000, 0x63], [0xff, 0x63], [0b0001, 0], [0b0001, 11], [0b0001, 31], [0b0001, 32],
            [0b0001, 0x20], [0b0001, 0x41], [0b0001, 0x5a], [0b0001, 0x7b], [0b0001, 0x7e], [0b0001, 0x7f], [0b0001, 0xff],
        ]
        for payload in payloads {
            #expect(throws: PointerControlPacket.Failure.invalidShortcut, "\(payload)") {
                _ = try PointerControlPacket.decode(Data([4, 9, 0, 2]) + Data(payload), format: .keyboardShortcuts)
            }
        }
        for size in [0, 1, 3] {
            #expect(throws: PointerControlPacket.Failure.invalidSize) {
                _ = try PointerControlPacket.decode(
                    Data([4, 9, 0, UInt8(size)]) + Data(repeating: 1, count: size), format: .keyboardShortcuts
                )
            }
        }
    }

    @Test func versionFourDecodesOnlyDefinedKeyCodes() throws {
        for code: UInt8 in 11...255 {
            #expect(throws: PointerControlPacket.Failure.invalidHeader) {
                _ = try PointerControlPacket.decode(Data([4, 4, 0, 1, code]), format: .keyboardShortcuts)
            }
        }
        #expect(throws: PointerControlPacket.Failure.invalidHeader) {
            _ = try PointerControlPacket.decode(Data([4, 4, 0, 1, 0]), format: .keyboardShortcuts)
        }
        // Kind 10 does not exist yet.
        #expect(throws: PointerControlPacket.Failure.invalidHeader) {
            _ = try PointerControlPacket.decode(Data([4, 10, 0, 2, 1, 0x63]), format: .keyboardShortcuts)
        }
    }

    @Test func olderFormatsNeverCarryTheKeysAndShortcutsOfNewerOnes() throws {
        let newKeys = RemoteKey.allCases.filter(\.requiresKeyboardShortcuts)
        #expect(newKeys == [.tab, .escape, .forwardDelete, .space])
        let newMessages: [PointerControlMessage] = newKeys.map { .keyboard(.key($0)) }
            + [.keyboard(.shortcut([.command], .character("c"))), .keyboard(.shortcut([.option], .named(.left)))]

        for format in [PointerControlFormat.legacy, .extended, .continuousTouch] {
            for message in newMessages {
                #expect(throws: PointerControlPacket.Failure.unsupportedMessage) {
                    _ = try PointerControlPacket.encode(message, format: format)
                }
            }
        }
        // A peer that negotiated version 2 or 3 treats the new codes as a malformed stream.
        for (format, version) in [(PointerControlFormat.extended, UInt8(2)), (.continuousTouch, 3)] {
            for key in newKeys {
                #expect(throws: PointerControlPacket.Failure.invalidHeader) {
                    _ = try PointerControlPacket.decode(Data([version, 4, 0, 1, key.rawValue]), format: format)
                }
            }
            #expect(throws: PointerControlPacket.Failure.invalidHeader) {
                _ = try PointerControlPacket.decode(Data([version, 9, 0, 2, 1, 0x63]), format: format)
            }
        }
        // The keys of the extended format still work everywhere that format is spoken.
        for format in [PointerControlFormat.extended, .continuousTouch, .keyboardShortcuts] {
            for key in RemoteKey.allCases where !key.requiresKeyboardShortcuts {
                let message = PointerControlMessage.keyboard(.key(key))
                #expect(try PointerControlPacket.decode(PointerControlPacket.encode(message, format: format), format: format) == message)
            }
        }
    }

    @Test func formatsPermitExactlyTheMessagesTheyIntroduced() throws {
        let position = try #require(PointerPosition(x: 0.5, y: 0.5))
        let order = PointerControlFormat.allCases
        #expect(order == [.legacy, .extended, .continuousTouch, .keyboardShortcuts])
        let introduced: [(PointerControlMessage, PointerControlFormat)] = [
            (.firstPresentation, .legacy),
            (.input(.move(dx: 1, dy: 2)), .legacy),
            (.input(.doubleClick), .legacy),
            (.directClick(position), .extended),
            (.keyboard(.text("Mañana")), .extended),
            (.keyboard(.key(.return)), .extended),
            (.keyboard(.key(.delete)), .extended),
            (.keyboard(.key(.left)), .extended),
            (.directTouch(.began, position), .continuousTouch),
            (.directTouch(.cancelled, position), .continuousTouch),
            (.keyboard(.key(.tab)), .keyboardShortcuts),
            (.keyboard(.key(.escape)), .keyboardShortcuts),
            (.keyboard(.key(.forwardDelete)), .keyboardShortcuts),
            (.keyboard(.key(.space)), .keyboardShortcuts),
            (.keyboard(.shortcut([.command], .character("v"))), .keyboardShortcuts),
        ]
        for (message, minimum) in introduced {
            for sender in order {
                let available = try #require(order.firstIndex(of: sender)) >= #require(order.firstIndex(of: minimum))
                guard available else {
                    #expect(throws: PointerControlPacket.Failure.unsupportedMessage) {
                        _ = try PointerControlPacket.encode(message, format: sender)
                    }
                    continue
                }
                let frame = try PointerControlPacket.encode(message, format: sender)
                #expect(try PointerControlPacket.decode(frame, format: sender) == message)
                // A receiver that negotiated a different version never decodes the frame.
                for receiver in order where receiver != sender {
                    #expect(throws: PointerControlPacket.Failure.self) {
                        _ = try PointerControlPacket.decode(frame, format: receiver)
                    }
                }
            }
        }

        #expect(PointerControlFormat.legacy.supportsExtendedInput == false)
        #expect(order.dropFirst().allSatisfy { $0.supportsExtendedInput })
        #expect(order.map(\.supportsContinuousTouch) == [false, false, true, true])
        #expect(order.map(\.supportsKeyboardShortcuts) == [false, false, false, true])
    }

    @Test func versionFourKeepsDirectTouchAndComposedText() throws {
        let position = try #require(PointerPosition(x: 0.1, y: 0.9))
        for message in [PointerControlMessage.directTouch(.began, position), .directTouch(.moved, position),
                        .directTouch(.ended, position), .directTouch(.cancelled, position), .directClick(position)] {
            let frame = try PointerControlPacket.encode(message, format: .keyboardShortcuts)
            #expect(frame[0] == 4)
            #expect(try PointerControlPacket.decode(frame, format: .keyboardShortcuts) == message)
        }
        let text = PointerControlMessage.keyboard(.text("\u{FEFF}Mañana, café ☕ 👨‍👩‍👧‍👦"))
        #expect(try PointerControlPacket.decode(
            PointerControlPacket.encode(text, format: .keyboardShortcuts), format: .keyboardShortcuts
        ) == text)
    }
}
