import AppKit

struct SidebarWorkspaceCardRenderResult {
    let bottomY: CGFloat
    let views: [NSView]
    let hitAreas: [SidebarHitArea]
    /// Initially-clear overlay covering the row — SidebarView tints it
    /// while the pointer is anywhere over the row.
    let cardHoverView: NSView
    /// The "⋯" action badge — brightens while directly hovered.
    let menuBadge: SidebarBadgeView?
    let hover: SidebarRowHover
    /// A glass line's character.
    let character: AgentCharacterView?
    /// Initially-clear backing view per column chip (keyed by column index)
    /// for the chip hover highlight.
    let columnHoverViews: [Int: NSView]
    /// The same per agent's line that a click opens.
    let agentHoverViews: [SidebarAgent.Place: NSView]
    /// The armed buttons, keyed like `SidebarHoverTarget`'s button keys.
    let approvalButtons: [String: SidebarBadgeView]
}

/// What changes in a row while the pointer is over it: its "⋯" and the link of what it offers show,
/// where its time and the end of its sentence give way.
@MainActor
struct SidebarRowHover {
    var badges: [SidebarBadgeView] = []
    var atRest: [NSView] = []
    var underPointer: [NSView] = []

    func apply(_ on: Bool) {
        badges.forEach { $0.isCardHovered = on }
        atRest.forEach { $0.isHidden = on }
        underPointer.forEach { $0.isHidden = !on }
    }
}

/// Draws a `SidebarCardLayout`. Two grounds, two meanings: light, the row on
/// screen; amber, the user is waited for.
@MainActor
final class SidebarWorkspaceCardRenderer {
    typealias Metrics = SidebarExpandedMetrics

    private let layout: SidebarCardLayout
    private let yOffset: CGFloat
    /// The row moves (see `SidebarView.animates`): its mark draws a check
    /// when a turn ends.
    private let animates: Bool
    /// When the row's agent ended its turn (`CACurrentMediaTime`), while
    /// its check may still be drawing (see `SidebarView.turnEndNotedAt`).
    private let turnEndedAt: CFTimeInterval?
    /// When the row's pull request became ready to merge, and when it was
    /// merged, while the row still shows it (see SidebarView+Merge).
    private let readyAt: CFTimeInterval?
    private let mergedAt: CFTimeInterval?
    /// How its character comes in, kept as an agent a moment ago (see
    /// SidebarView+Residents).
    private let arrival: SidebarView.CharacterArrival?
    /// What its character showed a moment ago, while the change still
    /// plays (see SidebarView+Characters).
    private let characterChange: SidebarView.CharacterChange?
    /// A glass line's place in its pane: nil for any other row.
    private let glassPlace: GlassPlace?
    /// When the kept agent fell asleep, woke, asked or was answered, while
    /// its row shows it (see SidebarView+Wakes).
    private let agentMoment: SidebarView.AgentMoment?
    /// The clock the row's movements are timed from (`CACurrentMediaTime`).
    private let now: CFTimeInterval
    /// The wall clock its ages and tooltips read (`Clock`).
    private let date: Date

    private var views: [NSView] = []
    private var hitAreas: [SidebarHitArea] = []
    private var menuBadge: SidebarBadgeView?
    private var hover = SidebarRowHover()
    private var character: AgentCharacterView?
    private var columnHoverViews: [Int: NSView] = [:]
    private var agentHoverViews: [SidebarAgent.Place: NSView] = [:]
    private var approvalButtons: [String: SidebarBadgeView] = [:]

    private var workspace: WorkspaceInfo { layout.workspace }
    private var isSelected: Bool {
        workspace.chosenForSquad || (workspace.squad?.selectedMember == nil ? workspace.isActive : workspace.squad?.folded == true)
    }

    private let onOpenPulls: (() -> Void)?
    /// The user checks a step of theirs, by its id.
    private let onCheckStep: ((String) -> Void)?
    private let onOpenAgent: ((SidebarAgent.Place) -> Void)?

    init(
        workspace: WorkspaceInfo, sidebarWidth: CGFloat, yOffset: CGFloat, animates: Bool = true,
        turnEndedAt: CFTimeInterval? = nil, readyAt: CFTimeInterval? = nil, mergedAt: CFTimeInterval? = nil,
        arrival: SidebarView.CharacterArrival? = nil, agentMoment: SidebarView.AgentMoment? = nil,
        characterChange: SidebarView.CharacterChange? = nil, glassPlace: GlassPlace? = nil, now: CFTimeInterval = CACurrentMediaTime(),
        date: Date = Date(), onOpenPulls: (() -> Void)? = nil, onCheckStep: ((String) -> Void)? = nil,
        onOpenAgent: ((SidebarAgent.Place) -> Void)? = nil
    ) {
        self.onOpenPulls = onOpenPulls
        self.onCheckStep = onCheckStep
        self.onOpenAgent = onOpenAgent
        self.date = date
        layout = SidebarCardLayout(workspace: workspace, sidebarWidth: sidebarWidth, now: date)
        self.yOffset = yOffset
        self.animates = animates
        self.turnEndedAt = turnEndedAt
        self.readyAt = readyAt
        self.mergedAt = mergedAt
        self.arrival = arrival
        self.agentMoment = agentMoment
        self.characterChange = characterChange
        // A line laid out as the pane's is drawn as one, wherever it is built.
        self.glassPlace = layout.figure == nil ? nil : glassPlace ?? GlassPlace(isFirst: true, isLast: true)
        self.now = now
    }

    /// A glass line in its pane (`GlassPaneView`): the first and the last
    /// touch the pane's round corners.
    struct GlassPlace: Equatable {
        let isFirst: Bool
        let isLast: Bool
    }

    func render() -> SidebarWorkspaceCardRenderResult {
        let frame = NSRect(
            x: layout.cardX, y: yOffset - layout.height, width: layout.cardWidth, height: layout.height
        )
        if layout.isAsking { append(ground(frame, Theme.Color.waitingGlass, id: Self.askingID)) }
        if isSelected {
            append(ground(frame, layout.isAsking ? Theme.Color.selectionGlassOnAmber : Theme.Color.selectionGlass, id: Self.selectionID))
        }
        let cardHover = ground(frame, nil)
        append(cardHover)
        if let glassPlace, !glassPlace.isFirst {
            let hairline = SidebarBackgroundView(frame: NSRect(x: frame.minX, y: frame.maxY, width: frame.width, height: 1))
            hairline.wantsLayer = true
            hairline.layer?.backgroundColor = Theme.Color.line.cgColor
            append(hairline)
        }
        var top = frame.maxY - layout.paddingY
        buildTitle(top: top)
        top -= layout.title.height
        for piece in layout.pieces {
            top -= piece.gap
            build(piece, top: top)
            top -= piece.height
        }
        buildMergeSweep(frame: frame)
        // Last: the first area under the pointer takes the click.
        hitAreas.append(SidebarHitArea(frame: frame, region: .workspace(workspace.index)))

        return SidebarWorkspaceCardRenderResult(
            bottomY: frame.minY,
            views: views,
            hitAreas: hitAreas,
            cardHoverView: cardHover,
            menuBadge: menuBadge,
            hover: hover,
            character: character,
            columnHoverViews: columnHoverViews,
            agentHoverViews: agentHoverViews,
            approvalButtons: approvalButtons
        )
    }

    static let selectionID = NSUserInterfaceItemIdentifier("nirux.sidebar.selection")
    static let askingID = NSUserInterfaceItemIdentifier("nirux.sidebar.asking")

    /// A fill behind the row, or the band of a line in the agents' pane.
    private func ground(_ frame: NSRect, _ color: NSColor?, id: NSUserInterfaceItemIdentifier? = nil) -> NSView {
        let view: NSView
        if let glassPlace {
            view = Self.glassBand(frame, in: glassPlace, color: color)
        } else {
            view = SidebarBackgroundView(frame: frame)
            view.wantsLayer = true
            view.layer?.cornerRadius = layout.isCompact ? Theme.Radius.control : Theme.Radius.card
            view.layer?.backgroundColor = color?.cgColor
        }
        view.identifier = id
        return view
    }

    // MARK: - Title

    private func buildTitle(top: CGFloat) {
        let midY = top - Metrics.titleRowHeight / 2
        if let squad = workspace.squad {
            let disclosure = SidebarRowButton(.fold, label: "\(squad.folded ? "Expand" : "Collapse") \(workspace.title)",
                                                 frame: NSRect(x: layout.cardX, y: midY - 13, width: 24, height: 26))
            disclosure.setAccessibilityExpanded(!squad.folded)
            disclosure.image = SidebarRenderer.symbol(squad.folded ? "chevron.right" : "chevron.down", color: Theme.SidebarColor.textSecondary, pointSize: 11)
            append(disclosure)
            let crest = SidebarImageView(image: SidebarRenderer.symbol("person.3.fill", color: Theme.SidebarColor.accent, pointSize: 14))
            crest.frame = NSRect(x: layout.cardX + 23, y: midY - 10, width: 23, height: 20)
            crest.setAccessibilityElement(false)
            append(crest)
        } else if let figure = layout.figure {
            buildCharacter(figure, centerY: midY)
        } else if workspace.isLead {
            let icon = SidebarImageView(image: SidebarRenderer.symbol(Theme.Symbol.lead, color: Theme.SidebarColor.accent, pointSize: 13))
            icon.frame = NSRect(x: Metrics.markCenterX + layout.nestIndent - 8, y: midY - 8, width: 16, height: 16)
            icon.setAccessibilityElement(false)
            append(icon)
        } else if let mark = buildMark(layout.mark, centerY: midY), !layout.isCompact, Self.drawsTurnEnd(over: layout.mark) {
            // A turn's end on a task's full row (see `showsTurnEnds`), over its
            // grey dot, or over the ring of the checks its push started.
            buildCheck(over: mark, startedAt: turnEndedAt, holds: true)
        }

        // The "⋯" shows over the time while the pointer is over the row.
        menuButton(frame: NSRect(
            x: layout.maxX - Metrics.menuButtonWidth, y: midY - Metrics.menuButtonHeight / 2,
            width: Metrics.menuButtonWidth, height: Metrics.menuButtonHeight
        ))
        if let end = layout.end {
            let label = NSTextField.sidebarLine(end.text, lineBreakMode: .byClipping)
            let size = NSSize(width: SidebarCardLayout.width(of: end), height: ceil(label.fittingSize.height))
            label.frame = NSRect(x: layout.maxX - size.width, y: midY - size.height / 2, width: size.width, height: size.height)
            label.toolTip = end.toolTip
            label.setAccessibilityLabel(end.spoken)
            append(label)
            hover.atRest.append(label)
        }
        if let budget = layout.budget {
            let width = ceil(budget.size().width) + Theme.Space.sm
            let frame = NSRect(x: layout.maxX - layout.trailingWidth - width, y: midY - 11, width: width, height: 22)
            let button = SidebarRowButton(.budget, label: "Over budget, choices for \(workspace.title)", frame: frame)
            button.attributedTitle = budget
            append(button)
        }

        let title = titleLabel(layout.title, top: top)
        if let hovered = layout.hoveredTitle {
            showUnderPointer(titleLabel(hovered.lines, top: top), insteadOf: title)
            buildCorner(hovered.corner, maxX: layout.maxX - Metrics.menuButtonWidth, top: midY + Metrics.buttonHeight / 2)
        }
        if workspace.squad != nil || workspace.isResident {
            let label = workspace.squad.map { "Open \(workspace.title), shared thread, \($0.members.count) members, \($0.detail)" }
                ?? "Open \(spokenTitle()), private terminal"
            let button = SidebarRowButton(.open, label: label, frame: title.frame)
            button.setAccessibilitySelected(isSelected)
            if let member = workspace.squadMember, member.needsReconnect {
                let help = SidebarSquad.reconnectHelp(member.name)
                title.toolTip = [title.toolTip, help].compactMap(\.self).joined(separator: "\n")
                button.toolTip = title.toolTip
                button.setAccessibilityLabel("\(label). \(help)")
            } else {
                button.toolTip = title.toolTip
            }
            title.setAccessibilityElement(false)
            append(button)
        }
        guard layout.showsNewDot else { return }
        let dot = NSImageView(image: SidebarRenderer.dot(Theme.SidebarColor.accent, diameter: Metrics.newDotSide))
        dot.identifier = Self.newDotID
        dot.setAccessibilityElement(false)
        dot.frame = NSRect(
            x: min(title.frame.maxX, title.frame.minX + ceil(title.fittingSize.width)) + Metrics.newDotGap, y: midY - Metrics.newDotSide / 2,
            width: Metrics.newDotSide, height: Metrics.newDotSide
        )
        append(dot)
    }

    private func titleLabel(_ lines: SidebarCardLayout.Lines, top: CGFloat) -> NSTextField {
        let label = SidebarWrappedText.label(lines.text, lineHeight: lines.lineHeight, maxLines: lines.count)
        label.frame = NSRect(x: layout.textX, y: top - lines.height, width: lines.width, height: lines.height)
        // The time hides under the "⋯" while the pointer is over the row: the title says it too.
        label.toolTip = [titleToolTip(), layout.end?.toolTip].compactMap { $0 }.joined(separator: "\n")
        label.setAccessibilityLabel(spokenTitle())
        append(label)
        return label
    }

    private func showUnderPointer(_ beside: NSView, insteadOf atRest: NSView) {
        beside.isHidden = true
        hover.atRest.append(atRest)
        hover.underPointer.append(beside)
    }

    /// After a kept agent's name: its last wake did something the user hasn't opened its row on.
    static let newDotID = NSUserInterfaceItemIdentifier("nirux.sidebar.agentNews")

    /// The title, then what no other line of the row says aloud: the state of one with no sentence.
    private func spokenTitle() -> String {
        let status = layout.summary.status
        let end = layout.figure == nil ? nil : layout.end?.spoken
        let state = layout.isCompact ? "archived" : layout.sentence != nil || end != nil ? nil : status.tone == .branch ? "at rest" : status.words
        return [
            workspace.title, workspace.isPinned ? "agent" : nil, workspace.isActive ? "selected" : nil, workspace.subtaskText, state,
            layout.showsNewDot ? workspace.last.map { "new since you opened it, \($0.line)" } : nil, end
        ].compactMap(\.self).joined(separator: ", ")
    }

    /// The title's tooltip: what the row may not print — the task it is a
    /// sub-task of, the branch, the changes, the phase, the purpose, the
    /// last summary, the blocker and the next step, whole.
    private func titleToolTip() -> String {
        var lines = [workspace.title]
        for agent in workspace.columns.compactMap(\.agentLabel) { lines.append("Agent: \(agent)") }
        if let subtask = workspace.subtaskText { lines.append(subtask) }
        if let branch = workspace.gitBranch { lines.append("Branch: \(branch)") }
        if let stats = workspace.diffStats { lines.append("Changes: \(SidebarRenderer.formatDiffStats(stats))") }
        lines.append("Phase: \(workspace.phase.displayName)")
        if let purpose = workspace.purpose { lines.append("Purpose: \(purpose)") }
        if let last = workspace.last { lines.append(last.line) }
        if let watch = workspace.watch { lines.append(watch) }
        // An agent's "Last" is its wake's: where its own turns left it reads apart.
        if let summary = workspace.lastSummary, layout.sentence?.whole.hasSuffix(summary) != true, summary != workspace.last?.words {
            lines.append("\(workspace.last == nil ? "Last" : "Status"): \(summary)")
        }
        if let round = workspace.followUp?.roundText { lines.append(round) }
        if let pulls = workspace.pullSummary { lines.append("Pull requests: \(pulls.detail)") }
        let status = layout.summary.status
        if layout.sentence == nil, !layout.summary.isAtRest { lines.append(status.words) }
        lines += workspace.columns.compactMap(\.deferredAgent?.tooltip)
        if let blocker = workspace.blockerText { lines.append("Blocker: \(blocker)") }
        if let next = workspace.nextStepText { lines.append("Next: \(next)") }
        if let held = workspace.heldMessages { lines.append(held.line) }
        if let file = workspace.frontPill { lines.append("\(file) waits in its front editor") }
        if workspace.columns.contains(where: { $0.isEditor && $0.editorIsDirty }) { lines.append("Unsaved changes in the editor") }
        if workspace.lastActivityAt == nil { lines.append("No activity yet") }
        if let usage = workspace.usage { lines.append(usage.toolTip(now: date.timeIntervalSince1970)) }
        return lines.joined(separator: "\n")
    }

    /// The row's state as the glass interface's state icon (`StateIcon`,
    /// as on the rail, the command bar and the inbox): a wait's amber disc
    /// with its reason, from the column that waits; a failure's "!"; work's
    /// ring with its station; a finished turn's grey check; checks passed,
    /// merged, blocked, asking its parent. The ring of checks that run
    /// (the family's dashed ring) turns while rows may move. Returns the
    /// icon a turn's end draws its check over (the grey ring, the grey
    /// check, the ring of checks).
    @discardableResult
    private func buildMark(_ mark: SidebarRowMark, centerY: CGFloat) -> NSView? {
        let center = NSPoint(x: Metrics.markCenterX + layout.nestIndent, y: centerY)
        if mark == .checksRunning { return buildChecksRing(center: center) }
        // Only the row's own mark waits for the user: a compact row's is
        // merged or grey. The sentence says it to VoiceOver.
        let icon = mark == .needsYou ? workspace.stateIcon(summary: layout.summary) : StateIcon(mark: mark, station: workspace.station)
        let host = Self.stateIconView(icon, size: Metrics.stateIconSize, center: center)
        append(host)
        // Drawn once, when the checks pass in front of the user.
        if mark == .readyToMerge { buildCheck(over: host, startedAt: readyAt, holds: false) }
        return Self.drawsTurnEnd(over: mark) ? host : nil
    }

    /// A state icon centred on `center`, in a host that takes no click (as
    /// the dot didn't) and has a layer of its own: a check drawn over it
    /// fades it meanwhile. The rows, the Lead's row and the catch-up card.
    static func stateIconView(_ icon: StateIcon, size: CGFloat, center: NSPoint) -> SidebarBackgroundView {
        let host = SidebarBackgroundView(frame: NSRect(x: center.x - size / 2, y: center.y - size / 2, width: size, height: size))
        host.wantsLayer = true
        let view = StateIconView(icon, size: size, tint: icon.sidebarColor)
        view.frame = host.bounds
        view.setAccessibilityElement(false)
        host.addSubview(view)
        return host
    }

    /// A glass line's band, for its tint or the pointer's: its frame out to
    /// the lines beside it (the gap between two is theirs, half each), round
    /// where it touches the pane's corners.
    static func glassBand(_ frame: NSRect, in place: GlassPlace, color: NSColor? = nil) -> GlassBandView {
        let above = place.isFirst ? 0 : Metrics.workspaceGap / 2
        let below = place.isLast ? 0 : Metrics.workspaceGap / 2
        // The layer's y goes up.
        let corners = CACornerMask(place.isFirst ? [.layerMinXMaxYCorner, .layerMaxXMaxYCorner] : [])
            .union(place.isLast ? [.layerMinXMinYCorner, .layerMaxXMinYCorner] : [])
        let band = GlassBandView(
            frame: NSRect(x: frame.minX, y: frame.minY - below, width: frame.width, height: frame.height + above + below), .line(corners)
        )
        band.fill = color?.cgColor
        return band
    }

    /// The line's glass character in its state. What it showed a moment ago
    /// turns into it (`characterChange`), and one just kept arrives: both
    /// timed from their moment, so a rebuild in the middle carries on.
    private func buildCharacter(_ figure: GlassFigure, centerY: CGFloat) {
        let side = Metrics.glassCharacterSize
        let view = AgentCharacterView(figure, state: layout.characterState, side: side, showsZ: true, moves: animates)
        view.frame.origin = NSPoint(x: Metrics.glassCharacterCenterX + layout.nestIndent - side / 2, y: centerY - side / 2)
        if let characterChange { view.play(from: characterChange.from, since: characterChange.at) }
        switch arrival {
        case .grows(let since)?: view.arrive(since: since)
        case .lands(let at)?: view.land(at: at)
        case nil: break
        }
        append(view)
        character = view
    }

    /// Whether a turn's end can show on this workspace's row: an archived
    /// task's compact row stays quiet, and the Lead's has no grey dot.
    static func showsTurnEnds(_ workspace: WorkspaceInfo) -> Bool {
        !workspace.isLead && !workspace.showsCompactRow
    }

    /// The marks a turn's end draws its check over: the grey dot, the grey
    /// check of a finished turn, and the ring of checks that run (an agent
    /// that pushed, then stopped).
    static func drawsTurnEnd(over mark: SidebarRowMark) -> Bool {
        mark == .idle || mark == .finished || mark == .checksRunning
    }

    // MARK: - Motion

    static let turnEndCheckID = NSUserInterfaceItemIdentifier("nirux.sidebar.turnEndCheck")
    static let checksRingID = NSUserInterfaceItemIdentifier("nirux.sidebar.checksRing")
    static let mergeSweepID = NSUserInterfaceItemIdentifier("nirux.sidebar.mergeSweep")
    static let checkDrawKey = "draw"
    static let checksRingKey = "turn"
    static let mergeSweepKey = "sweep"
    /// How long the merge's sweep takes to cross its row.
    static let mergeSweepDuration: CFTimeInterval = 1.0
    /// The check drawn when a pull request's checks pass.
    static let readyCheckDuration: CFTimeInterval = 0.6
    /// How long a turn's end shows on its row: the check draws, holds,
    /// then gives way to the grey dot.
    static let checkDuration: CFTimeInterval = 1.6
    /// One turn of the ring that says a pull request's checks run.
    static let checksRingDuration: CFTimeInterval = 1.6

    /// The pull request's checks run: a grey ring turns where the row's
    /// mark is, in step with every other one. A still dashed ring while
    /// rows may not move, and for an archived task, whose pull request
    /// isn't read again: nothing turns there for ever.
    private func buildChecksRing(center: NSPoint) -> NSView {
        let size = Metrics.stateIconSize
        let icon = StateIcon(.waiting, stage: StateIcon.stage(of: workspace.station))
        guard animates, !workspace.isInactive else {
            // Still: the family's own dashed ring.
            let still = Self.stateIconView(icon, size: size, center: center)
            still.identifier = Self.checksRingID
            append(still)
            return still
        }
        // One arc of the family's ring going round, its station inside.
        let host = SidebarBackgroundView(frame: NSRect(x: center.x - size / 2, y: center.y - size / 2, width: size, height: size))
        host.identifier = Self.checksRingID
        host.wantsLayer = true
        let ring = icon.ringLayer(side: size)
        ring.strokeColor = icon.sidebarColor.cgColor
        ring.lineCap = .round
        ring.strokeEnd = 0.37
        let turn = CABasicAnimation(keyPath: "transform.rotation.z")
        turn.fromValue = 0
        turn.toValue = -2 * Double.pi
        turn.duration = Self.checksRingDuration
        turn.repeatCount = .infinity
        // Began when the clock's current turn did: a rebuilt row's
        // ring carries on exactly where the old one was.
        turn.beginTime = now - now.truncatingRemainder(dividingBy: turn.duration)
        // Endless, so under the lights' cap
        // (`CABasicAnimation.lightMovement`), and slow enough to stay
        // smooth at that rate.
        turn.preferredFrameRateRange = CAFrameRateRange(minimum: 8, maximum: 15, preferred: 15)
        ring.add(turn, forKey: Self.checksRingKey)
        host.layer?.addSublayer(ring)
        if let pie = icon.pieLayer(side: size) {
            pie.fillColor = icon.sidebarColor.cgColor
            host.layer?.addSublayer(pie)
        }
        append(host)
        return host
    }

    /// At the merge, one sweep of light crosses the row. Timed from the
    /// moment the pull request was seen merged: a rebuild in the middle
    /// carries on, and once it is over nothing is built.
    private func buildMergeSweep(frame: NSRect) {
        guard animates, let mergedAt, now - mergedAt < Self.mergeSweepDuration else { return }
        let host = SidebarBackgroundView(frame: frame)
        host.identifier = Self.mergeSweepID
        host.wantsLayer = true
        host.layer?.masksToBounds = true
        host.layer?.cornerRadius = Theme.Radius.card
        let width = frame.width * 0.5
        let green = Theme.Color.working
        let band = CAGradientLayer()
        band.startPoint = CGPoint(x: 0, y: 0.5)
        band.endPoint = CGPoint(x: 1, y: 0.5)
        band.colors = ([0, 0.24, 0] as [CGFloat]).map { green.withAlphaComponent($0).cgColor }
        // Rests out of sight: a sweep that never runs shows nothing.
        band.frame = CGRect(x: -width, y: 0, width: width, height: frame.height)
        host.layer?.addSublayer(band)
        let sweep = CABasicAnimation(keyPath: "position.x")
        sweep.fromValue = -width / 2
        sweep.toValue = frame.width + width / 2
        sweep.duration = Self.mergeSweepDuration
        sweep.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)
        sweep.beginTime = mergedAt
        sweep.fillMode = .backwards
        band.add(sweep, forKey: Self.mergeSweepKey)
        append(host)
    }

    static let arriveKey = "arrive"
    static let arriveSpringKey = "arrive.spring"

    /// `view` comes in on `kind`'s moment, `delay` after it: faded in and
    /// risen `rising` points on a birth's spring.
    private func arrive(_ view: NSView, after delay: CFTimeInterval, on kind: SidebarView.AgentMoment.Kind, rising: CGFloat) {
        guard animates, let moment = agentMoment, moment.kind == kind, now - moment.at < SidebarView.AgentMoment.duration else { return }
        view.wantsLayer = true
        view.layer?.add(SidebarView.birthAppearance(at: moment.at + delay), forKey: Self.arriveKey)
        view.layer?.add(SidebarView.birthSpring(from: -rising, at: moment.at + delay, damping: 18), forKey: Self.arriveSpringKey)
    }

    /// A kept agent that asks: what its row grew by comes in, its buttons
    /// one after another.
    private func arriveOneAfterAnother(_ added: ArraySlice<NSView>) {
        guard workspace.isResident else { return }
        var button = 0
        for view in added {
            if view is SidebarBadgeView {
                arrive(view, after: 0.2 + 0.05 * CFTimeInterval(button), on: .asked, rising: 6)
                button += 1
            } else {
                arrive(view, after: 0.12, on: .asked, rising: 4)
            }
        }
    }

    /// A green check is stroked where the row's mark is. At a turn's end
    /// (`holds`) it stays about a second, then gives way to the grey dot;
    /// when a pull request becomes ready, it gives way at once to the
    /// check the row keeps. Timed from `startedAt`, so a rebuild in the
    /// middle carries on; once it is over the mark alone is built.
    private func buildCheck(over dot: NSView, startedAt: CFTimeInterval?, holds: Bool) {
        let duration = holds ? Self.checkDuration : Self.readyCheckDuration
        guard animates, let turnEndedAt = startedAt, now - turnEndedAt < duration else { return }
        let size: CGFloat = 12
        let host = SidebarBackgroundView(frame: NSRect(
            x: dot.frame.midX - size / 2, y: dot.frame.midY - size / 2, width: size, height: size
        ))
        host.identifier = Self.turnEndCheckID
        host.wantsLayer = true
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 2.25, y: 5.6))
        path.addLine(to: CGPoint(x: 4.65, y: 3.2))
        path.addLine(to: CGPoint(x: 9.75, y: 8.4))
        let check = CAShapeLayer()
        check.frame = host.bounds
        check.path = path
        check.fillColor = nil
        check.strokeColor = Theme.Color.working.cgColor
        check.lineWidth = 1.6
        check.lineCap = .round
        check.lineJoin = .round
        // Gone once its time is over, whether or not the animations ran.
        check.opacity = 0
        host.layer?.addSublayer(check)

        let draw = CABasicAnimation(keyPath: "strokeEnd")
        draw.fromValue = 0
        draw.toValue = 1
        draw.duration = 0.45
        draw.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)
        let show = CAKeyframeAnimation(keyPath: "opacity")
        show.values = [1, 1, 0]
        show.keyTimes = [0, 0.75, 1]
        show.duration = duration
        // The mark waits for the check to leave.
        let wait = CAKeyframeAnimation(keyPath: "opacity")
        wait.values = [0, 0, 1]
        wait.keyTimes = [0, 0.75, 1]
        wait.duration = duration
        for animation in [draw, show, wait] as [CAAnimation] {
            animation.beginTime = turnEndedAt
            animation.fillMode = .backwards
        }
        check.add(draw, forKey: Self.checkDrawKey)
        check.add(show, forKey: "show")
        dot.layer?.add(wait, forKey: "wait")
        append(host)
    }

    // MARK: - Under the title

    private func build(_ piece: SidebarCardLayout.Piece, top: CGFloat) {
        switch piece.content {
        case .sentence(let sentence):
            buildSentence(sentence, top: top)
            if let corner = sentence.corner { buildCorner(corner, maxX: layout.maxX, top: top - sentence.cornerTop) }
        case .words(let lines): append(label(lines, top: top))
        case .squadColumn(let member):
            let frame = NSRect(x: layout.cardX + Metrics.nestIndent, y: top - piece.height,
                               width: layout.cardWidth - Metrics.nestIndent, height: piece.height)
            if member.isSelected { append(ground(frame, Theme.Color.selectionGlass, id: Self.selectionID)) }
            let face = AgentCharacterView(.agent(member.character), state: member.isWorking ? .working : .idle, side: 24, moves: animates)
            face.frame.origin = NSPoint(x: frame.minX + 8, y: frame.midY - 12)
            append(face)
            let name = NSTextField(labelWithString: member.name)
            name.font = Theme.Font.title
            name.textColor = Theme.Color.textPrimary
            name.lineBreakMode = .byTruncatingTail
            name.frame = NSRect(x: frame.minX + 41, y: frame.midY - 9, width: max(0, frame.width - 50), height: 18)
            name.setAccessibilityElement(false)
            append(name)
            let button = SidebarRowButton(.member(member.agentUUID), label: "Open \(member.name), private terminal", frame: frame)
            button.setAccessibilitySelected(member.isSelected)
            append(button)
        case .action(let action):
            let before = views.count
            buildAction(action, top: top)
            arriveOneAfterAnother(views[before...])
        case .steps:
            let steps = SidebarPlanRowRenderer.stepViews(
                workspace.planSteps, x: layout.textX + Metrics.labelInset, maxX: layout.maxX, top: top,
                agentWorks: layout.mark == .working, onCheck: onCheckStep
            )
            steps.views.forEach(append)
            hitAreas += steps.hitAreas
        case .agents(let agents):
            for (index, agent) in agents.enumerated() {
                buildAgent(agent, top: top - CGFloat(index) * SidebarPlanRowRenderer.stepHeight)
            }
        case let .strip(chips, links):
            buildChips(chips, top: top)
            let width = SidebarCardLayout.width(of: links, gap: Metrics.linkGap, \.width)
            buildLinks(links, x: chips.isEmpty ? layout.textX + Metrics.labelInset : layout.maxX - width, top: top, height: piece.height)
        }
    }

    private func buildAgent(_ agent: SidebarAgent, top: CGFloat) {
        let height = SidebarPlanRowRenderer.stepHeight
        let (markState, color): (SidebarStepMark.State, NSColor) = switch agent.state {
        case .working: (.working, Theme.SidebarColor.textOnPane)
        case .needsYou: (.forUser, Theme.SidebarColor.waiting)
        case .atRest, .ended: (.open, Theme.SidebarColor.textOnPane)
        }
        if let place = agent.place { buildOpenLine(agent, place, top: top) }
        let mark = SidebarStepMark(state: markState)
        mark.frame = NSRect(x: layout.textX + Metrics.labelInset, y: top - (height + 10) / 2, width: 10, height: 10)
        append(mark)
        let state = NSTextField.sidebarLine(NSAttributedString(
            string: agent.state.rawValue, attributes: [.font: Theme.Font.caption, .foregroundColor: color]
        ))
        let stateSize = NSSize(width: ceil(state.fittingSize.width), height: ceil(state.fittingSize.height))
        state.frame = NSRect(origin: NSPoint(x: layout.maxX - stateSize.width, y: top - (height + stateSize.height) / 2), size: stateSize)
        state.setAccessibilityElement(false)
        append(state)
        let name = NSTextField.sidebarLine(NSAttributedString(
            string: agent.name, attributes: [.font: Theme.Font.body, .foregroundColor: Theme.Color.textPrimary]
        ))
        let x = mark.frame.maxX + Theme.Space.xs
        let nameHeight = ceil(name.fittingSize.height)
        name.frame = NSRect(x: x, y: top - (height + nameHeight) / 2, width: max(0, state.frame.minX - Theme.Space.xs - x), height: nameHeight)
        name.toolTip = [agent.name, agent.type].compactMap(\.self).joined(separator: "\n")
        name.setAccessibilityLabel("\(agent.name), \(agent.state.rawValue)")
        append(name)
    }

    /// Under a line that a click opens: its light while its agent is on screen, the pointer's outline, VoiceOver's button.
    private func buildOpenLine(_ agent: SidebarAgent, _ place: SidebarAgent.Place, top: CGFloat) {
        let height = SidebarPlanRowRenderer.stepHeight
        let x = layout.textX + Metrics.labelInset - Theme.Space.xs
        let frame = NSRect(x: x, y: top - height, width: layout.maxX + Theme.Space.xs - x, height: height)
        func ground() -> SidebarBackgroundView {
            let view = SidebarBackgroundView(frame: frame)
            view.wantsLayer = true
            view.layer?.cornerRadius = Theme.Radius.chip
            append(view)
            return view
        }
        if agent.isShown { ground().layer?.backgroundColor = Theme.Color.shownAgent.cgColor }
        let hover = ground()
        hover.layer?.borderWidth = 1
        hover.layer?.borderColor = NSColor.clear.cgColor
        agentHoverViews[place] = hover
        let button = SidebarSectionToggleView(frame: frame)
        button.setAccessibilityLabel("Show \(agent.name)")
        button.setAccessibilityValue(agent.isShown ? "shown" : nil)
        button.onPress = { [onOpenAgent] in onOpenAgent?(place) }
        append(button)
        hitAreas.append(SidebarHitArea(frame: frame, region: .agent(workspaceIndex: workspace.index, place)))
    }

    /// Whole for VoiceOver and the tooltip, cut or not.
    private func label(_ lines: SidebarCardLayout.Lines, top: CGFloat) -> NSTextField {
        let label = SidebarWrappedText.label(lines.text, lineHeight: lines.lineHeight, maxLines: lines.count)
        label.frame = NSRect(x: layout.textX, y: top - lines.height, width: lines.width, height: lines.height)
        label.toolTip = lines.whole
        if lines.isCut { label.setAccessibilityLabel(lines.whole) }
        return label
    }

    /// The sentence. One that does something (a Mission question's popover,
    /// an answer to paste) is a link as wide as its words; any other is the
    /// row's, where one clicks to switch rows.
    private func buildSentence(_ sentence: SidebarCardLayout.Sentence, top: CGFloat) {
        let status = layout.summary.status
        let label = self.label(sentence.lines, top: top)
        label.toolTip = [statusToolTip(status, words: sentence.lines.whole), sentence.explanation].compactMap(\.self).joined(separator: "\n")
        if let question = shownQuestion(status) { Self.describe(label, question: question) }
        append(label)
        arrive(label, after: 0, on: .fellAsleep, rising: 5)
        if let hovered = sentence.hovered {
            let beside = self.label(hovered, top: top)
            beside.toolTip = label.toolTip
            append(beside)
            showUnderPointer(beside, insteadOf: label)
        }
        guard let action = status.action else { return }
        let url = switch action {
        case .missionQuestion(let columnIndex): SidebarView.missionQuestionActionURL(workspaceIndex: workspace.index, columnIndex: columnIndex)
        case .pasteCloudAnswer(let answer): answer.url
        case .ask: SidebarView.askActionURL(workspaceID: workspace.id)
        }
        // Over the link's words only ("Paste it"), else the whole text.
        let text = label.attributedStringValue
        let link = status.linkText.map { (text.string as NSString).range(of: $0, options: .backwards) }
        let words = link.flatMap { $0.location == NSNotFound ? nil : $0 } ?? NSRange(location: 0, length: text.length)
        for line in SidebarWrappedText.frames(of: words, in: text, width: label.frame.width, maxLines: sentence.lines.count) {
            let frame = NSRect(x: label.frame.minX + line.minX, y: label.frame.maxY - line.maxY, width: line.width, height: line.height)
            hitAreas.append(SidebarHitArea(frame: frame.insetBy(dx: -4, dy: -2), region: .link(url: url, label: label)))
        }
    }

    /// What the row offers, armed and hovered like Allow / Deny.
    private func buildCorner(_ corner: SidebarCardLayout.Corner, maxX: CGFloat, top: CGFloat) {
        let button = corner.isNeeded ? SidebarActionButton.secondary(corner.title, label: "\(corner.title): \(workspace.title)")
            : SidebarActionButton.link(corner.title, label: "\(corner.title): \(workspace.title)")
        button.toolTip = corner.toolTip
        let overhang = corner.isNeeded ? 0 : Metrics.cornerLinkPaddingX - Metrics.labelInset
        button.frame = NSRect(x: maxX + overhang - corner.width, y: top - Metrics.buttonHeight, width: corner.width, height: Metrics.buttonHeight)
        if corner.hidesUntilHover {
            button.hidesUntilHover = true
            hover.badges.append(button)
        }
        let before = views.count
        append(button)
        arriveOneAfterAnother(views[before...])
        let region = SidebarHitRegion.offer(workspaceIndex: workspace.index, workspaceID: workspace.id, action: corner.action)
        if let key = SidebarView.armedButtonKey(for: region) { approvalButtons[key] = button }
        // Before the "⋯" just above it, whose area is larger than its dots.
        hitAreas.insert(SidebarHitArea(frame: button.frame, region: region), at: 0)
    }

    /// The Mission question the sentence shows, asked or answered.
    private func shownQuestion(_ status: SidebarStatusLine) -> SidebarMissionQuestion? {
        if case .missionQuestion(let columnIndex)? = status.action {
            return workspace.columns.first { $0.index == columnIndex }?.missionQuestion
        }
        return layout.mark == .asking ? WorkspaceInfo.questionColumn(in: workspace.columns)?.missionQuestion : nil
    }

    /// What the line can't hold: what the agent waits on. A Mission question's: `describe`.
    private func statusToolTip(_ status: SidebarStatusLine, words: String) -> String {
        switch status.action {
        case .missionQuestion?:
            return status.text
        case .pasteCloudAnswer?:
            return "Paste the answer into Claude’s prompt. Press Enter in the terminal when ready."
        case .ask?:
            return words + "\nClick to read it and answer."
        case nil:
            let asking = workspace.columns.first { $0.attention == .waiting } ?? workspace.columns.first { $0.attention == .error }
            return [words, status.detail ?? asking?.attentionToolTip].compactMap { $0 }.joined(separator: "\n")
        }
    }

    private func buildLinks(_ links: [SidebarCardLink], x: CGFloat, top: CGFloat, height: CGFloat) {
        var x = x
        for link in links {
            let width = min(link.width, layout.maxX - x)
            let label = NSTextField.sidebarLine(link.text, lineBreakMode: width < link.width ? .byTruncatingTail : .byClipping)
            let textHeight = ceil(label.fittingSize.height)
            label.frame = NSRect(
                x: x - Metrics.labelInset, y: top - (height + textHeight) / 2, width: width + 2 * Metrics.labelInset, height: textHeight
            )
            label.toolTip = link.toolTip
            append(label)
            x += width + Metrics.linkGap
            guard let url = link.url else { continue }
            let area = NSRect(x: label.frame.minX, y: top - height, width: label.frame.width, height: height).insetBy(dx: -2, dy: -2)
            hitAreas.append(SidebarHitArea(frame: area, region: .link(url: url, label: label)))
            guard url.hasPrefix(SidebarView.sessionPullsPrefix) else { continue }
            label.setAccessibilityElement(false)
            let control = SidebarSectionToggleView(frame: area)
            control.role = .link
            control.takesKeyboard = true
            control.focusRingType = .exterior
            control.toolTip = link.toolTip
            control.setAccessibilityLabel("\(workspace.title), \(link.toolTip)")
            control.onPress = onOpenPulls
            append(control)
        }
    }

    private func buildChips(_ chips: [SidebarColumnChip], top: CGFloat) {
        let rowY = top - Metrics.chipHeight
        var x = layout.textX + Metrics.labelInset
        for chip in chips {
            let frame = NSRect(x: x, y: rowY, width: min(chip.width, layout.maxX - x), height: Metrics.chipHeight)
            x += chip.width + Metrics.chipGap
            let background = SidebarBackgroundView(frame: frame)
            background.wantsLayer = true
            background.layer?.cornerRadius = Theme.Radius.chip
            background.layer?.backgroundColor = chip.fillColor.cgColor
            append(background)
            // The pointer's: an outline, since a lighter fill would cost the words their contrast.
            let hover = SidebarBackgroundView(frame: frame)
            hover.wantsLayer = true
            hover.layer?.cornerRadius = Theme.Radius.chip
            hover.layer?.borderWidth = 1
            hover.layer?.borderColor = NSColor.clear.cgColor
            append(hover)
            columnHoverViews[chip.column.index] = hover

            let label = NSTextField.sidebarLine(chip.text, lineBreakMode: .byClipping)
            let height = ceil(label.fittingSize.height)
            label.frame = NSRect(
                x: frame.minX + Metrics.chipPaddingX - 2, y: rowY + (Metrics.chipHeight - height) / 2,
                width: max(0, frame.width - Metrics.chipPaddingX * 2) + 4, height: height
            )
            label.toolTip = chip.toolTip
            label.setAccessibilityLabel(chip.accessibilityLabel)
            append(label)
            // A focused column that waits or broke keeps a sign of focus.
            if chip.column.isFocused, [.waiting, .error].contains(chip.style) {
                background.layer?.borderWidth = 1
                background.layer?.borderColor = Theme.SidebarColor.accent.withAlphaComponent(0.6).cgColor
            }
            hitAreas.append(SidebarHitArea(
                frame: frame.insetBy(dx: -Metrics.chipGap / 2, dy: -2),
                region: .column(workspaceIndex: workspace.index, columnIndex: chip.column.index)
            ))
        }
    }

    // MARK: - What it asks or offers

    private func buildAction(_ action: SidebarCardAction, top: CGFloat) {
        let x = layout.textX
        let width = layout.textWidth
        switch action {
        case let .approval(columnIndex, _, approval):
            add(SidebarApprovalBlockRenderer(
                approval: approval, workspaceIndex: workspace.index, columnIndex: columnIndex, x: x, width: width, top: top
            ).render())
        case let .talk(consent):
            add(SidebarTalkBlockRenderer(consent: consent, workspaceIndex: workspace.index, x: x, width: width, top: top).render())
        case let .turnQuestion(columnIndex, question):
            add(SidebarTurnQuestionBlockRenderer(
                question: question, workspaceIndex: workspace.index, columnIndex: columnIndex, x: x, width: width, top: top
            ).render())
        case let .missionRecommendation(columnIndex, question):
            add(SidebarMissionRecommendationBlockRenderer(
                question: question, workspaceIndex: workspace.index, columnIndex: columnIndex, x: x, width: width, top: top
            ).render())
        case let .dialog(columnIndex, dialog):
            add(SidebarDialogBlockRenderer(
                dialog: dialog, workspaceIndex: workspace.index, columnIndex: columnIndex, x: x, width: width, top: top
            ).render())
        case let .missionQuestion(columnIndex, question):
            let label = wrappedActionLine(Self.missionQuestionText(question), maxLines: Metrics.missionQuestionMaxLines, top: top)
            append(label)
            Self.describe(label, question: question)
            guard !question.isAnswered else { return }
            hitAreas.append(SidebarHitArea(
                frame: label.frame.insetBy(dx: -2, dy: -2),
                region: .link(
                    url: SidebarView.missionQuestionActionURL(workspaceIndex: workspace.index, columnIndex: columnIndex),
                    label: label
                )
            ))
        case .next(let text):
            let label = wrappedActionLine(Self.nextText(text), maxLines: Metrics.nextStepMaxLines, top: top)
            label.toolTip = "Next: \(text)"
            append(label)
        case .moveToFeature:
            let label = NSTextField.sidebarLine(Self.actionText("In no feature", link: "Move to…"))
            label.toolTip = "Puts the task in one of the day plan's features."
            label.setAccessibilityLabel("In no feature, move to a feature")
            label.frame = NSRect(
                x: layout.textX, y: top - Metrics.actionLineHeight,
                width: layout.textWidth, height: Metrics.actionLineHeight
            )
            append(label)
            hitAreas.append(SidebarHitArea(
                frame: label.frame.insetBy(dx: -2, dy: -2),
                region: .link(url: SidebarView.moveToFeatureActionURL(workspaceID: workspace.id), label: label)
            ))
        case .frontPill(let file):
            let label = NSTextField.sidebarLine(NSAttributedString(string: file + "  " + NiruxShortcuts.frontEditor.chord.display, attributes: [
                .font: Theme.Font.captionEmphasized, .foregroundColor: Theme.SidebarColor.accent
            ]))
            label.toolTip = "An agent showed this while you were busy: click the task to see it in its front editor."
            label.frame = NSRect(
                x: layout.textX, y: top - Metrics.actionLineHeight,
                width: layout.textWidth, height: Metrics.actionLineHeight
            )
            append(label)
        case .heldMessages(let held):
            let label = NSTextField.sidebarLine(NSAttributedString(string: held.line, attributes: [
                .font: Theme.Font.caption, .foregroundColor: Theme.SidebarColor.textOnPane
            ]))
            label.toolTip = held.tooltip
            label.frame = NSRect(
                x: layout.textX, y: top - Metrics.actionLineHeight,
                width: layout.textWidth, height: Metrics.actionLineHeight
            )
            append(label)
        }
    }

    /// A line that wraps: as tall as
    /// `SidebarExpandedMetrics.height(of:width:)` counts it.
    private func wrappedActionLine(_ text: NSAttributedString, maxLines: Int, top: CGFloat) -> NSTextField {
        let width = layout.textWidth
        let height = SidebarWrappedText.height(text, width: width, lineHeight: Metrics.actionLineHeight, maxLines: maxLines)
        let label = SidebarWrappedText.label(text, lineHeight: Metrics.actionLineHeight, maxLines: maxLines)
        label.frame = NSRect(x: layout.textX, y: top - height, width: width, height: height)
        return label
    }

    /// "In no feature · Move to…": grey, the link in the accent.
    private static func actionText(_ title: String, link: String) -> NSAttributedString {
        let font = Theme.Font.caption
        let result = NSMutableAttributedString(string: title + " · ", attributes: [
            .font: font, .foregroundColor: Theme.SidebarColor.textOnPane
        ])
        result.append(NSAttributedString(string: link, attributes: [.font: font, .foregroundColor: Theme.SidebarColor.accent]))
        return result
    }

    /// "Asking web-main · <question>", "Dismissed · <question>", or that its
    /// answer is ready.
    static func missionQuestionText(_ question: SidebarMissionQuestion) -> NSAttributedString {
        let font = Theme.Font.caption
        guard !question.isAnswered else {
            return NSAttributedString(string: answeredText(question), attributes: [
                .font: font, .foregroundColor: Theme.SidebarColor.textOnPane
            ])
        }
        let heading = question.isDismissed ? "Dismissed" : "Asking \(question.parentTitle)"
        let words = [heading, AgentText.clean(question.text, maxLength: 300)].compactMap(\.self)
        return NSAttributedString(string: words.joined(separator: " · "), attributes: [
            .font: font, .foregroundColor: Theme.SidebarColor.textOnPane
        ])
    }

    /// The meaning first: a long parent title is what the line cuts.
    static func answeredText(_ question: SidebarMissionQuestion) -> String {
        question.parentTitle == "you" ? "Your answer is ready" : "Answer ready · from \(question.parentTitle)"
    }

    /// A Mission question's tooltip and VoiceOver label, on the status line
    /// or its own line: the whole question (or answer) and what happens.
    static func describe(_ label: NSTextField, question: SidebarMissionQuestion) {
        if question.isAnswered {
            label.toolTip = "Answer from \(question.parentTitle): \(question.text)\n\nNirux types it into this agent’s "
                + "prompt once its turn is over and nothing is typed there. A Claude started since it asked "
                + "takes it after one prompt from you."
            label.setAccessibilityLabel("Answer from \(question.parentTitle) waiting: \(question.text)")
        } else {
            label.toolTip = ([question.text] + [question.recommendationLine, "\(question.explanation) Click to answer."].compactMap { $0 })
                .joined(separator: "\n\n")
            let heading = question.isDismissed ? "Dismissed question"
                : question.handOff == nil ? "Asking \(question.parentTitle)" : "Needs you, a question"
            label.setAccessibilityLabel("\(heading): \(question.text)")
        }
    }

    static func nextText(_ text: String) -> NSAttributedString {
        let font = Theme.Font.caption
        let result = NSMutableAttributedString(string: "Next", attributes: [
            .font: font, .foregroundColor: Theme.SidebarColor.textOnPane
        ])
        result.append(SidebarColumnChip.spacer(6))
        result.append(NSAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: Theme.SidebarColor.textOnPane
        ]))
        return result
    }

    private func add(_ block: SidebarApprovalBlockRenderer.Result) {
        views += block.views
        hitAreas += block.hitAreas
        approvalButtons.merge(block.buttons) { _, new in new }
    }

    // MARK: - Pieces

    /// "⋯": the workspace menu, shown while the pointer is over the row; it
    /// answers clicks either way.
    private func menuButton(frame: NSRect) {
        let badge = SidebarBadgeView(text: "", textColor: Theme.SidebarColor.textOnPane, fillColor: .clear, font: Theme.Font.caption)
        badge.frame = frame
        badge.symbolName = Theme.Symbol.more
        badge.hoverTextColor = Theme.Color.textPrimary
        badge.hoverFillColor = Theme.Color.fillPressed
        badge.hidesUntilHover = true
        badge.toolTip = "Workspace actions"
        badge.setAccessibilityElement(true)
        badge.setAccessibilityRole(.button)
        badge.setAccessibilityLabel("Workspace actions")
        menuBadge = badge
        hover.badges.append(badge)
        append(badge)
        hitAreas.append(SidebarHitArea(frame: frame.insetBy(dx: -4, dy: -2), region: .workspaceMenu(workspace.index)))
    }

    private func append(_ view: NSView) {
        views.append(view)
    }
}

/// An image drawn in its frame, aspect kept; clicks go through to the
/// sidebar's hit areas.
final class SidebarImageView: NSView {
    let image: NSImage?

    init(image: NSImage?) {
        self.image = image
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .image }

    override func draw(_ dirtyRect: NSRect) {
        guard let image, image.size.width > 0, image.size.height > 0 else { return }
        let scale = min(bounds.width / image.size.width, bounds.height / image.size.height, 1)
        let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        image.draw(in: NSRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                              width: size.width, height: size.height))
    }
}

/// A row's buttons: drawn, but in `NiruxButton`'s looks and
/// small size (the glass interface, 3.4), so that a row, the inbox and the
/// callout show the same buttons.
@MainActor
enum SidebarActionButton {
    /// Allow: the one action the block recommends.
    static func primary(_ title: String, label: String) -> SidebarBadgeView {
        configured(looking(.primary, title), label: label)
    }

    static func secondary(_ title: String, label: String) -> SidebarBadgeView { configured(looking(.secondary, title), label: label) }

    /// "Clean up", at the right of a row's sentence.
    static func link(_ title: String, label: String) -> SidebarBadgeView {
        let button = looking(.quiet, title, ink: Theme.SidebarColor.accent, font: SidebarCardLayout.Corner.font(isNeeded: false))
        return configured(button, label: label)
    }

    /// Dismiss: a grey word without a frame, lit under the pointer.
    static func quiet(_ title: String, label: String) -> SidebarBadgeView {
        configured(looking(.quiet, title, ink: Theme.SidebarColor.textOnPane), label: label)
    }

    /// A drawn button in `kind`'s look, at rest and under the pointer.
    private static func looking(
        _ kind: NiruxButton.Kind, _ title: String, ink: NSColor? = nil, font: NSFont = NiruxButton.Size.small.font
    ) -> SidebarBadgeView {
        let rest = NiruxButton.look(kind, hovered: false, pressed: false, enabled: true)
        let hover = NiruxButton.look(kind, hovered: true, pressed: false, enabled: true)
        let button = SidebarBadgeView(text: title, textColor: ink ?? rest.text, fillColor: rest.fill, font: font)
        button.borderColor = rest.border
        button.hoverFillColor = hover.fill
        button.hoverTextColor = hover.text
        return button
    }

    private static func configured(_ button: SidebarBadgeView, label: String) -> SidebarBadgeView {
        // A capsule, as `NiruxButton`.
        button.cornerRadius = SidebarExpandedMetrics.buttonHeight / 2
        button.toolTip = label
        button.setAccessibilityElement(true)
        button.setAccessibilityRole(.button)
        button.setAccessibilityLabel(label)
        return button
    }
}

extension SidebarWorkspaceCardRenderer {
    /// What a card draws from the wall clock, as it draws it: its age, its
    /// question's wait, its idle spend, when its plan's limit falls and,
    /// selected, when its reviews ran.
    /// Drawn again with the same clock and inputs, a card draws the same.
    struct Clock: Equatable {
        let age: String?
        let wait: String?
        let idle: String?
        let handoff: String?
        let reviewsRan: String?

        @MainActor
        init(_ workspace: WorkspaceInfo, at date: Date) {
            age = workspace.lastActivityAt.map { SidebarView.cardAge(since: $0, now: date) }
            wait = WorkspaceInfo.questionColumn(in: workspace.columns)?.missionQuestion?.waitAge(now: date)
            idle = workspace.usage?.idleLine(now: date.timeIntervalSince1970)
            handoff = workspace.handoff?.caption(now: date.timeIntervalSince1970, calendar: .current)
            reviewsRan = workspace.isActive ? workspace.reviewBadges.map { SidebarReviewBadgesRow.toolTip($0, now: date) } : nil
        }
    }
}
