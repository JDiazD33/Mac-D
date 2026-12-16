import Foundation

/// A complete key press on the Mac, without modifiers.
///
/// The raw values are the wire codes of the key message. Keys up to `right` belong to the extended
/// format. The keys after them only travel on a stream that negotiated keyboard shortcuts, so a peer
/// that predates them never receives a code it cannot decode.
public enum RemoteKey: UInt8, CaseIterable, Sendable {
    case `return` = 1
    case delete = 2
    case up = 3
    case down = 4
    case left = 5
    case right = 6
    case tab = 7
    case escape = 8
    case forwardDelete = 9
    case space = 10

    /// True for the keys that only `PointerControlFormat.keyboardShortcuts` can carry.
    public var requiresKeyboardShortcuts: Bool { rawValue > Self.right.rawValue }

    public var isArrow: Bool {
        switch self {
        case .up, .down, .left, .right: true
        default: false
        }
    }
}

/// The modifier keys held while a shortcut key is pressed. The raw value is the wire bit mask.
public struct RemoteKeyModifiers: OptionSet, Hashable, Sendable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let command = RemoteKeyModifiers(rawValue: 1 << 0)
    public static let option = RemoteKeyModifiers(rawValue: 1 << 1)
    public static let control = RemoteKeyModifiers(rawValue: 1 << 2)
    public static let shift = RemoteKeyModifiers(rawValue: 1 << 3)

    public static let all: RemoteKeyModifiers = [.command, .option, .control, .shift]
}

/// The key a shortcut presses.
public enum RemoteShortcutKey: Hashable, Sendable {
    /// A key that every keyboard has, such as an arrow, Tab or Space.
    case named(RemoteKey)
    /// A printable key, named by the unshifted character it types: `a` to `z`, `0` to `9` and
    /// ``-=[]\;',./` ``. The Mac finds the physical key that types it with its own layout.
    case character(Unicode.Scalar)

    public static let supportedCharacters: Set<Unicode.Scalar> = {
        var scalars = Set<Unicode.Scalar>()
        for range in [UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9")] {
            for code in range { scalars.insert(Unicode.Scalar(code)) }
        }
        for character in "-=[]\\;',./`".unicodeScalars { scalars.insert(character) }
        return scalars
    }()

    /// The shortcut key, and the modifiers it implies, for one character typed on the iPhone keyboard.
    /// A capital letter implies Shift. Characters that no shortcut key types, such as `ñ`, return nil.
    public static func typing(_ character: Character) -> (key: RemoteShortcutKey, modifiers: RemoteKeyModifiers)? {
        switch character {
        case " ": return (.named(.space), [])
        case "\t": return (.named(.tab), [])
        case "\n", "\r", "\r\n": return (.named(.return), [])
        default: break
        }
        guard character.isASCII, character.unicodeScalars.count == 1, let scalar = character.unicodeScalars.first else {
            return nil
        }
        if character.isUppercase, let lowercase = character.lowercased().unicodeScalars.first,
           supportedCharacters.contains(lowercase) {
            return (.character(lowercase), .shift)
        }
        return supportedCharacters.contains(scalar) ? (.character(scalar), []) : nil
    }

    var isSupported: Bool {
        switch self {
        case .named: true
        case .character(let scalar): Self.supportedCharacters.contains(scalar)
        }
    }

    /// Named keys keep their `RemoteKey` code, which is below 32. Characters use their ASCII code.
    var wireCode: UInt8? {
        switch self {
        case .named(let key): key.rawValue
        case .character(let scalar): isSupported ? UInt8(truncatingIfNeeded: scalar.value) : nil
        }
    }

    init?(wireCode: UInt8) {
        if let key = RemoteKey(rawValue: wireCode) {
            self = .named(key)
        } else if wireCode >= 0x21, wireCode <= 0x7e, Self.supportedCharacters.contains(Unicode.Scalar(wireCode)) {
            self = .character(Unicode.Scalar(wireCode))
        } else {
            return nil
        }
    }
}

public enum RemoteKeyboardEvent: Equatable, Sendable {
    /// Characters the iPhone keyboard committed, in the order they were typed.
    case text(String)
    /// A key pressed on its own.
    case key(RemoteKey)
    /// A key pressed while modifier keys are held, such as ⌘C or ⌥←. Needs `PointerControlFormat.keyboardShortcuts`.
    case shortcut(RemoteKeyModifiers, RemoteShortcutKey)

    /// App Exposé for the frontmost Mac app, shared by the menu and the trackpad.
    public static let appWindows = Self.shortcut(.control, .named(.down))

    public static let maximumTextUTF8Bytes = 1_024

    public static func acceptsText(_ text: String) -> Bool {
        (1...maximumTextUTF8Bytes).contains(text.utf8.count)
            && text.unicodeScalars.allSatisfy { $0.properties.generalCategory != .control }
    }

    /// A shortcut holds at least one modifier and names a key that has a wire code.
    public static func acceptsShortcut(_ modifiers: RemoteKeyModifiers, _ key: RemoteShortcutKey) -> Bool {
        !modifiers.isEmpty && RemoteKeyModifiers.all.isSuperset(of: modifiers) && key.isSupported
    }

    /// True when only a stream with the keyboard shortcut format can carry the event.
    public var requiresKeyboardShortcuts: Bool {
        switch self {
        case .text: false
        case .key(let key): key.requiresKeyboardShortcuts
        case .shortcut: true
        }
    }
}
