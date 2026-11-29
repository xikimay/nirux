import AppKit

/// A share as a hair bar, in the meters' look.
final class QuotaShareBar: NSView {
    static let height: CGFloat = 4
    var ink = Theme.Color.textSecondary
    var share: Double = 0 {
        didSet { if share != oldValue { needsDisplay = true } }
    }

    override func draw(_ dirtyRect: NSRect) {
        let radius = bounds.height / 2
        Theme.Color.lineStrong.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        guard share > 0 else { return }
        ink.setFill()
        let fill = NSRect(x: 0, y: 0, width: bounds.width * min(1, share), height: bounds.height)
        NSBezierPath(roundedRect: fill, xRadius: radius, yRadius: radius).fill()
    }
}
