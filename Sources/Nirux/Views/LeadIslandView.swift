import AppKit

/// The Lead island (docs/design/plan.md): a glass capsule beside the command bar with the Lead's line now, how many
/// to-dos wait for the user and how many proposals the Lead made. A press opens its panel (`LeadIslandPanel`), a
/// second one closes it.
final class LeadIslandView: NSView {
    struct Content: Equatable {
        /// The Lead's first open line; nil: nothing planned for it.
        var now: String?
        /// The user's open to-dos.
        var toDos: Int
        /// The Lead's proposals the user hasn't added or dropped.
        var proposed: Int
    }

    static let maximumWidth: CGFloat = 320
    private static let inset = Theme.Space.md
    private static let gap = Theme.Space.sm
    /// Between the capsule and the command bar.
    private static let margin = Theme.Space.sm

    var onPress: (() -> Void)?
    /// It went in or out of a window, or was hidden or shown: the toolbar laid it out, sent it to its » menu or back,
    /// or hid itself.
    var onPlacement: (() -> Void)?

    var level: InterfaceTransparency {
        get { glass.level }
        set { glass.level = newValue }
    }
    var resolveLevel: @MainActor (InterfaceTransparency) -> InterfaceTransparency {
        get { glass.resolveLevel }
        set { glass.resolveLevel = newValue }
    }

    private(set) var content: Content?
    private let glass: GlassView
    let star = NSTextField(labelWithString: "✦")
    let nowLabel = NSTextField(labelWithString: "")
    let countsLabel = NSTextField(labelWithString: "")
    let button = NiruxButton(title: "", kind: .quiet)

    init(level: InterfaceTransparency) {
        glass = GlassView(role: .chrome, level: level, cornerRadius: CommandBarView.height / 2)
        super.init(frame: NSRect(x: 0, y: 0, width: 200, height: CommandBarView.height))
        addSubview(glass)
        star.font = Theme.Font.caption
        star.textColor = Theme.Color.accent
        nowLabel.font = Theme.Font.body
        nowLabel.lineBreakMode = .byTruncatingTail
        countsLabel.font = Theme.Font.captionDigits
        countsLabel.textColor = Theme.Color.textSecondary
        for label in [star, nowLabel, countsLabel] {
            label.setAccessibilityElement(false)
            label.cell?.setAccessibilityElement(false)
            glass.contentView.addSubview(label)
        }
        glass.contentView.addSubview(button)
        button.target = self
        button.action = #selector(pressed)
        button.toolTip = "The Lead's day"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(_ content: Content) {
        guard content != self.content else { return }
        self.content = content
        nowLabel.stringValue = content.now ?? "Nothing planned for the Lead"
        nowLabel.textColor = content.now == nil ? Theme.Color.textTertiary : Theme.Color.textPrimary
        countsLabel.stringValue = [(content.toDos, content.toDos == 1 ? "to-do" : "to-dos"), (content.proposed, "proposed")]
            .filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }.joined(separator: " · ")
        button.setAccessibilityLabel((["Lead", nowLabel.stringValue] + (countsLabel.stringValue.isEmpty ? [] : [countsLabel.stringValue])).joined(separator: ", "))
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    override var intrinsicContentSize: NSSize {
        let words = [star, nowLabel, countsLabel].filter { !$0.stringValue.isEmpty }
        let width = words.reduce(Self.inset * 2) { $0 + ceil($1.attributedStringValue.size().width) + 4 } + Self.gap * CGFloat(words.count - 1)
        return NSSize(width: min(Self.maximumWidth, width + Self.margin), height: CommandBarView.height)
    }

    override func layout() {
        super.layout()
        glass.frame = NSRect(x: 0, y: 0, width: max(0, bounds.width - Self.margin), height: bounds.height)
        let height = bounds.height
        let bounds = glass.bounds
        func place(_ label: NSTextField, x: CGFloat, width: CGFloat) {
            let lineHeight = ceil(label.fittingSize.height)
            label.frame = NSRect(x: x, y: (height - lineHeight) / 2, width: max(0, width), height: lineHeight)
        }
        let starWidth = ceil(star.attributedStringValue.size().width) + 4
        let countsWidth = countsLabel.stringValue.isEmpty ? 0 : ceil(countsLabel.attributedStringValue.size().width) + 4
        place(star, x: Self.inset, width: starWidth)
        place(countsLabel, x: bounds.width - Self.inset - countsWidth, width: countsWidth)
        let nowX = Self.inset + starWidth + Self.gap
        place(nowLabel, x: nowX, width: bounds.width - Self.inset - countsWidth - (countsWidth > 0 ? Self.gap : 0) - nowX)
        button.frame = bounds.insetBy(dx: Theme.Space.xs, dy: Theme.Space.xs)
    }

    @objc func pressed() { onPress?() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onPlacement?()
    }

    override func viewDidHide() {
        super.viewDidHide()
        onPlacement?()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        onPlacement?()
    }

    /// The capsule, without its gap to the bar.
    var capsuleRect: NSRect { glass.frame }
}

/// The island's panel: what the Lead proposed, by feature, each to add, start or drop; the Lead's line now; the
/// user's to-dos with Done; then the Lead's next lines and the planned sessions, each saying what it waits for. A press
/// on the button that opened it closes it.
final class LeadIslandPanel: NSViewController, NSPopoverDelegate {
    enum Action: Equatable {
        case done(String), add(String), start(String), drop(String), addAll
    }

    /// What a press came to.
    enum Answer: Equatable {
        case done
        /// A planned session starts, or the New sheet shows it: the panel goes.
        case starting
        case refused(String)
    }

    static let width: CGFloat = 360
    /// Taller, the panel scrolls.
    static let maximumHeight: CGFloat = 640

    var onAction: ((Action) -> Void)?
    var onOpen: ((URL) -> Void)?
    /// The island's button: its mouse-down leaves the panel open, so that its press closes it.
    weak var opener: NSView?
    /// The space whose plan it shows.
    let spaceID: String
    private(set) var plan: Plan
    /// Why Nirux refused the last press, until the panel shows another plan.
    private(set) var note: String?
    private let stack = NSStackView()
    private let scroll = NSScrollView()
    private lazy var height = scroll.heightAnchor.constraint(equalToConstant: 0)

    init(plan: Plan, spaceID: String) {
        self.plan = plan
        self.spaceID = spaceID
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func loadView() {
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = Theme.Space.sm
        stack.edgeInsets = NSEdgeInsets(top: Theme.Space.md, left: Theme.Space.md, bottom: Theme.Space.md, right: Theme.Space.md)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let document = Document()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        scroll.documentView = document
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: document.topAnchor),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            scroll.widthAnchor.constraint(equalToConstant: Self.width),
            height,
        ])
        view = scroll
        show(plan)
    }

    /// Shows `plan` in place of what the panel showed, under `note`.
    func show(_ plan: Plan, note: String? = nil) {
        self.plan = plan
        self.note = note
        guard isViewLoaded else { return }
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let refusal: [NSView] = note.map { note in
            let label = NSTextField(wrappingLabelWithString: note)
            label.font = Theme.Font.body
            label.textColor = Theme.Color.error
            label.preferredMaxLayoutWidth = Self.width - Theme.Space.md * 2
            return [label]
        } ?? []
        for section in refusal + sections(plan.island) {
            stack.addArrangedSubview(section)
            section.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -Theme.Space.md * 2).isActive = true
        }
        // Its labels hold one line each, the note wraps at its set width: the height doesn't hang on the stack's.
        height.constant = min(ceil(stack.fittingSize.height), Self.maximumHeight)
        preferredContentSize = NSSize(width: Self.width, height: height.constant)
    }

    /// False for the opener's mouse-down: a transient popover would close on it, and the press open it again.
    func closes(on event: NSEvent?) -> Bool {
        guard let opener, let event, event.type == .leftMouseDown, event.windowNumber == opener.window?.windowNumber else { return true }
        return !opener.bounds.contains(opener.convert(event.locationInWindow, from: nil))
    }

    func popoverShouldClose(_ popover: NSPopover) -> Bool {
        closes(on: NSApp.currentEvent)
    }

    private func sections(_ island: Plan.Island) -> [NSView] {
        var views: [NSView] = []
        let proposed = island.proposed.flatMap(\.proposals)
        if !proposed.isEmpty {
            let addAll = NiruxButton(title: "Add All", kind: .secondary, size: .small, target: self, action: #selector(addAllPressed))
            addAll.setAccessibilityLabel("Add all \(proposed.count) proposals")
            views.append(line([header("Proposed by the Lead · \(proposed.count)")], trailing: [addAll]))
            for group in island.proposed {
                let name = SidebarPlanRowRenderer.label(group.feature ?? "No feature", font: Theme.Font.captionEmphasized, color: Theme.Color.textSecondary)
                views.append(line([name] + (group.isNewFeature ? [chip("new feature", color: Theme.Color.accent)] : [])))
                views += group.proposals.map(proposalRow)
            }
            views.append(SidebarPlanRowRenderer.label("✓ add · ▶ start · ✕ drop · or tell the Lead", font: Theme.Font.caption, color: Theme.Color.textTertiary))
        }
        views.append(header("Now · Lead"))
        if let now = island.now {
            views.append(row(now, trailing: []))
        } else {
            views.append(SidebarPlanRowRenderer.label("Nothing planned for the Lead", font: Theme.Font.body, color: Theme.Color.textTertiary))
        }
        if !island.toDos.isEmpty {
            views.append(header("Your to-dos"))
            views += island.toDos.map { row($0, trailing: [button("Done", kind: .secondary, for: $0, #selector(donePressed(_:)), label: "Done")]) }
        }
        if !island.next.isEmpty {
            views.append(header("Next"))
            views += island.next.map { row($0, trailing: [$0.isPlanned ? chip("planned", color: Theme.Color.textTertiary) : chip("Lead", color: Theme.Color.accent)]) }
        }
        return views
    }

    /// Its title (and the line it goes under) over where the Lead read it, a link when it gave one, and why; then ✓, ▶
    /// for a planned session, and ✕.
    private func proposalRow(_ proposed: Plan.Proposal) -> NSView {
        let proposal = proposed.line
        var source: [NSView] = []
        if let read = proposal.origin.source {
            if let url = read.url {
                let link = button("\(read.name) ↗", kind: .secondary, for: proposal, #selector(openPressed(_:)), label: "Open in \(read.name)")
                link.toolTip = url
                source.append(link)
            } else {
                source.append(chip(read.name, color: Theme.Color.textSecondary))
            }
            if let why = read.why {
                let label = SidebarPlanRowRenderer.label(why, font: Theme.Font.caption, color: Theme.Color.textTertiary)
                label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                source.append(label)
            }
        }
        let buttons = [button("✓", for: proposal, #selector(addPressed(_:)), label: "Add", tip: "Add to the plan")]
            + (proposal.isPlanned ? [button("▶", for: proposal, #selector(startPressed(_:)), label: "Start", tip: "Add, then start in the New sheet")] : [])
            + [button("✕", for: proposal, #selector(dropPressed(_:)), label: "Drop", tip: "Drop")]
        let parent: Plan.Line? = if case .under(let id) = proposed.place { plan.line(id) } else { nil }
        let place = parent.flatMap { $0.kind == .feature ? nil : " · under “\($0.title)”" }
        return row(proposal, place: place, below: source.isEmpty ? nil : line(source), trailing: buttons)
    }

    private func header(_ text: String) -> NSTextField {
        SidebarPlanRowRenderer.label(text, font: Theme.Font.captionEmphasized, color: Theme.Color.textTertiary)
    }

    private func chip(_ text: String, color: NSColor) -> SidebarBadgeView {
        let chip = SidebarBadgeView(text: text, textColor: color, fillColor: Theme.Color.tint(color, 0.16), font: Theme.Font.caption)
        chip.cornerRadius = Theme.Radius.card
        chip.widthAnchor.constraint(equalToConstant: ceil(chip.fittingWidth)).isActive = true
        chip.setAccessibilityElement(true)
        chip.setAccessibilityRole(.staticText)
        chip.setAccessibilityLabel(text)
        return chip
    }

    /// Spoken as "`label`: the line's title".
    private func button(_ title: String, kind: NiruxButton.Kind = .quiet, for line: Plan.Line, _ action: Selector, label: String, tip: String? = nil) -> NiruxButton {
        let button = NiruxButton(title: title, kind: kind, size: .small, target: self, action: action)
        button.identifier = NSUserInterfaceItemIdentifier(line.id)
        button.setAccessibilityLabel("\(label): \(line.title)")
        button.toolTip = tip
        return button
    }

    /// `trailing` at the right edge: a spacer takes what the line has left.
    private func line(_ leading: [NSView], trailing: [NSView] = []) -> NSStackView {
        let spacer = NSView()
        spacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        let line = NSStackView(views: leading + [spacer] + trailing)
        line.orientation = .horizontal
        line.distribution = .fill
        line.spacing = Theme.Space.sm
        line.alignment = .centerY
        return line
    }

    private func row(_ line: Plan.Line, place: String? = nil, below: NSView? = nil, trailing: [NSView]) -> NSStackView {
        let mark = SidebarPlanMark(kind: line.kind, isChecked: false)
        mark.widthAnchor.constraint(equalToConstant: 12).isActive = true
        mark.heightAnchor.constraint(equalToConstant: 12).isActive = true
        let waits = line.after.flatMap { plan.line($0) }.flatMap { $0.isChecked ? nil : " · after “\($0.title)”" } ?? ""
        let title = SidebarPlanRowRenderer.label(line.title + (place ?? "") + waits, font: Theme.Font.body, color: Theme.Color.textPrimary)
        title.toolTip = SidebarPlanRowRenderer.origin(of: line)
        // A long title gives way to what follows it, and ends with an ellipsis.
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        guard let below else { return self.line([mark, title], trailing: trailing) }
        // Above its words' own resistance, below the buttons': its labels shorten, never the stack's edge.
        let giveWay = NSLayoutConstraint.Priority(NSLayoutConstraint.Priority.defaultLow.rawValue + 1)
        (below as? NSStackView)?.setClippingResistancePriority(giveWay, for: .horizontal)
        let words = NSStackView(views: [title, below])
        words.orientation = .vertical
        words.alignment = .leading
        words.spacing = Theme.Space.xs
        words.setClippingResistancePriority(giveWay, for: .horizontal)
        let row = self.line([mark, words], trailing: trailing)
        row.alignment = .top
        return row
    }

    @objc private func donePressed(_ sender: NSButton) { act(sender, Action.done) }
    @objc private func addPressed(_ sender: NSButton) { act(sender, Action.add) }
    @objc private func startPressed(_ sender: NSButton) { act(sender, Action.start) }
    @objc private func dropPressed(_ sender: NSButton) { act(sender, Action.drop) }
    @objc private func addAllPressed() { onAction?(.addAll) }

    @objc private func openPressed(_ sender: NSButton) {
        let proposal = plan.proposals.first { $0.id == sender.identifier?.rawValue }
        guard let url = proposal?.line.origin.source?.url.flatMap(URL.init(string:)) else { return }
        onOpen?(url)
    }

    private func act(_ sender: NSButton, _ action: (String) -> Action) {
        guard let id = sender.identifier?.rawValue else { return }
        onAction?(action(id))
    }

    private final class Document: NSView {
        override var isFlipped: Bool { true }
    }
}
