import AppKit

/// Building blocks of the Settings window's panes: section headers,
/// checkboxes with their hint underneath, labeled rows. A pane is a vertical
/// stack of sections, as wide as every other pane, as tall as its content
/// (the window fits each pane when it is picked).
@MainActor
enum SettingsForm {
    static let paneWidth: CGFloat = 560
    private static let insets = NSEdgeInsets(top: 20, left: 28, bottom: 24, right: 28)
    static let textWidth = paneWidth - insets.left - insets.right
    /// Hints under a checkbox start where its title does.
    private static let checkboxTextIndent: CGFloat = 20

    /// Sections stack with more room between them than between their rows.
    static func pane(_ sections: [[NSView]]) -> NSView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = insets
        stack.translatesAutoresizingMaskIntoConstraints = false
        for (index, section) in sections.enumerated() {
            section.forEach(stack.addArrangedSubview)
            if index < sections.count - 1, let last = section.last {
                stack.setCustomSpacing(Theme.Space.lg, after: last)
            }
        }
        let pane = NSView()
        pane.addSubview(stack)
        // The stack keeps to the top. While the window animates to another
        // pane's height, this one may be shorter than its content: below
        // windowSizeStayPut, it never pushes the window to its own height
        // mid-animation (which made the window jump).
        let holdsContent = pane.bottomAnchor.constraint(greaterThanOrEqualTo: stack.bottomAnchor)
        holdsContent.priority = NSLayoutConstraint.Priority(NSLayoutConstraint.Priority.windowSizeStayPut.rawValue - 10)
        let fill = pane.bottomAnchor.constraint(equalTo: stack.bottomAnchor)
        fill.priority = .defaultLow
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: pane.topAnchor),
            stack.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
            stack.widthAnchor.constraint(equalToConstant: paneWidth),
            holdsContent,
            fill
        ])
        return pane
    }

    static func header(_ title: String) -> NSTextField {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        label.textColor = .labelColor
        return label
    }

    static func header(_ title: String, help: String) -> NSView {
        let row = NSStackView(views: [header(title), SettingsHelpButton(topic: title, text: help)])
        row.spacing = 6
        return row
    }

    static func checkbox(_ title: String, target: AnyObject, action: Selector) -> NSButton {
        let checkbox = NSButton(checkboxWithTitle: title, target: target, action: action)
        checkbox.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return checkbox
    }

    /// Secondary text under a section's controls.
    static func hint(_ text: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = .secondaryLabelColor
        label.isSelectable = false
        label.preferredMaxLayoutWidth = textWidth
        return label
    }

    /// A checkbox's hint, lined up with its title; VoiceOver reads it once,
    /// as the checkbox's help.
    static func hint(_ text: String, under checkbox: NSButton, help: String? = nil) -> NSView {
        checkbox.setAccessibilityHelp(help ?? text)
        let label = hint(text)
        label.setAccessibilityElement(false)
        return indented(label)
    }

    /// `label` lined up with a checkbox's title.
    static func indented(_ label: NSTextField) -> NSView {
        label.preferredMaxLayoutWidth = textWidth - checkboxTextIndent
        let container = NSView()
        label.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: container.topAnchor),
            label.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: checkboxTextIndent),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor)
        ])
        return container
    }

    static func popup(target: AnyObject, action: Selector) -> NSPopUpButton {
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.target = target
        popup.action = action
        return popup
    }

    /// A label, then its control (a pop-up at its natural width). The label
    /// titles the control for VoiceOver.
    static func row(_ title: String, _ control: NSView, help: String? = nil) -> NSView {
        let label = NSTextField(labelWithString: title)
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        control.setAccessibilityTitleUIElement(label)
        let row = NSStackView(views: [label, control])
        if let help {
            control.setAccessibilityHelp(help)
            row.addArrangedSubview(SettingsHelpButton(topic: title, text: help))
        }
        row.orientation = .horizontal
        row.alignment = .firstBaseline
        row.spacing = 8
        row.widthAnchor.constraint(equalToConstant: textWidth).isActive = true
        return row
    }

    /// Selects the item whose represented object is `value`; an unknown
    /// value leaves the selection alone rather than blanking the pop-up.
    static func select(_ value: Any, in popup: NSPopUpButton) {
        let index = popup.indexOfItem(withRepresentedObject: value)
        if index >= 0 { popup.selectItem(at: index) }
    }
}

final class SettingsHelpButton: NSButton {
    private let popover = NSPopover()

    init(topic: String, text: String) {
        super.init(frame: .zero)
        bezelStyle = .helpButton
        title = ""
        setAccessibilityLabel("Help for “\(topic)”")
        setAccessibilityHelp(text)
        toolTip = text
        target = self
        action = #selector(toggleHelp)

        let label = NSTextField(wrappingLabelWithString: text)
        label.preferredMaxLayoutWidth = 320
        let stack = NSStackView(views: [label])
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        stack.setFrameSize(stack.fittingSize)
        let controller = NSViewController()
        controller.view = stack
        popover.contentViewController = controller
        popover.behavior = .transient
        popover.animates = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func toggleHelp() {
        if popover.isShown {
            popover.performClose(nil)
        } else {
            popover.show(relativeTo: bounds, of: self, preferredEdge: .maxY)
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { popover.close() }
        super.viewWillMove(toWindow: newWindow)
    }
}
