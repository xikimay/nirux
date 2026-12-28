import AppKit

/// Over a session's terminal while the user looks at one of its agents: what that one was asked, writes and runs.
/// Read-only. The terminal goes on underneath.
final class SessionAgentView: NSView {
    private(set) var agent: SidebarAgent
    /// Back to the main agent, by Esc or a click.
    var onBack: ((_ isEscape: Bool) -> Void)?
    /// Follows the transcript.
    var reading: Task<Void, Never>?
    /// The terminal's, held back: a covered view still gets the pointer's moves, and the CLI would be sent them.
    var terminalTracking: [NSTrackingArea] = []

    /// In the column's header, in place of its title.
    let title = SessionAgentTitle()
    let text = SessionAgentTextView(usingTextLayoutManager: false)
    /// Shown while an agent of the session waits for the user, whose answer goes to the terminal.
    let band = SessionAgentBand()
    let footer = NSTextField(labelWithString: "")
    private let scroll = NSScrollView()
    private let footerLine = NSView()

    /// An entry as it is drawn.
    private struct Piece: Equatable {
        let entry: SessionAgentTranscript.Entry
        let isFirst: Bool
        let elapsed: String?
    }

    private var pieces: [Piece] = []
    /// Of each piece's text.
    private var lengths: [Int] = []
    private var entries: [SessionAgentTranscript.Entry] = []

    private static let inset: CGFloat = 20
    private static let maxTextWidth: CGFloat = 820
    private static let footerHeight: CGFloat = 28

    init(_ agent: SidebarAgent) {
        self.agent = agent
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = Theme.Color.canvas.cgColor

        text.isEditable = false
        text.drawsBackground = false
        text.textContainerInset = NSSize(width: Self.inset - 5, height: Theme.Space.lg)
        text.isVerticallyResizable = true
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        text.onEscape = { [weak self] in self?.onBack?(true) }
        scroll.documentView = text
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        addSubview(scroll)

        footerLine.wantsLayer = true
        footerLine.layer?.backgroundColor = Theme.Color.line.cgColor
        addSubview(footerLine)
        footer.font = Theme.Font.caption
        footer.textColor = Theme.Color.textSecondary
        footer.lineBreakMode = .byTruncatingTail
        addSubview(footer)

        band.isHidden = true
        band.button.target = self
        band.button.action = #selector(goBack)
        addSubview(band)
        title.back.target = self
        title.back.action = #selector(goBack)
        take([agent])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit { reading?.cancel() }

    @objc private func goBack() { onBack?(false) }

    var hasKeyboard: Bool { (window?.firstResponder as? NSView)?.isDescendant(of: self) == true }

    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(text) }

    // MARK: - What it shows

    /// The session's agents as its row reads them.
    func take(_ agents: [SidebarAgent]) {
        agent = agents.first { $0.id == agent.id } ?? agent.ended
        title.show(name: agent.name, type: agent.type)
        text.setAccessibilityLabel("What \(agent.name) does")
        footer.stringValue = (agent.state == .ended ? "This agent has ended" : "Read-only") + " · Esc goes back to the main agent"
        let asking = agents.first { $0.state == .needsYou }
        band.label.stringValue = asking.map { "\($0.name) needs you" } ?? ""
        band.isHidden = asking == nil
        needsLayout = true
        show(entries)
    }

    /// Only what changed is laid out again: the rest keeps its place and the user's selection.
    func show(_ entries: [SessionAgentTranscript.Entry], now: Date = Date()) {
        self.entries = entries
        let next = zip(entries, [nil] + entries.map(Optional.some)).map { entry, previous in
            Piece(entry: entry, isFirst: previous?.isCall != true, elapsed: elapsed(entry, now: now))
        }
        let head = zip(pieces, next).prefix { $0 == $1 }.count
        let tail = zip(pieces.dropFirst(head).reversed(), next.dropFirst(head).reversed()).prefix { $0 == $1 }.count
        guard head + tail < max(pieces.count, next.count), let storage = text.textStorage else { return }
        let added = next[head..<next.count - tail].map { SessionAgentText.paragraphs(of: $0.entry, isFirst: $0.isFirst, elapsed: $0.elapsed) }
        let start = lengths.prefix(head).reduce(0, +)
        let end = storage.length - lengths.suffix(tail).reduce(0, +)
        let paragraphs = NSMutableAttributedString()
        added.forEach(paragraphs.append)
        keepingTheEnd { storage.replaceCharacters(in: NSRange(location: start, length: end - start), with: paragraphs) }
        lengths.replaceSubrange(head..<lengths.count - tail, with: added.map(\.length))
        pieces = next
    }

    private func elapsed(_ entry: SessionAgentTranscript.Entry, now: Date) -> String? {
        guard agent.state != .ended, case .called(let call) = entry, call.isRunning else { return nil }
        return call.startedAt.map { now.timeIntervalSince($0) }.flatMap { $0 < 1 ? nil : $0.shortDuration } ?? ""
    }

    /// Read to its end, it follows what comes; scrolled up, it stays there.
    private func keepingTheEnd(_ change: () -> Void) {
        let isAtEnd = pieces.isEmpty || scroll.contentView.bounds.maxY >= text.frame.maxY - Theme.Space.xl
        change()
        guard isAtEnd else { return }
        if let container = text.textContainer { text.layoutManager?.ensureLayout(for: container) }
        text.scrollToEndOfDocument(nil)
    }

    // MARK: - Layout

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        layer?.roundCardCorners(top: false)
        let bandHeight = band.isHidden ? 0 : SessionAgentBand.height
        band.frame = NSRect(x: 0, y: bounds.height - bandHeight, width: bounds.width, height: bandHeight)
        footerLine.frame = NSRect(x: 0, y: Self.footerHeight, width: bounds.width, height: 1)
        let footerTextHeight = ceil(footer.intrinsicContentSize.height)
        footer.frame = NSRect(
            x: Self.inset - 2, y: (Self.footerHeight - footerTextHeight) / 2, width: max(0, bounds.width - 2 * Self.inset), height: footerTextHeight
        )
        let area = NSRect(
            x: 0, y: Self.footerHeight + 1, width: bounds.width, height: max(0, bounds.height - bandHeight - Self.footerHeight - 1)
        )
        let width = min(area.width, Self.maxTextWidth)
        guard scroll.frame != area || text.frame.width != width else { return }
        keepingTheEnd {
            scroll.frame = area
            text.minSize = NSSize(width: 0, height: area.height)
            text.setFrameSize(NSSize(width: width, height: max(text.frame.height, area.height)))
        }
    }
}

/// An agent's text: to select, copy and scroll. No key leaves it.
final class SessionAgentTextView: NSTextView {
    var onEscape: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 0x35 {
            if !event.isARepeat { onEscape?() }
            return
        }
        switch event.specialKey {
        case .upArrow?: scrollLineUp(nil)
        case .downArrow?: scrollLineDown(nil)
        case .pageUp?: scrollPageUp(nil)
        case .pageDown?: scrollPageDown(nil)
        case .home?: scrollToBeginningOfDocument(nil)
        case .end?: scrollToEndOfDocument(nil)
        default: break
        }
    }
}

/// "‹ Main agent", then the agent's name and type.
final class SessionAgentTitle: NSView {
    let back = NiruxButton(title: "‹ Main agent", kind: .secondary, size: .small)
    let name = NSTextField(labelWithString: "")
    let type = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        back.toolTip = "Back to the main agent (Esc)"
        name.font = Theme.Font.bodyEmphasized
        name.textColor = Theme.Color.textPrimary
        type.font = Theme.Font.mono
        type.textColor = Theme.Color.textTertiary
        for label in [name, type] { label.lineBreakMode = .byTruncatingTail }
        [back, name, type].forEach(addSubview)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }

    func show(name: String, type: String?) {
        self.name.stringValue = name
        self.name.toolTip = name
        self.type.stringValue = type ?? ""
        needsLayout = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        func place(_ view: NSView, x: CGFloat, width: CGFloat) {
            let height = ceil(view.intrinsicContentSize.height)
            view.frame = NSRect(x: x, y: ((bounds.height - height) / 2).rounded(), width: max(0, min(width, bounds.width - x)), height: height)
        }
        place(back, x: 0, width: back.intrinsicContentSize.width)
        place(name, x: back.frame.maxX + Theme.Space.sm, width: ColumnHeaderView.textWidth(name))
        place(type, x: name.frame.maxX + Theme.Space.xs, width: ColumnHeaderView.textWidth(type))
        type.isHidden = type.frame.width < ColumnHeaderView.textWidth(type)
    }
}

/// "Main agent needs you", with the way to its terminal.
final class SessionAgentBand: NSView {
    static let height: CGFloat = 36
    let label = NSTextField(labelWithString: "")
    let button = NiruxButton(title: "Show Terminal", kind: .secondary, size: .small)

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = Theme.Color.waiting.withAlphaComponent(0.16).cgColor
        label.font = Theme.Font.bodyEmphasized
        label.textColor = Theme.Color.waiting
        label.lineBreakMode = .byTruncatingTail
        [label, button].forEach(addSubview)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let size = button.intrinsicContentSize
        button.frame = NSRect(x: bounds.width - size.width - Theme.Space.md, y: ((bounds.height - size.height) / 2).rounded(), width: size.width, height: size.height)
        let height = ceil(label.intrinsicContentSize.height)
        label.frame = NSRect(x: 18, y: ((bounds.height - height) / 2).rounded(), width: max(0, button.frame.minX - Theme.Space.sm - 18), height: height)
    }
}
