import AppKit

/// What a plan ring shows: the share left of an agent's leading limit, from
/// 12 o'clock.
struct QuotaRing: Equatable {
    enum Tone: Equatable {
        case calm
        /// The limit fills before it resets: red.
        case stops
        /// The limit is full: no arc, a red track.
        case out
        /// A stale reading, or none yet: dashed.
        case faint
    }

    /// 0…1 left.
    let share: Double
    let tone: Tone

    init(_ standing: PlanStanding) {
        let left = standing.leading?.remaining.map { min(1, max(0, $0 / 100)) }
        switch standing.outlook {
        case .out:
            tone = .out
            share = 0
        case .stops:
            tone = .stops
            share = left ?? 0
        case .fine:
            tone = left == nil || standing.leading?.stale == true ? .faint : .calm
            share = left ?? 0
        }
    }

    var arcColor: NSColor { tone == .stops ? Theme.Color.error : Theme.Color.textSecondary }

    var trackColor: NSColor {
        switch tone {
        case .calm: Theme.Color.lineStrong
        case .stops: Theme.Color.error.withAlphaComponent(0.3)
        case .out: Theme.Color.error.withAlphaComponent(0.6)
        case .faint: Theme.Color.textDisabled
        }
    }
}

/// Draws a `QuotaRing` on a track and an arc of its own, so that a new
/// share can sweep. `StateIcon` draws a task's state by quarters in that
/// state's colour; only its dashes fit here.
final class QuotaRingView: NSView {
    static let side: CGFloat = 16
    static let sweepKey = "nirux.quotaRing.sweep"
    static let sweepDuration: CFTimeInterval = 0.4
    private static let lineWidth: CGFloat = 2.5
    private static let radius = (side - lineWidth) / 2 - 0.5

    private(set) var ring: QuotaRing
    /// Whether a new share may sweep now: its owner's answer, no unless given.
    private let animates: @MainActor () -> Bool
    let track = CAShapeLayer()
    let arc = CAShapeLayer()

    init(_ ring: QuotaRing, animates: @escaping @MainActor () -> Bool = { false }) {
        self.ring = ring
        self.animates = animates
        super.init(frame: NSRect(x: 0, y: 0, width: Self.side, height: Self.side))
        wantsLayer = true
        for shape in [track, arc] {
            shape.fillColor = nil
            shape.lineWidth = Self.lineWidth
            layer?.addSublayer(shape)
        }
        setAccessibilityElement(false)
        reshape()
        apply()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var intrinsicContentSize: NSSize { NSSize(width: Self.side, height: Self.side) }

    override func layout() {
        super.layout()
        reshape()
    }

    /// While `animates` says so, a new share sweeps from where the arc
    /// shows; else it shows at once, a sweep on its way cut short.
    func show(_ ring: QuotaRing) {
        let animated = animates()
        if !animated { arc.removeAnimation(forKey: Self.sweepKey) }
        guard ring != self.ring else { return }
        let shown = arc.presentation()?.strokeEnd ?? arc.strokeEnd
        self.ring = ring
        apply()
        guard animated, shown != arc.strokeEnd else { return }
        let sweep = CABasicAnimation(keyPath: "strokeEnd")
        sweep.fromValue = shown
        sweep.toValue = arc.strokeEnd
        sweep.duration = Self.sweepDuration
        sweep.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        arc.add(sweep, forKey: Self.sweepKey)
    }

    private func apply() {
        let dashes = ring.tone == .faint ? StateIcon.dashes(radius: Self.radius).map { $0 as NSNumber } : nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        track.strokeColor = ring.trackColor.cgColor
        track.lineDashPattern = dashes
        arc.strokeColor = ring.arcColor.cgColor
        arc.lineDashPattern = dashes
        // Round ends only on a solid arc that shows: a cap would dot an empty one.
        arc.lineCap = dashes == nil && ring.share > 0 ? .round : .butt
        arc.strokeEnd = ring.share
        CATransaction.commit()
    }

    /// The circle from 12 o'clock, clockwise on screen, whichever way the
    /// layer counts y.
    private func reshape() {
        let flipped = layer?.contentsAreFlipped() ?? false
        let up: CGFloat = flipped ? -1 : 1
        let path = CGMutablePath()
        path.addArc(
            center: CGPoint(x: bounds.midX, y: bounds.midY), radius: Self.radius,
            startAngle: up * CGFloat.pi / 2, endAngle: up * (CGFloat.pi / 2 - 2 * CGFloat.pi), clockwise: !flipped
        )
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for shape in [track, arc] {
            shape.frame = bounds
            shape.path = path
        }
        CATransaction.commit()
    }
}
