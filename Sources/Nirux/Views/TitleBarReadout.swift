import AppKit

/// The readout at the trailing end of the title bar: the cup while Nirux
/// keeps the Mac awake (`KeepAwakeController`), then one ring per agent
/// with a plan limit, in a capsule that opens their panel. With nothing to
/// show it takes no room: the controller's `isHidden` only works for top
/// and bottom accessories (a hidden trailing one keeps its frame and stays
/// drawn), so the view hides and shrinks to nothing itself.
final class TitleBarReadout: NSTitlebarAccessoryViewController, NSPopoverDelegate {
    /// A transient popover closes on the mouse-down of the click that meant
    /// to close it; that click's toggle, right after, must not open it again.
    static let reopenDelay: TimeInterval = 0.3
    /// What the window keeps left of the readout at its narrowest: its
    /// buttons, the toolbar's margins and the command bar at its minimum.
    static let reservedWidth = CommandBarToolbar.minimumBarWidth + 100

    let capsule: ReadoutCapsule
    let popoverContent = QuotaPopoverViewController()
    /// The Usage window, from the panel.
    var onShowUsage: (() -> Void)?
    /// The tasks spending Claude's session, asked as the panel opens and
    /// at each update while it shows; their actions go to `onBurnAction`.
    var burnRows: (([QuotaReading]) -> [QuotaBurnRow])?
    var onBurnAction: ((String, QuotaBurnRow.Action) -> Void)?
    /// Each reading's limits, with their forecasts (`QuotaAlerter`).
    var onLimits: (([QuotaLimit], TimeInterval) -> Void)?
    /// Shows the panel under the capsule; a test sets its own.
    var presentPopover: (NSPopover, NSView) -> Void = { popover, view in
        guard view.window != nil else { return }
        popover.show(relativeTo: view.bounds, of: view, preferredEdge: view.isFlipped ? .maxY : .minY)
    }
    /// A ring waits this long for a first reading: an agent whose plan
    /// reports no limit (on an API key, say) would wait for ever.
    static let patience: TimeInterval = 10 * 60
    var animates: @MainActor () -> Bool {
        get { capsule.animates }
        set { capsule.animates = newValue }
    }
    /// Times read in the user's calendar; a test sets its own.
    var calendar = Calendar.current
    var level: InterfaceTransparency {
        get { capsule.level }
        set { capsule.level = newValue }
    }
    var resolveLevel: @MainActor (InterfaceTransparency) -> InterfaceTransparency {
        get { capsule.resolveLevel }
        set { capsule.resolveLevel = newValue }
    }

    /// The limits read, each with its forecast: the next reading holds them.
    private(set) var limits: [QuotaLimit] = []
    private(set) var standings: [PlanStanding] = []
    /// Unlike the capsule, the Usage window also accounts for missing readings.
    var usageStandings: [PlanStanding] {
        guard enabled else { return [] }
        return QuotaBalance.providers.map { agent in
            standings.first { $0.agent == agent } ?? .unread(agent, claudeReports: claudeReports)
        }
    }

    private var enabled = false
    private var claudeReports = true
    private var claude: ClaudeUsageLimits?
    private var claudeReadings: [String: [QuotaReading]] = [:]
    private var codex: CodexRateLimits?
    private var codexReadings: [Int: [QuotaReading]] = [:]
    private var agy: AgyQuota?
    private var running: Set<CodingAgent> = []
    /// Since when each running agent has shown no reading; a reading ends it.
    private var waitingSince: [CodingAgent: TimeInterval] = [:]
    private var keepAwake: String?
    private var room = CGFloat.greatestFiniteMagnitude
    private var readAt: TimeInterval = 0
    private lazy var popover: NSPopover = {
        let popover = NSPopover()
        popover.behavior = .transient
        popover.appearance = Theme.appearance
        popover.contentViewController = popoverContent
        popover.delegate = self
        return popover
    }()
    private var popoverClosedAt: TimeInterval = 0

    init(level: InterfaceTransparency = .defaultValue) {
        capsule = ReadoutCapsule(level: level)
        super.init(nibName: nil, bundle: nil)
        layoutAttribute = .trailing
        popoverContent.onShowUsage = { [weak self] in
            self?.popover.performClose(nil)
            self?.onShowUsage?()
        }
        popoverContent.onBurnAction = { [weak self] workspaceID, action in
            self?.popover.performClose(nil)
            self?.onBurnAction?(workspaceID, action)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        capsule.isHidden = true
        capsule.button.target = self
        capsule.button.action = #selector(togglePopover)
        capsule.onWindowChange = { [weak self] in self?.windowChanged() }
        view = capsule
    }

    /// `isReporting`: Claude Code's status line is Nirux's. Another one
    /// keeps Claude's limits from Nirux, so no ring waits for them.
    func update(
        limits: ClaudeUsageLimits?, enabled: Bool = true, isReporting: Bool = true, readings: [String: [QuotaReading]] = [:],
        now: TimeInterval
    ) {
        self.enabled = enabled
        claudeReports = isReporting
        if !enabled {
            agy = nil
            codex = nil
            codexReadings = [:]
        }
        claude = limits
        claudeReadings = readings
        read(now: now)
    }

    func update(codex limits: CodexRateLimits?, readings: [Int: [QuotaReading]] = [:], now: TimeInterval) {
        codex = limits
        codexReadings = readings
        read(now: now)
    }

    /// nil: the probe failed. The last reading stays until its age takes
    /// it away (`QuotaBalance.antigravity`).
    func update(agy: AgyQuota?, now: TimeInterval) {
        self.agy = agy ?? self.agy
        read(now: now)
    }

    /// Why Nirux keeps the Mac awake, in a sentence; nil: it doesn't, the
    /// cup goes.
    func update(keepAwake: String?) {
        guard keepAwake != self.keepAwake else { return }
        self.keepAwake = keepAwake
        show()
    }

    /// The agents running in Nirux: one that hasn't reported a limit yet
    /// shows a ring that waits for it.
    func update(running: Set<CodingAgent>) {
        guard running != self.running else { return }
        self.running = running
        show()
    }

    /// The room the title bar leaves changed (the window's width, or the
    /// Lead island came, went or changed its words): the readout says what
    /// fits. The room is the window's width less `reservedWidth` and what
    /// the toolbar's other items ask for.
    func fit() {
        let room = capsule.window.map { window in
            let others = (window.toolbar?.items ?? []).filter { $0.itemIdentifier != CommandBarToolbar.barItemID }
            return window.frame.width - Self.reservedWidth - others.reduce(0) { $0 + max(0, $1.view?.intrinsicContentSize.width ?? 0) }
        } ?? .greatestFiniteMagnitude
        guard room != self.room else { return }
        self.room = room
        show()
    }

    func popoverDidClose(_ notification: Notification) {
        popoverClosedAt = Date().timeIntervalSince1970
    }

    /// Opens the panel, or closes it when it shows.
    @objc func togglePopover() {
        if popover.isShown { return popover.performClose(nil) }
        guard !standings.isEmpty, Date().timeIntervalSince1970 - popoverClosedAt >= Self.reopenDelay else { return }
        refreshPopover()
        popover.animates = animates()
        presentPopover(popover, capsule.button)
    }

    var isShowing: Bool { !capsule.isHidden && capsule.frame.width > 0 }

    private func read(now: TimeInterval) {
        readAt = now
        limits = QuotaLimit.current(
            claude: claude, claudeReadings: claudeReadings, codex: codex, codexReadings: codexReadings, previous: limits, now: now
        )
        onLimits?(limits, now)
        show()
    }

    /// Shows what the inputs say as of the last reading, in the room the
    /// title bar leaves.
    private func show() {
        loadViewIfNeeded()
        let waited = claudeReports ? running : running.subtracting([.claude])
        let all = enabled ? PlanStanding.all(limits: limits, agy: agy, running: waited, now: readAt, calendar: calendar) : []
        waitingSince = waitingSince.filter { wait in enabled && !all.contains { $0.agent == wait.key && $0.leading != nil } }
        for standing in all where standing.leading == nil { waitingSince[standing.agent] = waitingSince[standing.agent] ?? readAt }
        standings = all.filter { $0.leading != nil || readAt - (waitingSince[$0.agent] ?? readAt) < Self.patience }
        let content = ReadoutCapsule.content(
            fitting: room, standings: standings, showsCup: keepAwake != nil, now: readAt, calendar: calendar
        )
        capsule.show(content)
        let awake = [keepAwake].compactMap { $0 }
        let lines = standings.map(\.line) + awake
        capsule.toolTip = lines.isEmpty ? nil : lines.joined(separator: "\n")
        capsule.button.toolTip = capsule.toolTip
        capsule.cup.setAccessibilityLabel(keepAwake)
        let troublesFirst = standings.filter(\.isInTrouble) + standings.filter { !$0.isInTrouble }
        capsule.button.setAccessibilityLabel((["Plan limits."] + troublesFirst.map(\.line) + awake).joined(separator: " "))
        let width = ReadoutCapsule.width(of: content)
        if capsule.frame.width != width || capsule.isHidden != (width == 0) {
            capsule.isHidden = width == 0
            capsule.frame.size.width = width
            relayOutTitleBar()
        }
        guard popover.isShown else { return }
        if standings.isEmpty { popover.performClose(nil) } else { refreshPopover() }
    }

    private func refreshPopover() {
        popoverContent.update(
            standings: standings, burn: burnRows?(claudeReadings["five_hour"] ?? []) ?? [], keepAwake: keepAwake,
            readAt: (limits.map(\.latest.time) + [agy?.reportedAt].compactMap { $0 }).max(), now: readAt, calendar: calendar
        )
    }

    private func windowChanged() {
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didResizeNotification, object: nil)
        if let window = capsule.window {
            center.addObserver(self, selector: #selector(windowDidResize(_:)), name: NSWindow.didResizeNotification, object: window)
        }
        fit()
    }

    @objc private func windowDidResize(_ notification: Notification) {
        fit()
    }
}
