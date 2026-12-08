import AppKit

/// Says what just happened with what can be done about it: a workspace
/// that opened in the default space ("Move to…", "Anchor to…"), a wake
/// dropped ("Undo"). At the bottom of the viewport, where the toast shows;
/// the toast goes above it. Unlike the toast it takes clicks, and keys
/// don't put it away: an agent may be typed into meanwhile.
@MainActor
final class ActionBanner: NSView {
    /// A button on it; `run` gets the button, to pop a menu under it.
    struct Action {
        let title: String
        let run: @MainActor (NSButton) -> Void
    }

    private enum Style {
        static let height: CGFloat = 36
    }

    static let duration: TimeInterval = 12

    private(set) var message = ""
    private var actions: [Action] = []
    let label = NSTextField(labelWithString: "")
    private(set) var buttons: [NSButton] = []
    let closeButton = NSButton(title: "", target: nil, action: nil)

    var onClose: (() -> Void)?

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 0, height: Style.height))
        wantsLayer = true
        layer?.cornerRadius = Theme.Radius.card
        layer?.backgroundColor = Theme.Color.raised.cgColor
        layer?.borderWidth = 1
        layer?.borderColor = Theme.Color.lineStrong.cgColor
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.5
        layer?.shadowOffset = CGSize(width: 0, height: -8)
        layer?.shadowRadius = 12
        label.font = Theme.Font.body
        label.textColor = Theme.Color.textPrimary
        label.lineBreakMode = .byTruncatingMiddle
        addSubview(label)
        closeButton.isBordered = false
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close")?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
        closeButton.contentTintColor = Theme.Color.textSecondary
        closeButton.target = self
        closeButton.action = #selector(close(_:))
        addSubview(closeButton)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(_ message: String, actions: [Action]) {
        self.message = message
        self.actions = actions
        label.stringValue = message
        setAccessibilityLabel(message)
        buttons.forEach { $0.removeFromSuperview() }
        buttons = actions.indices.map { index in
            let button = NSButton(title: actions[index].title, target: self, action: #selector(run(_:)))
            button.tag = index
            button.bezelStyle = .rounded
            button.controlSize = .small
            button.font = Theme.Font.caption
            addSubview(button)
            return button
        }
        needsLayout = true
    }

    /// Centered on `area`'s bottom edge plus the toast's gap, never wider
    /// than `area` minus a margin.
    func frame(centeredIn area: NSRect) -> NSRect {
        let buttonsWidth = buttons.reduce(0) { $0 + ceil($1.fittingSize.width) + Theme.Space.sm }
        let content = ceil(label.fittingSize.width) + Theme.Space.md + buttonsWidth + 16
        let width = min(content + Theme.Space.md * 2, max(0, area.width - Theme.Space.md * 4))
        return NSRect(
            x: (area.midX - width / 2).rounded(), y: area.minY + ToastView.bottomGap,
            width: width, height: Style.height
        )
    }

    override func layout() {
        super.layout()
        let closeSize: CGFloat = 16
        var right = bounds.width - Theme.Space.sm - closeSize
        closeButton.frame = NSRect(x: right, y: ((bounds.height - closeSize) / 2).rounded(), width: closeSize, height: closeSize)
        right -= Theme.Space.sm
        for button in buttons.reversed() {
            let size = button.fittingSize
            right -= ceil(size.width)
            button.frame = NSRect(x: right, y: ((bounds.height - size.height) / 2).rounded(), width: ceil(size.width), height: size.height)
            right -= Theme.Space.sm
        }
        let labelHeight = label.fittingSize.height
        label.frame = NSRect(
            x: Theme.Space.md, y: ((bounds.height - labelHeight) / 2).rounded(),
            width: max(0, right - Theme.Space.md - Theme.Space.xs), height: labelHeight
        )
        // CoreGraphics aborts on a radius over half a side.
        let radius = min(Theme.Radius.card, bounds.width / 2, bounds.height / 2)
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    @objc private func run(_ sender: NSButton) {
        actions[safe: sender.tag]?.run(sender)
    }

    @objc private func close(_ sender: Any?) {
        onClose?()
    }

    /// A button's menu, built when it is clicked: what it lists may have changed.
    static func pop(_ menu: NSMenu?, under button: NSButton) {
        guard let menu else { return NSSound.beep() }
        let below = button.isFlipped ? button.bounds.maxY + 4 : -4
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: below), in: button)
    }
}
