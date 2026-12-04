import AppKit

/// A feature's fold row, and a line of the plan that isn't a task's (a to-do, a Lead line, a planned session) with its
/// steps, in the sidebar's document view (docs/design/plan.md).
struct SidebarPlanRowRenderer {
    typealias Metrics = SidebarExpandedMetrics

    enum Row: Equatable {
        /// `forUser`: its unchecked to-dos and tasks asking the user; `waits`: one of those tasks; `done` of `total`: its
        /// lines done (`SidebarView.featureProgress`).
        case feature(Plan.Line, isFolded: Bool, forUser: Int, waits: Bool, done: Int, total: Int)
        case line(Plan.Line, isNested: Bool)
        /// A Lead line under the Lead's row.
        case leadLine(Plan.Line)
        case completed(Plan.DayLine)
        /// `after`: the title of the line it waits for, while unchecked.
        case planned(Plan.Line, isNested: Bool, after: String?)
    }

    static let featureHeight: CGFloat = 28
    static let lineHeight: CGFloat = 22
    static let ringSize: CGFloat = 12
    /// A task row's with one status line: it lights up in place.
    static let plannedHeight = Metrics.rowPaddingY * 2 + Metrics.titleRowHeight + Metrics.statusGap + Metrics.statusRowHeight
    /// In a feature: a task's line's.
    static let plannedLineHeight = Metrics.compactRowHeight

    let row: Row
    let sidebarWidth: CGFloat
    let top: CGFloat
    var onFold: () -> Void = {}
    var onStart: () -> Void = {}
    /// A to-do's box or one of its steps, by id.
    var onCheck: (String) -> Void = { _ in }
    /// The feature row's "+".
    var onCompose: () -> Void = {}

    /// What a row built: its views and hit areas, where it ends, and a feature's "+", lit while the row is hovered.
    typealias Built = (views: [NSView], hitAreas: [SidebarHitArea], bottomY: CGFloat, plus: SidebarBadgeView?)

    static func height(of row: Row) -> CGFloat {
        switch row {
        case .feature: featureHeight
        case .completed(let entry): lineHeight + CGFloat(steps(of: entry.line).count) * stepHeight
        case .line(let line, _), .leadLine(let line): lineHeight + CGFloat(steps(of: line).count) * stepHeight
        case .planned(let line, let isNested, _): (isNested ? plannedLineHeight : plannedHeight) + CGFloat(steps(of: line).count) * stepHeight
        }
    }

    /// The steps listed under a to-do, a Lead line or a planned session.
    static func steps(of line: Plan.Line) -> [Plan.Line] {
        line.children.filter { $0.kind == .step }
    }

    func render() -> Built {
        switch row {
        case .feature(let feature, let isFolded, let forUser, let waits, let done, let total):
            renderFeature(feature, isFolded: isFolded, forUser: forUser, waits: waits, done: done, total: total)
        case .completed(let entry): renderLine(entry.line, isNested: true, completed: entry)
        case .line(let line, let isNested): renderLine(line, isNested: isNested, namesLead: true)
        case .leadLine(let line): renderLine(line, isNested: true)
        case .planned(let line, let isNested, let after): renderPlanned(line, isNested: isNested, after: after)
        }
    }

    private func renderFeature(_ feature: Plan.Line, isFolded: Bool, forUser: Int, waits: Bool, done: Int, total: Int) -> Built {
        let rowY = top - Self.featureHeight
        let frame = NSRect(x: Metrics.workspaceInsetX, y: rowY, width: sidebarWidth - Metrics.workspaceInsetX * 2, height: Self.featureHeight)
        var views: [NSView] = []
        let chevron = NSImageView(image: NSImage(systemSymbolName: isFolded ? "chevron.right" : "chevron.down", accessibilityDescription: nil) ?? NSImage())
        chevron.symbolConfiguration = .init(pointSize: 9, weight: .semibold)
        chevron.contentTintColor = Theme.Color.textTertiary
        chevron.frame = NSRect(x: Metrics.markCenterX - 6, y: rowY + (Self.featureHeight - 12) / 2, width: 12, height: 12)
        views.append(chevron)

        var right = frame.maxX - Metrics.cardPaddingX
        let ring = SidebarProgressRing(done: done, total: total)
        ring.frame = NSRect(x: right - Self.ringSize, y: rowY + (Self.featureHeight - Self.ringSize) / 2, width: Self.ringSize, height: Self.ringSize)
        views.append(ring)
        right = ring.frame.minX - Theme.Space.xs
        var trailing = ["\(done)/\(total)"]
        if isFolded, forUser > 0 { trailing.insert("\(forUser) for you", at: 0) }
        // Amber only while an agent in it waits for the user.
        let forUserColor = waits ? Theme.Color.waiting : Theme.Color.textSecondary
        for (index, text) in trailing.reversed().enumerated() {
            let label = Self.label(text, font: Theme.Font.captionDigits, color: index == trailing.count - 1 && isFolded && forUser > 0 ? forUserColor : Theme.Color.textTertiary)
            let width = ceil(label.fittingSize.width)
            label.frame = NSRect(x: right - width, y: rowY + (Self.featureHeight - 14) / 2, width: width, height: 14)
            views.append(label)
            right = label.frame.minX - Theme.Space.sm
        }
        let plus = SidebarBadgeView(text: "", textColor: Theme.Color.textSecondary, fillColor: .clear, font: Theme.Font.caption)
        plus.symbolName = Theme.Symbol.add
        plus.hoverTextColor = Theme.Color.textPrimary
        plus.hoverFillColor = Theme.Color.fillPressed
        plus.hidesUntilHover = true
        plus.frame = NSRect(x: right - 18, y: rowY + (Self.featureHeight - 18) / 2, width: 18, height: 18)
        plus.toolTip = "New To-Do in “\(feature.title)”"
        plus.setAccessibilityElement(true)
        plus.setAccessibilityRole(.button)
        plus.setAccessibilityLabel(plus.toolTip)
        let compose = onCompose
        plus.onPress = {
            compose()
            return true
        }
        right = plus.frame.minX - Theme.Space.xs
        let title = Self.label(feature.title, font: Theme.Font.title, color: Theme.Color.textPrimary)
        title.frame = NSRect(x: Metrics.textX, y: rowY + (Self.featureHeight - 17) / 2, width: max(0, right - Metrics.textX), height: 17)
        views.append(title)

        let toggle = SidebarSectionToggleView(frame: frame)
        toggle.setAccessibilityLabel("\(feature.title), feature, \(done) of \(total) done")
        toggle.toolTip = isFolded ? "Unfold" : "Fold"
        toggle.setAccessibilityExpanded(!isFolded)
        toggle.onPress = onFold
        views += [toggle, plus]
        let plusArea = SidebarHitArea(frame: plus.frame.insetBy(dx: -3, dy: -3), region: .planCompose(featureID: feature.id))
        return (views, [plusArea, SidebarHitArea(frame: frame, region: .featureFold(feature.id))], rowY, plus)
    }

    /// `namesLead`: a Lead line among the plan's other lines says whose it is.
    private func renderLine(_ line: Plan.Line, isNested: Bool, namesLead: Bool = false, completed: Plan.DayLine? = nil) -> Built {
        let rowY = top - Self.lineHeight
        let indent = isNested ? Metrics.nestIndent : 0
        var views: [NSView] = []
        var hitAreas: [SidebarHitArea] = []
        let mark = SidebarPlanMark(kind: line.kind, isChecked: line.isChecked)
        mark.frame = NSRect(x: Metrics.markCenterX - 6 + indent, y: rowY + (Self.lineHeight - 12) / 2, width: 12, height: 12)
        views.append(mark)
        if completed == nil, line.kind == .todo {
            let check = checkButton(for: line, over: mark.frame)
            views.append(check.view)
            hitAreas.append(check.area)
        }
        var right = sidebarWidth - Metrics.workspaceInsetX - Metrics.cardPaddingX
        if namesLead, line.kind == .lead {
            let chip = SidebarBadgeView(text: "Lead", textColor: Theme.Color.accent, fillColor: Theme.Color.tint(Theme.Color.accent, 0.16), font: Theme.Font.caption)
            chip.cornerRadius = Theme.Radius.card
            let width = ceil(chip.fittingWidth)
            chip.frame = NSRect(x: right - width, y: rowY + (Self.lineHeight - 16) / 2, width: width, height: 16)
            views.append(chip)
            right = chip.frame.minX - Theme.Space.xs
        }
        let title = Self.title(line, color: Theme.Color.textPrimary, text: completed?.title)
        let x = Metrics.textX + indent
        title.frame = NSRect(x: x, y: rowY + (Self.lineHeight - 15) / 2, width: max(0, right - x), height: 15)
        views.append(title)
        if completed == nil { hitAreas.append(lineArea(line, y: rowY, height: Self.lineHeight)) }
        let steps = renderSteps(of: line, x: x, top: rowY, interactive: completed == nil)
        return (views + steps.views, hitAreas + steps.hitAreas, steps.bottomY, nil)
    }

    /// Its steps under its title, each with its mark; a to-do's are the user's to check.
    private func renderSteps(of line: Plan.Line, x: CGFloat, top: CGFloat, interactive: Bool = true) -> (views: [NSView], hitAreas: [SidebarHitArea], bottomY: CGFloat) {
        var views: [NSView] = []
        var hitAreas: [SidebarHitArea] = []
        var y = top
        for step in Self.steps(of: line) {
            let rowY = y - Self.stepHeight
            let mark = SidebarPlanMark(kind: .step, isChecked: step.isChecked)
            mark.frame = NSRect(x: x, y: rowY + (Self.stepHeight - 10) / 2, width: 10, height: 10)
            let title = Self.title(step, color: Theme.Color.textSecondary)
            let titleX = mark.frame.maxX + Theme.Space.sm
            title.frame = NSRect(x: titleX, y: rowY + 2, width: max(0, sidebarWidth - Metrics.workspaceInsetX - Metrics.cardPaddingX - titleX), height: 15)
            views += [mark, title]
            if interactive && line.kind == .todo {
                let check = checkButton(for: step, over: mark.frame)
                views.append(check.view)
                hitAreas.append(check.area)
            }
            if interactive { hitAreas.append(lineArea(step, y: rowY, height: Self.stepHeight)) }
            y = rowY
        }
        return (views, hitAreas, y)
    }

    /// Over a box or a ring: a click, or VoiceOver's press, checks or unchecks the line.
    private func checkButton(for line: Plan.Line, over frame: NSRect) -> (view: NSView, area: SidebarHitArea) {
        let area = frame.insetBy(dx: -4, dy: -4)
        let button = SidebarSectionToggleView(frame: area)
        button.setAccessibilityLabel((line.isChecked ? "Uncheck “" : "Check “") + line.title + "”")
        button.toolTip = line.isChecked ? "Uncheck" : "Check"
        let check = onCheck
        let id = line.id
        button.onPress = { check(id) }
        return (button, SidebarHitArea(frame: area, region: .planCheck(line.id)))
    }

    /// A line's title, struck once checked, with where it comes from as its tooltip.
    private static func title(_ line: Plan.Line, color: NSColor, text: String? = nil) -> NSTextField {
        let title = label(line.title, font: Theme.Font.body, color: line.isChecked ? Theme.Color.textTertiary : color)
        if line.isChecked {
            title.attributedStringValue = NSAttributedString(string: text ?? line.title, attributes: [
                .font: Theme.Font.body, .foregroundColor: Theme.Color.textTertiary,
                .strikethroughStyle: NSUnderlineStyle.single.rawValue
            ])
        }
        title.toolTip = origin(of: line)
        return title
    }

    /// A planned session: pale, "Planned · Start", or what it waits for; Start opens the New sheet with it. In a
    /// feature, one line: its title, then Start; what it waits for goes to the title's tooltip.
    private func renderPlanned(_ line: Plan.Line, isNested: Bool, after: String?) -> Built {
        let height = isNested ? Self.plannedLineHeight : Self.plannedHeight
        let rowY = top - height
        let indent = isNested ? Metrics.nestIndent : 0
        let x = Metrics.textX + indent
        let maxX = sidebarWidth - Metrics.workspaceInsetX - Metrics.cardPaddingX
        let waits = after.map { "After “\($0)”" }
        let start = Self.label("Start", font: Theme.Font.body, color: Theme.Color.accent)
        let startWidth = ceil(start.fittingSize.width)
        let mark = SidebarPlanMark(kind: .session, isChecked: false)
        let title: NSTextField
        var waiting: NSTextField?
        if isNested {
            let textY = rowY + (height - 15) / 2
            mark.frame = NSRect(x: Metrics.markCenterX - 6 + indent, y: rowY + (height - 12) / 2, width: 12, height: 12)
            start.frame = NSRect(x: maxX - startWidth, y: textY, width: startWidth, height: 15)
            title = Self.label(line.title, font: Theme.Font.bodyMedium, color: Theme.Color.textSecondary)
            title.frame = NSRect(x: x, y: textY, width: max(0, start.frame.minX - Theme.Space.sm - x), height: 15)
            if let waits { title.setAccessibilityLabel("\(line.title), \(waits)") }
        } else {
            let titleY = top - Metrics.rowPaddingY - Metrics.titleRowHeight
            mark.frame = NSRect(x: Metrics.markCenterX - 6 + indent, y: titleY + (Metrics.titleRowHeight - 12) / 2, width: 12, height: 12)
            title = Self.label(line.title, font: Theme.Font.title, color: Theme.Color.textSecondary)
            title.frame = NSRect(x: x, y: titleY, width: max(0, maxX - x), height: Metrics.titleRowHeight + 1)
            let statusY = titleY - Metrics.statusGap - Metrics.statusRowHeight
            let label = Self.label(waits.map { $0 + " · " } ?? "Planned · ", font: Theme.Font.body, color: Theme.Color.textTertiary)
            let waitingWidth = min(ceil(label.fittingSize.width), max(0, maxX - x - startWidth))
            label.frame = NSRect(x: x, y: statusY, width: waitingWidth, height: Metrics.statusRowHeight)
            start.frame = NSRect(x: x + waitingWidth, y: statusY, width: startWidth, height: Metrics.statusRowHeight)
            waiting = label
        }
        title.toolTip = ([Self.origin(of: line)] + (isNested ? [waits] : []).compactMap { $0 } + (line.detail.map { [$0] } ?? []))
            .joined(separator: "\n\n")
        let button = SidebarSectionToggleView(frame: start.frame)
        button.setAccessibilityLabel("Start “\(line.title)”")
        button.toolTip = "Opens the New sheet with this session"
        button.onPress = onStart
        let steps = renderSteps(of: line, x: x, top: rowY)
        let areas = [SidebarHitArea(frame: start.frame, region: .planStart(line.id)), lineArea(line, y: rowY, height: height)]
        return ([mark, title] + [waiting].compactMap { $0 } + [start, button] + steps.views, areas + steps.hitAreas, steps.bottomY, nil)
    }

    /// A line's row, under its buttons: its right-click menu.
    private func lineArea(_ line: Plan.Line, y: CGFloat, height: CGFloat) -> SidebarHitArea {
        SidebarHitArea(frame: NSRect(x: Metrics.workspaceInsetX, y: y, width: sidebarWidth - Metrics.workspaceInsetX * 2, height: height), region: .planLine(line.id))
    }

    /// "Added by the Lead · 10:31 · Slack: a mention at 08:12".
    static func origin(of line: Plan.Line) -> String {
        let who = [Plan.Author.user: "you", .lead: "the Lead", .agent: "the agent", .nirux: "Nirux"][line.origin.by] ?? line.origin.by.rawValue
        let added = Date(timeIntervalSince1970: line.origin.at)
        // Lines stay for days: the date unless today.
        let time = DateFormatter.localizedString(from: added, dateStyle: Calendar.current.isDateInToday(added) ? .none : .short, timeStyle: .short)
        let source = line.origin.source.map { [$0.name, $0.why].compactMap { $0 }.joined(separator: ": ") }
        return (["Added by \(who)", time] + (source.map { [$0] } ?? [])).joined(separator: " · ")
    }

    static func label(_ text: String, font: NSFont, color: NSColor) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = font
        label.textColor = color
        label.lineBreakMode = .byTruncatingTail
        return label
    }
}

/// A feature's done lines over all of them.
final class SidebarProgressRing: NSView {
    let done: Int
    let total: Int

    init(done: Int, total: Int) {
        self.done = done
        self.total = total
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 1, dy: 1)
        let track = NSBezierPath(ovalIn: rect)
        track.lineWidth = 2
        Theme.Color.lineStrong.setStroke()
        track.stroke()
        guard total > 0, done > 0 else { return }
        let arc = NSBezierPath()
        let center = NSPoint(x: rect.midX, y: rect.midY)
        arc.appendArc(withCenter: center, radius: rect.width / 2, startAngle: 90, endAngle: 90 - 360 * CGFloat(done) / CGFloat(total), clockwise: true)
        arc.lineWidth = 2
        arc.lineCapStyle = .round
        Theme.Color.done.setStroke()
        arc.stroke()
    }
}

/// A plan line's mark where a task row has its state: a box for a to-do, ✦ for the Lead's, a dashed ring for a
/// planned session, a small ring for a step.
final class SidebarPlanMark: NSView {
    let kind: Plan.Line.Kind
    let isChecked: Bool

    init(kind: Plan.Line.Kind, isChecked: Bool) {
        self.kind = kind
        self.isChecked = isChecked
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 1.5, dy: 1.5)
        switch kind {
        case .lead:
            let star = NSAttributedString(string: "✦", attributes: [.font: Theme.Font.caption, .foregroundColor: Theme.Color.accent])
            let size = star.size()
            star.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2))
        case .session:
            let ring = NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5))
            ring.lineWidth = 1.5
            ring.setLineDash([2, 2], count: 2, phase: 0)
            Theme.Color.textTertiary.setStroke()
            ring.stroke()
        case .step:
            let ring = NSBezierPath(ovalIn: rect.insetBy(dx: 1.5, dy: 1.5))
            if isChecked {
                Theme.Color.done.setFill()
                ring.fill()
            } else {
                ring.lineWidth = 1.5
                Theme.Color.textTertiary.setStroke()
                ring.stroke()
            }
        default:
            let box = NSBezierPath(roundedRect: rect, xRadius: Theme.Radius.box, yRadius: Theme.Radius.box)
            if isChecked {
                Theme.Color.done.setFill()
                box.fill()
            } else {
                box.lineWidth = 1.5
                Theme.Color.textTertiary.setStroke()
                box.stroke()
            }
        }
    }
}

// MARK: - Steps

extension SidebarPlanRowRenderer {
    static let stepHeight: CGFloat = 18

    /// The selected row's steps: "✓ N done", then each open one, the current first.
    @MainActor
    static func stepViews(
        _ steps: [SidebarPlanStep], x: CGFloat, maxX: CGFloat, top: CGFloat, agentWorks: Bool, onCheck: ((String) -> Void)? = nil
    ) -> (views: [NSView], hitAreas: [SidebarHitArea]) {
        var views: [NSView] = []
        var hitAreas: [SidebarHitArea] = []
        var y = top
        let done = steps.filter(\.isDone).count
        if done > 0 {
            let label = Self.label("✓ \(done) done", font: Theme.Font.caption, color: Theme.Color.textTertiary)
            label.setAccessibilityLabel("\(done) steps done")
            label.frame = NSRect(x: x, y: y - stepHeight + 2, width: max(0, maxX - x), height: 14)
            views.append(label)
            y -= stepHeight
        }
        for (index, step) in steps.filter({ !$0.isDone }).enumerated() {
            let isCurrent = index == 0
            let mark = SidebarStepMark(state: step.isForUser ? .forUser : isCurrent && agentWorks ? .working : .open)
            mark.frame = NSRect(x: x, y: y - stepHeight + (stepHeight - 10) / 2, width: 10, height: 10)
            views.append(mark)
            // The user's step is theirs to check.
            if step.isForUser, !step.id.isEmpty {
                let area = mark.frame.insetBy(dx: -4, dy: -4)
                let button = SidebarSectionToggleView(frame: area)
                button.setAccessibilityLabel("Check “\(step.title)”")
                button.toolTip = "Check"
                let id = step.id
                button.onPress = { onCheck?(id) }
                views.append(button)
                hitAreas.append(SidebarHitArea(frame: area, region: .planCheck(id)))
            }
            var right = maxX
            if step.isForUser {
                let chip = SidebarBadgeView(text: "you", textColor: Theme.Color.waiting, fillColor: Theme.Color.tint(Theme.Color.waiting, 0.16), font: Theme.Font.caption)
                let height: CGFloat = 14
                chip.cornerRadius = height / 2
                let width = ceil(chip.fittingWidth)
                chip.frame = NSRect(x: right - width, y: y - stepHeight + 2, width: width, height: height)
                views.append(chip)
                right = chip.frame.minX - Theme.Space.xs
            }
            let label = Self.label(step.title, font: isCurrent ? Theme.Font.bodyMedium : Theme.Font.body,
                                   color: isCurrent ? Theme.Color.textPrimary : Theme.Color.textSecondary)
            let textX = x + 10 + Theme.Space.sm
            label.frame = NSRect(x: textX, y: y - stepHeight + 2, width: max(0, right - textX), height: 15)
            label.toolTip = step.title
            label.setAccessibilityLabel((step.isForUser ? "Your step: " : isCurrent ? "Current step: " : "Step: ") + step.title)
            views.append(label)
            y -= stepHeight
        }
        return (views, hitAreas)
    }
}

/// One segment per step of a task's line: done ones in violet, the current one in green while its agent works
/// (amber when it is the user's), the rest grey.
final class SidebarSegmentBar: NSView {
    static let maxWidth: CGFloat = 48
    static let gap: CGFloat = 2

    let steps: [SidebarPlanStep]
    let agentWorks: Bool

    static func width(count: Int) -> CGFloat {
        min(maxWidth, CGFloat(count) * 10)
    }

    init(steps: [SidebarPlanStep], agentWorks: Bool) {
        self.steps = steps
        self.agentWorks = agentWorks
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.progressIndicator)
        setAccessibilityLabel(Self.spoken(steps))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// "2 of 5 steps done, the current one yours".
    static func spoken(_ steps: [SidebarPlanStep]) -> String {
        let done = "\(steps.filter(\.isDone).count) of \(steps.count) steps done"
        return steps.first { !$0.isDone }?.isForUser == true ? done + ", the current one yours" : done
    }

    /// Each segment's span: the gap narrows, then goes, so any count fits the bar.
    static func spans(count: Int, width: CGFloat) -> [(x: CGFloat, width: CGFloat)] {
        guard count > 0 else { return [] }
        let gap = count > 1 ? max(0, min(Self.gap, (width - CGFloat(count)) / CGFloat(count - 1))) : 0
        let segment = (width - gap * CGFloat(count - 1)) / CGFloat(count)
        return (0..<count).map { (CGFloat($0) * (segment + gap), segment) }
    }

    override func draw(_ dirtyRect: NSRect) {
        let current = steps.firstIndex { !$0.isDone }
        for (index, span) in Self.spans(count: steps.count, width: bounds.width).enumerated() {
            let step = steps[index]
            let color: NSColor = step.isDone ? Theme.Color.done
                : index == current ? (step.isForUser ? Theme.Color.waiting : agentWorks ? Theme.Color.working : Theme.Color.textSecondary)
                : Theme.Color.lineStrong
            color.setFill()
            let radius = min(bounds.height, span.width) / 2
            NSBezierPath(roundedRect: NSRect(x: span.x, y: 0, width: span.width, height: bounds.height), xRadius: radius, yRadius: radius).fill()
        }
    }
}

/// A step's mark in the selected row's list.
final class SidebarStepMark: NSView {
    enum State { case open, working, forUser }

    let state: State

    init(state: State) {
        self.state = state
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 1.5, dy: 1.5)
        let ring = NSBezierPath(ovalIn: rect)
        ring.lineWidth = 1.5
        (state == .working ? Theme.Color.working : state == .forUser ? Theme.Color.waiting : Theme.Color.textTertiary).setStroke()
        ring.stroke()
        if state == .working {
            Theme.Color.working.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 2.5, dy: 2.5)).fill()
        }
    }
}
