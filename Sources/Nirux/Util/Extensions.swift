import AppKit
import Foundation

extension NSColor {
    /// Old name of `Theme.Color.accent`, kept so branches written before
    /// the tokens still build; ThemeGuardTests then points them to the token.
    @available(*, deprecated, message: "Use Theme.Color.accent")
    static let niruxAccent = Theme.Color.accent
    /// A warning, a usage close to its limit among them: the text's own
    /// colour, its words after "⚠︎ " (`String.asWarning`). Orange would read
    /// as amber, which says something waits for the user's answer
    /// (`Theme.Color.waiting`).
    static let niruxWarning = Theme.Color.textPrimary
}

extension NSEvent {
    /// Return or Enter.
    var isReturn: Bool { [0x24, 0x4C].contains(keyCode) }
    var pressesControl: Bool {
        (keyCode == 49 || isReturn) && modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
    }

    /// Return held down: never a press, or a key held on one screen would
    /// press the default button of the next.
    var isHeldReturn: Bool { type == .keyDown && isARepeat && isReturn }
}
