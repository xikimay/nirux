import AppKit

/// Stays outside the document. Opening the requests covers the list without changing its scroll position.
final class SidebarShortcuts: NSView {
    static let height: CGFloat = 34
    private static let rowHeight: CGFloat = 52
    var onOpen: ((WaitingRequest) -> Void)?
    var onReveal: (() -> Void)?
    private(set) var requests: [WaitingRequest] = []
    var coveredHeight: CGFloat { list.isHidden ? 0 : list.frame.height }
    var onCoverageChange: (() -> Void)?
    let requestButton = SidebarButton()
    let activeButton = SidebarButton()
    let list = NSScrollView()
    private let rows = FlippedView()
    private var available = NSRect.zero
    private var active: String?

    override init(frame: NSRect) {
        super.init(frame: frame)
        list.isHidden = true
        list.hasVerticalScroller = true
        list.autohidesScrollers = true
        list.documentView = rows
        list.backgroundColor = Theme.Color.canvas
        list.wantsLayer = true
        list.layer?.cornerRadius = Theme.Radius.card
        addSubview(list)
        addSubview(requestButton)
        addSubview(activeButton)
        requestButton.press = { [weak self] in self?.toggleRequests() }
        activeButton.press = { [weak self] in
            self?.closeRequests()
            self?.onReveal?()
        }
        requestButton.isHidden = true
        activeButton.isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ requests: [WaitingRequest]) {
        guard self.requests != requests else { return }
        let countChanged = self.requests.count != requests.count
        self.requests = requests
        if requests.isEmpty {
            closeRequests()
            requestButton.isHidden = true
            place(in: available, active: active)
            return
        }
        let count = requests.count
        let title = count == 1 ? "1 request" : "\(count) requests"
        requestButton.show(title + "  ›", color: Theme.SidebarColor.waiting, label: title)
        requestButton.isHidden = false
        if !list.isHidden { buildRows() }
        place(in: available, active: active)
        if countChanged && !list.isHidden { onCoverageChange?() }
    }

    private func toggleRequests() {
        guard list.isHidden else { return closeRequests() }
        guard !requests.isEmpty else { return }
        buildRows()
        list.isHidden = false
        place(in: available, active: active)
        onCoverageChange?()
        rows.scroll(.zero)
        if window?.firstResponder === requestButton { window?.makeFirstResponder(rows.subviews.first) }
    }

    func closeRequests() {
        guard !list.isHidden else { return }
        list.isHidden = true
        rows.subviews = []
        place(in: available, active: active)
        onCoverageChange?()
    }

    override func cancelOperation(_ sender: Any?) {
        guard !list.isHidden else { return super.cancelOperation(sender) }
        closeRequests()
        window?.makeFirstResponder(requestButton)
    }

    func update(in available: NSRect, active: String?) {
        guard available != self.available || active != self.active else { return }
        place(in: available, active: active)
    }

    private func place(in available: NSRect, active: String?) {
        self.available = available
        if active != self.active {
            self.active = active
            if let active {
                activeButton.show("◎  Active · " + active, color: Theme.SidebarColor.accent, label: "Show active task, " + active)
            }
        }
        activeButton.isHidden = active == nil
        let height = list.isHidden ? 0 : min(CGFloat(requests.count) * Self.rowHeight, floor(available.height / 2))
        frame = NSRect(x: 0, y: available.maxY - Self.height - height, width: available.width, height: Self.height + height)
        let inset = SidebarExpandedMetrics.workspaceInsetX
        let width = max(0, bounds.width - 2 * inset)
        let requestWidth = active == nil ? width : floor(width * 0.46)
        requestButton.frame = NSRect(x: inset, y: height + 3, width: requestWidth, height: 27)
        let offset = requests.isEmpty ? 0 : requestWidth + Theme.Space.xs
        activeButton.frame = NSRect(x: inset + offset, y: height + 3, width: max(0, width - offset), height: 27)
        requestButton.setAccessibilityExpanded(!list.isHidden)
        guard !list.isHidden else { return }
        list.frame = NSRect(x: inset, y: 0, width: width, height: height)
        rows.frame.size = NSSize(width: list.contentSize.width, height: CGFloat(requests.count) * Self.rowHeight)
        for (index, row) in rows.subviews.enumerated() {
            row.frame = NSRect(x: 0, y: CGFloat(index) * Self.rowHeight, width: rows.frame.width, height: Self.rowHeight - 1)
        }
    }

    private func buildRows() {
        let focused = rows.subviews.first { window?.firstResponder === $0 }?.identifier
        rows.subviews = requests.map { request in
            let row = SidebarButton()
            row.identifier = NSUserInterfaceItemIdentifier(request.id)
            let kind = request.icon.kind == .needsYou(.command) ? "Permission" : "Question"
            let title = request.taskTitle + "  ·  " + kind
            let prompt = WorkspaceInfo.oneRunOfWords(request.prompt) ?? "Open task"
            row.show(title, color: Theme.SidebarColor.waiting, label: "\(title), \(prompt), Open task", detail: prompt + "  ›")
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
