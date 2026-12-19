import AppKit

extension NSPanel {
    /// A sheet of `size` whose content goes up to its top edge.
    convenience init(fullHeightSheet size: NSSize) {
        self.init(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        titlebarAppearsTransparent = true
        titleVisibility = .hidden
        appearance = Theme.appearance
        backgroundColor = Theme.Color.base
    }

    /// A sheet around `content`. A panel: ⌘Z reaches its fields (see
    /// PanelTextUndo).
    static func sheet(_ content: NSView) -> NSPanel {
        let panel = NSPanel(contentRect: content.frame, styleMask: [.titled], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.appearance = Theme.appearance
        panel.backgroundColor = Theme.Color.base
        panel.contentView = content
        return panel
    }
}

extension NSWindow {
    func closeSheet() {
        sheetParent?.endSheet(self)
        orderOut(nil)
    }
}

extension NSButton {
    /// A button at the foot of a sheet.
    static func sheetButton(_ title: String, target: AnyObject, action: Selector, key: String = "") -> NSButton {
        let button = NSButton(title: title, target: target, action: action)
        button.keyEquivalent = key
        button.bezelStyle = .rounded
        button.sizeToFit()
        button.frame.size.width = max(button.frame.width, 88)
        return button
    }
}

extension NSTextView {
    /// For text agents read: no curly quotes, no `—` for `--`, no
    /// corrected command names.
    func keepTextAsTyped() {
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
    }
}
