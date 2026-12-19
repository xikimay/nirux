import AppKit
import NiruxCore

/// Keep an Eye On…'s sheet: what a kept agent keeps an eye on, and how
/// often (`AgentWake.look`).
@MainActor
final class KeepAnEyeSheet: NSObject, NSTextFieldDelegate {
    static let size = NSSize(width: 440, height: 192)
    static let keepTitle = "Keep an Eye"

    let titleLabel = NSTextField(labelWithString: "")
    let whatField = NSTextField()
    let rhythmControl = NSSegmentedControl(
        labels: AgentWake.Rhythm.allCases.map(\.title), trackingMode: .selectOne, target: nil, action: nil
    )
    let statusLabel = NSTextField(labelWithString: "")
    private(set) var keepButton: NSButton?
    private(set) var window: NSWindow?

    private let name: String
    /// Notes the look: nil once noted (the sheet closes), else why not (it
    /// stays open, saying so).
    var onKeep: (String, AgentWake.Rhythm) -> String? = { _, _ in nil }

    init(name: String) {
        self.name = name
        super.init()
        rhythmControl.selectedSegment = 0
    }

    var isOpen: Bool { window != nil }
    var rhythm: AgentWake.Rhythm { AgentWake.Rhythm.allCases[max(0, rhythmControl.selectedSegment)] }

    func begin(on parent: NSWindow) {
        let window = makeWindow()
        self.window = window
        update()
        parent.beginSheet(window)
        window.makeFirstResponder(whatField)
    }

    @objc func keep() {
        guard keepButton?.isEnabled == true else { return NSSound.beep() }
        guard let problem = onKeep(whatField.stringValue, rhythm) else { return close() }
        statusLabel.stringValue = problem
    }

    @objc func cancel() {
        close()
    }

    func close() {
        window?.closeSheet()
        window = nil
    }

    /// Keep an Eye takes words that fit a row; past that, the sheet says so.
    func update() {
        let text = whatField.stringValue
        let fits = AgentWake.lookWords(text) != nil
        let length = text.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.count
        statusLabel.stringValue = !fits && length > AgentWake.maxReasonLength
            ? "At most \(AgentWake.maxReasonLength) characters: it shows on its row." : ""
        keepButton?.isEnabled = fits
    }

    func controlTextDidChange(_ obj: Notification) {
        update()
    }

    private func makeWindow() -> NSPanel {
        let size = Self.size
        let content = NSView(frame: NSRect(origin: .zero, size: size))
        let inset = Theme.Space.xl
        let width = size.width - inset * 2
        var y = size.height - inset

        let title = "What should “\(name)” keep an eye on?"
        titleLabel.stringValue = title
        titleLabel.toolTip = title
        titleLabel.font = Theme.Font.title
        titleLabel.textColor = Theme.Color.textPrimary
        titleLabel.lineBreakMode = .byTruncatingTail
        y -= 20
        titleLabel.frame = NSRect(x: inset, y: y, width: width, height: 20)
        content.addSubview(titleLabel)

        y -= Theme.Space.md + 24
        whatField.frame = NSRect(x: inset, y: y, width: width, height: 24)
        whatField.placeholderString = "New quotes from the movers"
        whatField.font = Theme.Font.body
        whatField.delegate = self
        whatField.setAccessibilityLabel("What it keeps an eye on")
        content.addSubview(whatField)

        y -= Theme.Space.md + 24
        rhythmControl.sizeToFit()
        rhythmControl.frame = NSRect(x: inset, y: y, width: rhythmControl.frame.width, height: 24)
        rhythmControl.setAccessibilityLabel("How often")
        content.addSubview(rhythmControl)

        y -= Theme.Space.sm + 15
        statusLabel.font = Theme.Font.caption
        statusLabel.textColor = Theme.Color.error
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.frame = NSRect(x: inset, y: y, width: width, height: 15)
        content.addSubview(statusLabel)

        let keep = NSButton.sheetButton(Self.keepTitle, target: self, action: #selector(keep), key: "\r")
        keep.frame.origin = NSPoint(x: size.width - inset - keep.frame.width, y: 14)
        content.addSubview(keep)
        keepButton = keep
        let cancel = NSButton.sheetButton("Cancel", target: self, action: #selector(cancel), key: "\u{1b}")
        cancel.frame.origin = NSPoint(x: keep.frame.minX - Theme.Space.sm - cancel.frame.width, y: 14)
        content.addSubview(cancel)
        whatField.nextKeyView = rhythmControl
        rhythmControl.nextKeyView = keep
        keep.nextKeyView = cancel
        cancel.nextKeyView = whatField

        return .sheet(content)
    }
}
