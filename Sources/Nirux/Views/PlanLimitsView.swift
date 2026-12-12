import AppKit

/// Shared by the panel and Usage. Keep each disclosure in place across timer updates.
final class PlanLimitsView: NSStackView {
    private let compact: Bool
    var onResize: (() -> Void)?

    init(compact: Bool) {
        self.compact = compact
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
                let row = AgentLimitsView(standing, compact: compact)
                row.onResize = { [weak self] in self?.onResize?() }
                UsageLayout.append(row, to: self)
            }
        }
        isHidden = standings.isEmpty
    }
}

private final class AgentLimitsView: NSStackView {
    private(set) var standing: PlanStanding
    private let compact: Bool
    private let main = UsageLayout.column(spacing: Theme.Space.xs)
    private let button = UsageButton(title: "", kind: .quiet, focusable: true)
    private let chevron = NSImageView()
    private var expanded = false
    var onResize: (() -> Void)?

    init(_ standing: PlanStanding, compact: Bool) {
        self.standing = standing
        self.compact = compact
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

    private var status: String {
        guard let leading = standing.leading else { return "No reading yet" }
        if let warning = leading.warning { return warning }
        if leading.stale { return "Stale" }
        if leading.remaining == nil { return "No current value" }
        if standing.balances.contains(where: { $0.remaining == 0 }) { return "Some groups full" }
        if standing.balances.contains(where: { $0.stale || ($0.remaining == nil && !$0.isDisabled) }) { return "Partial data" }
        return "Available"
    }

    private func build() {
        main.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let leading = standing.leading
        let hasHidden = standing.balances.dropFirst().contains { $0.remaining != 0 }
        button.isHidden = !hasHidden
        let name = UsageLayout.label(standing.agent.productName, Theme.Font.title, Theme.Color.textPrimary)
        name.widthAnchor.constraint(equalToConstant: 86).isActive = true
        let state = UsageLayout.label(status, Theme.Font.bodyDigits, standing.isInTrouble ? Theme.Color.error : Theme.Color.textSecondary, wraps: true)
        let ring = QuotaRingView(QuotaRing(standing))
        ring.widthAnchor.constraint(equalToConstant: QuotaRingView.side).isActive = true
        var fields: [NSView] = [ring, name, state, NSView()]
        if let leading {
            if !compact, let remaining = leading.remaining, !leading.stale {
                fields.append(UsageLayout.meter(remaining / 100, width: 96, ink: standing.isInTrouble ? Theme.Color.error : Theme.Color.textSecondary))
            }
            fields.append(value(leading))
        }
        if hasHidden {
            fields.append(chevron)
        } else {
            let spacer = NSView()
            spacer.widthAnchor.constraint(equalToConstant: 12).isActive = true
            fields.append(spacer)
        }
        let top = UsageLayout.row(fields)
        UsageLayout.append(top, to: main)
        let detail = leading.map {
            let window = standing.limitName == "week" ? "Weekly limit" : standing.limitName
            return [window, $0.timing, $0.age].compactMap { $0 }.joined(separator: " · ")
        } ?? standing.source
        let description = UsageLayout.label(detail, wraps: true)
        let lower = UsageLayout.row([description])
        lower.edgeInsets.left = QuotaRingView.side + Theme.Space.sm
        UsageLayout.append(lower, to: main)
        main.toolTip = standing.line
        if hasHidden {
            for field in (fields + [description]).compactMap({ $0 as? NSTextField }) {
                field.setAccessibilityElement(false)
                field.cell?.setAccessibilityElement(false)
            }
        }
        updateDisclosure()
    }

    private func value(_ balance: QuotaBalance) -> NSTextField {
        let color = balance.warning != nil ? Theme.Color.error : balance.stale ? Theme.Color.textSecondary : Theme.Color.textPrimary
        let field = UsageLayout.label(balance.value, Theme.Font.value, color)
        field.alignment = .right
        field.widthAnchor.constraint(equalToConstant: 88).isActive = true
        return field
    }

    @objc private func toggle() {
        expanded.toggle()
        updateDisclosure()
        onResize?()
    }

    private func updateDisclosure() {
        arrangedSubviews.dropFirst().forEach { $0.removeFromSuperview() }
        chevron.image = NSImage(systemSymbolName: expanded ? Theme.Symbol.fold : Theme.Symbol.unfold, accessibilityDescription: nil)
        let line = standing.isInTrouble ? standing.line : "\(standing.line) \(status)."
        button.setAccessibilityLabel("\(line) \(expanded ? "Hide" : "Show") its other limits")
        button.setAccessibilityExpanded(expanded)
        for balance in standing.balances.dropFirst() where expanded || balance.remaining == 0 {
            let title = UsageLayout.label(balance.name, Theme.Font.bodyEmphasized, Theme.Color.textPrimary, wraps: true)
            let detail = UsageLayout.label(balance.detail, Theme.Font.body, balance.warning == nil ? Theme.Color.textSecondary : Theme.Color.error, wraps: true)
            let text = UsageLayout.column(spacing: 2)
            UsageLayout.append(title, to: text)
            UsageLayout.append(detail, to: text)
            let row = UsageLayout.row([text, value(balance)])
            row.edgeInsets = NSEdgeInsets(top: 0, left: QuotaRingView.side + Theme.Space.sm, bottom: 0, right: 20)
            UsageLayout.append(row, to: self)
        }
    }
}
