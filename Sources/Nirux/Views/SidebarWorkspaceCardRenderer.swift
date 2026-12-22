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
    /// The title row's time (a plan line: its steps' bar), which the "⋯" takes the place of while the pointer is
    /// over the row.
    let trailingLabel: NSView?
    /// A glass line's character.
    let character: AgentCharacterView?
    /// Initially-clear backing view per column chip (keyed by column index)
    /// for the chip hover highlight.
    let columnHoverViews: [Int: NSView]
    /// Allow / Deny and Resume buttons, keyed like `SidebarHoverTarget`'s
    /// button keys.
    let approvalButtons: [String: SidebarBadgeView]
}

/// No border: the selected row is tinted, the others light under the
/// pointer. An archived row that asks nothing is one line.
@MainActor
final class SidebarWorkspaceCardRenderer {
    typealias Metrics = SidebarExpandedMetrics

    private let layout: SidebarCardLayout
    private let yOffset: CGFloat
    /// The row moves (see `SidebarView.animates`): a line of light runs
    /// under it while its agent works, and its mark draws a check when a
    /// turn ends.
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
    private var titleTrailing: NSView?
    private var character: AgentCharacterView?
    private var columnHoverViews: [Int: NSView] = [:]
    private var approvalButtons: [String: SidebarBadgeView] = [:]

    private var workspace: WorkspaceInfo { layout.workspace }

    private let onOpenPulls: (() -> Void)?
    private let onToggleBlock: (() -> Void)?
    private let onOpenTask: (() -> Void)?
    /// The user checks a step of theirs, by its id.
    private let onCheckStep: ((String) -> Void)?

    init(
        workspace: WorkspaceInfo, sidebarWidth: CGFloat, yOffset: CGFloat, animates: Bool = true,
        turnEndedAt: CFTimeInterval? = nil, readyAt: CFTimeInterval? = nil, mergedAt: CFTimeInterval? = nil,
        arrival: SidebarView.CharacterArrival? = nil, agentMoment: SidebarView.AgentMoment? = nil,
        characterChange: SidebarView.CharacterChange? = nil, glassPlace: GlassPlace? = nil, now: CFTimeInterval = CACurrentMediaTime(),
        date: Date = Date(), onOpenPulls: (() -> Void)? = nil,
        onToggleBlock: (() -> Void)? = nil, onOpenTask: (() -> Void)? = nil, onCheckStep: ((String) -> Void)? = nil
    ) {
        self.onOpenPulls = onOpenPulls
        self.onToggleBlock = onToggleBlock
        self.onOpenTask = onOpenTask
        self.onCheckStep = onCheckStep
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
        let cardHover: NSView
        if let glassPlace {
            // Selected, lighter; asking, a little amber.
            let tint = workspace.isActive ? Theme.Color.selectionGlass
                : layout.characterState == .asking ? Theme.SidebarColor.waiting.withAlphaComponent(0.07) : nil
            if let tint { append(Self.glassBand(frame, in: glassPlace, color: tint)) }
            cardHover = Self.glassBand(frame, in: glassPlace)
            if !glassPlace.isFirst {
                let hairline = SidebarBackgroundView(frame: NSRect(x: frame.minX, y: frame.maxY, width: frame.width, height: 1))
                hairline.wantsLayer = true
                hairline.layer?.backgroundColor = Theme.Color.line.cgColor
                append(hairline)
            }
        } else {
            if workspace.isActive { append(Self.selectionGlass(frame: frame)) }
            cardHover = SidebarBackgroundView(frame: frame)
            cardHover.wantsLayer = true
            cardHover.layer?.cornerRadius = layout.isCompact ? Theme.Radius.control : Theme.Radius.card
        }
        append(cardHover)
        if workspace.isActive {
            let stripe = CALayer()
            stripe.backgroundColor = Theme.SidebarColor.accent.cgColor
            stripe.frame = CGRect(x: 0, y: Theme.Radius.card, width: 2, height: max(0, frame.height - 2 * Theme.Radius.card))
            cardHover.layer?.addSublayer(stripe)
        }
        if layout.isPlanLine {
            buildTitleRow(top: frame.maxY - (frame.height - Metrics.titleRowHeight) / 2)
        } else if layout.isCompact {
            buildCompactRow(frame: frame)
        } else if workspace.isLead {
            buildLeadRow(frame: frame)
        } else {
            buildRow(frame: frame)
        }
        // A character's eyes say it works.
        if animates, layout.summary.mark == .working, layout.figure == nil { buildWorkingLine(frame: frame) }
        buildMergeSweep(frame: frame)
        // Last: the first area under the pointer takes the click.
        hitAreas.append(SidebarHitArea(frame: frame, region: .workspace(workspace.index)))

        return SidebarWorkspaceCardRenderResult(
            bottomY: frame.minY,
            views: views,
            hitAreas: hitAreas,
            cardHoverView: cardHover,
            menuBadge: menuBadge,
            trailingLabel: titleTrailing,
            character: character,
            columnHoverViews: columnHoverViews,
            approvalButtons: approvalButtons
        )
    }

    // MARK: - Row

    private func buildPullLink(midY: CGFloat, maxX: CGFloat) -> CGFloat {
        guard let link = layout.pullLink else { return maxX }
        let label = NSTextField.sidebarLine(link.text)
        label.frame = NSRect(x: maxX - link.width - 2, y: midY - Metrics.statusRowHeight / 2,
                             width: link.width + 4, height: Metrics.statusRowHeight)
        label.setAccessibilityElement(false)
        append(label)
        let control = SidebarSectionToggleView(frame: label.frame)
        control.role = .link
        control.takesKeyboard = true
        control.focusRingType = .exterior
        control.toolTip = link.toolTip
        control.setAccessibilityLabel("\(workspace.title), \(link.toolTip)")
        control.onPress = onOpenPulls
        append(control)
        hitAreas.append(SidebarHitArea(frame: label.frame, region: .link(url: link.url, label: label)))
        return maxX - layout.pullSpace
    }

    private func buildRow(frame: NSRect) {
        var top = frame.maxY - layout.paddingY
        buildTitleRow(top: top)
        guard !layout.isClosed else { return }
        top -= Metrics.titleRowHeight + layout.titleGap
        if let goal = layout.goal {
            let width = max(0, layout.contentMaxX - layout.indentX)
            let cut = SidebarWrappedText.cutAtWord(
                NSAttributedString(string: goal, attributes: [.font: Theme.Font.body]),
                width: width, lineHeight: Metrics.statusRowHeight, maxLines: 1
            )?.string
            let label = textLabel(cut ?? goal, font: Theme.Font.body, color: Theme.SidebarColor.textSecondary)
            label.frame = NSRect(x: layout.indentX, y: top - Metrics.statusRowHeight, width: width, height: Metrics.statusRowHeight)
            label.toolTip = goal
            if cut != nil { label.setAccessibilityLabel(goal) }
            append(label)
            top -= Metrics.statusRowHeight
        }
        for line in layout.agentLines {
            let height = CGFloat(line.lineCount) * Metrics.statusRowHeight
            let label = SidebarWrappedText.label(line.text, lineHeight: Metrics.statusRowHeight, maxLines: SidebarCardLayout.AgentLine.limit)
            label.frame = NSRect(x: layout.indentX, y: top - height, width: max(0, layout.contentMaxX - layout.indentX), height: height)
            label.toolTip = line.whole
            if line.isCut { label.setAccessibilityLabel(line.whole) }
            append(label)
            top -= height
        }
        if layout.figure == nil { buildStep(top: top) }
        if layout.statusBelowStep { top -= Metrics.statusRowHeight }
        let statusLink = buildStatusLine(top: top)
        top -= CGFloat(layout.statusLineCount) * Metrics.statusRowHeight
        if layout.planStepLines > 0 {
            top -= Metrics.columnsGap
            let steps = SidebarPlanRowRenderer.stepViews(
                workspace.planSteps, x: layout.indentX, maxX: layout.contentMaxX, top: top, agentWorks: layout.summary.mark == .working,
                onCheck: onCheckStep
            )
            steps.views.forEach(append)
            hitAreas += steps.hitAreas
            top -= CGFloat(layout.planStepLines) * SidebarPlanRowRenderer.stepHeight
        }
        let lineCount = max(layout.chipRows.count, layout.links.isEmpty ? 0 : 1)
        var chipAreas: [SidebarHitArea] = []
        if lineCount > 0 { top -= Metrics.columnsGap }
        for line in 0..<lineCount {
            if line == 0 { buildLinks(top: top) }
            if line < layout.chipRows.count {
                chipAreas += buildChips(layout.chipRows[line], top: top)
            }
            top -= Metrics.chipHeight + (line < lineCount - 1 ? Metrics.chipGap : 0)
        }
        buildActionBlock(top: buildBlock(top: top))
        hitAreas += chipAreas
        if let statusLink { hitAreas.append(statusLink) }
    }

    private func buildTitleRow(top: CGFloat) {
        let rowY = top - Metrics.titleRowHeight
        let midY = rowY + Metrics.titleRowHeight / 2
        if let figure = layout.figure {
            buildCharacter(figure, centerY: midY)
        } else if let mark = buildMark(layout.summary.mark, centerY: midY), Self.drawsTurnEnd(over: layout.summary.mark) {
            // A turn's end on a task's full row (see `showsTurnEnds`), over its
            // grey dot, or over the ring of the checks its push started.
            buildCheck(over: mark, startedAt: turnEndedAt, holds: true)
        }

        var maxX = layout.contentMaxX
        let badgeFrame = { (maxX: CGFloat) in
            NSRect(
                x: maxX - Metrics.menuButtonWidth, y: rowY + (Metrics.titleRowHeight - Metrics.menuButtonHeight) / 2,
                width: Metrics.menuButtonWidth, height: Metrics.menuButtonHeight
            )
        }
        // The "⋯" shows over the time while the pointer is over the row, so the title keeps that room. A plan line
        // shows its steps' bar there instead.
        let title = textLabel(workspace.title, font: layout.isPlanLine ? Theme.Font.bodyMedium : Theme.Font.title, color: Theme.Color.textPrimary)
        let usage = usageLabel()
        let reserved = (layout.pullOnTitle ? layout.pullSpace : 0) + (usage.map { $0.fittingSize.width + Theme.Space.sm } ?? 0)
        let time = layout.figure == nil ? trailingLabel() : glassTrailing()
        let trailing: (view: NSView, size: NSSize)? = if layout.isPlanLine, layout.segmentsWidth > 0 {
            (SidebarSegmentBar(steps: workspace.planSteps, agentWorks: layout.summary.mark == .working),
             NSSize(width: layout.segmentsWidth - Theme.Space.xs, height: 4))
        } else {
            time.map { ($0, NSSize(width: $0.fittingSize.width, height: Metrics.titleRowHeight)) }
        }
        let menu = menuButton(frame: badgeFrame(maxX))
        if let trailing, !layout.pullOnTitle || layout.isPlanLine || layout.isClosed || trailing.size.width <= Metrics.menuButtonWidth
            || title.fittingSize.width + reserved + trailing.size.width + Theme.Space.sm <= maxX - layout.indentX {
            let size = trailing.size
            trailing.view.frame = NSRect(
                x: maxX - size.width, y: rowY + (Metrics.titleRowHeight - size.height) / 2, width: size.width, height: size.height
            )
            append(trailing.view)
            titleTrailing = trailing.view
            let edge = layout.pullOnTitle ? min(menu.frame.minX, trailing.view.frame.minX) : trailing.view.frame.minX
            maxX = edge - Theme.Space.sm
        } else {
            maxX = menu.frame.minX - Theme.Space.sm
        }
        if let usage {
            let width = usage.fittingSize.width
            usage.frame = NSRect(x: maxX - width, y: rowY, width: width, height: Metrics.titleRowHeight)
            append(usage)
            maxX = usage.frame.minX - Theme.Space.sm
        }
        let titleEnd = layout.pullOnTitle ? buildPullLink(midY: midY, maxX: maxX) : maxX
        // The time hides under the "⋯" while the pointer is over the row: the title says it too.
        title.toolTip = [titleToolTip(), time?.toolTip].compactMap { $0 }.joined(separator: "\n")
        // A plan line has no status line: its title says it.
        // A closed line neither: its right end says it.
        let news = layout.showsNewDot ? workspace.last.map { "new since you opened it, \($0.line)" } : nil
        let spoken = [
            workspace.title, workspace.isResident ? "agent" : nil, workspace.isActive ? "selected" : nil, workspace.subtaskText,
            layout.isPlanLine ? layout.summary.status.words : nil, news, layout.isClosed ? time?.accessibilityLabel() : nil
        ].compactMap(\.self)
        title.setAccessibilityLabel(spoken.joined(separator: ", "))
        let dotRoom = layout.showsNewDot ? Self.newDotGap + Self.newDotSide : 0
        title.frame = NSRect(
            x: layout.indentX, y: rowY,
            width: max(0, titleEnd - dotRoom - layout.indentX), height: Metrics.titleRowHeight + 1
        )
        append(title)
        guard layout.showsNewDot else { return }
        let dot = NSImageView(image: SidebarRenderer.dot(Theme.SidebarColor.accent, diameter: Self.newDotSide))
        dot.identifier = Self.newDotID
        dot.setAccessibilityElement(false)
        dot.frame = NSRect(
            x: min(title.frame.maxX, title.frame.minX + ceil(title.fittingSize.width)) + Self.newDotGap, y: midY - Self.newDotSide / 2,
            width: Self.newDotSide, height: Self.newDotSide
        )
        append(dot)
    }

    /// After a kept agent's name: its last wake did something the user hasn't opened its row on.
    static let newDotID = NSUserInterfaceItemIdentifier("nirux.sidebar.agentNews")
    private static let newDotSide: CGFloat = 6
    private static let newDotGap: CGFloat = 8

    /// The time since the last activity (how long it has waited, or sat),
    /// how long the turn has run, or the pull request a "Ready to merge" or
    /// "Merged" line doesn't name. `trailing` overrides the summary's.
    private func trailingLabel(_ trailing: SidebarRowSummary.Trailing? = nil) -> NSTextField? {
        var shown = trailing ?? layout.summary.trailing
        // The task step names the pull request.
        if case .pullRequest? = shown, !layout.isCompact && !workspace.isLead { shown = Self.age(of: workspace, now: date) }
        guard let shown else { return nil }
        let label = textLabel(shown.text, font: Theme.Font.caption, color: Theme.SidebarColor.textTertiary)
        label.alignment = .right
        let description: String?
        switch shown {
        case .pullRequest:
            description = workspace.prInfo.map(SidebarRenderer.pullRequestToolTip)
        case .turn(let text):
            description = "This turn has run \(text)"
        case .age(let text):
            description = text == "now" ? "Last activity less than a minute ago" : "Last activity \(text) ago"
        }
        label.toolTip = description
        label.setAccessibilityLabel(description)
        return label
    }

    private func usageLabel() -> NSTextField? {
        guard let usage = workspace.usage, usage.isOverBudget else { return nil }
        let label = textLabel("Budget".asWarning, font: Theme.Font.captionDigits, color: .niruxWarning)
        label.alignment = .right
        let toolTip = usage.toolTip(now: date.timeIntervalSince1970)
        label.toolTip = toolTip
        label.setAccessibilityLabel("Token usage: " + toolTip.replacingOccurrences(of: "\n", with: ", "))
        return label
    }

    private static func age(of workspace: WorkspaceInfo, now: Date) -> SidebarRowSummary.Trailing? {
        workspace.lastActivityAt.map { .age(SidebarView.cardAge(since: $0, now: now)) }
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
        if let summary = workspace.lastSummary, summary != layout.summary.status.text, summary != workspace.last?.words {
            lines.append("\(workspace.last == nil ? "Last" : "Status"): \(summary)")
        }
        if let blocker = workspace.blockerText { lines.append("Blocker: \(blocker)") }
        if let next = workspace.nextStepText { lines.append("Next: \(next)") }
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
        // merged or grey. The status line says it to VoiceOver.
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
        view.frame.origin = NSPoint(x: Metrics.glassCharacterCenterX - side / 2, y: centerY - side / 2)
        if let characterChange { view.play(from: characterChange.from, since: characterChange.at) }
        switch arrival {
        case .grows(let since)?: view.arrive(since: since)
        case .lands(let at)?: view.land(at: at)
        case nil: break
        }
        append(view)
        character = view
    }

    /// A glass line's right end: asleep, a moon and the day it wakes;
    /// working, that it does; else nothing.
    private func glassTrailing() -> NSTextField? {
        switch layout.characterState {
        case .asleep:
            guard let wake = workspace.wake, let when = wake.when else { return nil }
            let font = Theme.Font.captionDigits
            let text = NSMutableAttributedString()
            if let moon = SidebarRenderer.symbol(Theme.Symbol.asleep, color: Theme.SidebarColor.textTertiary) {
                text.append(SidebarColumnChip.attachment(moon, side: 9, font: font))
                text.append(SidebarColumnChip.spacer(font: font))
            }
            text.append(NSAttributedString(string: when, attributes: [.font: font, .foregroundColor: Theme.SidebarColor.textTertiary]))
            let label = NSTextField.sidebarLine(text, lineBreakMode: .byClipping)
            label.toolTip = wake.line
            label.setAccessibilityLabel("asleep until \(when)")
            return label
        case .working:
            let label = textLabel("Working", font: Theme.Font.caption, color: Theme.SidebarColor.success)
            label.setAccessibilityLabel("working")
            return label
        case .waking, .idle, .asking, .failed:
            return nil
        }
    }

    /// The selected row's pane of glass (the glass interface, 3.4): a
    /// translucent fill, a light rim, and the light on its top edge, at
    /// every transparency level, Opaque included.
    static let selectionGlassID = NSUserInterfaceItemIdentifier("nirux.sidebar.selection")
    static func selectionGlass(frame: NSRect) -> NSView {
        let pane = SidebarBackgroundView(frame: frame)
        pane.identifier = selectionGlassID
        pane.wantsLayer = true
        let radius = Theme.Radius.card
        pane.layer?.cornerRadius = radius
        pane.layer?.backgroundColor = Theme.Color.selectionGlass.cgColor
        pane.layer?.borderWidth = 1
        pane.layer?.borderColor = Theme.Color.line.cgColor
        let light = CALayer()
        // The layer's y goes up: its top edge, inside the rounded corners.
        light.frame = CGRect(x: radius, y: frame.height - 2, width: max(0, frame.width - 2 * radius), height: 1)
        light.backgroundColor = Theme.Color.lineStrong.cgColor
        pane.layer?.addSublayer(light)
        return pane
    }

    /// Whether a turn's end can show on this workspace's row: a task's
    /// row, full or a plan line. An archived task's compact row stays
    /// quiet, and the Lead's row has no grey dot.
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

    static let workingLineID = NSUserInterfaceItemIdentifier("nirux.sidebar.workingLine")
    static let turnEndCheckID = NSUserInterfaceItemIdentifier("nirux.sidebar.turnEndCheck")
    static let checksRingID = NSUserInterfaceItemIdentifier("nirux.sidebar.checksRing")
    static let mergeSweepID = NSUserInterfaceItemIdentifier("nirux.sidebar.mergeSweep")
    static let workingLineKey = "run"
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
    /// One pass of a working row's line.
    static let workingLineDuration: CFTimeInterval = 3

    /// A thin line of light running along the row's bottom edge while its
    /// agent works. Timed from the clock, not from when the row was built:
    /// every row's line runs in step, and a rebuilt row's carries on
    /// exactly where the old one was.
    private func buildWorkingLine(frame: NSRect) {
        let inset = Theme.Radius.card
        let line = SidebarBackgroundView(frame: NSRect(
            x: frame.minX + inset, y: frame.minY + 1, width: max(0, frame.width - inset * 2), height: 2
        ))
        line.identifier = Self.workingLineID
        line.wantsLayer = true
        line.layer?.masksToBounds = true
        line.layer?.cornerRadius = 1
        let width = line.frame.width
        let bandWidth = width * 0.3
        let green = Theme.Color.working
        let band = CAGradientLayer()
        band.startPoint = CGPoint(x: 0, y: 0.5)
        band.endPoint = CGPoint(x: 1, y: 0.5)
        band.colors = ([0, 0.9, 0] as [CGFloat]).map { green.withAlphaComponent($0).cgColor }
        // Rests out of sight: a run that never starts shows nothing.
        band.frame = CGRect(x: -bandWidth, y: 0, width: bandWidth, height: line.frame.height)
        line.layer?.addSublayer(band)
        let run = CABasicAnimation(keyPath: "position.x")
        run.fromValue = -bandWidth / 2
        run.toValue = width + bandWidth / 2
        run.duration = Self.workingLineDuration
        run.repeatCount = .infinity
        // Began when the clock's current pass did.
        run.beginTime = now - now.truncatingRemainder(dividingBy: run.duration)
        // Under the same cap as every light (`CABasicAnimation.lightMovement`):
        // a working row asks for no more frames than the dots ever did,
        // and its pass is slow enough to stay smooth at that rate.
        run.preferredFrameRateRange = CAFrameRateRange(minimum: 8, maximum: 15, preferred: 15)
        band.add(run, forKey: Self.workingLineKey)
        append(line)
    }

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

    private func buildStep(top: CGFloat) {
        let color: NSColor = switch layout.step {
        case .merged: Theme.SidebarColor.done
        case .ready: Theme.SidebarColor.success
        default: layout.summary.mark == .error ? Theme.SidebarColor.error : Theme.SidebarColor.textSecondary
        }
        let badge = SidebarBadgeView(text: layout.stepTitle, textColor: color, fillColor: Theme.Color.tint(color, 0.12),
                                    font: Theme.Font.captionEmphasized)
        badge.frame = NSRect(x: layout.indentX, y: top - Metrics.statusRowHeight, width: layout.stepWidth, height: Metrics.statusRowHeight)
        badge.setAccessibilityElement(true)
        badge.setAccessibilityRole(.staticText)
        badge.setAccessibilityLabel(layout.stepTitle)
        append(badge)
    }

    private func blockDisclosure(_ label: NSTextField, top: CGFloat) -> SidebarHitArea {
        let open = layout.block != nil
        let arrow = SidebarImageView(image: SidebarRenderer.symbol(open ? "chevron.down" : "chevron.right",
                                                                   color: Theme.SidebarColor.accent, pointSize: 10))
        arrow.frame = NSRect(x: layout.contentX, y: top - Metrics.statusRowHeight, width: 14, height: Metrics.statusRowHeight)
        arrow.setAccessibilityElement(false)
        append(arrow)
        let frame = NSRect(x: layout.contentX, y: label.frame.minY, width: label.frame.maxX - layout.contentX, height: label.frame.height)
        let control = SidebarSectionToggleView(frame: frame)
        control.takesKeyboard = true
        control.focusRingType = .exterior
        control.onPress = onToggleBlock
        control.setAccessibilityLabel("\(workspace.title), \(layout.summary.status.words)")
        control.setAccessibilityExpanded(open)
        control.toolTip = layout.summary.status.words
        label.setAccessibilityElement(false)
        append(control)
        return SidebarHitArea(frame: frame, region: .link(url: SidebarView.blockPrefix + workspace.id, label: label))
    }

    private func buildBlock(top: CGFloat) -> CGFloat {
        guard let block = layout.block else { return top }
        let bottom = top - block.height
        let background = SidebarBackgroundView(frame: NSRect(
            x: layout.contentX, y: bottom, width: layout.contentMaxX - layout.contentX + Theme.Space.sm, height: block.height - Theme.Space.sm
        ))
        background.wantsLayer = true
        background.layer?.cornerRadius = Theme.Radius.control
        background.layer?.backgroundColor = Theme.Color.fillHover.cgColor
        append(background)
        hitAreas.append(.init(frame: background.frame, region: .actionBlock(workspaceIndex: workspace.index)))
        let label = SidebarWrappedText.label(block.text, lineHeight: Metrics.statusRowHeight, maxLines: 0)
        label.frame = NSRect(x: layout.indentX, y: top - Theme.Space.sm * 2 - block.textHeight,
                             width: max(0, layout.contentMaxX - layout.indentX), height: block.textHeight)
        append(label)
        if !workspace.isActive {
            let open = SidebarButton()
            open.show("Open Task  ›", color: Theme.SidebarColor.accent, label: "Open Task, " + workspace.title)
            open.frame = NSRect(x: layout.indentX, y: bottom + Theme.Space.sm, width: min(94, label.frame.width), height: 22)
            open.press = onOpenTask
            append(open)
        }
        return bottom
    }

    // MARK: - Status line

    /// "Needs you · npm run migrate" in amber, "Stopped on an API error"
    /// in red, "Working", "Asking web-main", "#39 · checks passed", "Ready
    /// to merge", "Merged · Clean up", else the branch. It wraps, up to
    /// the lines the layout gives it (`SidebarRowSummary.statusLineLimit`),
    /// then ends on "…". A line that does something (the Mission question
    /// popover, the pull request, Clean up) is a link as wide as its text.
    private func buildStatusLine(top: CGFloat) -> SidebarHitArea? {
        let status = layout.summary.status
        let text = layout.statusText
        let end = layout.pullOnTitle ? layout.contentMaxX
            : buildPullLink(midY: top - Metrics.statusRowHeight / 2, maxX: layout.contentMaxX)
        guard text.length > 0 else { return nil }
        let label = layout.statusLineLimit > 1
            ? SidebarWrappedText.label(text, lineHeight: Metrics.statusRowHeight, maxLines: layout.statusLineLimit)
            : NSTextField.sidebarLine(text)
        let x = layout.indentX + (layout.statusBelowStep ? 0 : layout.stepSpace) + layout.segmentsWidth
        let height = CGFloat(layout.statusLineCount) * Metrics.statusRowHeight
        label.frame = NSRect(x: x, y: top - height, width: max(0, end - x), height: height)
        if layout.segmentsWidth > 0 {
            let bar = SidebarSegmentBar(steps: workspace.planSteps, agentWorks: layout.summary.mark == .working)
            bar.frame = NSRect(x: x - layout.segmentsWidth, y: top - Metrics.statusRowHeight + (Metrics.statusRowHeight - 4) / 2,
                               width: layout.segmentsWidth - Theme.Space.xs, height: 4)
            append(bar)
        }
        label.toolTip = statusToolTip(status)
        // The grey check says it on screen.
        if layout.summary.mark == .finished { label.setAccessibilityLabel("Done: \(status.text)") }
        else if let whole = layout.uncutStatus { label.setAccessibilityLabel(whole) }
        if let question = shownQuestion(status) { Self.describe(label, question: question) }
        append(label)
        arrive(label, after: 0, on: .fellAsleep, rising: 5)
        if layout.summary.mark == .blocked { return blockDisclosure(label, top: top) }
        guard let action = status.action else { return nil }
        let url: String
        switch action {
        case .missionQuestion(let columnIndex):
            url = SidebarView.missionQuestionActionURL(workspaceIndex: workspace.index, columnIndex: columnIndex)
        case .cleanUp:
            url = SidebarView.cleanupActionURL(workspaceIndex: workspace.index)
        case let .resume(columnIndex, columnID):
            url = SidebarView.resumeActionURL(workspaceIndex: workspace.index, columnIndex: columnIndex, columnID: columnID)
        case .pasteCloudAnswer(let answer):
            url = answer.url
        case .seeChanges:
            url = SidebarView.seeChangesActionURL(workspaceIndex: workspace.index)
        }
        // Several lines: all of them.
        guard layout.statusLineCount == 1 else {
            return SidebarHitArea(frame: label.frame.insetBy(dx: -2, dy: -2), region: .link(url: url, label: label))
        }
        // Over the link's words only ("Clean up"), else the whole text.
        let full = ceil(label.attributedStringValue.size().width)
        var start: CGFloat = 0
        let printed = text.string
        if let link = status.linkText, printed.hasSuffix(link) {
            let prefix = label.attributedStringValue.attributedSubstring(
                from: NSRange(location: 0, length: (printed as NSString).length - (link as NSString).length)
            )
            start = floor(prefix.size().width)
        }
        let width = min(label.frame.width, full + 4) - start
        guard width > 0 else { return nil }
        return SidebarHitArea(
            frame: NSRect(x: label.frame.minX - 2 + start, y: label.frame.minY - 2, width: width + 2, height: label.frame.height + 4),
            region: .link(url: url, label: label)
        )
    }

    /// The status line as the row prints it (`SidebarRowSummary.lineText`).
    static func statusText(_ summary: SidebarRowSummary, shown: String) -> NSAttributedString {
        let status = summary.status
        let font = status.tone == .branch ? Theme.Font.mono : Theme.Font.body
        let color: NSColor = switch status.tone {
        case .needsYou: Theme.SidebarColor.waiting
        case .error: Theme.SidebarColor.error
        case .neutral, .branch: Theme.SidebarColor.textSecondary
        }
        let text = NSMutableAttributedString(string: shown, attributes: [.font: font, .foregroundColor: color])
        if let link = status.linkText, shown.hasSuffix(link) {
            text.addAttribute(
                .foregroundColor, value: Theme.SidebarColor.accent,
                range: NSRange(location: (shown as NSString).length - (link as NSString).length, length: (link as NSString).length)
            )
        }
        return text
    }

    /// The Mission question the status line shows, asked or answered.
    private func shownQuestion(_ status: SidebarStatusLine) -> SidebarMissionQuestion? {
        if case .missionQuestion(let columnIndex)? = status.action {
            return workspace.columns.first { $0.index == columnIndex }?.missionQuestion
        }
        return layout.summary.mark == .asking ? WorkspaceInfo.questionColumn(in: workspace.columns)?.missionQuestion : nil
    }

    /// What the line can't hold: the pull request, what Clean up does,
    /// what the agent waits on. A Mission question's: `describe`.
    private func statusToolTip(_ status: SidebarStatusLine) -> String {
        switch status.action {
        case .missionQuestion?:
            return status.text
        case .resume?:
            let agent = workspace.columns.lazy.compactMap(\.deferredAgent).first
            return agent?.tooltip ?? status.text
        case .cleanUp?:
            return "Clean Up Worktree…: checks, then asks before deleting this worktree’s folder and "
                + "local branch and closing the workspaces open in it. The remote branch is kept."
        case .pasteCloudAnswer?:
            return "Paste the answer into Claude’s prompt. Press Enter in the terminal when ready."
        case .seeChanges?:
            return "See changes: what this task changed since its branch left the base branch, committed or not, in the editor."
        case nil:
            let asking = workspace.columns.first { $0.attention == .waiting } ?? workspace.columns.first { $0.attention == .error }
            return [status.text, status.detail ?? asking?.attentionToolTip].compactMap { $0 }.joined(separator: "\n")
        }
    }

    /// The pull request's links, right-aligned on the first chip line.
    private func buildLinks(top: CGFloat) {
        let rowY = top - Metrics.chipHeight
        var x = layout.contentMaxX - layout.links.reduce(CGFloat(0)) { $0 + $1.width }
            - SidebarCardLayout.linkGaps(layout.links)
        for link in layout.links {
            let label = NSTextField.sidebarLine(link.text, lineBreakMode: .byClipping)
            let height = ceil(label.fittingSize.height)
            label.frame = NSRect(x: x - 2, y: rowY + (Metrics.chipHeight - height) / 2, width: link.width + 4, height: height)
            label.toolTip = link.toolTip
            append(label)
            hitAreas.append(SidebarHitArea(
                frame: NSRect(x: x - 2, y: rowY, width: link.width + 4, height: Metrics.chipHeight),
                region: .link(url: link.url, label: label)
            ))
            x += link.width + Theme.Space.xs
        }
    }

    private func buildChips(_ row: [SidebarCardLayout.ChipPlacement], top: CGFloat) -> [SidebarHitArea] {
        let rowY = top - Metrics.chipHeight
        var areas: [SidebarHitArea] = []
        let maxWidth = layout.contentMaxX - layout.indentX
        for placement in row {
            let chip = placement.chip
            let frame = NSRect(
                x: layout.indentX + placement.x, y: rowY,
                width: min(chip.width, maxWidth - placement.x), height: Metrics.chipHeight
            )
            let background = SidebarBackgroundView(frame: frame)
            background.wantsLayer = true
            background.layer?.cornerRadius = Theme.Radius.chip
            background.layer?.backgroundColor = chip.fillColor.cgColor
            append(background)
            // Initially clear, tinted by SidebarView while the pointer is
            // over this chip.
            let hover = SidebarBackgroundView(frame: frame)
            hover.wantsLayer = true
            hover.layer?.cornerRadius = Theme.Radius.chip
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
            if let deferred = chip.column.deferredAgent {
                areas += buildResumeChip(deferred, columnIndex: chip.column.index, frame: frame)
                continue
            }
            // A focused column that waits or broke keeps a sign of focus.
            if chip.column.isFocused, [.waiting, .error].contains(chip.style) {
                background.layer?.borderWidth = 1
                background.layer?.borderColor = Theme.SidebarColor.accent.withAlphaComponent(0.6).cgColor
            }
            areas.append(SidebarHitArea(
                frame: frame.insetBy(dx: -Metrics.chipGap / 2, dy: -2),
                region: .column(workspaceIndex: workspace.index, columnIndex: chip.column.index)
            ))
        }
        return areas
    }

    /// A restored agent that hasn't resumed: "Resume" starts it here,
    /// armed and hovered like Allow / Deny; its icon focuses the column, as
    /// the row did around the button.
    private func buildResumeChip(_ deferred: SidebarDeferredAgent, columnIndex: Int, frame: NSRect) -> [SidebarHitArea] {
        let iconWidth = Metrics.chipPaddingX + 12 + Theme.Space.xs / 2
        let (icon, resume) = frame.divided(atDistance: iconWidth, from: .minXEdge)
        let button = SidebarBadgeView(text: "", textColor: .clear, fillColor: .clear, font: Theme.Font.caption)
        button.frame = resume
        button.cornerRadius = Theme.Radius.chip
        button.hoverFillColor = Theme.SidebarColor.accent.withAlphaComponent(0.14)
        button.toolTip = deferred.tooltip
        button.setAccessibilityElement(true)
        button.setAccessibilityRole(.button)
        button.setAccessibilityLabel("Resume \(deferred.agent.rawValue) here")
        views.last?.setAccessibilityElement(false)
        append(button)
        approvalButtons[SidebarHoverTarget.deferredResumeButtonKey(columnID: deferred.columnID)] = button
        return [
            SidebarHitArea(
                frame: NSRect(x: resume.minX, y: resume.minY - 2, width: resume.width + Metrics.chipGap / 2, height: resume.height + 4),
                region: .deferredAgentResume(workspaceIndex: workspace.index, columnIndex: columnIndex, columnID: deferred.columnID)
            ),
            SidebarHitArea(
                frame: NSRect(x: icon.minX - Metrics.chipGap / 2, y: icon.minY - 2, width: icon.width + Metrics.chipGap / 2, height: icon.height + 4),
                region: .column(workspaceIndex: workspace.index, columnIndex: columnIndex)
            )
        ]
    }

    // MARK: - Action block

    /// Approvals, Resume, a question, Clean up, then what's next: under
    /// line 3, after a separator unless it only says something.
    private func buildActionBlock(top: CGFloat) {
        let actions = layout.actions
        guard !actions.isEmpty else { return }
        var top = top
        if actions.allSatisfy(\.isQuiet) {
            top -= Metrics.quietBlockGap
        } else {
            top -= Metrics.actionBlockGap
            let separator = SidebarBackgroundView(frame: NSRect(
                x: layout.contentX, y: top - 1, width: layout.contentMaxX - layout.contentX, height: 1
            ))
            separator.wantsLayer = true
            separator.layer?.backgroundColor = Theme.Color.line.cgColor
            append(separator)
            top -= 1 + Metrics.actionBlockGap
        }
        let before = views.count
        defer { arriveOneAfterAnother(views[before...]) }
        for (position, action) in actions.enumerated() {
            if position > 0 { top -= Metrics.actionRowGap }
            buildAction(action, top: top)
            top -= Metrics.height(
                of: action, width: layout.contentMaxX - layout.contentX, textWidth: layout.contentMaxX - layout.indentX
            )
        }
    }

    private func buildAction(_ action: SidebarCardAction, top: CGFloat) {
        let x = layout.contentX
        let width = layout.contentMaxX - layout.contentX
        switch action {
        case let .approval(columnIndex, agent, approval):
            add(SidebarApprovalBlockRenderer(
                approval: approval, agent: agent, workspaceIndex: workspace.index, columnIndex: columnIndex,
                x: x, width: width, top: top
            ).render())
        case let .resume(columnIndex, kind, detail, failedAt, resume):
            add(SidebarResumeBlockRenderer(
                kind: kind, detail: detail, failedAt: failedAt, resume: resume,
                workspaceIndex: workspace.index, columnIndex: columnIndex, x: x, width: width, top: top
            ).render())
        case let .interrupt(columnIndex, since):
            add(SidebarInterruptBlockRenderer(
                since: since, workspaceIndex: workspace.index, columnIndex: columnIndex, x: x, width: width, top: top
            ).render())
        case let .budget(offer):
            add(SidebarBudgetBlockRenderer(offer: offer, workspaceIndex: workspace.index, x: x, width: width, top: top).render())
        case let .handoff(offer):
            add(SidebarHandoffBlockRenderer(
                offer: offer, title: workspace.title, workspaceIndex: workspace.index, x: x, width: width, top: top, now: date
            ).render())
        case let .cloud(offer):
            add(SidebarButtonRow.render(
                SidebarActionButton.secondary(offer.action, symbol: "icloud.and.arrow.down", label: "\(offer.action): \(workspace.title), \(offer.place)"),
                key: SidebarHoverTarget.cloudButtonKey(offer: offer), region: .cloudAction(workspaceIndex: workspace.index, offer: offer),
                workspaceIndex: workspace.index, x: x, width: width, top: top
            ) { y, width in
                let place = textLabel(offer.place, font: Theme.Font.caption, color: Theme.SidebarColor.textSecondary)
                place.lineBreakMode = .byTruncatingMiddle
                place.frame = NSRect(x: x, y: y - 1, width: max(0, width), height: Metrics.actionLineHeight + 2)
                return place
            })
        case let .wake(offer):
            add(SidebarButtonRow.render(
                SidebarActionButton.secondary(offer.button, label: offer.accessibilityLabel(of: workspace.title)),
                key: SidebarHoverTarget.wakeOfferButtonKey(workspaceID: workspace.id),
                region: .wakeOffer(workspaceIndex: workspace.index, workspaceID: workspace.id),
                workspaceIndex: workspace.index, x: x, width: width, top: top
            ) { y, width in
                let line = textLabel(offer.caption, font: Theme.Font.caption, color: Theme.SidebarColor.textSecondary)
                line.lineBreakMode = .byTruncatingTail
                line.toolTip = offer.toolTip
                line.frame = NSRect(x: x, y: y - 1, width: max(0, width), height: Metrics.actionLineHeight + 2)
                return line
            })
        case let .talk(consent):
            add(SidebarTalkBlockRenderer(consent: consent, workspaceIndex: workspace.index, x: x, width: width, top: top).render())
        case let .contextOffer(columnIndex, offer):
            add(SidebarContextOfferBlockRenderer(
                offer: offer, workspaceIndex: workspace.index, columnIndex: columnIndex, x: x, width: width, top: top
            ).render())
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
        case .reviewBadges(let badges):
            let indent = layout.indentX
            let prefix = textLabel("Reviews", font: Theme.Font.caption, color: Theme.SidebarColor.textTertiary)
            prefix.frame = NSRect(x: indent, y: top - Metrics.actionLineHeight, width: prefix.fittingSize.width, height: Metrics.actionLineHeight)
            append(prefix)
            let badgesX = prefix.frame.maxX + Theme.Space.sm
            append(SidebarReviewBadgesRow.label(
                badges, x: badgesX, width: layout.contentMaxX - badgesX, top: top, now: date
            ))
        case let .cleanup(offer, number):
            buildCleanup(offer, pullRequest: number, top: top)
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
        case let .startAgain(columnIndex, agent):
            launchLine(
                "\(agent.rawValue) didn't start", link: "Start again", tooltip: SidebarStuckState.didNotStart(agent: agent).tooltip,
                url: SidebarView.startAgainActionURL(workspaceIndex: workspace.index, columnIndex: columnIndex), top: top
            )
        case let .showStartup(columnIndex, agent):
            launchLine(
                "\(agent.rawValue) waits on your shell's startup", link: "Show", tooltip: SidebarStuckState.waitsOnStartup(agent: agent).tooltip,
                url: SidebarView.showStartupActionURL(workspaceIndex: workspace.index, columnIndex: columnIndex), top: top
            )
        case .leadRecovery(let issue):
            let label = NSTextField.sidebarLine(Self.actionText(issue.title, link: issue.action))
            label.toolTip = issue.title + " · " + issue.action
            label.setAccessibilityLabel(label.toolTip)
            label.frame = NSRect(x: layout.indentX, y: top - Metrics.actionLineHeight,
                                 width: layout.contentMaxX - layout.indentX, height: Metrics.actionLineHeight)
            append(label)
            hitAreas.append(SidebarHitArea(frame: label.frame, region: .link(
                url: SidebarView.leadRecoveryURL(issue, workspaceID: workspace.id), label: label
            )))
        case .ruleProposals(let count):
            let label = NSTextField.sidebarLine(Self.actionText(Self.ruleProposalsTitle(count: count), link: "Review"))
            label.toolTip = "The Lead proposes \(count == 1 ? "a rule" : "\(count) rules") for the space brief, from a "
                + "defect it found twice. Review: add, edit or dismiss \(count == 1 ? "it" : "them"). Nothing reaches the brief "
                + "without you."
            label.setAccessibilityLabel(Self.ruleProposalsTitle(count: count) + ", review")
            label.frame = NSRect(
                x: layout.indentX, y: top - Metrics.actionLineHeight,
                width: layout.contentMaxX - layout.indentX, height: Metrics.actionLineHeight
            )
            append(label)
            hitAreas.append(SidebarHitArea(
                frame: label.frame.insetBy(dx: -2, dy: -2),
                region: .link(url: SidebarView.ruleProposalsActionURL(spaceID: workspace.profileID), label: label)
            ))
        case .moveToFeature:
            let label = NSTextField.sidebarLine(Self.actionText("In no feature", link: "Move to…"))
            label.toolTip = "Puts the task in one of the day plan's features."
            label.setAccessibilityLabel("In no feature, move to a feature")
            label.frame = NSRect(
                x: layout.indentX, y: top - Metrics.actionLineHeight,
                width: layout.contentMaxX - layout.indentX, height: Metrics.actionLineHeight
            )
            append(label)
            hitAreas.append(SidebarHitArea(
                frame: label.frame.insetBy(dx: -2, dy: -2),
                region: .link(url: SidebarView.moveToFeatureActionURL(workspaceID: workspace.id), label: label)
            ))
        case .dailyPass(let note):
            let label = NSTextField.sidebarLine(NSAttributedString(string: note, attributes: [
                .font: Theme.Font.caption, .foregroundColor: Theme.SidebarColor.textSecondary
            ]))
            label.toolTip = "What the Lead's daily pass read of the space's day. Its reply in its terminal says what it proposes, "
                + "and why."
            label.frame = NSRect(
                x: layout.indentX, y: top - Metrics.actionLineHeight,
                width: layout.contentMaxX - layout.indentX, height: Metrics.actionLineHeight
            )
            append(label)
        case .frontPill(let file):
            let label = NSTextField.sidebarLine(NSAttributedString(string: file + "  " + NiruxShortcuts.frontEditor.chord.display, attributes: [
                .font: Theme.Font.captionEmphasized, .foregroundColor: Theme.SidebarColor.accent
            ]))
            label.toolTip = "An agent showed this while you were busy: click the task to see it in its front editor."
            label.frame = NSRect(
                x: layout.indentX, y: top - Metrics.actionLineHeight,
                width: layout.contentMaxX - layout.indentX, height: Metrics.actionLineHeight
            )
            append(label)
        case .heldMessages(let held):
            let label = NSTextField.sidebarLine(NSAttributedString(string: held.line, attributes: [
                .font: Theme.Font.caption, .foregroundColor: Theme.SidebarColor.textSecondary
            ]))
            label.toolTip = held.tooltip
            label.frame = NSRect(
                x: layout.indentX, y: top - Metrics.actionLineHeight,
                width: layout.contentMaxX - layout.indentX, height: Metrics.actionLineHeight
            )
            append(label)
        case let .waitingMessages(columnIndex, waiting):
            let label = wrappedActionLine(Self.waitingText(waiting), maxLines: Metrics.waitingMessagesMaxLines, top: top)
            label.toolTip = waiting.tooltip
            label.setAccessibilityLabel(waiting.line)
            append(label)
            // First, and only over the line: the button's area reaches into it.
            hitAreas.append(SidebarHitArea(
                frame: label.frame.insetBy(dx: -2, dy: waiting.offersTypeNow ? 0 : -2),
                region: .column(workspaceIndex: workspace.index, columnIndex: columnIndex)
            ))
            if waiting.offersTypeNow { buildTypeNow(waiting, columnIndex: columnIndex, top: label.frame.minY) }
        }
    }

    /// Under a row of waiting messages: "If its prompt is empty", then
    /// Type it now at the trailing edge, a button as Interrupt is.
    private func buildTypeNow(_ waiting: SidebarWaitingMessages, columnIndex: Int, top: CGFloat) {
        let button = SidebarActionButton.secondary(
            "Type it now", symbol: Theme.Symbol.typeNow, label: "Type it now: type one waiting message into claude"
        )
        button.toolTip = SidebarWaitingMessages.typeNowAdvice
        let x = layout.indentX
        add(SidebarButtonRow.render(
            button,
            key: SidebarHoverTarget.typeNowButtonKey(workspaceIndex: workspace.index, columnIndex: columnIndex, since: waiting.since),
            region: .missionTypeNow(workspaceIndex: workspace.index, columnIndex: columnIndex, since: waiting.since),
            workspaceIndex: workspace.index, x: x, width: layout.contentMaxX - x, top: top
        ) { y, width in
            let hint = NSTextField(labelWithString: "If its prompt is empty")
            hint.font = Theme.Font.caption
            hint.textColor = Theme.SidebarColor.textSecondary
            hint.lineBreakMode = .byTruncatingTail
            hint.toolTip = SidebarWaitingMessages.typeNowAdvice
            hint.frame = NSRect(x: x, y: y - 1, width: max(0, width), height: Metrics.actionLineHeight + 2)
            return hint
        })
    }

    /// "<title> · <link>" on one line of the action block, the whole line
    /// clicking `url`.
    private func launchLine(_ title: String, link: String, tooltip: String, url: String, top: CGFloat) {
        let label = NSTextField.sidebarLine(Self.actionText(title, link: link))
        label.toolTip = tooltip
        label.setAccessibilityLabel(title + ", " + link.lowercased())
        label.frame = NSRect(x: layout.indentX, y: top - Metrics.actionLineHeight,
                             width: layout.contentMaxX - layout.indentX, height: Metrics.actionLineHeight)
        append(label)
        hitAreas.append(SidebarHitArea(frame: label.frame, region: .link(url: url, label: label)))
    }

    /// A line of the action block that wraps, under the title: as tall as
    /// `SidebarExpandedMetrics.height(of:width:textWidth:)` counts it.
    private func wrappedActionLine(_ text: NSAttributedString, maxLines: Int, top: CGFloat) -> NSTextField {
        let width = layout.contentMaxX - layout.indentX
        let height = SidebarWrappedText.height(text, width: width, lineHeight: Metrics.actionLineHeight, maxLines: maxLines)
        let label = SidebarWrappedText.label(text, lineHeight: Metrics.actionLineHeight, maxLines: maxLines)
        label.frame = NSRect(x: layout.indentX, y: top - height, width: width, height: height)
        return label
    }

    /// "Rule proposed", "2 rules proposed".
    static func ruleProposalsTitle(count: Int) -> String {
        count == 1 ? "Rule proposed" : "\(count) rules proposed"
    }

    /// "Rule proposed · Review": grey, the link in the accent.
    private static func actionText(_ title: String, link: String) -> NSAttributedString {
        let font = Theme.Font.caption
        let result = NSMutableAttributedString(string: title + " · ", attributes: [
            .font: font, .foregroundColor: Theme.SidebarColor.textSecondary
        ])
        result.append(NSAttributedString(string: link, attributes: [.font: font, .foregroundColor: Theme.SidebarColor.accent]))
        return result
    }

    /// "Asking web-main · <question>" in grey while the parent may answer,
    /// "Needs you · <question>" in amber once it waits on the user.
    static func missionQuestionText(_ question: SidebarMissionQuestion) -> NSAttributedString {
        let font = Theme.Font.caption
        guard !question.isAnswered else {
            return NSAttributedString(string: answeredText(question), attributes: [
                .font: font, .foregroundColor: Theme.SidebarColor.textSecondary
            ])
        }
        guard question.handOff == nil else {
            return NSAttributedString(string: question.needsYouLine, attributes: [
                .font: font, .foregroundColor: Theme.SidebarColor.waiting
            ])
        }
        let result = NSMutableAttributedString(string: "Asking \(question.parentTitle)", attributes: [
            .font: font, .foregroundColor: Theme.SidebarColor.textSecondary
        ])
        if let text = AgentText.clean(question.text, maxLength: 300) {
            result.append(NSAttributedString(string: " · \(text)", attributes: [
                .font: font, .foregroundColor: Theme.SidebarColor.textTertiary
            ]))
        }
        return result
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
            label.setAccessibilityLabel(
                question.handOff == nil ? "Asking \(question.parentTitle): \(question.text)" : "Needs you, a question: \(question.text)"
            )
        }
    }

    static func waitingText(_ waiting: SidebarWaitingMessages) -> NSAttributedString {
        NSAttributedString(string: waiting.line, attributes: [.font: Theme.Font.caption, .foregroundColor: Theme.SidebarColor.textSecondary])
    }

    static func nextText(_ text: String) -> NSAttributedString {
        let font = Theme.Font.caption
        let result = NSMutableAttributedString(string: "Next", attributes: [
            .font: font, .foregroundColor: Theme.SidebarColor.textTertiary
        ])
        result.append(SidebarColumnChip.spacer(6))
        result.append(NSAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: Theme.SidebarColor.textSecondary
        ]))
        return result
    }

    /// "PR merged", then "Clean up": the ⋯ menu's "Clean Up Worktree…",
    /// with the same checks and confirmation. "Cleaning up…" while one
    /// runs, which does nothing.
    private func buildCleanup(_ offer: MergedCleanupOffer, pullRequest number: Int, top: CGFloat) {
        let rowY = top - Metrics.actionLineHeight
        let merged = textLabel("PR merged", font: Theme.Font.caption, color: Theme.SidebarColor.done)
        merged.toolTip = "Pull request #\(number) merged"
        merged.frame = NSRect(x: layout.indentX, y: rowY, width: merged.fittingSize.width, height: Metrics.actionLineHeight)
        append(merged)
        let link: NSTextField
        switch offer {
        case .available:
            link = textLabel("Clean up", font: Theme.Font.caption, color: Theme.SidebarColor.accent)
            link.toolTip = "Clean Up Worktree…: checks, then asks before deleting this worktree’s folder and "
                + "local branch and closing the workspaces open in it. The remote branch is kept."
        case .inProgress:
            link = textLabel("Cleaning up…", font: Theme.Font.caption, color: Theme.SidebarColor.textTertiary)
        }
        let width = link.fittingSize.width
        link.alignment = .right
        link.frame = NSRect(x: layout.contentMaxX - width, y: rowY, width: width, height: Metrics.actionLineHeight)
        append(link)
        guard offer == .available else { return }
        hitAreas.append(SidebarHitArea(
            frame: link.frame.insetBy(dx: -2, dy: -2),
            region: .link(url: SidebarView.cleanupActionURL(workspaceIndex: workspace.index), label: link)
        ))
    }

    private func add(_ block: SidebarApprovalBlockRenderer.Result) {
        views += block.views
        hitAreas += block.hitAreas
        approvalButtons.merge(block.buttons) { _, new in new }
    }

    // MARK: - Lead row

    /// The space's Lead (docs/design/spaces.md, "The Lead"): its sign, its title,
    /// and its state icon, small, while it works, needs you or broke; then
    /// the action block, as any row.
    private func buildLeadRow(frame: NSRect) {
        let rowY = frame.maxY - layout.leadRowHeight
        let midY = rowY + layout.leadRowHeight / 2
        var maxX = layout.contentMaxX
        if let figure = layout.figure {
            // With its agents: its star in glass, whose ring says its state.
            buildCharacter(figure, centerY: midY)
            if let working = glassTrailing() {
                let size = working.fittingSize
                working.frame = NSRect(x: maxX - size.width, y: midY - ceil(size.height) / 2, width: size.width, height: ceil(size.height))
                append(working)
                maxX = working.frame.minX - Theme.Space.sm
            }
        } else {
            let icon = SidebarImageView(image: SidebarRenderer.symbol(Theme.Symbol.lead, color: Theme.SidebarColor.accent, pointSize: 13))
            icon.frame = NSRect(x: (Metrics.markCenterX + layout.nestIndent) - 8, y: midY - 8, width: 16, height: 16)
            icon.setAccessibilityElement(false)
            append(icon)
        }
        if layout.figure == nil, [.working, .needsYou, .error].contains(layout.summary.mark) {
            let size = Metrics.leadStateIconSize
            let host = Self.stateIconView(
                workspace.stateIcon(summary: layout.summary), size: size, center: NSPoint(x: maxX - size / 2, y: midY)
            )
            append(host)
            maxX = host.frame.minX - Theme.Space.sm
        }
        if let usage = usageLabel() {
            let size = usage.fittingSize
            usage.frame = NSRect(x: maxX - size.width, y: midY - ceil(size.height) / 2, width: size.width, height: ceil(size.height))
            append(usage)
            maxX = usage.frame.minX - Theme.Space.sm
        }
        let badge = menuButton(frame: NSRect(
            x: maxX - Metrics.menuButtonWidth, y: midY - Metrics.menuButtonHeight / 2,
            width: Metrics.menuButtonWidth, height: Metrics.menuButtonHeight
        ))

        let title = textLabel(workspace.title, font: Theme.Font.title, color: Theme.Color.textPrimary)
        // Its words only: the row has no link to press ("Paused", not
        // "Paused · Resume": selecting the row resumes it).
        let status = layout.summary.status.words
        title.toolTip = "\(titleToolTip())\n\(status)"
        let spoken = [workspace.title, "agent", workspace.isActive ? "selected" : nil, status]
        title.setAccessibilityLabel(spoken.compactMap { $0 }.joined(separator: ", "))
        let height = ceil(title.fittingSize.height)
        let end = buildPullLink(midY: midY, maxX: badge.frame.minX - Theme.Space.sm)
        title.frame = NSRect(x: layout.indentX, y: midY - height / 2, width: max(0, end - layout.indentX), height: height)
        append(title)
        guard layout.summary.mark == .blocked else { return buildActionBlock(top: rowY) }
        let label = textLabel("Blocked", font: Theme.Font.body, color: Theme.SidebarColor.textSecondary)
        label.frame = NSRect(x: layout.indentX, y: rowY - Metrics.statusRowHeight, width: layout.contentMaxX - layout.indentX,
                             height: Metrics.statusRowHeight)
        append(label)
        hitAreas.append(blockDisclosure(label, top: rowY))
        buildActionBlock(top: buildBlock(top: label.frame.minY))
    }

    // MARK: - Compact row

    /// An archived workspace: its state, its title, its merged PR or age.
    private func buildCompactRow(frame: NSRect) {
        let midY = frame.midY
        buildMark(layout.state == .done ? .merged : .idle, centerY: midY)

        var maxX = layout.contentMaxX
        let trailing: NSTextField?
        if layout.state == .done, let number = workspace.prInfo?.number {
            trailing = trailingLabel(.pullRequest(number))
        } else {
            trailing = trailingLabel(Self.age(of: workspace, now: date))
        }
        if let trailing {
            let width = trailing.fittingSize.width
            let height = ceil(trailing.fittingSize.height)
            trailing.frame = NSRect(x: maxX - width, y: midY - height / 2, width: width, height: height)
            append(trailing)
            maxX = trailing.frame.minX - Theme.Space.sm
        }
        let badge = menuButton(frame: NSRect(
            x: maxX - Metrics.menuButtonWidth, y: midY - Metrics.menuButtonHeight / 2,
            width: Metrics.menuButtonWidth, height: Metrics.menuButtonHeight
        ))

        let titleX = layout.indentX
        let title = textLabel(workspace.title, font: Theme.Font.body, color: Theme.SidebarColor.textSecondary)
        let spoken = [workspace.title, "archived", workspace.isActive ? "selected" : nil]
        title.setAccessibilityLabel(spoken.compactMap { $0 }.joined(separator: ", "))
        title.toolTip = titleToolTip()
        let height = ceil(title.fittingSize.height)
        let end = buildPullLink(midY: midY, maxX: badge.frame.minX - Theme.Space.sm)
        title.frame = NSRect(x: titleX, y: midY - height / 2, width: max(0, end - titleX), height: height)
        append(title)
    }

    // MARK: - Pieces

    /// "⋯": the workspace menu, shown while the pointer is over the row; it
    /// answers clicks either way.
    private func menuButton(frame: NSRect) -> SidebarBadgeView {
        let badge = SidebarBadgeView(text: "", textColor: Theme.SidebarColor.textSecondary, fillColor: .clear, font: Theme.Font.caption)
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
        append(badge)
        hitAreas.append(SidebarHitArea(frame: frame.insetBy(dx: -4, dy: -2), region: .workspaceMenu(workspace.index)))
        return badge
    }

    private func textLabel(_ text: String, font: NSFont, color: NSColor) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = font
        label.textColor = color
        label.lineBreakMode = .byTruncatingTail
        return label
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

/// The action block's buttons: drawn, but in `NiruxButton`'s looks and
/// small size (the glass interface, 3.4), so that a row, the inbox and the
/// callout show the same buttons.
@MainActor
enum SidebarActionButton {
    /// Allow: the one action the block recommends.
    static func primary(_ title: String, label: String) -> SidebarBadgeView {
        configured(looking(.primary, title), label: label)
    }

    static func secondary(_ title: String, symbol: String? = nil, label: String) -> SidebarBadgeView {
        let button = looking(.secondary, title)
        button.symbolName = symbol
        return configured(button, label: label)
    }

    /// Dismiss: a grey word without a frame, lit under the pointer.
    static func quiet(_ title: String, label: String) -> SidebarBadgeView {
        configured(looking(.quiet, title), label: label)
    }

    /// A drawn button in `kind`'s look, at rest and under the pointer.
    private static func looking(_ kind: NiruxButton.Kind, _ title: String) -> SidebarBadgeView {
        let rest = NiruxButton.look(kind, hovered: false, pressed: false, enabled: true)
        let hover = NiruxButton.look(kind, hovered: true, pressed: false, enabled: true)
        let button = SidebarBadgeView(text: title, textColor: rest.text, fillColor: rest.fill, font: NiruxButton.Size.small.font)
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
    /// question's wait, its idle spend and, selected, when its reviews ran.
    /// Drawn again with the same clock and inputs, a card draws the same.
    struct Clock: Equatable {
        let age: String?
        let wait: String?
        let idle: String?
        let reviewsRan: String?

        @MainActor
        init(_ workspace: WorkspaceInfo, at date: Date) {
            age = workspace.lastActivityAt.map { SidebarView.cardAge(since: $0, now: date) }
            wait = WorkspaceInfo.questionColumn(in: workspace.columns)?.missionQuestion?.waitAge(now: date)
            idle = workspace.usage?.idleLine(now: date.timeIntervalSince1970)
            reviewsRan = workspace.isActive ? workspace.reviewBadges.map { SidebarReviewBadgesRow.toolTip($0, now: date) } : nil
        }
    }
}
