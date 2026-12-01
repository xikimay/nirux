import AppKit

/// Over the worker terminal of a task Nirux Cloud holds, or that moves:
/// where the task is, what its agent does there, the step a move is at or
/// why one failed, and what to do next. It takes the clicks and the keys:
/// the shell under it would start a second copy of the task's agent.
final class CloudTaskOverlay: NSView {
    var onAction: (() -> Void)?
    var onOpenPage: (() -> Void)?
    private(set) var line: SidebarCloudLine?

    private let heading = NSTextField(labelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let explanation = NSTextField(wrappingLabelWithString: "")
    let actionButton = NSButton(title: "", target: nil, action: nil)
    let pageButton = NSButton(title: "Open Nirux Cloud", target: nil, action: nil)

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = Theme.Color.canvas.withAlphaComponent(0.96).cgColor
        heading.font = Theme.Font.title
        heading.textColor = Theme.Color.textPrimary
        heading.alignment = .center
        for label in [detail, explanation] {
            label.alignment = .center
            label.maximumNumberOfLines = 4
            label.lineBreakMode = .byWordWrapping
            label.cell?.truncatesLastVisibleLine = true
        }
        detail.font = Theme.Font.body
        explanation.font = Theme.Font.caption
        explanation.textColor = Theme.Color.textTertiary
        for (button, action) in [(actionButton, #selector(actionClicked)), (pageButton, #selector(pageClicked))] {
            button.bezelStyle = .rounded
            button.font = Theme.Font.button
            button.target = self
            button.action = action
        }
        actionButton.keyEquivalent = "\r"
        for view in [heading, detail, explanation, pageButton, actionButton] as [NSView] { addSubview(view) }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ line: SidebarCloudLine) {
        guard line != self.line else { return }
        self.line = line
        heading.stringValue = line.headline
        // A failure's reason names the server itself.
        detail.stringValue = (line.tone == .error ? [line.detail] : [line.place, line.detail]).compactMap { $0 }.joined(separator: " · ")
        detail.textColor = switch line.tone {
        case .error: Theme.Color.error
        case .needsYou: Theme.Color.waiting
        case .neutral, .branch: Theme.Color.textSecondary
        }
        explanation.stringValue = line.explanation ?? ""
        explanation.isHidden = line.explanation == nil
        actionButton.title = line.action ?? ""
        actionButton.isHidden = line.action == nil
        setAccessibilityLabel([line.headline, detail.stringValue].joined(separator: ": "))
        needsLayout = true
    }

    override var acceptsFirstResponder: Bool { true }

    /// Return does what its button says; other keys go nowhere.
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36, !actionButton.isHidden { onAction?() }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
    }

    override func layout() {
        super.layout()
        // Over a terminal, at the bottom of its card: nothing of it lies in
        // the corners its column clips.
        layer?.roundCardCorners(top: false)
        let width = max(1, min(bounds.width - 48, 460))
        let x = (bounds.width - width) / 2
        let fit = { (field: NSTextField) -> CGFloat in
            field.preferredMaxLayoutWidth = width
            return field.isHidden ? 0 : ceil(field.sizeThatFits(NSSize(width: width, height: .greatestFiniteMagnitude)).height)
        }
        let buttons = [actionButton, pageButton].filter { !$0.isHidden }
        buttons.forEach { $0.sizeToFit() }
        let gaps: [CGFloat] = [8, 12, 20]
        let heights = [fit(heading), fit(detail), fit(explanation), 26]
        var y = (bounds.height + heights.reduce(0, +) + gaps.reduce(0, +)) / 2
        for (field, gap) in zip([heading, detail, explanation], gaps) {
            let height = fit(field)
            y -= height
            field.frame = NSRect(x: x, y: y, width: width, height: height)
            y -= height > 0 ? gap : 0
        }
        let total = buttons.reduce(CGFloat(0)) { $0 + $1.frame.width + 20 } + CGFloat(max(0, buttons.count - 1)) * 10
        var buttonX = (bounds.width - total) / 2
        // macOS order: the default action last.
        for button in buttons.reversed() {
            button.frame = NSRect(x: buttonX, y: y - 26, width: button.frame.width + 20, height: 26)
            buttonX = button.frame.maxX + 10
        }
    }

    @objc private func actionClicked() { onAction?() }
    @objc private func pageClicked() { onOpenPage?() }
}
