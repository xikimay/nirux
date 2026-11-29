import AppKit

/// The indicator's view: a click, or VoiceOver's press, opens the popover.
private final class PressableView: NSView {
    var onPress: (() -> Void)?

    /// The whole accessory takes the click in the draggable title bar.
    override var mouseDownCanMoveWindow: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        frame.contains(point) && !isHidden ? self : nil
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityPerformPress() -> Bool {
        onPress?()
        return true
    }
}

/// One remaining balance per provider at the trailing end of the title bar.
final class ClaudeUsageIndicator: NSTitlebarAccessoryViewController, NSPopoverDelegate {
    /// A transient popover closes on the mouse-down of the click that meant
    /// to close it; that click's toggle, right after, must not open it again.
    static let reopenDelay: TimeInterval = 0.3
    private let columns = NSStackView()
    private let labels = QuotaBalance.providers.map { _ in NSTextField(labelWithString: "") }
    private var enabled = false
    private var agy: AgyQuota?
    private(set) var balances: [QuotaBalance] = []
    let popoverContent = QuotaPopoverViewController()
    /// The Usage window, from the popover.
    var onShowUsage: (() -> Void)?
    /// The tasks spending Claude's session, asked as the popover opens and
    /// at each update while it shows; their actions go to `onBurnAction`.
    var burnRows: (([QuotaReading]) -> [QuotaBurnRow])?
    var onBurnAction: ((String, QuotaBurnRow.Action) -> Void)?
    /// Each update's limits, with their forecasts (`QuotaAlerter`).
    var onLimits: (([QuotaLimit], TimeInterval) -> Void)?
    /// Shows the popover under the indicator; a test sets its own.
    var presentPopover: (NSPopover, NSView) -> Void = { popover, view in
        guard view.window != nil else { return }
        popover.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
    }
    private lazy var popover: NSPopover = {
        let popover = NSPopover()
        popover.behavior = .transient
        popover.appearance = Theme.appearance
        popover.contentViewController = popoverContent
        popover.delegate = self
        return popover
    }()
    private var popoverClosedAt: TimeInterval = 0
    private var renderedAt: TimeInterval = 0
    /// Times read in the user's calendar; a test sets its own.
    var calendar = Calendar.current
    /// The limits shown, each with its forecast: the next update holds them.
    private(set) var limits: [QuotaLimit] = []
    private var claude: ClaudeUsageLimits?
    private var claudeReadings: [String: [QuotaReading]] = [:]
    private var codex: CodexRateLimits?
    private var codexReadings: [Int: [QuotaReading]] = [:]

    init() {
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
        let container = PressableView(frame: NSRect(x: 0, y: 0, width: 0, height: 40))
        container.isHidden = true
        container.onPress = { [weak self] in self?.togglePopover() }
        container.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(togglePopover)))
        columns.spacing = Theme.Space.xs
        for label in labels {
            label.alignment = .center
            label.maximumNumberOfLines = 3
            label.setAccessibilityElement(false)
            columns.addArrangedSubview(label)
        }
        container.addSubview(columns)
        view = container
    }

    func update(limits: ClaudeUsageLimits?, enabled: Bool = true, readings: [String: [QuotaReading]] = [:], now: TimeInterval) {
        self.enabled = enabled
        if !enabled {
            agy = nil
            codex = nil
            codexReadings = [:]
        }
        claude = limits
        claudeReadings = readings
        render(now: now)
    }

    func update(codex limits: CodexRateLimits?, readings: [Int: [QuotaReading]] = [:], now: TimeInterval) {
        codex = limits
        codexReadings = readings
        render(now: now)
    }

    func update(agy: AgyQuota?, now: TimeInterval) {
        self.agy = agy
        render(now: now)
    }

    func popoverDidClose(_ notification: Notification) {
        popoverClosedAt = Date().timeIntervalSince1970
    }

    /// Opens the popover, or closes it when it shows.
    @objc func togglePopover() {
        if popover.isShown { return popover.performClose(nil) }
        guard isShowing, Date().timeIntervalSince1970 - popoverClosedAt >= Self.reopenDelay else { return }
        refreshPopover(now: renderedAt)
        presentPopover(popover, view)
    }

    private func render(now: TimeInterval) {
        loadViewIfNeeded()
        renderedAt = now
        limits = QuotaLimit.current(
            claude: claude, claudeReadings: claudeReadings, codex: codex, codexReadings: codexReadings, previous: limits, now: now
        )
        onLimits?(limits, now)
        guard enabled else {
            balances = []
            view.isHidden = true
            view.frame.size.width = 0
            view.toolTip = nil
            view.setAccessibilityLabel(nil)
            if popover.isShown { popover.performClose(nil) }
            relayOutTitleBar()
            return
        }
        let known = QuotaPopoverViewController.ordered(limits).map { QuotaBalance.limit($0, now: now, calendar: calendar) }
            + QuotaBalance.antigravity(agy, now: now, calendar: calendar)
        balances = QuotaBalance.providers.flatMap { provider in
            let rows = known.filter { $0.provider == provider }
            return rows.isEmpty ? [QuotaBalance.unavailable(provider)] : rows
        }
        for (provider, label) in zip(QuotaBalance.providers, labels) {
            let rows = balances.filter { $0.provider == provider }
            guard let lowest = QuotaBalance.lowest(rows) else { continue }
            var heading = provider == .agy ? "agy" : provider.rawValue.capitalized
            if provider == .agy && lowest.remaining != nil { heading += " min" }
            if !lowest.window.isEmpty { heading += " " + lowest.window }
            let text = NSMutableAttributedString(string: heading + "\n", attributes: [
                .font: Theme.Font.label, .foregroundColor: Theme.Color.textSecondary
            ])
            let ink: NSColor = switch lowest.tone {
            case .runsOut: Theme.Color.error
            case .warning: .niruxWarning
            case .normal: lowest.remaining == nil ? Theme.Color.textSecondary : Theme.Color.textPrimary
            }
            text.append(NSAttributedString(string: lowest.value,
                                           attributes: [.font: Theme.Font.captionDigits, .foregroundColor: ink]))
            if lowest.stale {
                text.append(NSAttributedString(string: "\nStale", attributes: [.font: Theme.Font.label, .foregroundColor: Theme.Color.textSecondary]))
            }
            label.attributedStringValue = text
            label.alignment = .center
        }
        columns.setFrameSize(columns.fittingSize)
        view.frame.size.width = columns.frame.width + 2 * Theme.Space.xs
        view.isHidden = false
        view.needsLayout = true
        relayOutTitleBar()
        let details = balances.map { ($0.provider == .agy && !$0.window.isEmpty ? "Antigravity · " : "") + $0.description }
        view.toolTip = details.joined(separator: "\n")
        view.setAccessibilityLabel("Remaining quota. " + details.joined(separator: " "))
        if popover.isShown { refreshPopover(now: now) }
    }

    private func refreshPopover(now: TimeInterval) {
        let burn = burnRows?(claudeReadings["five_hour"] ?? []) ?? []
        popoverContent.update(balances: balances, burn: burn, readAt: (limits.map(\.latest.time) + [agy?.reportedAt].compactMap { $0 }).max(),
                              now: now, calendar: calendar)
    }

    var isShowing: Bool { !view.isHidden && view.frame.width > 0 }

    override func viewDidLayout() {
        super.viewDidLayout()
        columns.frame.origin = NSPoint(x: Theme.Space.xs, y: floor((view.bounds.height - columns.frame.height) / 2))
    }
}
