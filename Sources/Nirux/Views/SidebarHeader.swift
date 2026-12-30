import AppKit

/// Over the sidebar's list, which scrolls under none of it: the space, how many requests wait for the user and, pressed, the requests.
final class SidebarHeader: NSView {
    static let height: CGFloat = 48
    /// The middle of the space's name, above the list.
    private static let midline: CGFloat = 22
    private static let spaceButtonHeight: CGFloat = 28
    private static let requestHeight: CGFloat = 52

    var onOpen: ((WaitingRequest) -> Void)?
    var onCoverageChange: (() -> Void)?
    private(set) var requests: [WaitingRequest] = []
    private var available = NSRect.zero

    let spaceButton = NiruxButton(title: "", kind: .quiet)
    let requestButton = SidebarCapsuleButton(title: "", kind: .quiet, size: .small, focusable: true)
    let list = NSScrollView()
    private let rows = FlippedView()
    private let mark = NSImageView()
    private let name = NSTextField(labelWithString: "")
    private let chevron = NSImageView()
    let waitsElsewhere = NSImageView(image: SidebarRenderer.dot(Theme.SidebarColor.waiting, diameter: 7))
    private let count = CountBadge(fill: Theme.SidebarColor.waiting, padding: NiruxButton.Size.small.padding) { $0 == 1 ? "1 needs you" : "\($0) need you" }
    let edge = NSView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        name.font = Theme.Font.display
        name.textColor = Theme.Color.textPrimary
        name.lineBreakMode = .byTruncatingTail
        chevron.image = SidebarRenderer.symbol(Theme.Symbol.fold, color: Theme.SidebarColor.textSecondary, pointSize: 9)
        edge.wantsLayer = true
        edge.layer?.backgroundColor = Theme.Color.line.cgColor
        for view: NSControl in [mark, name, chevron, waitsElsewhere] {
            view.setAccessibilityElement(false)
            view.cell?.setAccessibilityElement(false)
        }
        spaceButton.opensMenu = true
        spaceButton.setAccessibilityLabel("Space")
        spaceButton.cell?.setAccessibilityRole(.menuButton)
        list.isHidden = true
        list.hasVerticalScroller = true
        list.autohidesScrollers = true
        list.documentView = rows
        list.backgroundColor = Theme.Color.canvas
        list.wantsLayer = true
        list.layer?.cornerRadius = Theme.Radius.card
        requestButton.target = self
        requestButton.action = #selector(toggleRequests)
        for view in [edge, list, mark, name, chevron, waitsElsewhere, spaceButton, count, requestButton] { addSubview(view) }
        for view in [edge, count, requestButton] { view.isHidden = true }
        show(nil, waiting: [])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// `waiting`: the other spaces where an agent waits, which the list doesn't show.
    func show(_ space: ProfileInfo?, waiting: [ProfileInfo]) {
        for view in [mark, name, chevron, spaceButton] { view.isHidden = space == nil }
        waitsElsewhere.isHidden = space == nil || waiting.isEmpty
        if let space {
            mark.image = SidebarRenderer.dot(SidebarView.profileColor(hex: space.colorHex), diameter: SidebarExpandedMetrics.pickerDotSize)
            name.stringValue = space.name
            let notes = [
                space.name,
                waiting.isEmpty ? nil : "An agent waits for you in \(ListFormatter.localizedString(byJoining: waiting.map(\.name)))",
                space.weekTokens.flatMap { tokens in
                    tokens > 0 ? "Spent over the last 7 days: \(UsageText.tokens(tokens)) tokens, \(UsageText.unitNote)" : nil
                },
            ].compactMap(\.self)
            spaceButton.toolTip = notes.joined(separator: "\n")
            spaceButton.cell?.setAccessibilityValue(notes.joined(separator: ". "))
        }
        place()
    }

    func show(_ requests: [WaitingRequest]) {
        guard self.requests != requests else { return }
        let covered = coveredHeight
        self.requests = requests
        count.count = requests.count
        requestButton.setAccessibilityLabel(requests.count == 1 ? "1 request needs you" : "\(requests.count) requests need you")
        for view in [count, requestButton] { view.isHidden = requests.isEmpty }
        if requests.isEmpty { list.isHidden = true }
        if !list.isHidden { buildRows() }
        place()
        if coveredHeight != covered { onCoverageChange?() }
    }

    @objc private func toggleRequests() {
        guard list.isHidden else { return closeRequests() }
        buildRows()
        list.isHidden = false
        place()
        onCoverageChange?()
        rows.scroll(.zero)
        if window?.firstResponder === requestButton { window?.makeFirstResponder(rows.subviews.first) }
    }

    func closeRequests() {
        guard !list.isHidden else { return }
        list.isHidden = true
        rows.subviews = []
        place()
        onCoverageChange?()
    }

    override func cancelOperation(_ sender: Any?) {
        guard !list.isHidden else { return super.cancelOperation(sender) }
        closeRequests()
        window?.makeFirstResponder(requestButton)
    }

    /// `isOverRows`: some of the list is scrolled past the header.
    func place(in available: NSRect, isOverRows: Bool) {
        edge.isHidden = !isOverRows
        guard available != self.available else { return }
        self.available = available
        place()
    }

    /// Of the list, under the requests.
    var coveredHeight: CGFloat {
        list.isHidden ? 0 : min(CGFloat(requests.count) * Self.requestHeight, floor(available.height / 2))
    }

    private func place() {
        typealias Metrics = SidebarExpandedMetrics
        let covered = coveredHeight
        frame = NSRect(x: 0, y: available.maxY - Self.height - covered, width: available.width, height: Self.height + covered)
        edge.frame = NSRect(x: 0, y: covered, width: bounds.width, height: 1)
        let middle = covered + Self.midline
        func center(_ view: NSView, x: CGFloat, width: CGFloat, height: CGFloat) {
            view.frame = NSRect(x: x, y: middle - height / 2, width: max(0, width), height: height)
        }

        let countWidth = count.fittingWidth
        let countX = bounds.width - Metrics.workspaceInsetX - Metrics.cardPaddingX - countWidth
        for view in [count, requestButton] { center(view, x: countX, width: countWidth, height: requestButton.size.height) }

        let dot = Metrics.pickerDotSize
        center(mark, x: Metrics.markCenterX - dot / 2, width: dot, height: dot)
        let maxX = requests.isEmpty ? bounds.width - Metrics.workspaceInsetX : countX - Theme.Space.xs
        let chevronSpace: CGFloat = 15, waitsSpace: CGFloat = waitsElsewhere.isHidden ? 0 : 13
        let nameSize = name.fittingSize
        let nameWidth = min(ceil(nameSize.width), maxX - Theme.Space.sm - waitsSpace - chevronSpace - Metrics.textX)
        center(name, x: Metrics.textX, width: nameWidth, height: ceil(nameSize.height))
        center(chevron, x: name.frame.maxX + 5, width: 10, height: 12)
        center(waitsElsewhere, x: chevron.frame.maxX + 6, width: 7, height: 7)
        let end = chevron.frame.maxX + waitsSpace + Theme.Space.sm
        center(spaceButton, x: Metrics.workspaceInsetX, width: end - Metrics.workspaceInsetX, height: Self.spaceButtonHeight)

        requestButton.cell?.setAccessibilityExpanded(!list.isHidden)
        guard !list.isHidden else { return }
        list.frame = NSRect(x: Metrics.workspaceInsetX, y: 0, width: max(0, bounds.width - 2 * Metrics.workspaceInsetX), height: covered)
        rows.frame.size = NSSize(width: list.contentSize.width, height: CGFloat(requests.count) * Self.requestHeight)
        for (index, row) in rows.subviews.enumerated() {
            row.frame = NSRect(x: 0, y: CGFloat(index) * Self.requestHeight, width: rows.frame.width, height: Self.requestHeight - 1)
        }
    }

    private func buildRows() {
        let focused = rows.subviews.first { window?.firstResponder === $0 }?.identifier
        rows.subviews = requests.map { request in
            let row = SidebarButton()
            row.identifier = NSUserInterfaceItemIdentifier(request.id)
            let kind = request.icon.kind == .needsYou(.command) ? "Permission" : "Question"
            let title = request.taskTitle + "  ·  " + kind
            let action = request.isAsk ? "Show card" : "Open task"
            let prompt = WorkspaceInfo.oneRunOfWords(request.prompt) ?? action
            row.show(title, color: Theme.SidebarColor.waiting, label: "\(title), \(prompt), \(action)", detail: prompt + "  ›")
            row.press = { [weak self] in
                guard let self, let current = requests.first(where: { $0.id == request.id && $0.columnID == request.columnID }) else { return }
                closeRequests()
                onOpen?(current)
            }
            return row
        }
        if let focused { window?.makeFirstResponder(rows.subviews.first { $0.identifier == focused } ?? requestButton) }
    }
}

/// Tab reaches it whatever Full Keyboard Access says, as the sidebar's other buttons.
final class SidebarCapsuleButton: NiruxKeyButton {
    override var canBecomeKeyView: Bool { isEnabled && !isHiddenOrHasHiddenAncestor }
}

final class SidebarButton: NSButton {
    var press: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        isBordered = false
        bezelStyle = .regularSquare
        wantsLayer = true
        layer?.cornerRadius = Theme.Radius.control
        target = self
        action = #selector(activate)
        lineBreakMode = .byTruncatingTail
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var canBecomeKeyView: Bool { !isHiddenOrHasHiddenAncestor && isEnabled }

    override func keyDown(with event: NSEvent) {
        if event.isReturn || event.keyCode == 49 {
            if !event.isARepeat { activate() }
        } else { super.keyDown(with: event) }
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled, !isHiddenOrHasHiddenAncestor, let press else { return false }
        press()
        return true
    }

    @objc private func activate() { press?() }

    func show(_ text: String, color: NSColor, label: String, detail: String? = nil) {
        let style = NSMutableParagraphStyle()
        style.alignment = detail == nil ? .center : .left
        style.lineBreakMode = .byTruncatingTail
        if detail != nil {
            style.firstLineHeadIndent = Theme.Space.md
            style.tailIndent = -Theme.Space.md
            style.paragraphSpacing = Theme.Space.xs
        }
        let title = NSMutableAttributedString(string: text, attributes: [
            .font: Theme.Font.bodyEmphasized, .foregroundColor: color, .paragraphStyle: style
        ])
        if let detail {
            title.append(NSAttributedString(string: "\n" + detail, attributes: [
                .font: Theme.Font.body, .foregroundColor: Theme.Color.textPrimary, .paragraphStyle: style
            ]))
        }
        attributedTitle = title
        layer?.backgroundColor = (detail == nil ? Theme.Color.tint(color, 0.13) : Theme.Color.fillHover).cgColor
        setAccessibilityLabel(label)
        toolTip = label
    }
}