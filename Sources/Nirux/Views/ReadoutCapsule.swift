import AppKit

/// What the title bar's readout shows: the keep-awake cup, then one ring
/// per agent with a plan limit.
struct ReadoutContent: Equatable {
    /// How much each agent says; the richest that fits the window shows.
    enum Density: CaseIterable {
        /// Space for the balance beside each healthy ring.
        case balances
        /// Every agent's name, a trouble's phrase in full.
        case names
        /// Rings; an agent in trouble keeps its name and a shorter phrase.
        case troubles
        /// Rings; an agent in trouble keeps its name.
        case troubleNames
        /// Rings alone: the tooltip and the panel say the rest.
        case rings
    }

    struct Agent: Equatable {
        let agent: CodingAgent
        let ring: QuotaRing
        let name: String?
        let phrase: String?
        var showsWarning: Bool { phrase != nil && (ring.tone == .out || ring.tone == .stops) }
    }

    var showsCup = false
    var agents: [Agent] = []
    var density = Density.names
}

extension ReadoutContent {
    init(standings: [PlanStanding], showsCup: Bool, density: Density, now: TimeInterval, calendar: Calendar) {
        self.showsCup = showsCup
        self.density = density
        agents = standings.map { standing in
            let named = density == .balances || density == .names || (standing.isInTrouble && density != .rings)
            let phrase: String?
            switch density {
            case .balances where !standing.isInTrouble:
                phrase = standing.leading.map { $0.stale ? "Stale" : $0.value } ?? "No data"
            case .balances, .names, .troubles:
                phrase = standing.phrase(short: density == .troubles, now: now, calendar: calendar)
            case .troubleNames, .rings:
                phrase = nil
            }
            return Agent(agent: standing.agent, ring: QuotaRing(standing), name: named ? standing.shortName : nil, phrase: phrase)
        }
    }
}

/// The readout's view: a glass capsule as tall as the command bar, one
/// button from edge to edge, holding the cup and the rings. The cup alone
/// stands bare, as it did before the rings.
final class ReadoutCapsule: NSView {
    static let unfoldKey = "nirux.readout.unfold"
    static let unfoldDuration: CFTimeInterval = 0.28
    static let bareCupWidth: CGFloat = 30
    private static let inset = Theme.Space.md
    /// Between the capsule and the command bar, and the window's edge.
    private static let leadingMargin = Theme.Space.sm
    private static let trailingMargin = Theme.Space.md
    private static let cupSide: CGFloat = 16
    private static let dividerHeight: CGFloat = 14
    private static var nameFont: NSFont { Theme.Font.bodyEmphasized }
    private static var phraseFont: NSFont { Theme.Font.bodyDigits }

    @MainActor
    private struct Segment {
        let ring: QuotaRingView
        let name = NSTextField(labelWithString: "")
        let phrase = NSTextField(labelWithString: "")
        var views: [NSView] { [ring, name, phrase] }
    }

    var level: InterfaceTransparency {
        get { glass.level }
        set { glass.level = newValue }
    }
    var resolveLevel: @MainActor (InterfaceTransparency) -> InterfaceTransparency {
        get { glass.resolveLevel }
        set { glass.resolveLevel = newValue }
    }
    /// It went in or out of a window: the room it may take changed.
    var onWindowChange: (() -> Void)?
    /// Whether a ring may sweep and a phrase fade in now: the shell's
    /// answer (`NiruxShellView.agentLightsMayMove`), or a test's.
    var animates: @MainActor () -> Bool = { false }

    private(set) var content = ReadoutContent()
    private let glass: GlassView
    let cup = ReadoutCapsule.makeCup()
    private let divider = NSView()
    let button = NiruxButton(title: "", kind: .quiet, focusable: true)
    private var segments: [CodingAgent: Segment] = [:]

    init(level: InterfaceTransparency) {
        glass = GlassView(role: .chrome, level: level, cornerRadius: CommandBarView.height / 2)
        super.init(frame: NSRect(x: 0, y: 0, width: 0, height: CommandBarView.height))
        glass.isHidden = true
        addSubview(glass)
        cup.isHidden = true
        addSubview(cup)
        divider.wantsLayer = true
        divider.layer?.backgroundColor = Theme.Color.lineStrong.cgColor
        divider.isHidden = true
        glass.contentView.addSubview(divider)
        glass.contentView.addSubview(button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The keep-awake cup, here and in the panel.
    static func makeCup() -> NSImageView {
        let cup = NSImageView()
        cup.image = NSImage(systemSymbolName: Theme.Symbol.keepAwake, accessibilityDescription: nil)
        cup.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: Theme.Font.caption.pointSize, weight: .regular)
        cup.contentTintColor = Theme.Color.textTertiary
        cup.imageScaling = .scaleNone
        return cup
    }

    /// The first density whose capsule fits `room`; the rings alone when none does.
    static func content(
        fitting room: CGFloat, standings: [PlanStanding], showsCup: Bool, now: TimeInterval, calendar: Calendar
    ) -> ReadoutContent {
        let choices = ReadoutContent.Density.allCases.map {
            ReadoutContent(standings: standings, showsCup: showsCup, density: $0, now: now, calendar: calendar)
        }
        return choices.first { width(of: $0) <= room } ?? choices[choices.count - 1]
    }

    /// What `content` takes of the title bar, its margins included; 0 with nothing to show.
    static func width(of content: ReadoutContent) -> CGFloat {
        guard !content.agents.isEmpty else { return content.showsCup ? bareCupWidth : 0 }
        let lead = content.showsCup ? cupSide + 2 * Theme.Space.sm + 1 : 0
        let agents = content.agents.reduce(0) { $0 + segmentWidth($1) } + spacing(content.density) * CGFloat(content.agents.count - 1)
        return leadingMargin + inset + lead + agents + inset + trailingMargin
    }

    private static func segmentWidth(_ agent: ReadoutContent.Agent) -> CGFloat {
        QuotaRingView.side + (agent.name.map { Theme.Space.xs + textWidth($0, nameFont) } ?? 0)
            + (agent.phrase.map { textWidth($0, phraseFont) } ?? 0)
    }

    /// A label's cell keeps 2 pt on each side of its text.
    private static func textWidth(_ text: String, _ font: NSFont) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: font]).width) + 4
    }

    private static func spacing(_ density: ReadoutContent.Density) -> CGFloat {
        density == .names || density == .balances ? Theme.Space.md : Theme.Space.sm
    }

    /// While `animates` says so, a ring's new share sweeps and a new phrase
    /// fades in; else everything shows at once.
    func show(_ content: ReadoutContent) {
        let animated = animates()
        guard content != self.content else {
            if !animated { stopMotion() }
            return
        }
        let before = self.content
        self.content = content
        let isCapsule = !content.agents.isEmpty
        glass.isHidden = !isCapsule
        let cupHost = isCapsule ? glass.contentView : self
        if cup.superview !== cupHost { cupHost.addSubview(cup, positioned: .below, relativeTo: nil) }
        cup.isHidden = !content.showsCup
        cup.setAccessibilityElement(!isCapsule)
        divider.isHidden = !isCapsule || !content.showsCup
        for (agent, segment) in segments where !content.agents.contains(where: { $0.agent == agent }) {
            segment.views.forEach { $0.removeFromSuperview() }
            segments[agent] = nil
        }
        for agent in content.agents {
            let segment = segments[agent.agent] ?? makeSegment(agent.ring)
            segments[agent.agent] = segment
            segment.ring.show(agent.ring)
            segment.name.stringValue = agent.name ?? ""
            segment.name.textColor = agent.ring.tone == .faint ? Theme.Color.textSecondary : Theme.Color.textPrimary
            segment.phrase.textColor = agent.showsWarning ? Theme.Color.error : Theme.Color.textSecondary
            segment.phrase.stringValue = agent.phrase ?? ""
            segment.phrase.layer?.removeAnimation(forKey: Self.unfoldKey)
            let warned = before.agents.first { $0.agent == agent.agent }?.showsWarning == true
            if animated, agent.showsWarning, !warned, let layer = segment.phrase.layer {
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = 0
                fade.toValue = 1
                fade.duration = Self.unfoldDuration
                fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
                layer.add(fade, forKey: Self.unfoldKey)
            }
        }
        needsLayout = true
    }

    func stopMotion() {
        for segment in segments.values {
            segment.ring.arc.removeAnimation(forKey: QuotaRingView.sweepKey)
            segment.phrase.layer?.removeAnimation(forKey: Self.unfoldKey)
        }
    }

    private func makeSegment(_ ring: QuotaRing) -> Segment {
        let segment = Segment(ring: QuotaRingView(ring, animates: { [weak self] in self?.animates() == true }))
        segment.name.font = Self.nameFont
        segment.phrase.font = Self.phraseFont
        for label in [segment.name, segment.phrase] {
            label.wantsLayer = true
            label.setAccessibilityElement(false)
            label.cell?.setAccessibilityElement(false)
        }
        for view in segment.views { glass.contentView.addSubview(view, positioned: .below, relativeTo: button) }
        return segment
    }

    /// The phrase's fade, for the tests.
    func phraseAnimation(of agent: CodingAgent) -> CAAnimation? {
        segments[agent]?.phrase.layer?.animation(forKey: Self.unfoldKey)
    }

    func ring(of agent: CodingAgent) -> QuotaRingView? { segments[agent]?.ring }

    override func layout() {
        super.layout()
        guard !content.agents.isEmpty else {
            cup.frame = bounds
            return
        }
        let height = CommandBarView.height
        glass.frame = NSRect(
            x: Self.leadingMargin, y: ((bounds.height - height) / 2).rounded(),
            width: max(0, bounds.width - Self.leadingMargin - Self.trailingMargin), height: height
        )
        button.frame = glass.bounds
        func centred(_ side: CGFloat) -> CGFloat { ((height - side) / 2).rounded() }
        func place(_ label: NSTextField, at x: CGFloat, font: NSFont) -> CGFloat {
            guard !label.stringValue.isEmpty else {
                label.frame = .zero
                return 0
            }
            let width = Self.textWidth(label.stringValue, font)
            let lineHeight = ceil(label.fittingSize.height)
            label.frame = NSRect(x: x, y: (height - lineHeight) / 2, width: width, height: lineHeight)
            return width
        }
        var x = Self.inset
        if content.showsCup {
            cup.frame = NSRect(x: x, y: centred(Self.cupSide), width: Self.cupSide, height: Self.cupSide)
            x += Self.cupSide + Theme.Space.sm
            divider.frame = NSRect(x: x, y: centred(Self.dividerHeight), width: 1, height: Self.dividerHeight)
            x += 1 + Theme.Space.sm
        }
        for (index, agent) in content.agents.enumerated() {
            guard let segment = segments[agent.agent] else { continue }
            if index > 0 { x += Self.spacing(content.density) }
            segment.ring.setFrameOrigin(NSPoint(x: x, y: centred(QuotaRingView.side)))
            x += QuotaRingView.side
            if agent.name != nil { x += Theme.Space.xs }
            x += place(segment.name, at: x, font: Self.nameFont)
            x += place(segment.phrase, at: x, font: Self.phraseFont)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onWindowChange?()
    }
}
