import AppKit

final class QuotaPopoverViewController: NSViewController {
    static let width: CGFloat = 320

    var onShowUsage: (() -> Void)?
    /// A burning task's action, by its task ID.
    var onBurnAction: ((String, QuotaBurnRow.Action) -> Void)?
    private final class Document: NSView {
        override var isFlipped: Bool { true }
    }

    private let stack = NSStackView()
    private let scroll = NSScrollView()
    private lazy var height = scroll.heightAnchor.constraint(equalToConstant: 0)
    /// What the rows last said: the same words keep the same views, so
    /// VoiceOver's place and a click in progress survive an update.
    private var shown: [QuotaBalance] = []
    private var shownFooter = ""
    private var shownBurn: [QuotaBurnRow] = []
    private var burnActions: [(String, QuotaBurnRow.Action)] = []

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

    func update(balances: [QuotaBalance], burn: [QuotaBurnRow] = [], readAt: TimeInterval?, now: TimeInterval, calendar: Calendar) {
        loadViewIfNeeded()
        let footerText = readAt.map { "Last reading at \(ClaudeUsageLimits.clockText($0, now: now, calendar: calendar))" } ?? "No reading yet"
        guard balances != shown || footerText != shownFooter || burn != shownBurn else { return }
        shown = balances
        shownFooter = footerText
        shownBurn = burn
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        burnActions = []
        let agy = balances.filter { $0.provider == .agy }
        let minimum = QuotaBalance.lowest(agy)
        for balance in balances {
            if balance.provider == .agy, balance == agy.first, !balance.window.isEmpty {
                stack.addArrangedSubview(label("Antigravity", font: Theme.Font.captionEmphasized, color: Theme.Color.textPrimary))
            }
            let isMinimum = balance.provider == .agy && balance == minimum && balance.remaining != nil
            stack.addArrangedSubview(Self.limitRow(balance, width: Self.width - 2 * Theme.Space.lg, minimum: isMinimum))
        }
        if !burn.isEmpty {
            let heading = label("What spends your session · last 30 min", font: Theme.Font.captionEmphasized, color: Theme.Color.textSecondary)
            stack.addArrangedSubview(heading)
            for row in burn { stack.addArrangedSubview(burnRow(row)) }
        }
        stack.addArrangedSubview(footer(footerText))
        height.constant = min(ceil(stack.fittingSize.height), 600)
        preferredContentSize = NSSize(width: Self.width, height: height.constant)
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

    static func limitRow(_ balance: QuotaBalance, width: CGFloat? = nil, minimum: Bool = false) -> NSView {
        let row = textRow(width: width, balance.name, value: balance.value,
                          detail: (minimum ? "Lowest · " : "") + balance.detail,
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
        Self.textRow(width: Self.width - 2 * Theme.Space.lg, name, value: value, detail: detail, detailColor: detailColor)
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
        footer.widthAnchor.constraint(equalToConstant: Self.width - 2 * Theme.Space.lg).isActive = true
        return footer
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
