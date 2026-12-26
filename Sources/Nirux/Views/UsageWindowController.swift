import AppKit

final class UsageWindowController: NSWindowController {
    let limitsStack = PlanLimitsView(compact: false)
    let period = NSSegmentedControl(labels: ["24 Hours", "7 Days"], trackingMode: .selectOne, target: nil, action: nil)
    let group = NSSegmentedControl(labels: UsageBreakdown.allCases.map(\.rawValue), trackingMode: .selectOne, target: nil, action: nil)
    let metric = NSSegmentedControl(labels: ["Tokens", "Claude quota"], trackingMode: .selectOne, target: nil, action: nil)
    let headline = UsageLayout.label("", Theme.Font.display, Theme.Color.textPrimary, wraps: true)
    let chart = UsageWeekChart()
    let breakdown = UsageRowsView()
    let details = NiruxKeyButton(title: "Details", kind: .secondary, size: .small, focusable: true)
    private let counts = UsageLayout.label("", wraps: true)
    private var showsDetails = false
    private let history = UsageLayout.column(spacing: Theme.Space.md)
    private let daily = UsageLayout.column()
    private let chartTitle = UsageLayout.label("", Theme.Font.title, Theme.Color.textPrimary, wraps: true)
    private var weekReadings: [QuotaReading]?
    private var report: UsageReport?
    private var names = UsageNames()

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 740, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: true
        )
        window.title = "Token Usage"
        window.appearance = Theme.appearance
        window.backgroundColor = Theme.Color.base
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 560, height: 480)
        window.setFrameAutosaveName("NiruxTokenUsage")
        super.init(window: window)

        for (control, title) in [(period, "Time period"), (group, "Group weighted tokens by"), (metric, "Daily chart units")] {
            control.selectedSegment = control === period ? 1 : 0
            control.target = self
            control.action = #selector(renderReport)
            control.setAccessibilityLabel(title)
            control.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        let stack = UsageLayout.column(spacing: Theme.Space.xl)
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        UsageLayout.append(limitsStack, to: stack)
        details.target = self
        details.action = #selector(toggleDetails)
        details.toolTip = "Session counts, token weights and task details"
        details.setAccessibilityHelp(details.toolTip)
        let totals = UsageLayout.column()
        UsageLayout.append(UsageLayout.row([headline, details, NSView(), period]), to: totals)
        UsageLayout.append(counts, to: totals)
        UsageLayout.append(totals, to: stack)
        UsageLayout.append(breakdown.header(group), to: history)
        UsageLayout.append(breakdown, to: history)
        UsageLayout.append(UsageLayout.rule(), to: daily)
        UsageLayout.append(UsageLayout.row([chartTitle, NSView(), metric]), to: daily)
        UsageLayout.append(chart, to: daily)
        chart.heightAnchor.constraint(equalToConstant: 178).isActive = true
        UsageLayout.append(daily, to: history)
        UsageLayout.append(history, to: stack)
        let scroll = NSScrollView()
        UsageDocumentView.install(stack, in: scroll)
        window.contentView = scroll
        renderReport()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func update(report: UsageReport?, names: UsageNames) {
        self.report = report
        self.names = names
        renderReport()
    }

    func update(weekReadings: [QuotaReading]) {
        guard weekReadings != self.weekReadings else { return }
        self.weekReadings = weekReadings
        renderReport()
    }

    func update(standings: [PlanStanding]) {
        limitsStack.show(standings)
    }

    @objc private func toggleDetails() {
        showsDetails.toggle()
        details.title = showsDetails ? "Hide details" : "Details"
        details.setAccessibilityExpanded(showsDetails)
        renderReport()
    }

    @objc private func renderReport() {
        guard let report else {
            headline.stringValue = "Reading usage…"
            counts.isHidden = true
            details.isHidden = true
            history.isHidden = true
            return
        }
        let isWeek = period.selectedSegment == 1
        let shown = isWeek ? report.week : report.day
        let empty = shown.total.calls == 0
        headline.stringValue = empty ? "No recorded usage" : "\(UsageText.tokens(shown.total.weightedTokens)) weighted tokens used"
        details.isHidden = empty
        counts.isHidden = !showsDetails || empty
        counts.stringValue = UsageBreakdown.counts(shown.total) + " on this Mac\n"
            + "All agents are measured \(UsageText.unitNote). For Opus, an output token counts as 5 and a cache read as 0.05."
        let starts = report.days.map(\.start)
        let week = isWeek ? weekReadings.flatMap {
            UsageWeek(rise: QuotaCalibration.dailyRise($0, dayStarts: starts), dayTasks: report.claudeDayTasks)
        } : nil
        history.isHidden = empty && week == nil
        let grouping = UsageBreakdown.allCases[safe: group.selectedSegment] ?? .agents
        let rows = grouping.rows(shown, names: names, week: week)
        daily.isHidden = !isWeek
        metric.isHidden = week == nil || empty
        let quota = metric.selectedSegment == 1 || empty ? week : nil
        let agentsAreLegend = isWeek && grouping == .agents && quota == nil
        breakdown.show(rows, group: grouping, total: shown.total.weightedTokens, details: showsDetails, asLegend: agentsAreLegend)
        chartTitle.stringValue = quota == nil ? "Daily usage" : "Claude’s weekly limit by day"
        chartTitle.toolTip = quota == nil ? "Weighted tokens used each day" : "Daily totals come from Claude Code. Task shares are estimates."
        chart.setAccessibilityHelp(chartTitle.toolTip)
        chart.show(days: report.days, week: quota, names: names.tasks.mapValues(\.title), showsLegend: !agentsAreLegend)
    }
}
