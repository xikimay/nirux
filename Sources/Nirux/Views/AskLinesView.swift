import AppKit

/// The lines of an ask's card: each its tick, what it is, what is known of
/// it and what the user should know first; then what a yes does with them,
/// and the warnings about them all; then what only the user can do, each
/// with the button that opens where.
/// A line alone, ticked as it came, has no box: the card's answer is its.
final class AskLinesView: FlippedView {
    /// A line's box or button, clicked.
    var onAnswer: ((AskAnswer, NSView) -> Void)?
    /// Asked at the press and at the release: the container's arming.
    var canAnswer: ((AskAnswer) -> Bool)?
    /// By line.
    private(set) var boxes: [String: NSButton] = [:]
    private(set) var steps: [String: NiruxButton] = [:]
    var armedViews: [AskAnswer: NSView] {
        Dictionary(uniqueKeysWithValues: boxes.map { (.tick(line: $0.key), $0.value) } + steps.map { (.open(line: $0.key), $0.value) })
    }
    private var shown: AskCard?
    private var rows: [Row] = []

    private struct Row {
        var box: NSButton?
        /// At the right of its texts.
        var step: NiruxButton?
        let texts: [NSTextField]

        var views: [NSView] { [box, step].compactMap(\.self) + texts }
    }

    static let stepsTitle = "Only you can do these"
    private static let lineHeight: CGFloat = 15
    private static let maxTextLines = 4
    private static let boxWidth: CGFloat = 20
    private static let gap: CGFloat = 2

    func show(_ card: AskCard) {
        defer { shown = card }
        let ticks = card.lines.filter { $0.button == nil }, own = card.lines.filter { $0.button != nil }
        let isAlone = ticks.count == 1 && ticks.allSatisfy { $0.startsTicked && $0.isTicked }
        if shown?.asAsked == card.asAsked, isAlone || ticks.isEmpty || !boxes.isEmpty {
            for line in ticks {
                boxes[line.id]?.state = line.isTicked ? .on : .off
                boxes[line.id]?.isEnabled = card.canTick(line)
            }
            return
        }
        subviews.forEach { $0.removeFromSuperview() }
        (boxes, steps) = ([:], [:])
        let about = [text(card.text, color: Theme.Color.textSecondary, toolTip: card.text)]
            + card.warnings.map { text($0.asWarning, color: .niruxWarning, toolTip: $0) }
        let title = text(Self.stepsTitle, font: Theme.Font.bodyEmphasized, color: Theme.Color.textPrimary, toolTip: Self.stepsTitle)
        rows = ticks.map { isAlone ? Row(texts: [titleText($0)] + texts(of: $0)) : tickRow($0, isEnabled: card.canTick($0)) }
            + (ticks.isEmpty ? [] : [Row(texts: about)])
            + (own.isEmpty ? [] : [Row(texts: [title])]) + own.map(stepRow)
        rows.flatMap(\.views).forEach(addSubview)
    }

    private func tickRow(_ line: AskCard.Line, isEnabled: Bool) -> Row {
        let box = TickBox(checkboxWithTitle: line.title, target: self, action: #selector(tick(_:)))
        box.acceptsPress = { [weak self] in self?.canAnswer?(.tick(line: line.id)) == true }
        box.font = Theme.Font.body
        box.lineBreakMode = .byTruncatingTail
        box.refusesFirstResponder = true
        box.state = line.isTicked ? .on : .off
        box.isEnabled = isEnabled
        box.toolTip = Self.toolTip(line)
        box.setAccessibilityHelp(Self.help(line))
        boxes[line.id] = box
        return Row(box: box, texts: texts(of: line))
    }

    private func stepRow(_ line: AskCard.Line) -> Row {
        let button = NiruxButton(title: line.button ?? "", kind: .secondary, size: .small, target: self, action: #selector(open(_:)))
        button.acceptsPress = { [weak self] event in event.clickCount == 1 && self?.canAnswer?(.open(line: line.id)) == true }
        button.setAccessibilityLabel("\(line.button ?? ""): \(line.title)")
        button.setAccessibilityHelp(Self.help(line))
        steps[line.id] = button
        return Row(step: button, texts: [titleText(line)] + texts(of: line))
    }

    private static func toolTip(_ line: AskCard.Line) -> String { ([line.title] + line.notes).joined(separator: "\n") }

    private static func help(_ line: AskCard.Line) -> String {
        ([line.detail] + line.warnings + line.notes).filter { !$0.isEmpty }.joined(separator: ". ")
    }

    private func titleText(_ line: AskCard.Line) -> NSTextField {
        text(line.title, font: Theme.Font.body, color: Theme.Color.textPrimary, toolTip: Self.toolTip(line))
    }

    private func texts(of line: AskCard.Line) -> [NSTextField] {
        (line.detail.isEmpty ? [] : [text(line.detail, color: Theme.Color.textTertiary, toolTip: Self.toolTip(line))])
            + line.warnings.map { text($0.asWarning, color: .niruxWarning, toolTip: $0) }
    }

    @objc private func tick(_ box: NSButton) {
        guard let line = boxes.first(where: { $0.value === box })?.key else { return }
        guard canAnswer?(.tick(line: line)) == true else { return box.state = box.state == .on ? .off : .on }
        onAnswer?(.tick(line: line), box)
    }

    @objc private func open(_ step: NiruxButton) {
        guard let line = steps.first(where: { $0.value === step })?.key, canAnswer?(.open(line: line)) == true else { return }
        onAnswer?(.open(line: line), step)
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
            let top = y, indent = row.box == nil ? 0 : Self.boxWidth
            var room = width - indent
            if let box = row.box {
                let height = ceil(box.intrinsicContentSize.height)
                if apply { box.frame = NSRect(x: 0, y: y, width: width, height: height) }
                y += height + Self.gap
            }
            if let step = row.step {
                let size = step.intrinsicContentSize
                if apply { step.frame = NSRect(x: width - size.width, y: y, width: size.width, height: size.height) }
                room -= size.width + Theme.Space.sm
            }
            for label in row.texts {
                let height = SidebarWrappedText.height(label.attributedStringValue, width: room, lineHeight: Self.lineHeight, maxLines: Self.maxTextLines)
                if apply { label.frame = NSRect(x: indent, y: y, width: room, height: height) }
                y += height + Self.gap
            }
            if let step = row.step { y = max(y, top + step.intrinsicContentSize.height + Self.gap) }
        }
        return max(0, y - Self.gap)
    }
}
