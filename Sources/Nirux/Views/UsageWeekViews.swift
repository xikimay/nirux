import AppKit

/// Both charts use the same seven columns. Only their unit and series differ.
final class UsageWeekChart: NSView, NSViewToolTipOwner {
    private struct Series: Equatable {
        var name: String
        var color: NSColor
    }

    private struct Day: Equatable {
        var name: String
        var parts: [Double]
        var total: Double { parts.reduce(0, +) }
    }

    private static let legendHeight: CGFloat = 30
    private static let labelHeight: CGFloat = 22
    private var series: [Series] = []
    private var days: [Day] = []
    private(set) var week: UsageWeek?

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(days: [UsageReport.Day], week: UsageWeek?, names: [String: String]) {
        let series: [Series]
        let parts: [[Double]]
        if let week {
            series = week.tasks.enumerated().map { index, id in
                Series(name: id.isEmpty ? "Other" : names[id] ?? "Closed task",
                       color: id.isEmpty ? Theme.Color.textTertiary : Theme.Color.chartSeries[index])
            }
            parts = week.days
        } else {
            let sources = UsageReport.Source.allCases.enumerated().filter { _, source in days.contains { $0.sources[source] != nil } }
            series = sources.map { Series(name: UsageBreakdown.name(of: $0.element), color: Theme.Color.chartSeries[$0.offset]) }
            parts = days.map { day in sources.map { day.sources[$0.element] ?? 0 } }
        }
        let columns = zip(days, parts).map { day, values in
            let date = Date(timeIntervalSince1970: day.start)
            let label = Calendar.current.isDateInToday(date) ? "Today" : date.formatted(.dateTime.weekday(.abbreviated).day())
            return Day(name: label, parts: values)
        }
        guard self.days != columns || self.series != series || self.week != week else { return }
        self.week = week
        self.days = columns
        self.series = series
        needsDisplay = true
        updateToolTips()
        setAccessibilityLabel(columns.map { description($0) }.joined(separator: "\n"))
    }

    private func amount(_ value: Double) -> String {
        guard week != nil else { return UsageText.tokens(value) }
        return value > 0 && value < 1 ? "<1%" : "\(Int(value.rounded()))%"
    }

    private func description(_ day: Day) -> String {
        let total = week == nil ? "\(amount(day.total)) weighted tokens" : "\(amount(day.total)) of Claude Code’s weekly limit"
        let lines = zip(series, day.parts).filter { $0.1 > 0 }.map { series, value in
            series.name + " " + (week == nil ? "" : "≈ ") + amount(value)
        }
        return ([day.name + " · " + total] + lines).joined(separator: "\n")
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateToolTips()
    }

    private func columns() -> [NSRect] {
        guard !days.isEmpty, bounds.height > Self.legendHeight else { return [] }
        let width = bounds.width / CGFloat(days.count)
        return days.indices.map { NSRect(x: CGFloat($0) * width, y: 0, width: width, height: bounds.height - Self.legendHeight) }
    }

    private func updateToolTips() {
        removeAllToolTips()
        for column in columns() { addToolTip(column, owner: self, userData: nil) }
        addToolTip(legend, owner: self, userData: nil)
    }

    private var legend: NSRect { NSRect(x: 0, y: bounds.height - Self.legendHeight, width: bounds.width, height: Self.legendHeight) }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        if legend.contains(point) { return series.map(\.name).joined(separator: "\n") }
        guard let index = columns().firstIndex(where: { $0.contains(point) }) else { return "" }
        return description(days[index])
    }

    override func draw(_ dirtyRect: NSRect) {
        drawLegend()
        let peak = days.map(\.total).max() ?? 0
        let radius = Theme.Radius.chartBar
        let plotHeight = bounds.height - Self.legendHeight - Self.labelHeight * 2
        let scale = peak > 0 ? plotHeight / peak : 0
        for (column, day) in zip(columns(), days) {
            let width = min(44, column.width * 0.52)
            let x = column.midX - width / 2
            var y = Self.labelHeight
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(roundedRect: NSRect(x: x, y: y - radius, width: width, height: day.total * scale + radius),
                         xRadius: radius, yRadius: radius).addClip()
            for (series, value) in zip(series, day.parts) where value > 0 {
                let height = value * scale
                series.color.setFill()
                NSRect(x: x, y: y, width: width, height: max(0, height - min(1, height / 4))).fill()
                y += height
            }
            NSGraphicsContext.restoreGraphicsState()
            center(day.name, in: column, y: 0, font: Theme.Font.body, color: Theme.Color.textSecondary)
            center(day.total > 0 ? amount(day.total) : "—", in: column, y: y, font: Theme.Font.bodyDigits, color: Theme.Color.textPrimary)
        }
    }

    private func center(_ string: String, in column: NSRect, y: CGFloat, font: NSFont, color: NSColor) {
        let text = NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color])
        let size = text.size()
        text.draw(at: NSPoint(x: column.midX - size.width / 2, y: y + (Self.labelHeight - size.height) / 2))
    }

    private func drawLegend() {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let entries = series.map { NSAttributedString(string: $0.name, attributes: [
            .font: Theme.Font.body, .foregroundColor: Theme.Color.textSecondary, .paragraphStyle: paragraph
        ]) }
        let widths = Self.legendWidths(entries.map { 14 + ceil($0.size().width) + Theme.Space.md }, fitting: bounds.width)
        var x: CGFloat = 0
        for (index, text) in entries.enumerated() {
            let width = widths[index]
            series[index].color.setFill()
            NSBezierPath(roundedRect: NSRect(x: x, y: legend.midY - 5, width: 10, height: 10),
                         xRadius: Theme.Radius.chartSwatch, yRadius: Theme.Radius.chartSwatch).fill()
            let height = ceil(text.size().height)
            text.draw(in: NSRect(x: x + 14, y: legend.midY - height / 2, width: max(0, width - 14 - Theme.Space.md), height: height))
            x += width
        }
    }

    /// Each legend entry's width: its own when they all fit, else the
    /// widest ones share what the others leave, cut to an even part.
    static func legendWidths(_ widths: [CGFloat], fitting available: CGFloat) -> [CGFloat] {
        var left = available
        var cap = CGFloat.infinity
        for (index, width) in widths.sorted().enumerated() {
            let share = left / CGFloat(widths.count - index)
            if width > share {
                cap = share
                break
            }
            left -= width
        }
        return widths.map { min($0, cap) }
    }
}

/// A single scrolling document keeps the numbers in view even with long names.
final class UsageRowsView: NSStackView {
    private(set) var rows: [UsageBreakdown.Row] = []
    private var group: UsageBreakdown?
    private var total: Double = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        orientation = .vertical
        alignment = .leading
        spacing = Theme.Space.sm
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ rows: [UsageBreakdown.Row], group: UsageBreakdown, total: Double) {
        guard rows != self.rows || group != self.group || total != self.total else { return }
        self.rows = rows
        self.group = group
        self.total = total
        arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard !rows.isEmpty else {
            addArrangedSubview(UsageLayout.label("No \(group.rawValue.lowercased()) recorded for this period."))
            return
        }
        let heading = group == .causes ? "Causes can overlap" : "Highest usage first"
        UsageLayout.append(UsageLayout.row([
            UsageLayout.label(heading), NSView(), number("Weighted tokens", width: 110), number("Of total", width: 58)
        ]), to: self)
        UsageLayout.append(UsageLayout.rule(), to: self)
        for row in rows {
            let share = UsageText.share(row.tokens, of: total)
            let label = UsageLayout.label(row.title, Theme.Font.listTitle, Theme.Color.textPrimary, wraps: true)
            label.maximumNumberOfLines = 2
            label.cell?.truncatesLastVisibleLine = true
            label.toolTip = row.title
            label.setContentHuggingPriority(.defaultLow, for: .horizontal)
            let fraction = total > 0 ? row.tokens / total : 0
            let meter = UsageLayout.meter(fraction, width: 112, ink: Theme.Color.accent)
            let tokens = UsageText.tokens(row.tokens)
            let line = UsageLayout.row([label, meter, number(tokens, width: 110, bold: true), number(share, width: 58, bold: true)])
            line.heightAnchor.constraint(greaterThanOrEqualToConstant: 22).isActive = true
            let item = UsageLayout.column(spacing: 2)
            UsageLayout.append(line, to: item)
            let points = row.points.map { "≈ \(max(1, Int($0.rounded())))% of Claude Code’s weekly limit" }
            let detail = [row.detail, points].compactMap { $0 }.joined(separator: " · ")
            if !detail.isEmpty { UsageLayout.append(UsageLayout.label(detail, wraps: true), to: item) }
            item.setAccessibilityElement(true)
            item.setAccessibilityRole(.staticText)
            let summary = "\(row.title), \(tokens) weighted tokens, \(share) of the total."
            item.setAccessibilityLabel(detail.isEmpty ? summary : summary + " " + detail)
            item.setAccessibilityChildren([])
            UsageLayout.append(item, to: self)
        }
    }

    private func number(_ text: String, width: CGFloat, bold: Bool = false) -> NSTextField {
        let field = UsageLayout.label(text, bold ? Theme.Font.bodyDigits : Theme.Font.body, bold ? Theme.Color.textPrimary : Theme.Color.textSecondary)
        field.alignment = .right
        field.widthAnchor.constraint(equalToConstant: width).isActive = true
        return field
    }
}
