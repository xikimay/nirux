import AppKit

/// The folded sidebar (docs/design/glass-interface.md): a vertical glass
/// capsule with the space's Lead, then one state icon per task in the
/// sidebar's order; under it, the archived tasks (while there are some), a
/// new task and the Board. The task on screen wears a halo and stays in
/// view; a task whose agent waits for the user wears an amber ring; a
/// working one breathes while the interface may move. A click on an amber
/// icon asks for its request (`onRequest`); a double-click on it, or a click
/// on any other icon, goes to the task. A right-click opens the task's menu.
final class IconRail: NSView {
    struct Item: Equatable {
        var id: String
        var title: String
        var icon: StateIcon
        /// What the task's row says (its status line), for the tooltip;
        /// nil: the icon's state.
        var detail: String?
        /// The task's initials (`TaskInitials`), in the ring while the icon
        /// has no glyph; nil for the Lead.
        var label: String?
        /// The Lead's or a kept agent's glass character, in place of the
        /// icon (docs/kept-agents.md); nil for a task.
        var character: Character?
        /// A task kept as an agent.
        var isResident = false

        struct Character: Equatable {
            var figure: GlassFigure
            var state: CharacterState
        }
    }

    struct Content: Equatable {
        /// The space's Lead, first, apart.
        var lead: Item?
        /// The tasks kept as agents, under it, apart too.
        var residents: [Item] = []
        var tasks: [Item]
        /// The task on screen, or the Lead.
        var selectedID: String?
        /// The space's archived tasks: their button shows while there are
        /// some.
        var archivedCount = 0
    }

    static let width: CGFloat = 38
    /// One icon's place, top to bottom.
    static let pitch: CGFloat = 28
    static let iconSize: CGFloat = 22
    private static let gap = Theme.Space.sm

    /// A click on a task, a double-click on a waiting one, or VoiceOver's
    /// "Open task": go to it.
    var onTaskHover: ((String, Bool) -> Void)?
    var onSelect: ((String) -> Void)?
    /// A click on a waiting task: its request, anchored to the task's icon
    /// (scrolled into view first), which a popover can follow as the rail
    /// scrolls or changes.
    var onRequest: ((String, NSView) -> Void)?
    var onArchived: (() -> Void)?
    var onNew: (() -> Void)?
    var onBoard: (() -> Void)?
    /// A right-click on a task: its menu, nil for none.
    var menuForTask: ((String) -> NSMenu?)?
    /// Working icons breathe and icons lift under the pointer; false:
    /// states show steady (Reduce motion, the setting, a window nobody sees).
    var animates = true {
        didSet {
            guard animates != oldValue else { return }
            for item in items { itemViews[item.id]?.moves = animates }
            guard !animates else { return }
            // A birth or a kept agent's move under way stops where it is:
            // its icon in place.
            let moving = [SidebarView.birthKey, SidebarView.residentMoveKey, SidebarView.residentAboveKey]
            for layer in list.subviews.compactMap(\.layer) {
                layer.animationKeys()?.filter { key in moving.contains { key.hasPrefix($0) } }.forEach(layer.removeAnimation)
            }
        }
    }

    var level: InterfaceTransparency {
        get { glass.level }
        set {
            glass.level = newValue
            for button in roundButtons { button.level = newValue }
        }
    }
    /// Turns the picked level into the one drawn (the shell's, so that the
    /// window and its chrome agree).
    var resolveLevel: @MainActor (InterfaceTransparency) -> InterfaceTransparency {
        get { glass.resolveLevel }
        set {
            glass.resolveLevel = newValue
            for button in roundButtons { button.resolveLevel = newValue }
        }
    }

    private(set) var content = Content(lead: nil, tasks: [])
    /// The Lead, its residents, then the tasks, top to bottom.
    private var items: [Item] { (content.lead.map { [$0] } ?? []) + content.residents + content.tasks }
    private let glass: GlassView
    private let scroll = NSScrollView()
    private let list = FlippedView()
    /// Between the pinned icons (the Lead, its residents) and the tasks,
    /// when both show.
    let separator = NSView()
    /// Between the Lead and its agents.
    let leadSeparator = NSView()
    /// The characters on the rail, top to bottom.
    var characters: [AgentCharacterView] { items.compactMap { itemViews[$0.id]?.characterView } }
    /// One view per item, reused by id.
    private(set) var itemViews: [String: RailItemView] = [:]
    /// The selection changed: scroll it into view at the next layout.
    private var revealPending = false
    /// The task whose first click was handled last, and when: a double-click
    /// counts as one only on top of it.
    private var firstClick: (id: String, time: TimeInterval)?
    let archivedButton: RailRoundButton
    let newButton: RailRoundButton
    let boardButton: RailRoundButton
    /// Under the capsule, top to bottom: the Board last, at the rail's foot.
    private var roundButtons: [RailRoundButton] { [archivedButton, newButton, boardButton] }

    init(level: InterfaceTransparency) {
        glass = GlassView(role: .chrome, level: level, cornerRadius: Self.width / 2)
        archivedButton = RailRoundButton(symbol: Theme.Symbol.inactiveWorkspaces, label: "Archived tasks", level: level)
        newButton = RailRoundButton(symbol: Theme.Symbol.add, label: "New task", level: level)
        boardButton = RailRoundButton(symbol: Theme.Symbol.projectBoard, label: "Board", level: level)
        newButton.toolTip = "New task (\(NiruxShortcuts.newWorkspaceDisplay))"
        boardButton.toolTip = SidebarNavigation().boardTip
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: 480))
        addSubview(glass)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = false
        scroll.hasHorizontalScroller = false
        scroll.verticalScrollElasticity = .allowed
        scroll.documentView = list
        // VoiceOver goes through the scroll area to the tasks: a flat group
        // of buttons, as the icons are.
        scroll.setAccessibilityElement(false)
        scroll.contentView.setAccessibilityElement(false)
        glass.contentView.addSubview(scroll)
        for separator in [separator, leadSeparator] {
            separator.wantsLayer = true
            separator.layer?.backgroundColor = Theme.Color.lineStrong.cgColor
            separator.isHidden = true
            list.addSubview(separator)
        }
        archivedButton.onPress = { [weak self] in self?.onArchived?() }
        newButton.onPress = { [weak self] in self?.onNew?() }
        boardButton.onPress = { [weak self] in self?.onBoard?() }
        archivedButton.isHidden = true
        roundButtons.forEach(addSubview)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    /// Shows `content`, reusing each item's view by its id. An id shows
    /// once: a Lead listed again among the tasks, or a task listed twice,
    /// keeps its first place. `changes`: what a character showed a moment
    /// ago, by id, timed on the layers' clock: it turns into its state.
    func show(_ content: Content, changes: [String: SidebarView.CharacterChange] = [:]) {
        var content = content
        var seen = Set(content.lead.map { [$0.id] } ?? [])
        content.residents = content.residents.filter { seen.insert($0.id).inserted }
        content.tasks = content.tasks.filter { seen.insert($0.id).inserted }
        guard content != self.content else { return }
        if content.selectedID != self.content.selectedID { revealPending = true }
        self.content = content
        let ids = Set(items.map(\.id))
        for (id, view) in itemViews where !ids.contains(id) {
            view.removeFromSuperview()
            itemViews[id] = nil
        }
        for item in items {
            let view = itemViews[item.id] ?? {
                let view = RailItemView()
                view.onPress = { [weak self] id, clicks, time in self?.press(id, clicks: clicks, at: time) }
                view.onHover = { [weak self] id, entered in self?.onTaskHover?(id, entered) }
                view.onOpen = { [weak self] id in self?.onSelect?(id) }
                view.menuForTask = { [weak self] id in self?.menuForTask?(id) }
                itemViews[item.id] = view
                return view
            }()
            view.moves = animates
            view.show(item, isLead: item.id == content.lead?.id, isSelected: item.id == content.selectedID, change: changes[item.id])
        }
        // VoiceOver reads the icons in their views' order, not by position.
        let desired: [NSView] = [separator, leadSeparator] + items.compactMap { itemViews[$0.id] }
        if !list.subviews.elementsEqual(desired, by: ===) {
            list.subviews = desired
        }
        separator.isHidden = (content.lead == nil && content.residents.isEmpty) || content.tasks.isEmpty
        leadSeparator.isHidden = content.lead == nil || content.residents.isEmpty
        let count = content.archivedCount
        archivedButton.isHidden = count == 0
        archivedButton.toolTip = "Archived tasks (\(count))"
        archivedButton.label = "Archived tasks, \(count)"
        needsLayout = true
    }

    /// The icon of `id` in this view's coordinates, laid out first; nil
    /// when the rail doesn't show it, or not in view (the list scrolled).
    func iconFrame(of id: String) -> NSRect? {
        layoutSubtreeIfNeeded()
        guard let view = itemViews[id], view.superview != nil,
              scroll.contentView.documentVisibleRect.intersects(view.frame) else { return nil }
        return convert(view.bounds, from: view)
    }

    /// A task was born: its icon opens at `opens` (a time on the layers'
    /// clock, `CACurrentMediaTime`), the icons under it give way by one
    /// place, and the buttons under the capsule stay. Nothing is pushed in
    /// a list that scrolls: which icons kept their place depends on the
    /// scroll. False when the rail doesn't show `id`.
    @discardableResult
    func playBirth(of id: String, opens: CFTimeInterval) -> Bool {
        layoutSubtreeIfNeeded()
        guard let born = itemViews[id], born.superview != nil else { return false }
        born.wantsLayer = true
        born.layer?.add(SidebarView.birthAppearance(at: opens), forKey: SidebarView.birthKey)
        // The list is flipped, its layers too: up the screen is -y.
        born.layer?.add(SidebarView.birthSpring(from: -8, at: opens, damping: 16), forKey: SidebarView.birthSpringKey)
        guard list.frame.height <= scroll.contentSize.height + 0.5 else { return true }
        for view in list.subviews where view !== born && !view.isHidden && view.frame.minY >= born.frame.maxY - 1 {
            view.wantsLayer = true
            view.layer?.add(
                SidebarView.birthSpring(from: -Self.pitch, at: opens, damping: 26), forKey: SidebarView.birthPushKey(id)
            )
        }
        return true
    }

    /// Each icon's place and the separator's, by id (the separator's under
    /// `separatorID`), in the list's coordinates: what `playMoves` starts
    /// from.
    var placeFrames: [String: NSRect] {
        layoutSubtreeIfNeeded()
        var frames = itemViews.mapValues(\.frame)
        if !separator.isHidden { frames[Self.separatorID] = separator.frame }
        if !leadSeparator.isHidden { frames[Self.leadSeparatorID] = leadSeparator.frame }
        return frames
    }

    static let separatorID = "separator"
    static let leadSeparatorID = "separator.lead"

    /// A task was kept as an agent, or demoted: the icons that changed place
    /// since `frames` (`placeFrames`) slide from there on a birth's
    /// springs, `id` above the others; its character, if `grows`, arrives.
    /// Nothing slides in a list that scrolls, as for a
    /// birth. False when the rail doesn't show `id`; without motion,
    /// nothing plays.
    @discardableResult
    func playMoves(from frames: [String: NSRect], lifting id: String, grows: Bool, at start: CFTimeInterval) -> Bool {
        guard animates else { return true }
        layoutSubtreeIfNeeded()
        guard let lifted = itemViews[id], lifted.superview != nil else { return false }
        if grows { lifted.characterView?.arrive(since: start) }
        guard list.frame.height <= scroll.contentSize.height + 0.5 else { return true }
        var views: [String: NSView] = itemViews
        if !separator.isHidden { views[Self.separatorID] = separator }
        if !leadSeparator.isHidden { views[Self.leadSeparatorID] = leadSeparator }
        for (key, view) in views {
            // The list is flipped, its layers too: up the screen is -y.
            guard let old = frames[key], abs(old.minY - view.frame.minY) > 0.5 else { continue }
            view.wantsLayer = true
            view.layer?.add(
                SidebarView.birthSpring(from: old.minY - view.frame.minY, at: start, damping: SidebarView.residentDamping),
                forKey: SidebarView.residentMoveKey
            )
        }
        lifted.layer?.add(SidebarView.riseAbove(at: start), forKey: SidebarView.residentAboveKey)
        return true
    }

    /// A first click on a waiting task asks for its request and a
    /// double-click goes to the task (the callout closes as the task opens); a
    /// first click on any other task goes to it. A double-click counts only
    /// on the icon that took the first click: a quick click on the next icon
    /// down the rail, or one whose first click never came here (it closed a
    /// callout, say), is a first click.
    private func press(_ id: String, clicks: Int, at time: TimeInterval) {
        guard (1...2).contains(clicks), let item = items.first(where: { $0.id == id }), let view = itemViews[id] else { return }
        let isDouble = clicks == 2 && firstClick.map { $0.id == id && time - $0.time <= NSEvent.doubleClickInterval } == true
        firstClick = isDouble ? nil : (id, time)
        switch (item.icon.waitsForUser, isDouble) {
        case (true, false):
            list.scrollToVisible(view.frame)
            onRequest?(id, view)
        case (true, true), (false, false):
            onSelect?(id)
        case (false, true):
            break
        }
    }

    override func layout() {
        super.layout()
        let round = Self.width
        let shown = roundButtons.filter { !$0.isHidden }
        let capsuleHeight = max(Self.width, bounds.height - CGFloat(shown.count) * (round + Self.gap))
        glass.frame = NSRect(x: 0, y: 0, width: Self.width, height: capsuleHeight)
        var buttonY = capsuleHeight + Self.gap
        for button in shown {
            button.frame = NSRect(x: 0, y: buttonY, width: round, height: round)
            buttonY += round + Self.gap
        }
        // From the capsule's own size: on macOS 26 the glass sizes its
        // content view only at its next layout pass.
        scroll.frame = NSRect(origin: .zero, size: glass.frame.size).insetBy(dx: 0, dy: Theme.Space.xs)

        var y = Theme.Space.xs
        func place(_ item: Item) {
            itemViews[item.id]?.frame = NSRect(x: 0, y: y, width: Self.width, height: Self.pitch)
            y += Self.pitch
        }
        func part(with separator: NSView) {
            guard !separator.isHidden else { return }
            separator.frame = NSRect(x: (Self.width - 18) / 2, y: y + Self.gap / 2, width: 18, height: 1)
            y += Self.gap
        }
        if let lead = content.lead { place(lead) }
        part(with: leadSeparator)
        content.residents.forEach(place)
        part(with: separator)
        content.tasks.forEach(place)
        list.frame = NSRect(x: 0, y: 0, width: Self.width, height: max(y + Theme.Space.xs, scroll.contentSize.height))
        if revealPending, let id = content.selectedID, let view = itemViews[id] {
            revealPending = false
            list.scrollToVisible(view.frame)
        }
    }
}

extension StateIcon {
    /// An agent of the task waits for the user: amber, and a click asks for
    /// the request rather than going to the task.
    var waitsForUser: Bool {
        if case .needsYou = kind { return true }
        return false
    }
}

/// One task on the rail: its state icon (the Lead's sign, in its state's
/// colour), a halo when it is on screen or under the pointer, an amber ring
/// while its agent waits for the user; the Lead of a space that keeps agents
/// and each of them, its glass character, whose own ring says its state. A
/// button for VoiceOver.
final class RailItemView: NSView {
    /// A click: the task's id, the click count, the event's time.
    var onPress: ((String, Int, TimeInterval) -> Void)?
    /// VoiceOver's "Open task" on a waiting task.
    var onHover: ((String, Bool) -> Void)?
    var onOpen: ((String) -> Void)?
    /// A right-click: the task's menu.
    var menuForTask: ((String) -> NSMenu?)?
    /// While the interface may move, a working agent's icon breathes, at
    /// most 15 frames a second (the sidebar's old dots' cap,
    /// `CABasicAnimation.lightMovement`), and the place lifts under the
    /// pointer (`Relief`).
    var moves = true {
        didSet {
            guard moves != oldValue else { return }
            characterView?.moves = moves
            updateBreath()
            // Still at once when nothing may move any more.
            updateRelief(animated: moves)
        }
    }
    static var stall: ((String) -> Void)?
    static func trace(_ text: String) { print(String(format: "TRACE %.1f ms ", CACurrentMediaTime() * 1000) + text) }
    static let liftHeight: CGFloat = 1.5
    private(set) var item: IconRail.Item?
    let iconView = StateIconView(StateIcon(.idle), size: IconRail.iconSize)
    private(set) var characterView: AgentCharacterView?
    /// The task on screen, or under the pointer (fainter).
    let halo = NSView()
    /// Its agent waits for the user.
    let ring = NSView()
    let leadIcon = NSImageView()
    private var isSelected = false
    private var isHovered = false {
        didSet {
            Self.trace("isHovered \(oldValue) -> \(isHovered)")
            updateHalo()
            if isHovered != oldValue {
                updateRelief()
                if let item { onHover?(item.id, isHovered) }
            }
        }
    }
    private var isPressed = false {
        didSet { if isPressed != oldValue { updateRelief() } }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // A birth moves the whole place (`IconRail.playBirth`).
        wantsLayer = true
        for view in [halo, ring] {
            view.wantsLayer = true
            addSubview(view)
        }
        ring.layer?.borderColor = Theme.Color.waiting.cgColor
        ring.layer?.borderWidth = 1.5
        iconView.wantsLayer = true
        addSubview(iconView)
        leadIcon.image = NSImage(systemSymbolName: Theme.Symbol.lead, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        leadIcon.cell?.setAccessibilityElement(false)
        leadIcon.wantsLayer = true
        addSubview(leadIcon)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
        // An inactive app doesn't hear the pointer leave.
        NotificationCenter.default.addObserver(
            self, selector: #selector(pointerLost), name: NSApplication.didResignActiveNotification, object: nil
        )
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(_ item: IconRail.Item, isLead: Bool, isSelected: Bool, change: SidebarView.CharacterChange? = nil) {
        self.item = item
        self.isSelected = isSelected
        iconView.icon = item.icon
        iconView.label = item.label
        show(item.character, change: change)
        iconView.isHidden = isLead || characterView != nil
        leadIcon.isHidden = !isLead || characterView != nil
        leadIcon.contentTintColor = item.icon.color
        ring.isHidden = !item.icon.waitsForUser || characterView != nil
        updateHalo()
        updateBreath()
        let name = isLead ? "Lead" : item.title
        toolTip = "\(name) · \(item.detail ?? item.icon.accessibilityText)"
        let label = "\(name)\(item.isResident ? ", agent" : ""), \(item.icon.accessibilityText)"
        if label != accessibilityLabel() {
            let isChange = accessibilityLabel() != nil
            setAccessibilityLabel(label)
            // VoiceOver on this icon hears its new state.
            if isChange, window != nil { NSAccessibility.post(element: self, notification: .titleChanged) }
        }
        setAccessibilitySelected(isSelected)
        setAccessibilityCustomActions(item.icon.waitsForUser ? [
            NSAccessibilityCustomAction(name: "Open task") { [weak self] in
                guard let id = self?.item?.id else { return false }
                self?.onOpen?(id)
                return true
            },
        ] : nil)
        needsLayout = true
    }

    /// The same figure keeps its view, which turns into its new state.
    private func show(_ character: IconRail.Item.Character?, change: SidebarView.CharacterChange?) {
        if let character, let view = characterView, view.figure == character.figure {
            let was = view.state
            view.state = character.state
            if was != character.state, let change { view.play(from: change.from, since: change.at) }
            return
        }
        characterView?.removeFromSuperview()
        characterView = character.map { AgentCharacterView($0.figure, state: $0.state, side: IconRail.iconSize, moves: moves) }
        characterView.map(addSubview)
    }

    private var reliefState: Relief.State {
        guard moves else { return .resting }
        return isPressed ? .pressed : isHovered ? .lifted(height: Self.liftHeight) : .resting
    }

    private func updateRelief(animated: Bool = true) {
        guard let layer else { return }
        Relief.show(reliefState, on: layer, shape: halo.frame, radius: halo.frame.height / 2, animated: animated && window != nil)
    }

    private func updateHalo() {
        halo.isHidden = !isSelected && !isHovered
        halo.layer?.backgroundColor = (isSelected ? Theme.Color.fillPressed : Theme.Color.fillHover).cgColor
    }

    /// The sign shown breathes while its agent works, if icons may move;
    /// the other one stands still. Added once: a running breath keeps its
    /// beat as states refresh.
    private func updateBreath() {
        let isWorking = item?.icon.kind == .working
        for sign in [iconView, leadIcon] {
            guard let layer = sign.layer else { continue }
            let breathes = moves && isWorking && !sign.isHidden
            if !breathes {
                layer.removeAnimation(forKey: Self.breathKey)
            } else if layer.animation(forKey: Self.breathKey) == nil {
                layer.add(CABasicAnimation.lightMovement(for: .working), forKey: Self.breathKey)
            }
        }
    }

    static let breathKey = "breathe"

    override func viewWillDraw() {
        super.viewWillDraw()
        Self.stall?("viewWillDraw")
    }

    override func layout() {
        super.layout()
        Self.stall?("layout")
        let center = NSPoint(x: bounds.midX, y: bounds.midY)
        func circle(_ view: NSView, diameter: CGFloat) {
            view.frame = NSRect(x: center.x - diameter / 2, y: center.y - diameter / 2, width: diameter, height: diameter)
            view.layer?.cornerRadius = diameter / 2
        }
        circle(halo, diameter: bounds.height - 2)
        if let layer { Relief.reshape(layer, shape: halo.frame, radius: halo.frame.height / 2) }
        circle(ring, diameter: 24)
        iconView.frame.origin = NSPoint(x: center.x - iconView.frame.width / 2, y: center.y - iconView.frame.height / 2)
        characterView?.frame.origin = iconView.frame.origin
        leadIcon.frame = NSRect(x: center.x - 8, y: center.y - 8, width: 16, height: 16)
    }

    /// The whole place is the button: its sign, halo and ring are drawings.
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    /// A click acts even while the window is in the background, as the
    /// sidebar's rail does today.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    @objc private func pointerLost() { leave() }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        leave()
    }

    override func viewDidHide() {
        super.viewDidHide()
        leave()
    }

    /// Neither under the pointer nor pressed.
    private func leave() {
        isHovered = false
        isPressed = false
    }

    /// The view moved (a task arrived above, the rail scrolled): under the
    /// pointer or not, from where the pointer is now.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        Self.trace("updateTrackingAreas, app active \(NSApp.isActive), pointer \(NSEvent.mouseLocation)")
        guard let window else { return }
        Self.stall?("tracking, hover not read yet")
        isHovered = NSApp.isActive && bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
        Self.stall?("tracking, hover read")
    }

    override func mouseUp(with event: NSEvent) {
        isPressed = false
        guard let item, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onPress?(item.id, event.clickCount, event.timestamp)
    }

    override func mouseDown(with event: NSEvent) { isPressed = true }
    /// Dragged off, neither pressed nor lifted; back on, pressed again.
    override func mouseDragged(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        isHovered = inside
        isPressed = inside
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        item.flatMap { menuForTask?($0.id) }
    }

    override func isAccessibilityEnabled() -> Bool { item != nil }

    override func accessibilityPerformPress() -> Bool {
        guard let item else { return false }
        onPress?(item.id, 1, ProcessInfo.processInfo.systemUptime)
        return true
    }
}

/// A round glass button under the rail: the archived tasks, a new task, the
/// Board.
final class RailRoundButton: NSView, GlassBacked {
    var onPress: (() -> Void)?
    let glass: GlassView
    private let button: NiruxButton
    private var baseLabel: String

    /// Open while what it opens shows in the main area (the Board column on
    /// screen): its symbol in the accent, as the sidebar's Board row; the
    /// halo stays the task's.
    var isSelected = false {
        didSet {
            guard isSelected != oldValue else { return }
            updateLook()
        }
    }

    var isEnabled: Bool {
        get { button.isEnabled }
        set {
            button.isEnabled = newValue
            updateLook()
        }
    }

    init(symbol: String, label: String, level: InterfaceTransparency) {
        glass = GlassView(role: .chrome, level: level, cornerRadius: IconRail.width / 2)
        button = NiruxButton(title: "", kind: .quiet)
        baseLabel = label
        super.init(frame: NSRect(x: 0, y: 0, width: IconRail.width, height: IconRail.width))
        glass.frame = bounds
        glass.autoresizingMask = [.width, .height]
        addSubview(glass)
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        button.imagePosition = .imageOnly
        button.contentTintColor = Theme.Color.textSecondary
        button.setAccessibilityLabel(label)
        button.target = self
        button.action = #selector(pressed)
        // The whole disc takes the click; the button is as round.
        button.frame = bounds
        button.autoresizingMask = [.width, .height]
        glass.contentView.addSubview(button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// What VoiceOver calls it; ", open" follows while open.
    var label: String {
        get { baseLabel }
        set {
            baseLabel = newValue
            updateLook()
        }
    }

    /// What VoiceOver says now.
    var spokenLabel: String { button.accessibilityLabel() ?? "" }

    private func updateLook() {
        button.contentTintColor = !button.isEnabled ? Theme.Color.textDisabled
            : isSelected ? Theme.Color.accent : Theme.Color.textSecondary
        button.setAccessibilityLabel(isSelected ? "\(baseLabel), open" : baseLabel)
    }

    /// On the button, which takes the pointer.
    override var toolTip: String? {
        get { button.toolTip }
        set { button.toolTip = newValue }
    }

    @objc private func pressed() { onPress?() }
}
