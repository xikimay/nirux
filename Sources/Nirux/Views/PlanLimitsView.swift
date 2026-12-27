import AppKit

/// Shared by the panel and Usage. Keep each disclosure in place across timer updates.
final class PlanLimitsView: NSStackView {
    var onResize: (() -> Void)?

    init(compact: Bool) {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = Theme.Space.md
        if !compact {
            edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
            wantsLayer = true
            layer?.backgroundColor = Theme.Color.surface.cgColor
            layer?.cornerRadius = Theme.Radius.panel
            layer?.borderColor = Theme.Color.line.cgColor
            layer?.borderWidth = 1
        }
        let heading = UsageLayout.label(compact ? "Agent" : "Plan limits", compact ? Theme.Font.body : Theme.Font.display,
                                        compact ? Theme.Color.textSecondary : Theme.Color.textPrimary)
        heading.widthAnchor.constraint(equalToConstant: PlanColumns.agentWidth).isActive = true
        let window = UsageLayout.label("Window")
        window.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let header = PlanColumns.row([heading, window], reset: UsageLayout.label("Resets"), left: UsageLayout.label("Left"))
        header.setAccessibilityElement(false)
        UsageLayout.append(header, to: self)
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ standings: [PlanStanding]) {
        let rows = arrangedSubviews.compactMap { $0 as? AgentLimitsView }
        if rows.map(\.standing) == standings { return }
        if rows.map(\.standing.agent) == standings.map(\.agent) {
            for (row, standing) in zip(rows, standings) { row.show(standing) }
        } else {
            rows.forEach { $0.removeFromSuperview() }
            for standing in standings {
                let row = AgentLimitsView(standing)
                row.onResize = { [weak self] in self?.onResize?() }
                UsageLayout.append(row, to: self)
            }
        }
        isHidden = standings.isEmpty
    }
}

@MainActor
private enum PlanColumns {
    static let spacing: CGFloat = 6
    static let nameWidth: CGFloat = 82
    static let agentWidth = QuotaRingView.side + spacing + nameWidth

    static func row(_ fields: [NSView], reset: NSTextField, left: NSTextField, chevron: NSImageView? = nil) -> NSStackView {
        reset.widthAnchor.constraint(equalToConstant: 82).isActive = true
        reset.alignment = .right
        left.widthAnchor.constraint(equalToConstant: 52).isActive = true
        left.alignment = .right
        let row = UsageLayout.row(fields + [reset, left], spacing: spacing)
        if let chevron {
            row.addArrangedSubview(chevron)
        } else {
            row.edgeInsets.right = 12 + spacing
        }
        return row
    }
}

private final class AgentLimitsView: NSStackView {
    private(set) var standing: PlanStanding
    private let main = UsageLayout.column(spacing: Theme.Space.xs)
    private let button = NiruxKeyButton(title: "", kind: .quiet, focusable: true)
    private let chevron = NSImageView()
    private var expanded = false
    var onResize: (() -> Void)?

    init(_ standing: PlanStanding) {
        self.standing = standing
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = Theme.Space.sm
        UsageLayout.append(main, to: self)
        button.target = self
        button.action = #selector(toggle)
        button.translatesAutoresizingMaskIntoConstraints = false
        addSubview(button)
        NSLayoutConstraint.activate([
            button.leadingAnchor.constraint(equalTo: main.leadingAnchor, constant: -Theme.Space.sm),
            button.trailingAnchor.constraint(equalTo: main.trailingAnchor, constant: Theme.Space.sm),
            button.topAnchor.constraint(equalTo: main.topAnchor, constant: -Theme.Space.xs),
            button.bottomAnchor.constraint(equalTo: main.bottomAnchor, constant: Theme.Space.xs)
        ])
        chevron.contentTintColor = Theme.Color.textSecondary
        chevron.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: Theme.Font.body.pointSize, weight: .semibold)
        chevron.setAccessibilityElement(false)
        chevron.widthAnchor.constraint(equalToConstant: 12).isActive = true
        build()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ standing: PlanStanding) {
        guard self.standing != standing else { return }
        self.standing = standing
        build()
    }

    private func build() {
        main.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let hasHidden = standing.balances.dropFirst().contains { $0.remaining != 0 }
        button.isHidden = !hasHidden
        let name = UsageLayout.label(standing.agent.productName, Theme.Font.title, Theme.Color.textPrimary)
        name.widthAnchor.constraint(equalToConstant: PlanColumns.nameWidth).isActive = true
        let ring = QuotaRingView(QuotaRing(standing))
        ring.widthAnchor.constraint(equalToConstant: QuotaRingView.side).isActive = true
        let row = balanceRow(standing.leading, prefix: [ring, name], chevron: hasHidden ? chevron : nil)
        UsageLayout.append(row, to: main)
        let line = standing.leading == nil ? "\(standing.line) \(standing.source)" : standing.line
        if hasHidden {
            button.toolTip = line
        } else {
            row.toolTip = line
            row.setAccessibilityLabel(line)
        }
        updateDisclosure()
    }

    private func balanceRow(_ balance: QuotaBalance?, prefix: [NSView], chevron: NSImageView? = nil) -> NSStackView {
        let forecast = balance?.remaining == 0 ? nil : balance?.warning
        let age = balance?.age.map { "Stale \($0)" }
        let parts = [balance?.window ?? "No data", forecast, age, balance?.group]
        let label = UsageLayout.label(parts.compactMap { $0 }.joined(separator: " · "), Theme.Font.body,
                                      forecast == nil ? Theme.Color.textSecondary : Theme.Color.error, wraps: true)
        label.maximumNumberOfLines = 2
        label.cell?.truncatesLastVisibleLine = true
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let ink = balance?.warning != nil ? Theme.Color.error : balance?.stale == true ? Theme.Color.textSecondary : Theme.Color.textPrimary
        let reset = UsageLayout.label(balance?.resetClock ?? "—", Theme.Font.bodyDigits, wraps: true)
        let left = UsageLayout.label(balance?.percentage ?? (balance?.isDisabled == true ? "Off" : "—"), Theme.Font.value, ink)
        let row = PlanColumns.row(prefix + [label], reset: reset, left: left, chevron: chevron)
        row.heightAnchor.constraint(greaterThanOrEqualToConstant: 20).isActive = true
        row.toolTip = balance?.description
        row.setAccessibilityElement(chevron == nil)
        for field in row.arrangedSubviews.compactMap({ $0 as? NSTextField }) {
            field.setAccessibilityElement(false)
            field.cell?.setAccessibilityElement(false)
        }
        row.setAccessibilityRole(.staticText)
        row.setAccessibilityLabel(balance?.description)
        row.setAccessibilityChildren([])
        return row
    }

    @objc private func toggle() {
        expanded.toggle()
        updateDisclosure()
        onResize?()
    }

    private func updateDisclosure() {
        arrangedSubviews.dropFirst().forEach { $0.removeFromSuperview() }
        chevron.image = NSImage(systemSymbolName: expanded ? Theme.Symbol.fold : Theme.Symbol.unfold, accessibilityDescription: nil)
        button.setAccessibilityLabel("\(standing.line) \(expanded ? "Hide" : "Show") its other limits")
        button.setAccessibilityExpanded(expanded)
        for balance in standing.balances.dropFirst() where expanded || balance.remaining == 0 {
            let row = balanceRow(balance, prefix: [])
            row.edgeInsets.left = PlanColumns.agentWidth + PlanColumns.spacing
            UsageLayout.append(row, to: self)
        }
    }
}
