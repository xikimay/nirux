import AppKit

/// A key equivalent the way AppKit matches it: an uppercase key implies
/// Shift, so the key is stored lowercased with Shift added to the modifiers.
struct KeyChord: Hashable, Sendable {
    let key: String
    let modifiers: NSEvent.ModifierFlags

    init(_ key: String, _ modifiers: NSEvent.ModifierFlags = .command) {
        let lowercased = key.lowercased()
        var modifiers = modifiers.intersection([.command, .option, .control, .shift])
        if lowercased != key { modifiers.insert(.shift) }
        self.key = lowercased
        self.modifiers = modifiers
    }

    /// macOS menu order: ⌃ ⌥ ⇧ ⌘, then the key.
    var display: String {
        var result = ""
        if modifiers.contains(.control) { result += "\u{2303}" }
        if modifiers.contains(.option) { result += "\u{2325}" }
        if modifiers.contains(.shift) { result += "\u{21E7}" }
        if modifiers.contains(.command) { result += "\u{2318}" }
        return result + key.uppercased()
    }

    // Written out because NSEvent.ModifierFlags is Equatable but not Hashable.
    static func == (lhs: KeyChord, rhs: KeyChord) -> Bool {
        lhs.key == rhs.key && lhs.modifiers.rawValue == rhs.modifiers.rawValue
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(key)
        hasher.combine(modifiers.rawValue)
    }

    /// `event` types it: its modifiers, and its key as the layout types it
    /// without them (`-` for Control+Shift+Minus).
    func matches(_ event: NSEvent) -> Bool {
        event.modifierFlags.intersection([.command, .option, .control, .shift]) == modifiers
            && event.characters(byApplyingModifiers: [])?.lowercased() == key
    }
}

/// Chords that the menu bar binds and the command palette displays. Palette
/// rows can only show a case of this enum, and a test checks every case is
/// bound in the menu, so a row never advertises a chord that does nothing.
enum NiruxShortcuts: CaseIterable {
    case commandPalette
    /// In an editor column Monaco keeps ⌘P for its file picker, so ⇧⌘P
    /// (VS Code's palette chord) reaches the palette there.
    case commandPaletteAlternate
    case newTerminal
    case newWorkspace
    case openBrowser
    case closeColumn
    case cycleWidth
    case webInspector
    case searchWorkspace
    case searchEverywhere
    case toggleEditorDiff
    /// The front editor column up over the row, or back down as it was.
    case frontEditor
    case toggleSidebar
    case nextWaitingAgent
    case product
    case board
    case knowledge
    /// The active space's Lead (docs/design/spaces.md, "The Lead"). Not ⌘0: the
    /// editor's bridge keeps it for resetting the font size.
    case lead
    /// The Usage window: where the tokens went.
    case usage
    case settings

    var chord: KeyChord {
        switch self {
        case .commandPalette: KeyChord("p")
        case .commandPaletteAlternate: KeyChord("p", [.command, .shift])
        case .newTerminal: KeyChord("t")
        case .newWorkspace: KeyChord("n")
        case .openBrowser: KeyChord("b")
        case .closeColumn: KeyChord("w")
        case .cycleWidth: KeyChord("e")
        case .webInspector: KeyChord("i", [.command, .option])
        case .searchWorkspace: KeyChord("f", [.command, .shift])
        case .searchEverywhere: KeyChord("f", [.command, .option])
        case .toggleEditorDiff: KeyChord("d", [.command, .shift])
        case .frontEditor: KeyChord("y")
        case .toggleSidebar: KeyChord("s", [.command, .control])
        case .nextWaitingAgent: KeyChord("j")
        case .product: KeyChord("p", [.command, .control])
        case .board: KeyChord("b", [.command, .control])
        case .knowledge: KeyChord("k", [.command, .control])
        case .lead: KeyChord("l", [.command, .control])
        case .usage: KeyChord("u", [.command, .shift])
        case .settings: KeyChord(",")
        }
    }

    /// The new-task buttons' tooltips.
    static let newWorkspaceDisplay = newWorkspace.chord.display

    /// The front editor's history, while it has the keyboard. Not in the
    /// menu, which would take them from terminals (readline's undo) and pages.
    static let editorBack = KeyChord("-", .control)
    static let editorForward = KeyChord("-", [.control, .shift])
}
