import AppKit

/// One line of a folded feature of the day plan, as its dot says it (docs/design/plan.md).
enum SidebarFeatureDot: Hashable {
    case working, forUser, failed, resting, done
    /// A to-do, a Lead line or a planned session not checked yet: a ring.
    case open

    /// A task's, from its row: amber or red as its mark or its status says, else its mark's colour.
    init(_ summary: SidebarRowSummary) {
        self = switch (summary.mark, summary.status.tone) {
        case (.error, _), (_, .error): .failed
        case (.needsYou, _), (_, .needsYou): .forUser
        case (.working, _): .working
        case (.merged, _): .done
        default: .resting
        }
    }

    /// Amber or red: a folded feature still lists the row, which is never one line.
    var wantsAttention: Bool { self == .forUser || self == .failed }

    var color: NSColor {
        switch self {
        case .working: Theme.Color.working
        case .forUser: Theme.SidebarColor.waiting
        case .failed: Theme.SidebarColor.error
        case .done: Theme.SidebarColor.done
        case .resting, .open: Theme.SidebarColor.textTertiary
        }
    }

    var words: String {
        switch self {
        case .working: "working"
        case .forUser: "for you"
        case .failed: "failed"
        case .resting: "resting"
        case .done: "done"
        case .open: "to do"
        }
    }

    /// "1 for you, 2 working": how many of each kind, what waits for the user first.
    static func summary(of dots: [SidebarFeatureDot]) -> String {
        [Self.forUser, .failed, .working, .resting, .open, .done].compactMap { kind in
            let count = dots.count { $0 == kind }
            return count == 0 ? nil : "\(count) \(kind.words)"
        }.joined(separator: ", ")
    }
}

extension WorkspaceInfo {
    /// Its dot, its row's `summary` read: amber too while it asks the user, violet once its pull request merged, whatever
    /// its row says first.
    @MainActor
    func featureDot(_ summary: SidebarRowSummary) -> SidebarFeatureDot {
        let dot = SidebarFeatureDot(summary)
        if dot.wantsAttention { return dot }
        if asksUser { return .forUser }
        return prInfo?.state == .merged ? .done : dot
    }
}

/// A folded feature's dots, one per line, at most `maxShown`.
final class SidebarFeatureDots: NSView {
    static let diameter: CGFloat = 6
    static let pitch: CGFloat = 9
    static let maxShown = 10

    let dots: [SidebarFeatureDot]

    init(dots: [SidebarFeatureDot]) {
        self.dots = Array(dots.prefix(Self.maxShown))
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    static func width(of count: Int) -> CGFloat {
        CGFloat(min(count, maxShown)) * pitch - (pitch - diameter)
    }

    override func draw(_ dirtyRect: NSRect) {
        for (index, dot) in dots.enumerated() {
            let rect = NSRect(x: CGFloat(index) * Self.pitch, y: (bounds.height - Self.diameter) / 2, width: Self.diameter, height: Self.diameter)
            if dot == .open {
                let ring = NSBezierPath(ovalIn: rect.insetBy(dx: 0.6, dy: 0.6))
                ring.lineWidth = 1.2
                dot.color.setStroke()
                ring.stroke()
            } else {
                dot.color.setFill()
                NSBezierPath(ovalIn: rect).fill()
            }
        }
    }
}
