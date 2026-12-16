import Foundation

/// Turns what the iPhone keyboard reports into keyboard events for the Mac, and keeps the sticky modifiers.
///
/// Every committed character goes out at once. A modifier tapped on the accessory bar is latched for the
/// next key: that key leaves as one shortcut, and the latch is released only after the send succeeded, so a
/// refused key never loses it.
public struct RemoteKeyboardInput: Equatable, Sendable {
    /// Delivers one event and reports whether it was accepted, for example by `PointerControlSender`.
    public typealias Send = (RemoteKeyboardEvent) -> Bool

    /// False for a Mac that negotiated an older format: modifiers, Tab and Escape are then unavailable.
    public let supportsShortcuts: Bool
    public private(set) var latchedModifiers: RemoteKeyModifiers = []

    public init(supportsShortcuts: Bool) {
        self.supportsShortcuts = supportsShortcuts
    }

    /// Latches or releases one modifier for the next key. Ignored when the Mac takes no shortcuts.
    public mutating func toggleLatch(of modifier: RemoteKeyModifiers) {
        guard supportsShortcuts, RemoteKeyModifiers.all.contains(modifier), modifier.rawValue.nonzeroBitCount == 1 else {
            return
        }
        latchedModifiers.formSymmetricDifference(modifier)
    }

    public mutating func releaseLatchedModifiers() {
        latchedModifiers = []
    }

    /// Sends text the iPhone keyboard committed. Returns false when any part was refused, and then stops,
    /// so the Mac never receives a later part without the earlier one.
    ///
    /// Line breaks become Return and tabs become Tab. Other control characters are dropped. Text longer than
    /// one message is cut between characters. With a modifier latched, or `held` by a hardware keyboard, the
    /// text must be a single key, and it leaves as a shortcut.
    @discardableResult
    public mutating func type(_ text: String, holding held: RemoteKeyModifiers = [], send: Send) -> Bool {
        let pieces = Self.pieces(of: text)
        guard !pieces.isEmpty else { return true }

        let modifiers = latchedModifiers.union(held)
        if modifiers.isEmpty {
            for piece in pieces {
                switch piece {
                case .key(let key):
                    guard press(key, send: send) else { return false }
                case .text(let run):
                    for chunk in Self.chunks(of: run) {
                        guard send(.text(chunk)) else { return false }
                    }
                }
            }
            return true
        }

        guard pieces.count == 1 else { return false }
        switch pieces[0] {
        case .key(let key):
            return press(key, holding: held, send: send)
        case .text(let run):
            guard run.count == 1, let character = run.first, let typed = RemoteShortcutKey.typing(character) else { return false }
            return sendShortcut(typed.key, modifiers: modifiers.union(typed.modifiers), send: send)
        }
    }

    /// Sends a key from the accessory bar or the system keyboard, such as an arrow, Tab or Delete.
    /// With a modifier latched, or `held`, it leaves as a shortcut. Keys that need shortcuts are refused
    /// when the Mac has none.
    @discardableResult
    public mutating func press(_ key: RemoteKey, holding held: RemoteKeyModifiers = [], send: Send) -> Bool {
        if key.requiresKeyboardShortcuts, !supportsShortcuts { return false }
        let modifiers = latchedModifiers.union(held)
        guard !modifiers.isEmpty else { return send(.key(key)) }
        return sendShortcut(.named(key), modifiers: modifiers, send: send)
    }

    /// The latch is released only once the Mac took the shortcut.
    private mutating func sendShortcut(_ key: RemoteShortcutKey, modifiers: RemoteKeyModifiers, send: Send) -> Bool {
        guard supportsShortcuts, send(.shortcut(modifiers, key)) else { return false }
        latchedModifiers = []
        return true
    }

    enum Piece: Equatable {
        case text(String)
        case key(RemoteKey)
    }

    static func pieces(of text: String) -> [Piece] {
        var pieces: [Piece] = []
        var run = ""
        for character in text {
            switch character {
            case "\n", "\r", "\r\n", "\t":
                if !run.isEmpty { pieces.append(.text(run)) }
                run = ""
                pieces.append(.key(character == "\t" ? .tab : .return))
            default:
                // A control character cannot be sent as text, and has no key.
                if !character.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) {
                    run.append(character)
                }
            }
        }
        if !run.isEmpty { pieces.append(.text(run)) }
        return pieces
    }

    /// Splits text into messages of at most `RemoteKeyboardEvent.maximumTextUTF8Bytes` bytes, never inside a character.
    static func chunks(of text: String) -> [String] {
        var chunks: [String] = []
        var chunk = ""
        var size = 0
        for character in text {
            let characterSize = character.utf8.count
            if size + characterSize > RemoteKeyboardEvent.maximumTextUTF8Bytes, !chunk.isEmpty {
                chunks.append(chunk)
                chunk = ""
                size = 0
            }
            chunk.append(character)
            size += characterSize
        }
        if !chunk.isEmpty { chunks.append(chunk) }
        return chunks
    }
}
