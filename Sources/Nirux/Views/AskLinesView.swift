import AppKit

/// The lines of an ask's card: each its tick, what it is, what is known of
/// it and what the user should know first; then what a yes does with them,
/// and the warnings about them all.
/// A line alone, ticked as it came, has no box: the card's answer is its.
final class AskLinesView: FlippedView {
    /// The box of a line, clicked.
    var onTick: ((_ line: String, NSView) -> Void)?
    /// Asked at the press and at the release: the container's arming.
    var canTick: ((_ line: String) -> Bool)?
    /// By line.
    private(set) var boxes: [String: NSButton] = [:]
    private var shown: AskCard?
    private var rows: [(line: String?, box: NSButton?, title: NSTextField?, texts: [NSTextField])] = []

    private static let lineHeight: CGFloat = 15
    private static let maxTextLines = 4
    private static let boxWidth: CGFloat = 20
    private static let gap: CGFloat = 2

    func show(_ card: AskCard) {
        defer { shown = card }
        let isAlone = card.lines.count == 1 && card.lines.allSatisfy { $0.startsTicked && $0.isTicked }
        if shown?.asAsked == card.asAsked, isAlone || !boxes.isEmpty {
            for line in card.lines { boxes[line.id]?.state = line.isTicked ? .on : .off }
            return
        }
        subviews.forEach { $0.removeFromSuperview() }
        boxes = [:]
        rows = card.lines.map { line in
            let toolTip = ([line.title] + line.notes).joined(separator: "\n")
            let details = line.detail.isEmpty ? [] : [text(line.detail, color: Theme.Color.textTertiary, toolTip: toolTip)]
            let texts = details + line.warnings.map { text($0.asWarning, color: .niruxWarning, toolTip: $0) }
            guard !isAlone else {
                return (line.id, nil, text(line.title, font: Theme.Font.body, color: Theme.Color.textPrimary, toolTip: toolTip), texts)
            }
            let box = TickBox(checkboxWithTitle: line.title, target: self, action: #selector(tick(_:)))
            box.acceptsPress = { [weak self] in self?.canTick?(line.id) == true }
            box.font = Theme.Font.body
            box.lineBreakMode = .byTruncatingTail
            box.refusesFirstResponder = true
            box.state = line.isTicked ? .on : .off
            box.toolTip = toolTip
            box.setAccessibilityHelp(([line.detail] + line.warnings + line.notes).filter { !$0.isEmpty }.joined(separator: ". "))
            boxes[line.id] = box
            return (line.id, box, nil, texts)
        } + [(nil, nil, nil, [text(card.text, color: Theme.Color.textSecondary, toolTip: card.text)]
            + card.warnings.map { text($0.asWarning, color: .niruxWarning, toolTip: $0) })]
        for row in rows { ([row.box, row.title].compactMap { $0 } + row.texts).forEach(addSubview) }
    }

    @objc private func tick(_ box: NSButton) {
        guard let line = boxes.first(where: { $0.value === box })?.key else { return }
        guard canTick?(line) == true else { return box.state = box.state == .on ? .off : .on }
        onTick?(line, box)
    }

    private final class TickBox: NSButton {
        var acceptsPress: (() -> Bool)?

        override func mouseDown(with event: NSEvent) {
            if acceptsPress?() == true { super.mouseDown(with: event) }
        }
    }

    private func text(_ text: String, font: NSFont = Theme.Font.caption, color: NSColor, toolTip: String) -> NSTextField {
        let label = SidebarWrappedText.label(
            NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color]),
            lineHeight: Self.lineHeight, maxLines: Self.maxTextLines
        )
        label.toolTip = toolTip
        return label
    }

    /// Stacks the lines (or only measures them) and returns their height.
    @discardableResult
    func place(width: CGFloat, apply: Bool) -> CGFloat {
        var y: CGFloat = 0
        for (index, row) in rows.enumerated() {
            if index > 0 { y += Theme.Space.sm }
            let indent = row.box == nil ? 0 : Self.boxWidth
            if let box = row.box {
                let height = ceil(box.intrinsicContentSize.height)
                if apply { box.frame = NSRect(x: 0, y: y, width: width, height: height) }
                y += height + Self.gap
            }
            for label in [row.title].compactMap({ $0 }) + row.texts {
                let height = SidebarWrappedText.height(
                    label.attributedStringValue, width: width - indent, lineHeight: Self.lineHeight, maxLines: Self.maxTextLines
                )
                if apply { label.frame = NSRect(x: indent, y: y, width: width - indent, height: height) }
                y += height + Self.gap
            }
        }
        return max(0, y - Self.gap)
    }
}
