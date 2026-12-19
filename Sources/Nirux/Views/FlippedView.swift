import AppKit

/// A container laid out from the top, such as a scroll view's document.
class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
