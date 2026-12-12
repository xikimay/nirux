import AppKit

final class UsageWindowController: NSWindowController {
    let limitsStack = PlanLimitsView(compact: false)
    let period = NSSegmentedControl(labels: ["24 Hours", "7 Days"], trackingMode: .selectOne, target: nil, action: nil)
    let group = NSSegmentedControl(labels: UsageBreakdown.allCases.map(\.rawValue), trackingMode: .selectOne, target: nil, action: nil)
    let metric = NSSegmentedControl(labels: ["Tokens", "Claude quota"], trackingMode: .selectOne, target: nil, action: nil)
    let headline = UsageLayout.label("", Theme.Font.display, Theme.Color.textPrimary, wraps: true)
    let chart = UsageWeekChart()
    let breakdown = UsageRowsView()
    private let counts = UsageLayout.label("")
    private let history = UsageLayout.column(spacing: Theme.Space.md)
    private let daily = UsageLayout.column()
    private let chartTitle = UsageLayout.label("", Theme.Font.title, Theme.Color.textPrimary, wraps: true)
    private let estimate = UsageLayout.label("Daily changes come from Claude Code’s readings. Task shares are estimates based on each day’s usage.", wraps: true)
    private let plan = UsageLayout.column(spacing: Theme.Space.sm)
    private var weekReadings: [QuotaReading]?
    private var report: UsageReport?
    private var names = UsageNames()

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 740, height: 880),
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
        let planTitle = UsageLayout.label("Plan limits", Theme.Font.display, Theme.Color.textPrimary)
        let hint = UsageLayout.label("Most restrictive limit first")
        UsageLayout.append(UsageLayout.row([planTitle, NSView(), hint]), to: plan)
        UsageLayout.append(limitsStack, to: plan)
        plan.isHidden = true
        UsageLayout.append(plan, to: stack)
        let totals = UsageLayout.column(spacing: Theme.Space.xs)
        UsageLayout.append(headline, to: totals)
        totals.addArrangedSubview(counts)
        UsageLayout.append(UsageLayout.row([totals, NSView(), period]), to: stack)
        history.addArrangedSubview(group)
        UsageLayout.append(breakdown, to: history)
        UsageLayout.append(UsageLayout.rule(), to: daily)
        UsageLayout.append(UsageLayout.row([chartTitle, NSView(), metric]), to: daily)
        UsageLayout.append(chart, to: daily)
        UsageLayout.append(estimate, to: daily)
        chart.heightAnchor.constraint(equalToConstant: 178).isActive = true
        UsageLayout.append(daily, to: history)
        let note = UsageLayout.label(
            "Nirux counts activity on this Mac \(UsageText.unitNote). For Opus, one output token counts as 5 and a cache read as 0.05. "
            + "Codex and Antigravity use Opus prices. Each provider sets its own plan limits.", wraps: true
        )
        UsageLayout.append(note, to: history)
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
        plan.isHidden = standings.isEmpty
    }

    @objc private func renderReport() {
        guard let report else {
            headline.stringValue = "Reading the agents’ transcripts…"
            counts.isHidden = true
            history.isHidden = true
            return
        }
        let isWeek = period.selectedSegment == 1
        let shown = isWeek ? report.week : report.day
        let empty = shown.total.calls == 0
        headline.stringValue = empty ? "No recorded usage" : "\(UsageText.tokens(shown.total.weightedTokens)) weighted tokens used"
        counts.stringValue = UsageBreakdown.counts(shown.total)
        counts.isHidden = false
        let starts = report.days.map(\.start)
        let week = isWeek ? weekReadings.flatMap {
            UsageWeek(rise: QuotaCalibration.dailyRise($0, dayStarts: starts), dayTasks: report.claudeDayTasks)
        } : nil
        history.isHidden = empty && week == nil
        let grouping = UsageBreakdown.allCases[safe: group.selectedSegment] ?? .agents
        let rows = grouping.rows(shown, names: names, week: week)
        breakdown.show(rows, group: grouping, total: shown.total.weightedTokens)
        daily.isHidden = !isWeek
        metric.isHidden = week == nil || empty
        let quota = metric.selectedSegment == 1 || empty ? week : nil
        chartTitle.stringValue = quota == nil ? "Weighted tokens by day" : "Claude Code · Weekly limit used per day"
        estimate.isHidden = quota == nil
        chart.show(days: report.days, week: quota, names: names.tasks.mapValues(\.title))
    }
}
