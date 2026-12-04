import AppKit
import NiruxCore

/// The first-run screen: over the window on a fresh install, what Nirux
/// finds on this Mac, row by row as the scan answers, then Continue. Its
/// motion (the mark drawing itself, rows arriving, checks, a count) plays
/// only while `moves` says so, asked at each step; at rest it reads the
/// same.
final class FirstRunHelloView: NSView {
    enum Row: Int, CaseIterable {
        case agents, conversations, repositories, running

        var title: String {
            switch self {
            case .agents: "Agents"
            case .conversations: "Conversations"
            case .repositories: "Repositories"
            case .running: "Running now"
            }
        }
    }

    /// The ways to a first project, with no conversation to import.
    enum Way: CaseIterable {
        case folder, gitHub, newProject

        @MainActor var title: String {
            switch self {
            case .folder: "Open a Folder…"
            case .gitHub: NewTaskPanel.cloneProjectTitle
            case .newProject: NewTaskPanel.newProjectTitle
            }
        }

        var line: String {
            switch self {
            case .folder: "A repository already on this Mac"
            case .gitHub: "Paste a link: it’s cloned into \(NiruxShellView.projectsFolderTitle)"
            case .newProject: "An empty folder in \(NiruxShellView.projectsFolderTitle), with git"
            }
        }

        var symbol: String {
            switch self {
            case .folder: Theme.Symbol.openWorktree
            case .gitHub: Theme.Symbol.link
            case .newProject: Theme.Symbol.add
            }
        }
    }

    /// What the rows' place holds.
    enum Page: Equatable {
        case scan
        /// Nothing to import: the ways to a first project.
        case ways
        /// A project picked, cloned or made, by name: its first tasks.
        case project(String)
    }

    static let width: CGFloat = 420
    /// Fast out, long settle: cubic-bezier(.2, .8, .2, 1).
    static let curve = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)
    static let arrival: CFTimeInterval = 0.42
    /// The earliest the first row answers, from `arrive()`, then one row
    /// each step.
    static let firstAnswer: CFTimeInterval = 0.9
    static let rowStep: CFTimeInterval = 0.3
    /// Continue shows by then, whatever the scan does.
    static let continueDeadline: CFTimeInterval = 2.5
    static let fadeOut: CFTimeInterval = 0.24

    var onContinue: (() -> Void)?
    /// "See What I Found", with the screen's scan.
    var onImport: ((FirstRunScan) -> Void)?
    /// A tile: the way to a project to start from scratch in.
    var onPickProject: ((Way) -> Void)?
    /// The agent first tasks start with: the tiles show once the scan
    /// found it.
    var taskAgent: FirstRunScan.Agent?
    /// "Launch", with the checked first tasks.
    var onLaunch: (([TaskSuggestion]) -> Void)?
    private(set) var scan: FirstRunScan?
    let moves: @MainActor () -> Bool
    let afterCommit: @MainActor (CFTimeInterval, @escaping @MainActor () -> Void) -> Void
    private var arrivedAt: CFTimeInterval?

    let mark = FirstRunMark()
    /// The greeting and the line under it, rising together.
    let heading: NSView = FlippedView()
    let title = FirstRunHelloView.label("Hello.", font: Theme.Font.hero, color: Theme.Color.textPrimary)
    static let scanLine = "Let’s see what you already have."
    let subtitle = FirstRunHelloView.label(scanLine, font: Theme.Font.heroLine, color: Theme.Color.textSecondary)
    let progress = FirstRunProgress()
    let rows = Row.allCases.map { FirstRunRow($0) }
    static let waysLine = "Where do we start?"
    private(set) var page = Page.scan
    /// Return takes the first.
    let tiles = Way.allCases.map { FirstRunTile($0) }
    let tileList: NSView = FlippedView()
    /// The folder cloned or made for the screen, until it's picked or fails.
    private(set) var awaitedProject: String?
    let taskList: NSView = FlippedView()
    private(set) var taskRows: [FirstRunTaskRow] = []
    private(set) var isLaunching = false
    /// Its project cloned or its tasks read: stopped by another pick, and
    /// as the screen leaves.
    private var projectReading: BoundedProcess.Cancellation?
    /// Why a project or a task couldn't start.
    let message = FirstRunHelloView.wrappingLabel(font: Theme.Font.caption, color: Theme.Color.error)
    let footer = NSView()
    private(set) var isLeaving = false
    private let continueAlone = NiruxButton(title: "Continue", kind: .primary, focusable: true)
    private let continueBeside = NiruxButton(title: "Continue", kind: .secondary, focusable: true)
    let importButton = NiruxButton(title: "See What I Found", kind: .primary, focusable: true)
    let launchButton = NiruxButton(title: "Launch", kind: .primary, focusable: true)
    private let readOnly = FirstRunHelloView.label("Only read, never sent", font: Theme.Font.caption, color: Theme.Color.textTertiary)
    private let lock = NSImageView()

    init(
        moves: @escaping @MainActor () -> Bool,
        afterCommit: @escaping @MainActor (CFTimeInterval, @escaping @MainActor () -> Void) -> Void = { ColumnState.afterCommit($0, $1) }
    ) {
        self.moves = moves
        self.afterCommit = afterCommit
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Welcome to Nirux")
        lock.image = NSImage(systemSymbolName: Theme.Symbol.readOnly, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: Theme.Font.caption.pointSize, weight: .regular))
        lock.contentTintColor = Theme.Color.textTertiary
        for (button, action) in [
            (continueAlone, #selector(continuePressed)), (continueBeside, #selector(continuePressed)), (importButton, #selector(importPressed)),
            (launchButton, #selector(launchPressed))
        ] as [(NiruxButton, Selector)] {
            button.target = self
            button.action = action
        }
        for tile in tiles {
            tile.target = self
            tile.action = #selector(tilePressed)
            tileList.addSubview(tile)
        }
        for view in [lock, readOnly] as [NSView] { footer.addSubview(view) }
        heading.addSubview(title)
        heading.addSubview(subtitle)
        footer.isHidden = true
        for view in content + [tileList, taskList, message, footer] { addSubview(view) }
        content.forEach { $0.isHidden = true }
        tileList.isHidden = true
        taskList.isHidden = true
        message.isHidden = true
        updateFooter()
    }

    /// What shows from `arrive()` on; Continue follows.
    private var content: [NSView] { [mark, heading, progress] + rows }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    override func resizeSubviews(withOldSize oldSize: NSSize) { needsLayout = true }
    override func viewDidMoveToWindow() { needsLayout = true }
    /// In AppKit's layout pass: once the window has its size, the toolbar
    /// its height.
    override func layout() {
        super.layout()
        layOut()
    }

    /// The window behind stays out of reach, its terminal's keyboard too,
    /// until Continue; clicks pass while the screen fades away.
    override func hitTest(_ point: NSPoint) -> NSView? { isLeaving ? nil : super.hitTest(point) }
    override var acceptsFirstResponder: Bool { true }
    /// The way on the screen leads to: the import list, a project, its
    /// tasks. Nil: Continue alone.
    private var leadingButton: NiruxButton? {
        if project != nil { return launchButton }
        guard let scan, onImport != nil, !scan.conversations.isEmpty else { return nil }
        return importButton
    }

    /// Nothing to import, and the agent tasks start with: a first project
    /// from scratch.
    private var offersProjects: Bool {
        guard onPickProject != nil, let scan, scan.conversations.isEmpty, let taskAgent else { return false }
        return scan.installedAgents.contains(taskAgent)
    }

    var project: String? {
        guard case .project(let name) = page else { return nil }
        return name
    }

    /// Left to right: Continue quiet beside another way on.
    private var footerButtons: [NiruxButton] {
        if let leadingButton { return [continueBeside, leadingButton] }
        return page == .ways ? [continueBeside] : [continueAlone]
    }
    var continueButton: NiruxButton { footerButtons[0] }
    /// What Return presses: the way on.
    var defaultButton: NSButton { page == .ways ? tiles[0] : footerButtons[footerButtons.count - 1] }

    /// Return presses the default button once it shows; a held one never
    /// does: it would go from a tile to agents started.
    override func keyDown(with event: NSEvent) {
        guard event.isReturn, !event.isARepeat, !footer.isHidden, !isLeaving else { return }
        defaultButton.performClick(nil)
    }

    /// Nor through a button's key equivalent.
    override func performKeyEquivalent(with event: NSEvent) -> Bool { event.isHeldReturn || super.performKeyEquivalent(with: event) }
    override func mouseDown(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}

    override func draw(_ dirtyRect: NSRect) {
        Theme.Color.canvas.setFill()
        bounds.fill()
        NSGradient(starting: Theme.Color.surface, ending: Theme.Color.canvas)?
            .draw(in: bounds, relativeCenterPosition: NSPoint(x: 0, y: -0.35))
    }

    // MARK: - Motion

    /// Once on screen: the mark draws itself and the text arrives, the rows
    /// waiting on the scan; at once without motion.
    func arrive() {
        guard arrivedAt == nil else { return }
        arrivedAt = CACurrentMediaTime()
        content.forEach { $0.isHidden = false }
        let animated = moves()
        rows.forEach { $0.icon.show(.scanning, animated: animated) }
        guard animated else { return showContinue() }
        mark.draw(after: 0)
        for (view, delay) in [(heading, 0.2), (progress, 0.4)] as [(NSView, CFTimeInterval)] {
            Self.rise(view, after: delay)
        }
        for (index, row) in rows.enumerated() { Self.rise(row, after: 0.5 + Double(index) * 0.1) }
        afterCommit(Self.continueDeadline) { [weak self] in self?.showContinue() }
    }

    /// The scan's answer: each row on its deadline, one step apart.
    func show(_ scan: FirstRunScan) {
        guard self.scan == nil else { return }
        self.scan = scan
        guard moves(), let arrivedAt else {
            rows.forEach { $0.answer(scan, animated: false, afterCommit: afterCommit) }
            progress.fill(1, animated: false)
            return showContinue()
        }
        let start = max(0, Self.firstAnswer - (CACurrentMediaTime() - arrivedAt))
        for (index, row) in rows.enumerated() {
            afterCommit(start + Double(index) * Self.rowStep) { [weak self, weak row] in
                guard let self, let row else { return }
                let animated = moves()
                row.answer(scan, animated: animated, afterCommit: afterCommit)
                progress.fill(CGFloat(index + 1) / CGFloat(rows.count), animated: animated)
            }
        }
        afterCommit(start + Double(rows.count) * Self.rowStep) { [weak self] in self?.showContinue() }
    }

    /// Continue, after the rows or by its deadline, with the keyboard. Rows
    /// still waiting stop turning if motion is off by then.
    func showContinue() {
        let animated = moves()
        if !animated {
            for row in rows where row.icon.state == .scanning { row.icon.show(.scanning, animated: false) }
        }
        if page == .scan, offersProjects {
            turn(to: .ways, subtitle: Self.waysLine)
            if animated { for (index, tile) in tiles.enumerated() { Self.rise(tile, after: Double(index) * 0.09) } }
        }
        updateFooter()
        guard footer.isHidden else { return }
        footer.isHidden = false
        if window?.firstResponder === self { window?.makeFirstResponder(defaultButton) }
        if animated { Self.rise(footer, after: 0) }
    }

    /// The footer as things stand: another way on leads, with Return,
    /// Continue quiet beside it. The keyboard on a button that goes moves
    /// to the default one.
    private func updateFooter() {
        let buttons = footerButtons
        let checked = taskRows.filter(\.isChecked).count
        launchButton.title = isLaunching ? "Starting…" : checked == 0 ? "Launch" : "Launch \(checked)"
        launchButton.isEnabled = checked > 0 && !isLaunching
        continueBeside.isEnabled = !isLaunching
        let leaving = footer.subviews.compactMap { $0 as? NiruxButton }.filter { button in !buttons.contains { $0 === button } }
        let hadKeyboard = leaving.contains { window?.firstResponder === $0 } || (window?.firstResponder === self && !footer.isHidden)
        leaving.forEach { $0.removeFromSuperview() }
        for button in buttons where button.superview == nil { footer.addSubview(button) }
        for button in buttons as [NSButton] + tiles { button.keyEquivalent = !isLeaving && button === defaultButton ? "\r" : "" }
        // What the screen promises holds while it only reads.
        lock.isHidden = project != nil
        readOnly.isHidden = project != nil
        needsLayout = true
        layOut()
        // A disabled one can't take it: the screen holds it meanwhile.
        if hadKeyboard { window?.makeFirstResponder(defaultButton.isEnabled ? defaultButton : self) }
    }

    // MARK: - From scratch

    /// A project picked: the screen turns to its first tasks, read by
    /// `reading`.
    func readingProject(named name: String, reading: BoundedProcess.Cancellation) {
        gettingProject(name, subtitle: "Reading \(name)…", stoppedBy: reading)
    }

    /// A project cloned or made for the screen ("cloning acme/Widget into
    /// ~/Developer"): its folder awaited, `making` stopped as it leaves.
    func awaitProject(_ folder: String, doing: String, making: BoundedProcess.Cancellation) {
        gettingProject((folder as NSString).lastPathComponent, subtitle: doing.prefix(1).uppercased() + doing.dropFirst() + "…", stoppedBy: making)
        awaitedProject = folder
    }

    private func gettingProject(_ name: String, subtitle line: String, stoppedBy work: BoundedProcess.Cancellation) {
        if projectReading !== work { projectReading?.cancel() }
        projectReading = work
        awaitedProject = nil
        isLaunching = false
        setMessage(nil)
        setTaskRows([])
        turn(to: .project(name), subtitle: line)
        updateFooter()
    }

    private func turn(to page: Page, subtitle line: String) {
        keepingKeyboard(on: [tileList, taskList]) {
            self.page = page
            subtitle.stringValue = line
            progress.isHidden = page != .scan
            rows.forEach { $0.isHidden = page != .scan }
            tileList.isHidden = page != .ways
            taskList.isHidden = project == nil
        }
    }

    /// The keyboard on one of `views` stays on the screen through `change`,
    /// which hides, disables or removes them.
    private func keepingKeyboard(on views: [NSView], through change: () -> Void) {
        let hadKeyboard = (window?.firstResponder as? NSView).map { held in views.contains { held.isDescendant(of: $0) } } ?? false
        change()
        if hadKeyboard { window?.makeFirstResponder(self) }
    }

    /// Its first tasks, checked: nothing starts before Launch. `readOnlyMode`
    /// names how "Explain this project" only reads.
    func showFirstTasks(_ suggestions: [TaskSuggestion], readOnlyMode: String?) {
        guard let project else { return }
        subtitle.stringValue = suggestions.count == 1 ? "A first task for \(project)" : "First tasks for \(project)"
        setTaskRows(suggestions.map { suggestion in
            FirstRunTaskRow(suggestion, detail: suggestion == .explainProject ? readOnlyMode : nil, target: self, action: #selector(taskToggled))
        })
        if moves() { for (index, row) in taskRows.enumerated() { Self.rise(row, after: Double(index) * 0.1) } }
        updateFooter()
    }

    /// No project after all: the tiles again, with why.
    func projectFailed(_ reason: String) {
        projectReading?.cancel()
        projectReading = nil
        awaitedProject = nil
        setTaskRows([])
        turn(to: .ways, subtitle: Self.waysLine)
        setMessage(reason)
        updateFooter()
    }

    /// One started: it leaves the list.
    func started(_ suggestion: TaskSuggestion) {
        setTaskRows(taskRows.filter { $0.suggestion != suggestion })
        updateFooter()
    }

    /// Starting stopped: the tasks not started stay, with why.
    func launchFailed(_ reason: String) {
        isLaunching = false
        taskRows.forEach { $0.checkbox.isEnabled = true }
        setMessage(reason)
        updateFooter()
    }

    private func setTaskRows(_ newRows: [FirstRunTaskRow]) {
        let leaving = taskRows.filter { row in !newRows.contains { $0 === row } }
        keepingKeyboard(on: leaving) { leaving.forEach { $0.removeFromSuperview() } }
        taskRows = newRows
        for row in newRows where row.superview == nil { taskList.addSubview(row) }
    }

    private func setMessage(_ text: String?) {
        message.stringValue = text ?? ""
        message.isHidden = text == nil
    }

    /// Clicks pass at once; it fades away, unless motion is off, and
    /// leaves the window on its deadline.
    func leave() {
        isLeaving = true
        projectReading?.cancel()
        (footer.subviews.compactMap { $0 as? NSButton } + tiles).forEach { $0.keyEquivalent = "" }
        guard moves(), let layer else { return removeFromSuperview() }
        layer.allowsGroupOpacity = false
        alphaValue = 0
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.duration = Self.fadeOut
        fade.timingFunction = CAMediaTimingFunction(name: .easeIn)
        layer.add(fade, forKey: "leave")
        afterCommit(Self.fadeOut) { [weak self] in self?.removeFromSuperview() }
    }

    @objc private func continuePressed() { onContinue?() }
    @objc private func importPressed() { scan.map { onImport?($0) } }
    @objc private func tilePressed(_ tile: FirstRunTile) { onPickProject?(tile.way) }
    @objc private func taskToggled() { updateFooter() }

    /// The checked tasks start; the list waits for how it went.
    @objc private func launchPressed() {
        let chosen = taskRows.filter(\.isChecked).map(\.suggestion)
        guard !chosen.isEmpty, !isLaunching else { return }
        isLaunching = true
        keepingKeyboard(on: taskRows) { taskRows.forEach { $0.checkbox.isEnabled = false } }
        setMessage(nil)
        updateFooter()
        onLaunch?(chosen)
    }

    /// Fades in, `delay` from now, what it holds rising from a little
    /// below: the view's own transform stays AppKit's, the lift is its
    /// sublayers'. Its model stays where it rests.
    static func rise(_ view: NSView, after delay: CFTimeInterval, by distance: CGFloat = 6) {
        view.wantsLayer = true
        guard let layer = view.layer else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        let lift = CABasicAnimation(keyPath: "sublayerTransform.translation.y")
        lift.fromValue = layer.contentsAreFlipped() ? distance : -distance
        lift.toValue = 0
        let group = CAAnimationGroup()
        group.animations = [fade, lift]
        group.duration = arrival
        group.timingFunction = curve
        group.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + delay
        group.fillMode = .backwards
        layer.add(group, forKey: "arrive")
    }

    // MARK: - Layout

    private func layOut() {
        title.sizeToFit()
        subtitle.sizeToFit()
        let width = Self.width
        let rowHeight = FirstRunRow.height
        // Under the toolbar. In a short window the mark goes and the gaps
        // tighten, Continue on screen.
        let room = safeAreaRect
        let roomy = blockHeight(gap: Theme.Space.xl, mark: true) + 2 * Theme.Space.xl <= room.height
        let gap = roomy ? Theme.Space.xl : Theme.Space.md
        mark.alphaValue = roomy ? 1 : 0
        let height = blockHeight(gap: gap, mark: roomy)
        let x = ((bounds.width - width) / 2).rounded()
        var y = room.minY + max(gap, ((room.height - height) / 2).rounded())
        mark.frame = NSRect(origin: NSPoint(x: (bounds.midX - FirstRunMark.size.width / 2).rounded(), y: y), size: FirstRunMark.size)
        if roomy { y = mark.frame.maxY + gap }
        heading.frame = NSRect(x: x, y: y, width: width, height: title.frame.height + Theme.Space.sm + subtitle.frame.height)
        title.setFrameOrigin(NSPoint(x: ((width - title.frame.width) / 2).rounded(), y: 0))
        subtitle.setFrameOrigin(NSPoint(x: ((width - subtitle.frame.width) / 2).rounded(), y: title.frame.maxY + Theme.Space.sm))
        y = heading.frame.maxY + gap
        taskList.frame = NSRect(x: x, y: y, width: width, height: listHeight)
        tileList.frame = taskList.frame
        let tileHeight = ((listHeight - Theme.Space.sm * CGFloat(tiles.count - 1)) / CGFloat(tiles.count)).rounded(.down)
        for (index, tile) in tiles.enumerated() {
            tile.frame = NSRect(x: 0, y: CGFloat(index) * (tileHeight + Theme.Space.sm), width: width, height: tileHeight)
        }
        for (index, row) in taskRows.enumerated() {
            row.frame = NSRect(x: 0, y: CGFloat(index) * rowHeight, width: width, height: rowHeight)
        }
        progress.frame = NSRect(x: x, y: y, width: width, height: FirstRunProgress.height)
        y = progress.frame.maxY + Theme.Space.md
        for row in rows {
            row.frame = NSRect(x: x, y: y, width: width, height: rowHeight)
            y += rowHeight
        }
        if !message.isHidden {
            y += Theme.Space.sm
            message.frame = NSRect(x: x, y: y, width: width, height: messageHeight)
            y = message.frame.maxY
        }
        y += gap
        footer.frame = NSRect(x: x, y: y, width: width, height: NiruxButton.Size.regular.height)
        var right = width
        for button in footerButtons.reversed() {
            let size = button.intrinsicContentSize
            right -= size.width
            button.frame = NSRect(x: right, y: ((footer.frame.height - size.height) / 2).rounded(), width: size.width, height: size.height)
            right -= Theme.Space.sm
        }
        readOnly.sizeToFit()
        let lockSize = lock.image?.size ?? .zero
        lock.frame = NSRect(x: 0, y: ((footer.frame.height - lockSize.height) / 2).rounded(), width: lockSize.width, height: lockSize.height)
        readOnly.setFrameOrigin(NSPoint(x: lock.frame.maxX + Theme.Space.xs + 2, y: ((footer.frame.height - readOnly.frame.height) / 2).rounded()))
    }

    /// The rows' height, which the task list keeps: nothing jumps.
    private var listHeight: CGFloat { FirstRunProgress.height + Theme.Space.md + FirstRunRow.height * CGFloat(rows.count) }

    private var messageHeight: CGFloat {
        message.isHidden ? 0 : message.sizeThatFits(NSSize(width: Self.width, height: .greatestFiniteMagnitude)).height.rounded(.up)
    }

    private func blockHeight(gap: CGFloat, mark: Bool) -> CGFloat {
        (mark ? FirstRunMark.size.height + gap : 0) + title.frame.height + Theme.Space.sm + subtitle.frame.height
            + gap + listHeight + (message.isHidden ? 0 : Theme.Space.sm + messageHeight)
            + gap + NiruxButton.Size.regular.height
    }

    static func wrappingLabel(font: NSFont, color: NSColor) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: "")
        label.font = font
        label.textColor = color
        label.maximumNumberOfLines = 3
        return label
    }

    static func label(_ text: String, font: NSFont, color: NSColor) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = font
        label.textColor = color
        label.lineBreakMode = .byTruncatingTail
        label.sizeToFit()
        return label
    }
}

extension FirstRunScan.Agent {
    var displayName: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .agy: "Antigravity"
        case .grok: "Grok"
        }
    }
}

// MARK: - A row

/// One thing the scan looks for: its status, its name, what was found.
final class FirstRunRow: NSView {
    static let height: CGFloat = 40
    /// A count rises to its value over this.
    static let countDuration: CFTimeInterval = 0.6
    static let countFrameRate: Double = 30
    static let shownRepositories = 3
    static let shownRunning = 5

    let kind: FirstRunHelloView.Row
    let icon = FirstRunStatusIcon()
    private let name: NSTextField
    private let value = FirstRunHelloView.label("", font: Theme.Font.body, color: Theme.Color.textPrimary)
    private(set) var chips: [FirstRunChip] = []
    /// The value and the chips, rising together when the scan answers.
    let answerView: NSView = FlippedView()
    private var counter: Timer?

    init(_ kind: FirstRunHelloView.Row) {
        self.kind = kind
        name = FirstRunHelloView.label(kind.title, font: Theme.Font.body, color: Theme.Color.textSecondary)
        super.init(frame: .zero)
        for view in [icon, name, answerView] as [NSView] { addSubview(view) }
        answerView.addSubview(value)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    /// What the row reads, chips included.
    var valueText: String { chips.isEmpty ? value.stringValue : chips.map(\.title).joined(separator: " ") }

    /// Fills the row from the scan; animated: the check draws, the value
    /// arrives, a count rises.
    func answer(_ scan: FirstRunScan, animated: Bool, afterCommit: @escaping @MainActor (CFTimeInterval, @escaping @MainActor () -> Void) -> Void) {
        let found: Bool
        switch kind {
        case .agents:
            found = !scan.installedAgents.isEmpty
            setValue(found ? scan.installedAgents.map(\.displayName).joined(separator: " · ") : "None yet", found: found)
        case .conversations:
            let count = scan.conversations.count
            found = count > 0
            guard found else { setValue("None yet", found: false); break }
            setValue(Self.conversations(count), found: true)
            if animated { countUp(to: count, afterCommit: afterCommit) }
        case .repositories:
            let names = scan.repositories.map { ($0.root as NSString).lastPathComponent }
            found = !names.isEmpty
            guard found else { setValue("None yet", found: false); break }
            chips = Self.chips(for: names, in: bounds.width - name.frame.maxX - Theme.Space.md)
            chips.forEach { answerView.addSubview($0) }
            value.stringValue = ""
        case .running:
            let count = scan.runningAgents
            found = count > 0
            guard found else { setValue("None", found: false); break }
            let dots = NSAttributedString(
                string: String(repeating: "● ", count: min(count, Self.shownRunning)),
                attributes: [.foregroundColor: Theme.Color.working, .font: Theme.Font.caption]
            )
            let text = NSMutableAttributedString(attributedString: dots)
            text.append(NSAttributedString(
                string: count == 1 ? "1 agent" : "\(count) agents",
                attributes: [.foregroundColor: Theme.Color.textPrimary, .font: Theme.Font.body]
            ))
            value.attributedStringValue = text
        }
        icon.show(found ? .found : .empty, animated: animated)
        layOut()
        if animated { FirstRunHelloView.rise(answerView, after: 0, by: 4) }
    }

    static func conversations(_ count: Int) -> String { "\(count) in the last 7 days" }

    static let chipGap = Theme.Space.xs + 2

    /// As many names as fit `width`, `shownRepositories` at most, then
    /// "+N" for the rest.
    static func chips(for names: [String], in width: CGFloat) -> [FirstRunChip] {
        var shown: [FirstRunChip] = []
        for count in stride(from: min(names.count, shownRepositories), through: 0, by: -1) {
            let rest = names.count - count
            shown = names.prefix(count).map { FirstRunChip($0) } + (rest > 0 ? [FirstRunChip("+\(rest)")] : [])
            if shown.map(\.frame.width).reduce(0, +) + chipGap * CGFloat(shown.count - 1) <= width { break }
        }
        return shown
    }

    private func setValue(_ text: String, found: Bool) {
        value.stringValue = text
        value.textColor = found ? Theme.Color.textPrimary : Theme.Color.textTertiary
    }

    /// The count rises, eased, frame by frame; its deadline writes the value.
    private func countUp(to count: Int, afterCommit: @escaping @MainActor (CFTimeInterval, @escaping @MainActor () -> Void) -> Void) {
        let start = CACurrentMediaTime()
        value.stringValue = Self.conversations(0)
        let duration = Self.countDuration
        let timer = Timer(timeInterval: 1 / Self.countFrameRate, repeats: true) { [weak self] timer in
            let progress = min(1, (CACurrentMediaTime() - start) / duration)
            let counting = MainActor.assumeIsolated { () -> Bool in
                guard let self, progress < 1 else { return false }
                let eased = 1 - pow(1 - progress, 3)
                self.value.stringValue = Self.conversations(Int((eased * Double(count)).rounded()))
                self.layOut()
                return true
            }
            if !counting { timer.invalidate() }
        }
        RunLoop.main.add(timer, forMode: .common)
        counter = timer
        afterCommit(Self.countDuration) { [weak self] in
            guard let self else { return }
            counter?.invalidate()
            counter = nil
            value.stringValue = Self.conversations(count)
            layOut()
        }
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) { layOut() }

    private func layOut() {
        let size = FirstRunStatusIcon.size
        icon.frame = NSRect(x: 0, y: ((bounds.height - size) / 2).rounded(), width: size, height: size)
        name.setFrameOrigin(NSPoint(x: size + Theme.Space.md, y: ((bounds.height - name.frame.height) / 2).rounded()))
        answerView.frame = bounds
        value.sizeToFit()
        value.setFrameOrigin(NSPoint(x: bounds.width - value.frame.width, y: ((bounds.height - value.frame.height) / 2).rounded()))
        var x = bounds.width
        for chip in chips.reversed() {
            x -= chip.frame.width
            chip.setFrameOrigin(NSPoint(x: x, y: ((bounds.height - chip.frame.height) / 2).rounded()))
            x -= Self.chipGap
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard kind != FirstRunHelloView.Row.allCases.last else { return }
        Theme.Color.line.setFill()
        NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
    }
}

/// A repository's name, in a chip.
final class FirstRunChip: NSView {
    static let maxWidth: CGFloat = 160
    let title: String
    private var attributes: [NSAttributedString.Key: Any] {
        let truncating = NSMutableParagraphStyle()
        truncating.lineBreakMode = .byTruncatingTail
        return [.font: Theme.Font.caption, .foregroundColor: Theme.Color.textPrimary, .paragraphStyle: truncating]
    }

    init(_ title: String) {
        self.title = title
        super.init(frame: .zero)
        let text = (title as NSString).size(withAttributes: attributes)
        setFrameSize(NSSize(width: min(Self.maxWidth, (text.width + Theme.Space.sm * 2).rounded(.up)), height: 20))
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(title)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func draw(_ dirtyRect: NSRect) {
        Theme.Color.raised.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: Theme.Radius.chip, yRadius: Theme.Radius.chip).fill()
        let height = (title as NSString).size(withAttributes: attributes).height
        let line = NSRect(x: Theme.Space.sm, y: ((bounds.height - height) / 2).rounded(), width: bounds.width - Theme.Space.sm * 2, height: height)
        (title as NSString).draw(with: line, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attributes)
    }
}

/// A first task to launch: its checkbox and title, how it only reads.
final class FirstRunTaskRow: NSView {
    let suggestion: TaskSuggestion
    let checkbox: NSButton
    private let detail: NSTextField

    init(_ suggestion: TaskSuggestion, detail: String?, target: AnyObject, action: Selector) {
        self.suggestion = suggestion
        checkbox = NSButton(checkboxWithTitle: suggestion.title, target: target, action: action)
        checkbox.attributedTitle = NSAttributedString(string: suggestion.title, attributes: [
            .font: Theme.Font.body, .foregroundColor: Theme.Color.textPrimary
        ])
        checkbox.lineBreakMode = .byTruncatingTail
        checkbox.state = .on
        self.detail = FirstRunHelloView.label(detail ?? "", font: Theme.Font.caption, color: Theme.Color.textTertiary)
        super.init(frame: .zero)
        addSubview(checkbox)
        addSubview(self.detail)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    var isChecked: Bool { checkbox.state == .on }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        detail.sizeToFit()
        detail.setFrameOrigin(NSPoint(x: bounds.width - detail.frame.width, y: ((bounds.height - detail.frame.height) / 2).rounded()))
        let room = detail.stringValue.isEmpty ? bounds.width : detail.frame.minX - Theme.Space.md
        let height = checkbox.intrinsicContentSize.height
        checkbox.frame = NSRect(x: 0, y: ((bounds.height - height) / 2).rounded(), width: min(room, checkbox.intrinsicContentSize.width), height: height)
    }

    override func draw(_ dirtyRect: NSRect) {
        Theme.Color.line.setFill()
        NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
    }
}

// MARK: - A tile

/// A way to a first project: its symbol, its name, a line on what it
/// does. The tile draws itself; its cell draws nothing.
final class FirstRunTile: NSButton {
    let way: FirstRunHelloView.Way
    private let symbol = NSImageView()
    private let name: NSTextField
    private let line: NSTextField
    private var isHovered = false { didSet { needsDisplay = true } }
    private var hoverArea: NSTrackingArea?

    init(_ way: FirstRunHelloView.Way) {
        self.way = way
        name = FirstRunHelloView.label(way.title, font: Theme.Font.body, color: Theme.Color.textPrimary)
        line = FirstRunHelloView.label(way.line, font: Theme.Font.caption, color: Theme.Color.textSecondary)
        super.init(frame: .zero)
        title = ""
        isBordered = false
        refusesFirstResponder = false
        setAccessibilityLabel(way.title)
        setAccessibilityHelp(way.line)
        symbol.image = NSImage(systemSymbolName: way.symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: Theme.Font.heroLine.pointSize, weight: .regular))
        symbol.contentTintColor = Theme.Color.accent
        for view in [symbol, name, line] as [NSView] {
            view.setAccessibilityElement(false)
            addSubview(view)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }
    /// Its labels' clicks are its own.
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        let inset = Theme.Space.lg
        let symbolSide = Theme.Space.xl
        symbol.frame = NSRect(x: inset, y: ((bounds.height - symbolSide) / 2).rounded(), width: symbolSide, height: symbolSide)
        let textX = symbol.frame.maxX + Theme.Space.md
        let textWidth = bounds.width - textX - inset
        let gap: CGFloat = 2
        var y = ((bounds.height - name.frame.height - gap - line.frame.height) / 2).rounded()
        name.frame = NSRect(x: textX, y: y, width: textWidth, height: name.frame.height)
        y = name.frame.maxY + gap
        line.frame = NSRect(x: textX, y: y, width: textWidth, height: line.frame.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        let radius = Theme.Radius.card
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
        (isHighlighted ? Theme.Color.fillPressed : isHovered ? Theme.Color.fillHover : Theme.Color.surface).setFill()
        shape.fill()
        (isHovered ? Theme.Color.lineStrong : Theme.Color.line).setStroke()
        shape.stroke()
    }

    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: Theme.Radius.card, yRadius: Theme.Radius.card).fill()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        hoverArea.map(removeTrackingArea)
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }
    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
}

// MARK: - Drawn parts

/// A row's status: turning while the scan runs, a check drawn when it
/// found something, an empty ring when it didn't. Owned sublayers only.
final class FirstRunStatusIcon: NSView {
    enum State: Equatable { case scanning, found, empty }

    static let size: CGFloat = 18
    private(set) var state: State?
    private let ring = CAShapeLayer()
    private let disc = CAShapeLayer()
    private let tick = CAShapeLayer()

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: Self.size, height: Self.size))
        wantsLayer = true
        let bounds = CGRect(x: 0, y: 0, width: Self.size, height: Self.size)
        let circle = CGPath(ellipseIn: bounds.insetBy(dx: 1, dy: 1), transform: nil)
        ring.path = circle
        ring.fillColor = nil
        ring.strokeColor = Theme.Color.textTertiary.cgColor
        ring.lineWidth = 1.5
        ring.lineCap = .round
        disc.path = circle
        disc.fillColor = Theme.Color.success.cgColor
        let check = CGMutablePath()
        check.move(to: CGPoint(x: 5.2, y: 9.2))
        check.addLine(to: CGPoint(x: 7.8, y: 6.6))
        check.addLine(to: CGPoint(x: 12.8, y: 11.8))
        tick.path = check
        tick.fillColor = nil
        tick.strokeColor = Theme.Color.canvas.cgColor
        tick.lineWidth = 2
        tick.lineCap = .round
        tick.lineJoin = .round
        for part in [ring, disc, tick] {
            part.frame = bounds
            part.opacity = 0
            layer?.addSublayer(part)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(_ state: State, animated: Bool) {
        self.state = state
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ring.removeAllAnimations()
        ring.opacity = state == .found ? 0 : 1
        ring.strokeEnd = state == .scanning ? 0.75 : 1
        disc.opacity = state == .found ? 1 : 0
        tick.opacity = state == .found ? 1 : 0
        CATransaction.commit()
        guard animated else { return }
        switch state {
        case .scanning:
            let turn = CABasicAnimation(keyPath: "transform.rotation.z")
            turn.fromValue = 0
            turn.toValue = -2 * Double.pi
            turn.duration = 0.9
            turn.repeatCount = .infinity
            turn.preferredFrameRateRange = CAFrameRateRange(minimum: 8, maximum: 15, preferred: 12)
            ring.add(turn, forKey: "turn")
        case .found:
            let pop = CABasicAnimation(keyPath: "transform.scale")
            pop.fromValue = 0.6
            pop.toValue = 1
            pop.duration = 0.28
            pop.timingFunction = FirstRunHelloView.curve
            disc.add(pop, forKey: "pop")
            let draw = CABasicAnimation(keyPath: "strokeEnd")
            draw.fromValue = 0
            draw.toValue = 1
            draw.duration = 0.28
            draw.beginTime = tick.convertTime(CACurrentMediaTime(), from: nil) + 0.1
            draw.fillMode = .backwards
            draw.timingFunction = FirstRunHelloView.curve
            tick.add(draw, forKey: "draw")
        case .empty:
            break
        }
    }
}

/// Nirux's mark, as on its icon: three columns, a prompt and a cursor,
/// blue to violet. It draws itself in.
final class FirstRunMark: NSView {
    static let size = NSSize(width: 58, height: 44)
    private let gradient = CAGradientLayer()
    private let strokes: [CAShapeLayer]
    private let cursor = CAShapeLayer()

    init() {
        let frame = CGRect(origin: .zero, size: Self.size)
        let columns = [Self.column(x: 2, width: 22, left: true), Self.column(x: 27, width: 8, left: nil), Self.column(x: 38, width: 18, left: false)]
        let prompt = CGMutablePath()
        prompt.move(to: CGPoint(x: 9, y: 28))
        prompt.addLine(to: CGPoint(x: 16, y: 22))
        prompt.addLine(to: CGPoint(x: 9, y: 16))
        strokes = (columns + [prompt]).map { path in
            let shape = CAShapeLayer()
            shape.path = path
            shape.fillColor = nil
            shape.strokeColor = NSColor.black.cgColor
            shape.lineWidth = 2.2
            shape.lineCap = .round
            shape.lineJoin = .round
            shape.frame = frame
            return shape
        }
        super.init(frame: frame)
        wantsLayer = true
        cursor.path = CGPath(rect: CGRect(x: 44, y: 17, width: 6, height: 10), transform: nil)
        cursor.fillColor = NSColor.black.cgColor
        cursor.frame = frame
        let mask = CALayer()
        mask.frame = frame
        (strokes + [cursor]).forEach { mask.addSublayer($0) }
        gradient.colors = [Theme.Color.accent.cgColor, Theme.Color.done.cgColor]
        gradient.startPoint = CGPoint(x: 0, y: 0.5)
        gradient.endPoint = CGPoint(x: 1, y: 0.5)
        gradient.frame = frame
        gradient.mask = mask
        layer?.addSublayer(gradient)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// A column's outline, rounded on its outer side (`left` nil: square).
    private static func column(x: CGFloat, width: CGFloat, left: Bool?) -> CGPath {
        let rect = CGRect(x: x, y: 2, width: width, height: size.height - 4)
        let radius: CGFloat = 9
        let path = CGMutablePath()
        switch left {
        case true?:
            path.move(to: CGPoint(x: rect.maxX, y: rect.maxY))
            path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.maxY), tangent2End: CGPoint(x: rect.minX, y: rect.minY), radius: radius)
            path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.minY), tangent2End: CGPoint(x: rect.maxX, y: rect.minY), radius: radius)
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
            path.closeSubpath()
        case false?:
            path.move(to: CGPoint(x: rect.minX, y: rect.minY))
            path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.minY), tangent2End: CGPoint(x: rect.maxX, y: rect.maxY), radius: radius)
            path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.maxY), tangent2End: CGPoint(x: rect.minX, y: rect.maxY), radius: radius)
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            path.closeSubpath()
        case nil:
            path.addRect(rect)
        }
        return path
    }

    /// Each stroke draws in, one after another, then the cursor shows.
    func draw(after delay: CFTimeInterval) {
        let now = gradient.convertTime(CACurrentMediaTime(), from: nil) + delay
        for (index, stroke) in strokes.enumerated() {
            let draw = CABasicAnimation(keyPath: "strokeEnd")
            draw.fromValue = 0
            draw.toValue = 1
            draw.duration = index == strokes.count - 1 ? 0.3 : 0.56
            draw.beginTime = now + Double(index) * 0.11
            draw.fillMode = .backwards
            draw.timingFunction = FirstRunHelloView.curve
            stroke.add(draw, forKey: "draw")
        }
        let show = CABasicAnimation(keyPath: "opacity")
        show.fromValue = 0
        show.toValue = 1
        show.duration = 0.2
        show.beginTime = now + 0.62
        show.fillMode = .backwards
        cursor.add(show, forKey: "show")
    }
}

/// A hairline that fills as the rows answer. Owned sublayers only.
final class FirstRunProgress: NSView {
    static let height: CGFloat = 2
    private let track = CALayer()
    private let bar = CAGradientLayer()
    private(set) var fraction: CGFloat = 0

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        track.backgroundColor = Theme.Color.line.cgColor
        bar.colors = [Theme.Color.accent.cgColor, Theme.Color.done.cgColor]
        bar.startPoint = CGPoint(x: 0, y: 0.5)
        bar.endPoint = CGPoint(x: 1, y: 0.5)
        for part in [track, bar] {
            part.cornerRadius = Self.height / 2
            layer?.addSublayer(part)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func fill(_ fraction: CGFloat, animated: Bool) {
        self.fraction = fraction
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(FirstRunHelloView.arrival)
        CATransaction.setAnimationTimingFunction(FirstRunHelloView.curve)
        bar.frame = CGRect(x: 0, y: 0, width: bounds.width * fraction, height: bounds.height)
        CATransaction.commit()
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        track.frame = bounds
        bar.frame = CGRect(x: 0, y: 0, width: bounds.width * fraction, height: bounds.height)
        CATransaction.commit()
    }
}

/// A container whose children lay out from the top.
private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
