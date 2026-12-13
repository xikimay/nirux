import AppKit

@MainActor
enum UsageLayout {
    static func label(_ text: String, _ font: NSFont = Theme.Font.body, _ color: NSColor = Theme.Color.textSecondary,
                      wraps: Bool = false) -> NSTextField {
        let field = wraps ? NSTextField(wrappingLabelWithString: text) : NSTextField(labelWithString: text)
        field.font = font
        field.textColor = color
        field.setContentCompressionResistancePriority(.required, for: .vertical)
        if wraps {
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        return field
    }

    static func row(_ views: [NSView], spacing: CGFloat = Theme.Space.sm) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.spacing = spacing
        stack.alignment = .centerY
        stack.distribution = .fill
        return stack
    }

    static func column(spacing: CGFloat = Theme.Space.sm) -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
        return stack
    }

    static func append(_ view: NSView, to stack: NSStackView) {
        stack.addArrangedSubview(view)
        let inset = stack.edgeInsets.left + stack.edgeInsets.right
        view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -inset).isActive = true
    }

    static func rule() -> NSView {
        let line = NSView()
        line.wantsLayer = true
        line.layer?.backgroundColor = Theme.Color.line.cgColor
        line.heightAnchor.constraint(equalToConstant: 1).isActive = true
        line.setAccessibilityElement(false)
        return line
    }

    static func meter(_ share: Double, width: CGFloat, ink: NSColor) -> QuotaShareBar {
        let bar = QuotaShareBar()
        bar.share = share
        bar.ink = ink
        bar.setAccessibilityElement(false)
        NSLayoutConstraint.activate([
            bar.heightAnchor.constraint(equalToConstant: 6),
            bar.widthAnchor.constraint(equalToConstant: width)
        ])
        return bar
    }
}

final class UsageButton: NiruxButton {
    override func keyDown(with event: NSEvent) {
        guard event.pressesControl else { return super.keyDown(with: event) }
        if !event.isARepeat { performClick(nil) }
    }
}

final class UsageDocumentView: NSView {
    override var isFlipped: Bool { true }

    static func install(_ stack: NSStackView, in scroll: NSScrollView) {
        let document = UsageDocumentView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        scroll.documentView = document
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: document.topAnchor),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor)
        ])
    }
}
