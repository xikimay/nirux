import AppKit

struct SidebarShortcutHint {
    let key: String
    let label: String
}

final class SidebarShortcutHintView: NSView {
    private let hints: [(key: NSAttributedString, label: NSAttributedString)]

    init(hints: [SidebarShortcutHint]) {
        func text(_ string: String, _ weight: NSFont.Weight, _ color: NSColor) -> NSAttributedString {
            NSAttributedString(string: string, attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 10, weight: weight), .foregroundColor: color
            ])
        }
        self.hints = hints.map {
            (text($0.key, .semibold, Theme.SidebarColor.textSecondary), text($0.label, .medium, Theme.SidebarColor.textTertiary))
        }
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        var x: CGFloat = 0
        for hint in hints {
            let width = drawItem(hint, x: x)
            x += width + 18
        }
    }

    private func drawItem(_ hint: (key: NSAttributedString, label: NSAttributedString), x: CGFloat) -> CGFloat {
        let keySize = hint.key.size()
        let keyRect = NSRect(x: x, y: 1, width: keySize.width + 12, height: 20)
        NSColor.white.withAlphaComponent(0.07).setFill()
        NSBezierPath(roundedRect: keyRect, xRadius: 5, yRadius: 5).fill()
        NSColor.white.withAlphaComponent(0.13).setStroke()
        NSBezierPath(roundedRect: keyRect.insetBy(dx: 0.5, dy: 0.5), xRadius: 5, yRadius: 5).stroke()

        hint.key.draw(at: NSPoint(x: keyRect.midX - keySize.width / 2, y: keyRect.midY - keySize.height / 2))

        let labelSize = hint.label.size()
        hint.label.draw(at: NSPoint(x: keyRect.maxX + 7, y: keyRect.midY - labelSize.height / 2))

        return keyRect.width + 7 + labelSize.width
    }
}
