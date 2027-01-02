import AppKit

// MARK: - The glass characters

/// The Lead and the kept agents of a space that keeps some stand in one
/// pane of glass above the tasks, a line each, its glass character before
/// its name (docs/kept-agents.md). A character turns into its new state
/// when its agent falls asleep, wakes, works, asks or fails; awake and not
/// at work, it looks at the pointer over the sidebar and blinks now and
/// then. With nine agents or more, those asleep share the pane's last
/// line.
extension SidebarView {
    /// What a character showed before the refresh that changed it (folded,
    /// on the rail: `railCharacterState`), and when (`clock`): its row,
    /// rebuilt in the middle, carries on.
    struct CharacterChange: Equatable {
        let from: CharacterState
        let at: CFTimeInterval
    }

    /// Between two refreshes of the same space, before the rows are rebuilt.
    func noteCharacterChanges(from previous: [WorkspaceInfo], to infos: [WorkspaceInfo]) {
        let now = clock()
        characterChanges = characterChanges.filter { now - $0.value.at < AgentCharacterView.changeDuration }
        guard animates else { return }
        let shown: (WorkspaceInfo) -> CharacterState = isExpanded ? \.characterState : \.railCharacterState
        let was = Dictionary(previous.filter { $0.figure != nil }.map { ($0.id, shown($0)) }, uniquingKeysWith: { first, _ in first })
        for info in infos where info.figure != nil && !info.isInactive {
            let state = shown(info)
            guard let before = was[info.id], before != state else { continue }
            characterChanges[info.id] = CharacterChange(from: before, at: now)
        }
    }

    /// The pane of glass the Lead's and the agents' lines stand in.
    var glassPane: GlassPaneView? { expandedViews.lazy.compactMap { $0 as? GlassPaneView }.first }

    /// One of the pane's lines grew by `change` at `start`: its bottom edge
    /// comes from where it was, on the spring the rows under that line follow.
    func paneFollows(_ change: CGFloat, at start: CFTimeInterval, damping: CGFloat, key: String) {
        guard animates, abs(change) > 0.5, let glass = glassPane?.glass else { return }
        for (keyPath, from) in [("bounds.size.height", -change), ("position.y", change / 2)] {
            let spring = Self.birthSpring(keyPath, from: from, to: 0, at: start, damping: damping)
            spring.isAdditive = true
            glass.add(spring, forKey: key + "." + keyPath)
        }
    }

    /// The pane comes in with the first agent kept, at `start`.
    func paneArrives(at start: CFTimeInterval, key: String) {
        guard animates, let pane = glassPane else { return }
        for layer in [pane.glass, pane.light] { layer.add(Self.birthAppearance(at: start), forKey: key) }
    }

    /// The characters on show: the lines' and the sleepers', or the rail's.
    var shownCharacters: [AgentCharacterView] {
        isExpanded ? Array(characterViews.values) : showsRail ? iconRail.characters : []
    }

    // MARK: Sleepers

    /// Of a space that keeps nine agents or more, those asleep with nothing
    /// to read or press: they share one line. A single one keeps its own.
    var groupedSleepers: [WorkspaceInfo] {
        let agents = residentInfos
        guard agents.count >= SidebarExpandedMetrics.sleepersFrom else { return [] }
        let sleepers = agents.filter { info in
            guard info.character != nil, !squadSelection.contains(info.id) else { return false }
            let summary = info.rowSummary
            return info.characterState(summary: summary) == .asleep && SidebarCardLayout.isQuiet(info, summary: summary, now: wallClock())
        }
        return sleepers.count > 1 ? sleepers : []
    }

    static func sleepersPerRow(width: CGFloat) -> Int {
        typealias Metrics = SidebarExpandedMetrics
        let room = width - 2 * (Metrics.workspaceInsetX + Metrics.sleepersPadding.width)
        return max(1, Int((room + Metrics.sleeperGap.width) / (Metrics.sleeperSize + Metrics.sleeperGap.width)))
    }

    static func sleepersHeight(count: Int, width: CGFloat) -> CGFloat {
        typealias Metrics = SidebarExpandedMetrics
        let rows = CGFloat((count - 1) / sleepersPerRow(width: width) + 1)
        return Metrics.sleepersPadding.height * 2 + rows * Metrics.sleeperSize + (rows - 1) * Metrics.sleeperGap.height
            + Metrics.sleepersCaptionGap + Metrics.sleepersCaptionHeight
    }

    static func sleepersCaption(_ sleepers: [WorkspaceInfo]) -> String {
        let next = sleepers.compactMap(\.wake).min { $0.at < $1.at }?.when
        return "\(sleepers.count) asleep" + (next.map { " · next wake \($0)" } ?? "")
    }

    /// The sleepers' line, the pane's last: a character each, a click on
    /// one goes to its agent; under them, how many they are and the soonest
    /// wake. Returns its bottom.
    func buildSleepers(_ sleepers: [WorkspaceInfo], top: CGFloat) -> CGFloat {
        typealias Metrics = SidebarExpandedMetrics
        let frame = NSRect(
            x: Metrics.workspaceInsetX, y: top - Self.sleepersHeight(count: sleepers.count, width: listWidth),
            width: listWidth - 2 * Metrics.workspaceInsetX, height: Self.sleepersHeight(count: sleepers.count, width: listWidth)
        )
        let hairline = SidebarBackgroundView(frame: NSRect(x: frame.minX, y: frame.maxY, width: frame.width, height: 1))
        hairline.wantsLayer = true
        hairline.layer?.backgroundColor = Theme.Color.line.cgColor
        addExpandedView(hairline)

        let perRow = Self.sleepersPerRow(width: listWidth)
        let side = Metrics.sleeperSize
        for (position, info) in sleepers.enumerated() {
            guard let character = info.character else { continue }
            let origin = NSPoint(
                x: frame.minX + Metrics.sleepersPadding.width + CGFloat(position % perRow) * (side + Metrics.sleeperGap.width),
                y: frame.maxY - Metrics.sleepersPadding.height - side - CGFloat(position / perRow) * (side + Metrics.sleeperGap.height)
            )
            let place = NSRect(origin: origin, size: NSSize(width: side, height: side))
            let hover = GlassBandView(frame: place.insetBy(dx: -3, dy: -3), .round)
            addExpandedView(hover)
            cardHoverViews[info.index] = hover

            let view = AgentCharacterView(.agent(character), state: .asleep, side: side, moves: animates)
            view.frame.origin = origin
            if let change = characterChanges[info.id] { view.play(from: change.from, since: change.at) }
            addExpandedView(view)
            characterViews[info.id] = view

            // Over its character: what the pointer and VoiceOver find.
            let area = place.insetBy(dx: -Metrics.sleeperGap.width / 2, dy: -Metrics.sleeperGap.height / 2)
            let button = SidebarSectionToggleView(frame: area)
            button.acceptsFirstClick = false
            let words = info.wake?.when.map { "asleep until \($0)" } ?? "asleep"
            button.toolTip = [info.title, info.wake?.line].compactMap(\.self).joined(separator: "\n")
            button.setAccessibilityLabel("\(info.title), agent, \(words)")
            let index = info.index
            button.onPress = { [weak self] in self?.clickRow(index) }
            button.setAccessibilityCustomActions(squadActions(for: info.id))
            addExpandedView(button)
            hitAreas.append(SidebarHitArea(frame: area, region: .workspace(info.index)))
        }

        let caption = NSTextField(labelWithString: Self.sleepersCaption(sleepers))
        caption.font = Theme.Font.captionDigits
        caption.textColor = Theme.SidebarColor.textTertiary
        caption.lineBreakMode = .byTruncatingTail
        caption.frame = NSRect(
            x: frame.minX + Metrics.sleepersPadding.width, y: frame.minY + Metrics.sleepersPadding.height,
            width: frame.width - 2 * Metrics.sleepersPadding.width, height: Metrics.sleepersCaptionHeight
        )
        addExpandedView(caption)
        return frame.minY
    }

    // MARK: Eyes

    /// The awake characters look at the pointer over the sidebar
    /// (`windowPoint`); nil, straight ahead again. `animated` false: rebuilt
    /// under a pointer that didn't move, they look where the old ones did.
    func turnCharacters(to windowPoint: NSPoint?, animated: Bool = true) {
        for view in shownCharacters {
            view.look(at: windowPoint.map { view.convert($0, from: nil) }, animated: animated)
        }
    }

    /// After a rebuild, from where the pointer is.
    func turnCharactersToPointer() {
        guard animates, let window, !shownCharacters.isEmpty else { return }
        let point = window.mouseLocationOutsideOfEventStream
        turnCharacters(to: bounds.contains(convert(point, from: nil)) ? point : nil, animated: false)
    }

    /// One awake character blinks now and then: all that moves at rest, as
    /// the approved characters do. No timer runs while none is awake, or
    /// while nothing may move (`animates`: Reduce Motion, the setting, a
    /// window nobody sees).
    func scheduleBlink() {
        guard animates, window != nil, shownCharacters.contains(where: \.state.looksAround) else {
            blinkTimer?.invalidate()
            blinkTimer = nil
            return
        }
        guard blinkTimer == nil else { return }
        let timer = Timer(timeInterval: blinkPause(), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.blinkTimer = nil
                self?.blinkOne()
                self?.scheduleBlink()
            }
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        blinkTimer = timer
    }

    /// The character that blinked, if one is awake.
    @discardableResult
    func blinkOne() -> AgentCharacterView? {
        guard animates, let view = shownCharacters.filter(\.state.looksAround).randomElement() else { return nil }
        view.blink(since: CACurrentMediaTime())
        return view
    }
}

/// The pane of glass under the Lead's and the agents' lines: its fill and
/// its rim, and the light on its top edge. The glass is a layer of its own:
/// it follows a line that changes size (`SidebarView.paneFollows`), its top where it is.
final class GlassPaneView: NSView {
    let glass = CALayer()
    let light = CALayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        let radius = Theme.Radius.pane
        glass.frame = bounds
        glass.cornerRadius = Theme.Radius.pane
        glass.backgroundColor = Theme.Color.agentsPane.cgColor
        glass.borderWidth = 1
        glass.borderColor = Theme.Color.line.cgColor
        // The layer's y goes up.
        light.frame = CGRect(x: radius, y: frame.height - 2, width: max(0, frame.width - 2 * radius), height: 1)
        light.backgroundColor = Theme.Color.lineStrong.cgColor
        layer?.addSublayer(glass)
        layer?.addSublayer(light)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// A band of the agents' pane: a glass line's tint or the pointer's, a
/// sleeper's halo. Its colour and its round corners are its own layer's.
final class GlassBandView: NSView {
    enum Shape {
        /// A line of the pane, round at these corners: where it touches the pane's.
        case line(CACornerMask)
        /// A sleeper's halo.
        case round
    }

    let band = CALayer()

    init(frame: NSRect, _ shape: Shape) {
        super.init(frame: frame)
        wantsLayer = true
        band.frame = bounds
        switch shape {
        // No corner to round: no radius, an empty mask rounds them all.
        case .line(let corners) where !corners.isEmpty:
            band.cornerRadius = Theme.Radius.pane
            band.maskedCorners = corners
        case .line:
            break
        case .round:
            band.cornerRadius = frame.height / 2
        }
        layer?.addSublayer(band)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Its colour, changed at once.
    var fill: CGColor? {
        get { band.backgroundColor }
        set {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            band.backgroundColor = newValue
            CATransaction.commit()
        }
    }
}
