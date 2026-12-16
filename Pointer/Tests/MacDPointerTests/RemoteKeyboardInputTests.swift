import Foundation
import Testing
@testable import MacDPointer

/// A keyboard under test: collects what it sends, and can refuse events like a busy sender does.
private final class Keyboard {
    private(set) var input: RemoteKeyboardInput
    var events: [RemoteKeyboardEvent] = []
    var refusing: (RemoteKeyboardEvent) -> Bool = { _ in false }

    init(supportsShortcuts: Bool = true) {
        input = RemoteKeyboardInput(supportsShortcuts: supportsShortcuts)
    }

    var latched: RemoteKeyModifiers { input.latchedModifiers }

    @discardableResult
    func type(_ text: String, holding held: RemoteKeyModifiers = []) -> Bool {
        input.type(text, holding: held, send: send)
    }

    @discardableResult
    func press(_ key: RemoteKey, holding held: RemoteKeyModifiers = []) -> Bool {
        input.press(key, holding: held, send: send)
    }

    func toggle(_ modifier: RemoteKeyModifiers) {
        input.toggleLatch(of: modifier)
    }

    func release() {
        input.releaseLatchedModifiers()
    }

    private func send(_ event: RemoteKeyboardEvent) -> Bool {
        guard !refusing(event) else { return false }
        events.append(event)
        return true
    }
}

struct RemoteShortcutKeyTests {
    @Test func everySupportedKeyHasOneWireCodeThatRoundTrips() throws {
        var codes = Set<UInt8>()
        let keys: [RemoteShortcutKey] = RemoteKey.allCases.map { .named($0) }
            + RemoteShortcutKey.supportedCharacters.map { .character($0) }
        for key in keys {
            let code = try #require(key.wireCode)
            #expect(codes.insert(code).inserted, "\(key)")
            #expect(RemoteShortcutKey(wireCode: code) == key)
        }
        #expect(codes.count == RemoteKey.allCases.count + RemoteShortcutKey.supportedCharacters.count)
        // Named keys stay below the space character and printable keys above it, so they never collide.
        #expect(codes.filter { $0 < 0x20 }.count == RemoteKey.allCases.count)
        #expect(codes.filter { $0 >= 0x21 }.allSatisfy { $0 <= 0x7e })
    }

    @Test func unsupportedCharactersHaveNoWireCode() {
        for scalar: Unicode.Scalar in ["A", "Z", "ñ", "é", "!", "@", "_", "+", "{", "|", ":", "\"", "<", ">", "?", "~", " ", "\n", "\u{7f}", "☕"] {
            #expect(RemoteShortcutKey.character(scalar).wireCode == nil, "\(scalar)")
        }
        for code in [UInt8(0), 11, 20, 31, 32, 0x41, 0x5a, 0x7b, 0x7e, 0x7f, 0x80, 0xff] {
            #expect(RemoteShortcutKey(wireCode: code) == nil, "\(code)")
        }
    }

    @Test func typedCharactersMapToTheKeyThatTypesThem() throws {
        for character in "abcdefghijklmnopqrstuvwxyz0123456789-=[]\\;',./`" {
            let typed = try #require(RemoteShortcutKey.typing(character), "\(character)")
            #expect(typed.key == .character(try #require(character.unicodeScalars.first)))
            #expect(typed.modifiers.isEmpty)
        }
        for character in "ABCDEFGHIJKLMNOPQRSTUVWXYZ" {
            let typed = try #require(RemoteShortcutKey.typing(character), "\(character)")
            #expect(typed.key == .character(try #require(character.lowercased().unicodeScalars.first)))
            #expect(typed.modifiers == .shift)
        }
        #expect(RemoteShortcutKey.typing(" ")?.key == .named(.space))
        #expect(RemoteShortcutKey.typing("\t")?.key == .named(.tab))
        #expect(RemoteShortcutKey.typing("\n")?.key == .named(.return))
        #expect(RemoteShortcutKey.typing("\r\n")?.key == .named(.return))
        for character: Character in ["ñ", "Ñ", "á", "É", "ü", "¿", "¡", "€", "!", "@", "#", "+", "_", "☕", "👍", "e\u{0301}", "\u{7}"] {
            #expect(RemoteShortcutKey.typing(character) == nil, "\(character)")
        }
    }

    @Test func eventsKnowWhichFormatTheyNeed() {
        #expect(!RemoteKeyboardEvent.text("a").requiresKeyboardShortcuts)
        for key in RemoteKey.allCases {
            #expect(RemoteKeyboardEvent.key(key).requiresKeyboardShortcuts == key.requiresKeyboardShortcuts)
        }
        #expect(RemoteKeyboardEvent.shortcut([.command], .character("c")).requiresKeyboardShortcuts)
        #expect(RemoteKeyboardEvent.acceptsShortcut([.command], .character("c")))
        #expect(!RemoteKeyboardEvent.acceptsShortcut([], .character("c")))
        #expect(RemoteKey.allCases.filter(\.isArrow) == [.up, .down, .left, .right])
    }
}

struct RemoteKeyboardInputTests {
    @Test func charactersGoOutAtOnceInOrderWithAccentsAndEmoji() {
        let keyboard = Keyboard()
        let typed = ["H", "o", "l", "a", " ", "ñ", "á", "é\u{0301}", "☕", "👨‍👩‍👧‍👦", "\u{FEFF}"]
        for text in typed { #expect(keyboard.type(text)) }
        #expect(keyboard.events == typed.map { .text($0) })
    }

    @Test func returnTabAndOtherControlCharactersAreTranslated() {
        let keyboard = Keyboard()
        #expect(keyboard.type("uno\ndos\r\ntres\rcuatro\tcinco\u{7}!"))
        #expect(keyboard.events == [
            .text("uno"), .key(.return), .text("dos"), .key(.return), .text("tres"), .key(.return),
            .text("cuatro"), .key(.tab), .text("cinco!"),
        ])

        keyboard.events.removeAll()
        #expect(keyboard.type(""))
        #expect(keyboard.type("\u{7}\u{1b}"))
        #expect(keyboard.events.isEmpty)
    }

    @Test func longTextIsCutBetweenCharactersAtTheMessageLimit() {
        let keyboard = Keyboard()
        let limit = RemoteKeyboardEvent.maximumTextUTF8Bytes
        // Three-byte characters never divide evenly into 1,024 bytes, and a family emoji is 25 bytes.
        let text = String(repeating: "€", count: 700) + String(repeating: "👨‍👩‍👧‍👦", count: 90) + "fin"
        #expect(keyboard.type(text))

        var pieces: [String] = []
        for event in keyboard.events {
            guard case .text(let piece) = event else { Issue.record("Expected text"); return }
            #expect(RemoteKeyboardEvent.acceptsText(piece))
            #expect(piece.utf8.count <= limit)
            pieces.append(piece)
        }
        #expect(pieces.count > 2)
        #expect(pieces.joined() == text)
        // Only the last piece may be short: each earlier one is full to within one character.
        for piece in pieces.dropLast() {
            #expect(piece.utf8.count > limit - 25)
        }
    }

    @Test func aRefusedPartStopsTheRestSoNothingArrivesOutOfOrder() {
        let keyboard = Keyboard()
        keyboard.refusing = { $0 == .key(.return) }
        #expect(!keyboard.type("uno\ndos"))
        #expect(keyboard.events == [.text("uno")])

        keyboard.refusing = { _ in true }
        #expect(!keyboard.type("x"))
        #expect(!keyboard.press(.left))
        #expect(keyboard.events == [.text("uno")])
    }

    @Test func plainKeysGoOutAsKeys() {
        let keyboard = Keyboard()
        for key in RemoteKey.allCases { #expect(keyboard.press(key)) }
        #expect(keyboard.events == RemoteKey.allCases.map { .key($0) })
    }

    @Test func aLatchedModifierTurnsTheNextKeyIntoAShortcutAndThenReleases() {
        let keyboard = Keyboard()
        keyboard.toggle(.command)
        #expect(keyboard.latched == .command)
        #expect(keyboard.type("c"))
        #expect(keyboard.latched.isEmpty)
        #expect(keyboard.type("v"))
        #expect(keyboard.events == [.shortcut([.command], .character("c")), .text("v")])

        keyboard.events.removeAll()
        keyboard.toggle(.option)
        #expect(keyboard.press(.left))
        keyboard.toggle(.command)
        #expect(keyboard.press(.tab))
        keyboard.toggle(.command)
        #expect(keyboard.type(" "))
        keyboard.toggle(.control)
        #expect(keyboard.type("\n"))
        keyboard.toggle(.command)
        #expect(keyboard.press(.delete))
        keyboard.toggle(.command)
        #expect(keyboard.type("\t"))
        #expect(keyboard.events == [
            .shortcut([.option], .named(.left)), .shortcut([.command], .named(.tab)),
            .shortcut([.command], .named(.space)), .shortcut([.control], .named(.return)),
            .shortcut([.command], .named(.delete)), .shortcut([.command], .named(.tab)),
        ])
        #expect(keyboard.latched.isEmpty)
    }

    @Test func modifiersCombineAndToggleOff() {
        let keyboard = Keyboard()
        for modifier in [RemoteKeyModifiers.command, .shift, .option, .control] { keyboard.toggle(modifier) }
        #expect(keyboard.latched == .all)
        keyboard.toggle(.option)
        keyboard.toggle(.control)
        #expect(keyboard.latched == [.command, .shift])
        #expect(keyboard.type("z"))
        #expect(keyboard.events == [.shortcut([.command, .shift], .character("z"))])

        keyboard.toggle(.command)
        keyboard.toggle(.command)
        #expect(keyboard.latched.isEmpty)
        keyboard.toggle(.option)
        keyboard.release()
        #expect(keyboard.latched.isEmpty)
        // Only a single known modifier can be toggled.
        keyboard.toggle([])
        keyboard.toggle([.command, .option])
        keyboard.toggle(RemoteKeyModifiers(rawValue: 0x40))
        #expect(keyboard.latched.isEmpty)
    }

    @Test func aCapitalLetterWithAModifierAddsShift() {
        let keyboard = Keyboard()
        keyboard.toggle(.command)
        #expect(keyboard.type("S"))
        keyboard.toggle(.shift)
        keyboard.toggle(.command)
        #expect(keyboard.type("S"))
        #expect(keyboard.events == [
            .shortcut([.command, .shift], .character("s")), .shortcut([.command, .shift], .character("s")),
        ])
    }

    @Test func modifiersHeldOnAHardwareKeyboardJoinTheLatchedOnesForOneKey() {
        let keyboard = Keyboard()
        #expect(keyboard.type("c", holding: .command))
        #expect(keyboard.press(.left, holding: [.option, .shift]))
        #expect(keyboard.press(.tab, holding: .shift))
        #expect(keyboard.type("\n", holding: .command))
        #expect(keyboard.type(" ", holding: .command))
        #expect(keyboard.type("Z", holding: .command))
        keyboard.toggle(.control)
        #expect(keyboard.type("a", holding: .command))
        #expect(keyboard.latched.isEmpty)
        #expect(keyboard.events == [
            .shortcut([.command], .character("c")), .shortcut([.option, .shift], .named(.left)),
            .shortcut([.shift], .named(.tab)), .shortcut([.command], .named(.return)),
            .shortcut([.command], .named(.space)), .shortcut([.command, .shift], .character("z")),
            .shortcut([.control, .command], .character("a")),
        ])

        // Held modifiers are for that one key only: they never latch, and a refusal changes nothing.
        keyboard.events.removeAll()
        keyboard.refusing = { _ in true }
        #expect(!keyboard.type("c", holding: .command))
        #expect(keyboard.latched.isEmpty)
        keyboard.refusing = { _ in false }
        #expect(keyboard.type("c"))
        #expect(keyboard.events == [.text("c")])

        // Text that is not a single key cannot carry a modifier.
        #expect(!keyboard.type("ab", holding: .command))
        #expect(!keyboard.type("ñ", holding: .command))
        #expect(keyboard.events == [.text("c")])
    }

    @Test func aMacWithoutShortcutsRefusesHeldModifiers() {
        let keyboard = Keyboard(supportsShortcuts: false)
        #expect(!keyboard.type("c", holding: .command))
        #expect(!keyboard.press(.left, holding: .shift))
        #expect(keyboard.press(.left))
        #expect(keyboard.events == [.key(.left)])
    }

    @Test func aKeyThatCannotBeAShortcutOrWasRefusedKeepsTheLatch() {
        let keyboard = Keyboard()
        keyboard.toggle(.command)
        // Characters no key types, text longer than one key, and a refusal from a busy sender.
        for text in ["ñ", "é", "☕", "!", "hola", "ab", "a\nb", "\n\n"] {
            #expect(!keyboard.type(text), "\(text)")
            #expect(keyboard.latched == .command)
        }
        keyboard.refusing = { _ in true }
        #expect(!keyboard.type("c"))
        #expect(!keyboard.press(.right))
        #expect(keyboard.latched == .command)
        #expect(keyboard.events.isEmpty)

        keyboard.refusing = { _ in false }
        #expect(keyboard.type("c"))
        #expect(keyboard.latched.isEmpty)
        #expect(keyboard.events == [.shortcut([.command], .character("c"))])
    }

    @Test func aMacWithoutShortcutsGetsOnlyTheKeysItUnderstands() {
        let keyboard = Keyboard(supportsShortcuts: false)
        for modifier in [RemoteKeyModifiers.command, .option, .control, .shift] { keyboard.toggle(modifier) }
        #expect(keyboard.latched.isEmpty)

        #expect(keyboard.type("Mañana ☕\n"))
        let basicKeys = RemoteKey.allCases.filter { !$0.requiresKeyboardShortcuts }
        for key in basicKeys { #expect(keyboard.press(key)) }
        let sent = keyboard.events
        #expect(sent == [.text("Mañana ☕"), .key(.return)] + basicKeys.map { .key($0) })

        for key in RemoteKey.allCases where key.requiresKeyboardShortcuts {
            #expect(!keyboard.press(key))
        }
        #expect(!keyboard.type("\t"))
        #expect(!keyboard.type("uno\tdos"))
        #expect(keyboard.events == sent + [.text("uno")])
    }

    @Test func everyEventTheInputProducesIsValidForItsFormat() throws {
        let keyboard = Keyboard()
        keyboard.type("Hola, ¿qué tal? 🙂\n\tfin")
        for modifier in [RemoteKeyModifiers.command, .option, .control, .shift] {
            keyboard.toggle(modifier)
            keyboard.type("a")
            keyboard.toggle(modifier)
            keyboard.press(.right)
        }
        #expect(keyboard.events.count == 4 + 8)
        for event in keyboard.events {
            let message = PointerControlMessage.keyboard(event)
            let frame = try PointerControlPacket.encode(message, format: .keyboardShortcuts)
            #expect(try PointerControlPacket.decode(frame, format: .keyboardShortcuts) == message)
        }
    }
}
