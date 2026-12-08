import AppKit

/// The readout's panel: whether the user can keep working, what spends
/// Claude's session, then each agent with the limit that stops it first; a
/// press on an agent shows its other limits, a full one shows without.
final class QuotaPopoverViewController: NSViewController {
    static let width: CGFloat = 320
    private static var rowWidth: CGFloat { width - 2 * Theme.Space.lg }

    var onShowUsage: (() -> Void)?
    /// A burning task's action, by its task ID.
    var onBurnAction: ((String, QuotaBurnRow.Action) -> Void)?
    private final class Document: NSView {
        override var isFlipped: Bool { true }
    }

    /// What the panel says. The same words keep the same views, so
    /// VoiceOver's place and a click in progress survive an update that
    /// changes no word; a changed word rebuilds the panel.
    private struct Panel: Equatable {
        struct Agent: Equatable {
            var standing: PlanStanding
            /// "62% left", "stops ≈ 16:40", "No reading yet".
            var value: String
        }

        var verdict: PlanVerdict
        var agents: [Agent]
        var burn: [QuotaBurnRow]
        var keepAwake: String?
        var footer: String
        /// The agents whose other limits show.
        var expanded: Set<CodingAgent>
    }

    private let stack = NSStackView()
    private let scroll = NSScrollView()
    private lazy var height = scroll.heightAnchor.constraint(equalToConstant: 0)
    private var shown: Panel?
    private var burnActions: [(String, QuotaBurnRow.Action)] = []
    /// What a press on an agent's row changes, by the agent's place.
    private struct Disclosure {
        let block: NSStackView
        let chevron: NSImageView
        let button: NiruxButton
    }
    private var disclosures: [Int: Disclosure] = [:]

    override func loadView() {
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = Theme.Space.md
        stack.edgeInsets = NSEdgeInsets(top: Theme.Space.md, left: Theme.Space.lg, bottom: Theme.Space.md, right: Theme.Space.lg)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let container = Document()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        scroll.documentView = container
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            container.widthAnchor.constraint(equalToConstant: Self.width),
            container.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            container.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            scroll.widthAnchor.constraint(equalToConstant: Self.width),
            height
        ])
        view = scroll
    }

    /// Every label's words, top down.
    var texts: [String] {
        func walk(_ view: NSView) -> [String] {
            if let field = view as? NSTextField { return [field.stringValue] }
            if let button = view as? NSButton { return [button.title] }
            return view.subviews.flatMap(walk)
        }
        return walk(view)
    }

    /// Claude's first, then Codex's, the shorter window first.
    static func ordered(_ limits: [QuotaLimit]) -> [QuotaLimit] {
        limits.sorted { ($0.agent == .claude ? 0 : 1, $0.length) < ($1.agent == .claude ? 0 : 1, $1.length) }
    }

    func update(
        standings: [PlanStanding], burn: [QuotaBurnRow] = [], keepAwake: String? = nil,
        readAt: TimeInterval?, now: TimeInterval, calendar: Calendar
    ) {
        loadViewIfNeeded()
        show(Panel(
            verdict: PlanVerdict(standings, now: now, calendar: calendar),
            agents: standings.map { standing in
                let value = standing.phrase(short: false, now: now, calendar: calendar) ?? standing.leading?.value ?? "No reading yet"
                return Panel.Agent(standing: standing, value: value)
            },
            burn: burn, keepAwake: keepAwake,
            footer: readAt.map { "Last reading at \(ClaudeUsageLimits.clockText($0, now: now, calendar: calendar))" } ?? "No reading yet",
            expanded: (shown?.expanded ?? []).intersection(standings.filter { $0.balances.count > 1 }.map(\.agent))
        ))
    }

    private func show(_ panel: Panel) {
        guard panel != shown else { return }
        shown = panel
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        burnActions = []
        disclosures = [:]
        stack.addArrangedSubview(verdictView(panel.verdict))
        if !panel.burn.isEmpty {
            stack.addArrangedSubview(sectionLabel(panel.verdict.agent == .claude ? "What to do" : "What spends Claude’s session · last 30 min"))
            for row in panel.burn { stack.addArrangedSubview(burnRow(row)) }
        }
        if !panel.agents.isEmpty { stack.addArrangedSubview(sectionLabel("Plan limits")) }
        for (index, agent) in panel.agents.enumerated() {
            stack.addArrangedSubview(agentBlock(agent, index: index, isOpen: panel.expanded.contains(agent.standing.agent)))
        }
        if let keepAwake = panel.keepAwake { stack.addArrangedSubview(keepAwakeRow(keepAwake)) }
        stack.addArrangedSubview(footer(panel.footer))
        fitHeight()
    }

    private func fitHeight() {
        height.constant = min(ceil(stack.fittingSize.height), 600)
        preferredContentSize = NSSize(width: Self.width, height: height.constant)
    }

    /// An agent's row, then its other limits while it is open.
    private func agentBlock(_ agent: Panel.Agent, index: Int, isOpen: Bool) -> NSView {
        let block = NSStackView()
        block.orientation = .vertical
        block.alignment = .leading
        block.spacing = stack.spacing
        block.addArrangedSubview(agentRow(agent, index: index, in: block))
        setOpen(isOpen, agent, at: index, in: block)
        return block
    }

    /// In place: the button VoiceOver or a click stands on stays. A full
    /// limit shows open or not: a closed model group of Antigravity's, say.
    private func setOpen(_ isOpen: Bool, _ agent: Panel.Agent, at index: Int, in block: NSStackView) {
        block.arrangedSubviews.dropFirst().forEach { $0.removeFromSuperview() }
        for balance in agent.standing.balances.dropFirst() where isOpen || balance.remaining == 0 {
            block.addArrangedSubview(otherLimitRow(balance))
        }
        guard let disclosure = disclosures[index] else { return }
        disclosure.chevron.image = NSImage(systemSymbolName: isOpen ? Theme.Symbol.fold : Theme.Symbol.unfold, accessibilityDescription: nil)
        disclosure.button.setAccessibilityLabel("\(agent.standing.line) \(isOpen ? "Hide" : "Show") its other limits")
    }

    private func verdictView(_ verdict: PlanVerdict) -> NSView {
        let title = wrapping(verdict.title, font: Theme.Font.title, color: verdict.isWarning ? Theme.Color.error : Theme.Color.textPrimary)
        let lines = [verdict.detail, verdict.advice].compactMap { $0 }.map {
            wrapping($0, font: Theme.Font.caption, color: Theme.Color.textSecondary)
        }
        let view = NSStackView(views: [title] + lines)
        view.orientation = .vertical
        view.alignment = .leading
        view.spacing = Theme.Space.xs
        return view
    }

    /// An agent's ring, name and leading limit, or where its reading comes
    /// from; with other limits that aren't full, the whole row is a button
    /// that shows or hides them under it, in `block`.
    private func agentRow(_ agent: Panel.Agent, index: Int, in block: NSStackView) -> NSView {
        let standing = agent.standing
        let ring = QuotaRingView(QuotaRing(standing))
        ring.setContentHuggingPriority(.required, for: .horizontal)
        let name = label(standing.name, font: Theme.Font.captionEmphasized, color: Theme.Color.textPrimary)
        name.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let value = label(
            agent.value, font: Theme.Font.captionDigits,
            color: standing.isInTrouble ? Theme.Color.error : standing.leading == nil ? Theme.Color.textTertiary : Theme.Color.textPrimary
        )
        value.alignment = .right
        let hasHidden = standing.balances.dropFirst().contains { $0.remaining != 0 }
        let chevron = NSImageView()
        chevron.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: Theme.Font.label.pointSize, weight: .semibold)
        chevron.contentTintColor = Theme.Color.textTertiary
        let top = NSStackView(views: hasHidden ? [name, value, chevron] : [name, value])
        top.distribution = .fill
        let textWidth = Self.rowWidth - QuotaRingView.side - Theme.Space.sm
        var lines: [NSView] = [top]
        if let leading = standing.leading {
            lines.append(wrapping(
                [standing.limitName, leading.detail].compactMap { $0 }.joined(separator: " · "), font: Theme.Font.caption,
                color: leading.tone == .runsOut ? Theme.Color.error : Theme.Color.textSecondary, width: textWidth
            ))
        } else {
            lines.append(wrapping(standing.source, font: Theme.Font.caption, color: Theme.Color.textTertiary, width: textWidth))
        }
        let texts = NSStackView(views: lines)
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = Theme.Space.xs
        let row = NSStackView(views: [ring, texts])
        row.distribution = .fill
        row.alignment = .top
        row.spacing = Theme.Space.sm
        row.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            row.widthAnchor.constraint(equalToConstant: Self.rowWidth),
            top.widthAnchor.constraint(equalToConstant: textWidth)
        ])
        guard hasHidden else { return row }
        // The button says the row: its labels aren't read a second time.
        for label in [name, value] + lines.compactMap({ $0 as? NSTextField }) {
            label.setAccessibilityElement(false)
            label.cell?.setAccessibilityElement(false)
        }
        let button = NiruxButton(title: "", kind: .quiet, target: self, action: #selector(toggleLimits(_:)))
        button.tag = index
        button.translatesAutoresizingMaskIntoConstraints = false
        disclosures[index] = Disclosure(block: block, chevron: chevron, button: button)
        row.addSubview(button)
        NSLayoutConstraint.activate([
            button.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: -Theme.Space.sm),
            button.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: Theme.Space.sm),
            button.topAnchor.constraint(equalTo: row.topAnchor, constant: -Theme.Space.xs),
            button.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: Theme.Space.xs)
        ])
        return row
    }

    /// One more limit of an open agent, under its texts.
    private func otherLimitRow(_ balance: QuotaBalance) -> NSView {
        let indent = QuotaRingView.side + Theme.Space.sm
        let row = NSStackView(views: [Self.limitRow(balance, width: Self.rowWidth - indent)])
        row.edgeInsets = NSEdgeInsets(top: 0, left: indent, bottom: 0, right: 0)
        return row
    }

    private func keepAwakeRow(_ text: String) -> NSView {
        let cup = ReadoutCapsule.makeCup()
        cup.setContentHuggingPriority(.required, for: .horizontal)
        let row = NSStackView(views: [
            cup, wrapping(text, font: Theme.Font.caption, color: Theme.Color.textSecondary, width: Self.rowWidth - QuotaRingView.side - Theme.Space.sm)
        ])
        row.alignment = .top
        row.spacing = Theme.Space.sm
        return row
    }

    @objc private func toggleLimits(_ sender: NSButton) {
        guard var panel = shown, let agent = panel.agents[safe: sender.tag], let block = disclosures[sender.tag]?.block else { return }
        panel.expanded.formSymmetricDifference([agent.standing.agent])
        shown = panel
        setOpen(panel.expanded.contains(agent.standing.agent), agent, at: sender.tag, in: block)
        fitHeight()
    }

    /// Its estimated points of the 5-hour window when calibrated, else its
    /// share of the spend; a bar of its share; why; its actions.
    private func burnRow(_ row: QuotaBurnRow) -> NSView {
        let view = textRow(row.title, value: burnValue(row), detail: row.cause ?? "", detailColor: Theme.Color.textSecondary)
        view.toolTip = "\(Int((row.share * 100).rounded()))% of Claude’s spend over 30 minutes: \(UsageText.tokens(row.tokens)) tokens "
            + UsageText.unitNote + (row.points == nil ? "" : ". Points of the 5-hour window are estimated from its readings.")
        let bar = QuotaShareBar()
        bar.share = row.share
        bar.translatesAutoresizingMaskIntoConstraints = false
        view.insertArrangedSubview(bar, at: 1)
        NSLayoutConstraint.activate([
            bar.heightAnchor.constraint(equalToConstant: QuotaShareBar.height),
            bar.widthAnchor.constraint(equalTo: view.widthAnchor)
        ])
        if row.cause == nil { view.arrangedSubviews.last?.removeFromSuperview() }
        guard !row.actions.isEmpty else { return view }
        let buttons = row.actions.enumerated().map { offset, action in
            let button = NiruxButton(
                title: action.title, kind: offset == 0 ? .primary : .secondary, size: .small, target: self, action: #selector(takeBurnAction(_:))
            )
            button.tag = burnActions.count
            burnActions.append((row.workspaceID, action))
            return button
        }
        view.addArrangedSubview(NSStackView(views: buttons))
        return view
    }

    private func burnValue(_ row: QuotaBurnRow) -> String {
        row.points.map { "≈ \(max(1, Int($0.rounded())))%" } ?? "\(Int((row.share * 100).rounded()))% of it"
    }

    @objc private func takeBurnAction(_ sender: NSButton) {
        guard let (workspaceID, action) = burnActions[safe: sender.tag] else { return }
        onBurnAction?(workspaceID, action)
    }

    static func limitRow(_ balance: QuotaBalance, width: CGFloat? = nil) -> NSView {
        let row = textRow(width: width, balance.name, value: balance.value, detail: balance.detail,
                          detailColor: balance.tone == .runsOut ? Theme.Color.error : Theme.Color.textSecondary)
        guard let remaining = balance.remaining else { return row }
        let meter = QuotaShareBar()
        meter.share = remaining / 100
        meter.ink = balance.tone == .runsOut ? Theme.Color.error : Theme.Color.textSecondary
        meter.setAccessibilityElement(false)
        meter.translatesAutoresizingMaskIntoConstraints = false
        row.insertArrangedSubview(meter, at: 1)
        NSLayoutConstraint.activate([
            meter.heightAnchor.constraint(equalToConstant: QuotaShareBar.height),
            meter.widthAnchor.constraint(equalTo: row.widthAnchor)
        ])
        return row
    }

    private func textRow(_ name: String, value: String, detail: String, detailColor: NSColor) -> NSStackView {
        Self.textRow(width: Self.rowWidth, name, value: value, detail: detail, detailColor: detailColor)
    }

    private static func textRow(width: CGFloat?, _ name: String, value: String, detail: String, detailColor: NSColor) -> NSStackView {
        let nameLabel = label(name, font: Theme.Font.caption, color: Theme.Color.textPrimary)
        let valueLabel = label(value, font: Theme.Font.captionDigits, color: Theme.Color.textPrimary)
        valueLabel.alignment = .right
        let top = NSStackView(views: [nameLabel, valueLabel])
        top.distribution = .fill
        nameLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let detailLabel = NSTextField(wrappingLabelWithString: detail)
        detailLabel.font = Theme.Font.caption
        detailLabel.textColor = detailColor
        // 0: it wraps at the width its row gets.
        detailLabel.preferredMaxLayoutWidth = width ?? 0
        let row = NSStackView(views: [top, detailLabel])
        row.orientation = .vertical
        row.alignment = .leading
        row.spacing = Theme.Space.xs
        row.translatesAutoresizingMaskIntoConstraints = false
        top.widthAnchor.constraint(equalTo: row.widthAnchor).isActive = true
        if let width { row.widthAnchor.constraint(equalToConstant: width).isActive = true }
        return row
    }

    private func footer(_ read: String) -> NSView {
        let note = label(read, font: Theme.Font.caption, color: Theme.Color.textTertiary)
        note.toolTip = "Latest report across providers. Each balance reflects its last reading."
        note.lineBreakMode = .byTruncatingTail
        note.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let usage = NiruxButton(title: "Usage…", kind: .quiet, size: .small, target: self, action: #selector(showUsage))
        usage.toolTip = "Token usage over the last days (⇧⌘U)"
        let footer = NSStackView(views: [note, usage])
        footer.translatesAutoresizingMaskIntoConstraints = false
        footer.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true
        return footer
    }

    /// Uppercased and tracked, as section labels are (`Theme.Font.label`).
    private func sectionLabel(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: "")
        label.attributedStringValue = NSAttributedString(string: text.uppercased(), attributes: [
            .font: Theme.Font.label, .foregroundColor: Theme.Color.textTertiary, .kern: Theme.Font.labelKern
        ])
        return label
    }

    private func wrapping(
        _ text: String, font: NSFont, color: NSColor, width: CGFloat = QuotaPopoverViewController.rowWidth
    ) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = font
        label.textColor = color
        label.preferredMaxLayoutWidth = width
        return label
    }

    private func label(_ text: String, font: NSFont, color: NSColor) -> NSTextField {
        Self.label(text, font: font, color: color)
    }

    private static func label(_ text: String, font: NSFont, color: NSColor) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = font
        label.textColor = color
        return label
    }

    @objc private func showUsage() {
        onShowUsage?()
    }
}
