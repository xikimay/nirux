import AppKit

final class QuotaPopoverViewController: NSViewController {
    static let width: CGFloat = 420
    var onShowUsage: (() -> Void)?
    var onBurnAction: ((String, QuotaBurnRow.Action) -> Void)?

    private let stack = UsageLayout.column(spacing: Theme.Space.md)
    private let scroll = NSScrollView()
    private lazy var height = scroll.heightAnchor.constraint(equalToConstant: 0)
    private let verdictTitle = UsageLayout.label("", Theme.Font.display, wraps: true)
    private let advice = UsageLayout.label("", wraps: true)
    private let limits = PlanLimitsView(compact: true)
    private let tasks = UsageLayout.column(spacing: Theme.Space.md)
    private let awake = UsageLayout.label("", wraps: true)
    private let lastRead = UsageLayout.label("")
    private var burnRows: [QuotaBurnRow] = []
    private var burnActions: [(String, QuotaBurnRow.Action)] = []

    override func loadView() {
        let usage = UsageButton(title: "Usage…", kind: .secondary, focusable: true, target: self, action: #selector(showUsage))
        usage.toolTip = "Open Token Usage (⇧⌘U)"
        usage.setAccessibilityHelp(usage.toolTip)
        let header = UsageLayout.row([verdictTitle, NSView(), usage])
        limits.onResize = { [weak self] in self?.fitHeight() }
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        for row in [header, advice, UsageLayout.rule(), limits, tasks, UsageLayout.rule(), awake, lastRead] {
            UsageLayout.append(row, to: stack)
        }
        UsageDocumentView.install(stack, in: scroll)
        NSLayoutConstraint.activate([scroll.widthAnchor.constraint(equalToConstant: Self.width), height])
        view = scroll
    }

    var texts: [String] {
        func walk(_ view: NSView) -> [String] {
            if let field = view as? NSTextField { return [field.stringValue] }
            if let button = view as? NSButton { return [button.title] }
            return view.subviews.flatMap(walk)
        }
        return walk(view)
    }

    func update(
        standings: [PlanStanding], burn: [QuotaBurnRow] = [], keepAwake: String? = nil,
        readAt: TimeInterval?, now: TimeInterval, calendar: Calendar
    ) {
        loadViewIfNeeded()
        let verdict = PlanVerdict(standings, now: now, calendar: calendar)
        verdictTitle.stringValue = verdict.title
        verdictTitle.toolTip = verdict.detail
        verdictTitle.setAccessibilityHelp(verdict.detail)
        verdictTitle.textColor = verdict.isWarning ? Theme.Color.error : Theme.Color.textPrimary
        advice.stringValue = verdict.advice ?? ""
        advice.isHidden = verdict.advice == nil
        limits.show(standings)
        if burn != burnRows {
            burnRows = burn
            tasks.arrangedSubviews.forEach { $0.removeFromSuperview() }
            burnActions = []
            if !burn.isEmpty {
                UsageLayout.append(UsageLayout.rule(), to: tasks)
                tasks.addArrangedSubview(UsageLayout.label("Claude Code usage · Last 30 minutes", Theme.Font.title, Theme.Color.textPrimary))
                for row in burn { UsageLayout.append(burnRow(row), to: tasks) }
            }
        }
        tasks.isHidden = burn.isEmpty
        awake.stringValue = keepAwake ?? ""
        awake.isHidden = keepAwake == nil
        lastRead.stringValue = readAt.map { "Latest report · \(ClaudeUsageLimits.clockText($0, now: now, calendar: calendar))" } ?? "No reading yet"
        lastRead.toolTip = "Latest report across providers. Each balance reflects its last reading."
        fitHeight()
    }

    private func fitHeight() {
        scroll.layoutSubtreeIfNeeded()
        height.constant = min(ceil(stack.fittingSize.height), 600)
        preferredContentSize = NSSize(width: Self.width, height: height.constant)
    }

    private func burnRow(_ row: QuotaBurnRow) -> NSView {
        let column = UsageLayout.column(spacing: Theme.Space.xs)
        let task = UsageLayout.label(row.title, Theme.Font.listTitle, Theme.Color.textPrimary, wraps: true)
        task.maximumNumberOfLines = 2
        task.cell?.truncatesLastVisibleLine = true
        task.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let share = UsageText.share(row.share, of: 1)
        let value = UsageLayout.label(share + " of usage", Theme.Font.bodyDigits, Theme.Color.textPrimary)
        UsageLayout.append(UsageLayout.row([task, value]), to: column)
        let tokens = UsageText.tokens(row.tokens) + " weighted tokens"
        let estimate = row.points.map { "≈ \(max(1, Int($0.rounded())))% of the 5-hour limit" }
        let detail = [tokens, estimate].compactMap { $0 }.joined(separator: " · ")
        column.toolTip = "\(row.title) · \(share) of Claude Code usage over 30 minutes · \(detail)"
        UsageLayout.append(UsageLayout.label(detail, wraps: true), to: column)
        if let cause = row.cause { UsageLayout.append(UsageLayout.label(cause, wraps: true), to: column) }
        var buttons = UsageLayout.row([])
        for (index, action) in row.actions.enumerated() {
            let button = UsageButton(
                title: action.title, kind: index == 0 ? .primary : .secondary, focusable: true,
                target: self, action: #selector(takeBurnAction(_:))
            )
            button.setAccessibilityLabel("\(action.title) for \(row.title)")
            button.tag = burnActions.count
            burnActions.append((row.workspaceID, action))
            if buttons.fittingSize.width + buttons.spacing + button.intrinsicContentSize.width > Self.width - 48 {
                buttons = UsageLayout.row([])
            }
            if buttons.arrangedSubviews.isEmpty { column.addArrangedSubview(buttons) }
            buttons.addArrangedSubview(button)
        }
        return column
    }

    @objc private func takeBurnAction(_ sender: NSButton) {
        guard let (workspaceID, action) = burnActions[safe: sender.tag] else { return }
        onBurnAction?(workspaceID, action)
    }

    @objc private func showUsage() { onShowUsage?() }
}
