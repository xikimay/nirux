import AppKit

/// Session History (⌘P › Session History…): every session of the current
/// space, the ones a column holds first, filtered by text, pull request and
/// agent. Under the list, what Return does on the selected row: go to the
/// column that holds it, or resume it, and where (`AgentSessionResume.plan`,
/// read off the main thread). Return, the button or a double click hands
/// the row to `onPick`.
@MainActor
final class SessionHistoryPanel: NSObject {
    typealias PlanResult = Result<AgentSessionResume.Plan, AgentSessionResume.Unavailable>

    private static let panelSize = NSSize(width: 720, height: 480)
    static let placeholder = "Filter sessions…"
    static let openTitle = "Open"
    static let endedTitle = "Ended"
    /// Arrowing through rows doesn't run git for each one passed.
    static let planDelay: TimeInterval = 0.15

    /// A section header or a row, as the table lists them.
    enum Item: Equatable {
        case header(String)
        /// An index into `rows`.
        case row(Int)
    }

    private let searchWindow: SearchPanelWindow
    let pullRequestControl = NSSegmentedControl(
        labels: ["All", "With PR", "No PR"], trackingMode: .selectOne, target: nil, action: #selector(reload)
    )
    let agentControl = NSSegmentedControl(
        labels: ["All Agents"] + SessionHistory.agents.map(\.name), trackingMode: .selectOne, target: nil, action: #selector(reload)
    )
    let actionLabel = NSTextField(labelWithString: "")
    let detailLabel = NSTextField(labelWithString: "")
    let resumeButton = NSButton(title: "Resume", target: nil, action: #selector(commit))
    var searchField: NSTextField { searchWindow.field }
    var tableView: NSTableView { searchWindow.table }

    private(set) var rows: [SessionHistoryRow] = []
    private(set) var items: [Item] = []
    /// Every row, as the panel opened: the filters pick among them.
    private var allRows: [SessionHistoryRow] = []
    /// Plans read since the panel opened, by session, and the ones being
    /// read. A Resume closes the panel.
    private var plans: [String: PlanResult] = [:]
    private var plansReading: Set<String> = []
    /// Answers for an earlier opening are dropped.
    private var generation = 0
    private var pendingPlan: DispatchWorkItem?

    private var planProvider: (AgentSessionRecord, @escaping @MainActor @Sendable (PlanResult) -> Void) -> Void = { _, _ in }
    private var onPick: (SessionHistoryRow) -> Void = { _ in }

    var isVisible: Bool { searchWindow.isVisible }

    /// The selected row; nil on none.
    var selectedRow: SessionHistoryRow? {
        guard case .row(let index)? = items[safe: tableView.selectedRow] else { return nil }
        return rows[safe: index]
    }

    override init() {
        let size = Self.panelSize
        let footerHeight: CGFloat = 48
        for control in [pullRequestControl, agentControl] {
            // The keyboard stays in the field, whatever is clicked.
            control.refusesFirstResponder = true
            control.selectedSegmentBezelColor = Theme.Color.accent
            control.controlSize = .small
            control.font = Theme.Font.caption
            control.sizeToFit()
        }
        // The field, then the filters, at the top.
        let headerHeight = SearchPanelWindow.fieldRowHeight + pullRequestControl.frame.height + 2 * Theme.Space.sm
        searchWindow = SearchPanelWindow(
            size: size, icon: Theme.Symbol.sessionHistory, placeholder: Self.placeholder,
            tableInsets: (top: headerHeight, bottom: footerHeight + 1),
            colors: SearchPanelWindow.Colors(
                background: Theme.Color.base, border: Theme.Color.lineStrong, fieldRow: Theme.Color.fillHover,
                line: Theme.Color.line, text: Theme.Color.textPrimary
            )
        )
        super.init()
        for (control, x) in [(pullRequestControl, Theme.Space.lg), (agentControl, size.width / 2)] {
            control.target = self
            control.frame.origin = NSPoint(
                x: x, y: size.height - SearchPanelWindow.fieldRowHeight - control.frame.height - Theme.Space.sm
            )
            searchWindow.content.addSubview(control)
        }
        searchWindow.addLine(at: size.height - headerHeight)

        // What Return does, at the bottom.
        resumeButton.target = self
        resumeButton.bezelStyle = .rounded
        resumeButton.controlSize = .regular
        resumeButton.sizeToFit()
        resumeButton.frame.size.width = max(resumeButton.frame.width, 96)
        resumeButton.frame.origin = NSPoint(
            x: size.width - Theme.Space.lg - resumeButton.frame.width, y: (footerHeight - resumeButton.frame.height) / 2
        )
        searchWindow.content.addSubview(resumeButton)
        let textWidth = resumeButton.frame.minX - 2 * Theme.Space.lg
        actionLabel.font = Theme.Font.bodyEmphasized
        actionLabel.textColor = Theme.Color.textPrimary
        actionLabel.lineBreakMode = .byTruncatingMiddle
        actionLabel.frame = NSRect(x: Theme.Space.lg, y: 24, width: textWidth, height: 16)
        searchWindow.content.addSubview(actionLabel)
        detailLabel.font = Theme.Font.caption
        detailLabel.textColor = Theme.Color.textSecondary
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.frame = NSRect(x: Theme.Space.lg, y: 7, width: textWidth, height: 15)
        searchWindow.content.addSubview(detailLabel)
        searchWindow.addLine(at: footerHeight)

        searchField.delegate = self
        tableView.refusesFirstResponder = true
        tableView.allowsEmptySelection = false
        // A floating header would draw over the rows under it.
        tableView.floatsGroupRows = false
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(tableDoubleClicked)
    }

    /// Shows `rows` over `window`, filters cleared. `plan` reads where a
    /// session would resume and answers on the main thread.
    func show(
        relativeTo window: NSWindow,
        rows: [SessionHistoryRow],
        plan: @escaping (AgentSessionRecord, @escaping @MainActor @Sendable (PlanResult) -> Void) -> Void,
        onPick: @escaping (SessionHistoryRow) -> Void
    ) {
        allRows = rows
        planProvider = plan
        self.onPick = onPick
        generation += 1
        plans = [:]
        plansReading = []
        searchField.stringValue = ""
        pullRequestControl.selectedSegment = 0
        agentControl.selectedSegment = 0

        searchWindow.show(
            over: window,
            onKey: { [weak self] event in
                guard let self else { return event }
                return handleKey(event)
            },
            onClickOutside: { [weak self] in self?.dismiss() }
        )
        reload()
    }

    func dismiss() {
        pendingPlan?.cancel()
        pendingPlan = nil
        searchWindow.close()
    }

    // MARK: - Rows

    var filter: SessionHistoryFilter {
        let pullRequests: [AgentSessionLedger.Query.PullRequestFilter] = [.any, .with, .without]
        let agents = [nil] + SessionHistory.agents
        return SessionHistoryFilter(
            text: searchField.stringValue,
            pullRequest: pullRequests[safe: pullRequestControl.selectedSegment] ?? .any,
            agent: agents[safe: agentControl.selectedSegment] ?? nil
        )
    }

    /// Lists what the filters match, the first row selected.
    @objc func reload() {
        rows = SessionHistory.filtered(allRows, by: filter)
        let open = rows.indices.filter { rows[$0].isOpen }
        let ended = rows.indices.filter { !rows[$0].isOpen }
        items = (open.isEmpty ? [] : [.header(Self.openTitle)] + open.map(Item.row))
            + (ended.isEmpty ? [] : [.header(Self.endedTitle)] + ended.map(Item.row))
        tableView.reloadData()
        if let first = items.firstIndex(where: { if case .row = $0 { return true } else { return false } }) {
            select(item: first)
        } else {
            updateFooter()
        }
    }

    private func select(item index: Int) {
        searchWindow.select(row: index)
        updateFooter()
    }

    /// The row `step` rows above or below the selected one, headers skipped.
    private func moveSelection(by step: Int) {
        var index = tableView.selectedRow + step
        while let item = items[safe: index] {
            if case .row = item { return select(item: index) }
            index += step
        }
    }

    // MARK: - Footer

    private func updateFooter() {
        guard let row = selectedRow else {
            actionLabel.stringValue = rows.isEmpty
                ? allRows.isEmpty ? "No sessions in this space" : "No matching sessions"
                : ""
            detailLabel.stringValue = ""
            detailLabel.toolTip = nil
            resumeButton.isEnabled = false
            return
        }
        let plan = plans[row.record.key]
        if !row.isOpen, plan == nil { schedulePlan(for: row.record) }
        let outcome = SessionHistory.outcome(of: row, plan: plan) { $0.abbreviatedPath() }
        actionLabel.stringValue = outcome.isPossible ? "↩ " + outcome.action : outcome.action
        detailLabel.stringValue = (outcome.isWarning ? outcome.detail?.asWarning : outcome.detail) ?? ""
        // A long warning is cut: all of it on hover, and in the question.
        detailLabel.toolTip = outcome.detail
        // A warning, not a wait on the user: never amber.
        detailLabel.textColor = outcome.isWarning
            ? .niruxWarning
            : outcome.isPossible ? Theme.Color.textSecondary : Theme.Color.error
        resumeButton.title = row.isOpen ? "Go To" : "Resume"
        resumeButton.isEnabled = outcome.isPossible
    }

    private func schedulePlan(for record: AgentSessionRecord) {
        pendingPlan?.cancel()
        guard !plansReading.contains(record.key) else { return }
        let generation = generation
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            plansReading.insert(record.key)
            planProvider(record) { [weak self] plan in
                guard let self, self.generation == generation else { return }
                plansReading.remove(record.key)
                plans[record.key] = plan
                if selectedRow?.record.key == record.key { updateFooter() }
            }
        }
        pendingPlan = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.planDelay, execute: work)
    }

    // MARK: - Picking

    @objc private func commit() {
        guard let row = selectedRow, resumeButton.isEnabled else { return NSSound.beep() }
        dismiss()
        onPick(row)
    }

    @objc private func tableDoubleClicked() {
        guard case .row = items[safe: tableView.clickedRow] else { return }
        select(item: tableView.clickedRow)
        commit()
    }

    // MARK: - Keys and clicks

    private func handleKey(_ event: NSEvent) -> NSEvent? {
        guard event.window === searchWindow.panel, !searchWindow.isComposing else { return event }
        switch SearchPanelWindow.Key(event) {
        case .cancel: dismiss()
        case .commit: commit()
        case .move(let step): moveSelection(by: step)
        case nil: return event
        }
        return nil
    }
}

// MARK: - NSTextFieldDelegate

extension SessionHistoryPanel: NSTextFieldDelegate {
    func controlTextDidChange(_ obj: Notification) {
        reload()
    }
}

// MARK: - Table

extension SessionHistoryPanel: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        if case .header = items[safe: row] { return true }
        return false
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if case .header = items[safe: row] { return 24 }
        return 44
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        if case .row = items[safe: row] { return true }
        return false
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updateFooter()
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch items[safe: row] {
        case .header(let title):
            let label = NSTextField(labelWithAttributedString: NSAttributedString(string: title.uppercased(), attributes: [
                .font: Theme.Font.label, .kern: Theme.Font.labelKern, .foregroundColor: Theme.Color.textTertiary
            ]))
            let header = NSView()
            label.frame = NSRect(x: Theme.Space.lg, y: 4, width: Self.panelSize.width - 2 * Theme.Space.lg, height: 14)
            header.addSubview(label)
            return header
        case .row(let index):
            guard let row = rows[safe: index] else { return nil }
            let identifier = NSUserInterfaceItemIdentifier("SessionHistoryCell")
            let cell = (tableView.makeView(withIdentifier: identifier, owner: nil) as? SessionHistoryCellView)
                ?? SessionHistoryCellView()
            cell.identifier = identifier
            cell.configure(row, now: Date().timeIntervalSince1970)
            return cell
        case nil:
            return nil
        }
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        if case .header = items[safe: row] { return HeaderRowView() }
        return SearchResultRowView()
    }
}

/// A section header draws no group background.
private final class HeaderRowView: NSTableRowView {
    override func drawBackground(in dirtyRect: NSRect) {}
}

/// The session's agent and title, when it was last active on the right;
/// below, its state and column when one holds it, its branch, pull request
/// and folder.
private final class SessionHistoryCellView: NSTableCellView {
    private var icon: PaletteIconView?
    private let titleLabel = NSTextField(labelWithString: "")
    private let timeLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        titleLabel.font = Theme.Font.title
        titleLabel.textColor = Theme.Color.textPrimary
        titleLabel.lineBreakMode = .byTruncatingTail
        timeLabel.font = Theme.Font.caption
        timeLabel.textColor = Theme.Color.textTertiary
        timeLabel.alignment = .right
        detailLabel.maximumNumberOfLines = 1
        detailLabel.cell?.wraps = false
        [titleLabel, timeLabel, detailLabel].forEach(addSubview)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let textX: CGFloat = 46
        let timeWidth: CGFloat = 90
        icon?.frame = NSRect(x: Theme.Space.lg, y: (bounds.height - 20) / 2, width: 20, height: 20)
        titleLabel.frame = NSRect(x: textX, y: 22, width: bounds.width - textX - timeWidth - 2 * Theme.Space.lg, height: 17)
        timeLabel.frame = NSRect(x: bounds.width - Theme.Space.lg - timeWidth, y: 22, width: timeWidth, height: 16)
        detailLabel.frame = NSRect(x: textX, y: 5, width: bounds.width - textX - Theme.Space.lg, height: 15)
    }

    func configure(_ row: SessionHistoryRow, now: TimeInterval) {
        icon?.removeFromSuperview()
        let agentIcon = PaletteIconView(.agent(row.record.agent), frame: .zero)
        addSubview(agentIcon)
        icon = agentIcon
        titleLabel.stringValue = SessionHistory.title(of: row.record, agentName: row.agentName)
        timeLabel.stringValue = SessionHistory.ago(now - row.record.lastActivityAt)

        let detail = NSMutableAttributedString()
        // The string's paragraph style decides, not the field's: the middle
        // goes, the folder at the end stays.
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingMiddle
        let attributes: [NSAttributedString.Key: Any] = [
            .font: Theme.Font.caption, .foregroundColor: Theme.Color.textSecondary, .paragraphStyle: paragraph
        ]
        func append(_ text: String, color: NSColor = Theme.Color.textSecondary) {
            if detail.length > 0 { detail.append(NSAttributedString(string: " · ", attributes: attributes)) }
            detail.append(NSAttributedString(string: text, attributes: attributes.merging([.foregroundColor: color]) { $1 }))
        }
        var details = SessionHistory.details(of: row.record, displayPath: { $0.abbreviatedPath() })
        if let held = row.held {
            let state = Self.state(of: held, live: row.liveState, now: now)
            append(state.text, color: state.color)
            if let place = row.place {
                append(place)
                // The column's header already names its folder.
                details.removeAll { $0 == SessionHistory.folder(of: row.record).map { $0.abbreviatedPath() } }
            }
        }
        let merged = SessionHistory.mergedPullRequestLabel(of: row.record)
        for part in details {
            append(part, color: part == merged ? Theme.Color.done : Theme.Color.textSecondary)
        }
        detailLabel.attributedStringValue = detail
        needsLayout = true
    }

    /// The column's live state: ⌘P's badge's words in its icon's colour
    /// (`PaletteBadge`), amber only for an agent that waits on the user.
    private static func state(
        of held: HeldAgentSession, live: QuickSwitchAgentState?, now: TimeInterval
    ) -> (text: String, color: NSColor) {
        switch held.state {
        case .restored: return ("not resumed yet", Theme.Color.textTertiary)
        case .exited: return ("exited mid-turn", Theme.Color.error)
        case .running:
            guard let live else { return ("running", Theme.Color.textSecondary) }
            let badge = PaletteBadge(live, now: now)
            return (badge.text, badge.color)
        }
    }
}
