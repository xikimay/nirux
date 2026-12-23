import AppKit

@MainActor
final class SessionPullRequestsPanel: NSPanel, NSTableViewDataSource, NSTableViewDelegate {
    typealias Pulls = SessionPullRequests
    private enum Row {
        case title(String)
        case pull(Pulls.Reading)
    }

    private var rows: [Row] = []
    private var pulls: Pulls
    private var date: Date
    private let heading = NSTextField(labelWithString: "")
    private let checkout = NSTextField(labelWithString: "")
    let table = NSTableView()
    let address = NSTextField()
    let message = NSTextField(labelWithString: "")
    private let link = NSButton(title: "Link", target: nil, action: nil)
    private let unlink = NSButton(title: "Unlink", target: nil, action: nil)
    private let open = NSButton(title: "Open on GitHub ↗", target: nil, action: nil)
    var onLink: ((Pulls.Key) -> Void)?
    var onUnlink: ((Pulls.Key) -> Void)?
    var onOpen: (URL) -> Void = { NSWorkspace.shared.open($0) }

    func present(over window: NSWindow) {
        setFrameTopLeftPoint(NSPoint(x: window.frame.midX - frame.width / 2, y: window.frame.maxY - 70))
        window.addChildWindow(self, ordered: .above)
        makeKeyAndOrderFront(nil)
    }

    init(title: String, branch: String, pulls: Pulls, at date: Date, taskOnly: Bool = false) {
        self.pulls = pulls
        self.date = date
        let width: CGFloat = 490
        let listHeight = min(348, max(116, CGFloat(pulls.groups.count * 24 + pulls.count * 44)))
        let size = NSSize(width: width, height: listHeight + (taskOnly ? 122 : 184))
        super.init(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        self.title = title
        appearance = Theme.appearance
        backgroundColor = Theme.Color.base
        isReleasedWhenClosed = false
        heading.font = Theme.Font.display
        heading.textColor = Theme.Color.textPrimary
        heading.frame = NSRect(x: 18, y: size.height - 36, width: width - 36, height: 22)
        checkout.stringValue = branch
        checkout.toolTip = branch
        checkout.font = Theme.Font.bodyMedium
        checkout.textColor = Theme.Color.textSecondary
        checkout.lineBreakMode = .byTruncatingMiddle
        checkout.frame = NSRect(x: 18, y: size.height - 58, width: width - 36, height: 20)
        let list = NSScrollView(frame: NSRect(x: 16, y: taskOnly ? 54 : 116, width: width - 32, height: listHeight))
        list.hasVerticalScroller = true
        list.drawsBackground = false
        let column = NSTableColumn(identifier: .init("Pull request"))
        column.width = list.contentSize.width
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.intercellSpacing = .zero
        table.backgroundColor = .clear
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.delegate = self
        table.dataSource = self
        table.target = self
        table.doubleAction = #selector(openSelected)
        table.setAccessibilityLabel("Pull requests")
        list.documentView = table
        address.placeholderString = "https://github.com/owner/repo/pull/123"
        address.setAccessibilityLabel("Link a pull request to this session")
        address.frame = NSRect(x: 18, y: 77, width: width - 118, height: 24)
        address.cell?.sendsActionOnEndEditing = false
        address.target = self
        address.action = #selector(linkAddress)
        message.font = Theme.Font.caption
        message.frame = NSRect(x: 18, y: 55, width: width - 36, height: 18)
        for view in [heading, checkout, list, address, message] { contentView?.addSubview(view) }
        func button(_ button: NSButton, at x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ action: Selector) {
            button.bezelStyle = .rounded
            button.frame = NSRect(x: x, y: y, width: width, height: 32)
            button.target = self
            button.action = action
            contentView?.addSubview(button)
        }
        button(link, at: width - 94, 72, 82, #selector(linkAddress))
        button(unlink, at: 12, 12, 90, #selector(unlinkSelected))
        button(open, at: width - 162, 12, 150, #selector(openSelected))
        let done = NSButton(title: "Done", target: nil, action: nil)
        done.keyEquivalent = "\u{1b}"
        button(done, at: width - 250, 12, 80, #selector(performClose(_:)))
        show(pulls, at: date)
        if taskOnly {
            address.isHidden = true
            message.isHidden = true
            link.isHidden = true
            link.isEnabled = false
        }
        initialFirstResponder = pulls.count == 0 && !taskOnly ? address : table
    }

    override func resignKey() {
        super.resignKey()
        if parent != nil { close() }
    }

    override func close() {
        parent?.removeChildWindow(self)
        super.close()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.keyCode == 53 { close(); return true }
        if firstResponder === table, event.keyCode == 36 || event.keyCode == 76 {
            if !event.isARepeat { openSelected() }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    func show(_ next: Pulls, at date: Date) {
        self.date = date
        pulls = next
        heading.stringValue = next.count == 1 ? "1 pull request" : "\(next.count) pull requests"
        rows = next.groups.flatMap { [.title($0.title)] + $0.pulls.map(Row.pull) }
        if rows.isEmpty { rows = [.title("No pull requests linked yet.")] }
        table.reloadData()
        if next.count > 0 {
            table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
            table.scrollRowToVisible(0)
        }
        address.stringValue = ""
        if isKeyWindow { makeFirstResponder(next.count == 0 ? address : table) }
        setMessage("Links stay in this session. Opening a pull request keeps your branch.")
        updateButtons()
    }

    func setMessage(_ text: String, error: Bool = false, busy: Bool = false) {
        message.stringValue = text
        message.textColor = error ? Theme.Color.error : Theme.Color.textSecondary
        link.isEnabled = !busy
        address.isEnabled = !busy
        updateButtons()
    }

    private var selected: Pulls.Key? {
        guard case .pull(let pull) = rows[safe: table.selectedRow] else { return nil }
        return pull.key
    }

    private func updateButtons() {
        open.isEnabled = selected != nil
        unlink.isHidden = selected.map(pulls.linked.contains) != true
        unlink.isEnabled = link.isEnabled
    }

    @objc func linkAddress() {
        guard link.isEnabled else { return }
        guard let key = Pulls.Key(address.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)),
              key.repository.host == GitHub.host else {
            return setMessage("Paste the full GitHub pull request URL.", error: true)
        }
        setMessage("Checking \(key.repository.ownerAndName) #\(key.number)…", busy: true)
        onLink?(key)
    }

    @objc private func unlinkSelected() {
        if let selected, pulls.linked.contains(selected) { onUnlink?(selected) }
    }

    @objc private func openSelected() {
        guard let selected, let url = URL(string: selected.url) else { return }
        close()
        onOpen(url)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        if case .title = rows[row] { return false }
        return true
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if case .title = rows[row] { return 24 }
        return 44
    }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let width = column?.width ?? tableView.bounds.width
        let cell = NSTableCellView(frame: NSRect(x: 0, y: 0, width: width, height: self.tableView(tableView, heightOfRow: row)))
        func label(_ text: String, _ frame: NSRect, _ font: NSFont, _ color: NSColor) -> NSTextField {
            let field = NSTextField(labelWithString: text)
            field.font = font
            field.textColor = color
            field.lineBreakMode = .byTruncatingMiddle
            field.frame = frame
            field.toolTip = text
            cell.addSubview(field)
            return field
        }
        switch rows[row] {
        case .title(let title):
            cell.textField = label(title, NSRect(x: 4, y: 2, width: width - 8, height: 18),
                                   Theme.Font.bodyEmphasized, Theme.Color.textSecondary)
        case .pull(let pull):
            let current = pulls.current == pull.key
            let scope = current ? "Current" : pulls.linked.contains(pull.key) ? "Linked" :
                pulls.observed.contains(pull.key) ? "This session" : "Task only"
            let time = pull.date.map { SidebarView.cardAge(since: $0.timeIntervalSince1970, now: date) } ?? "age unknown"
            let origin = pull.failed ? "Read failed" : pull.source
            let detail = ([scope, origin, time] + [pull.branch].compactMap { $0 }).joined(separator: " · ")
            let state = (pull.isCached(at: date) && !pull.status.isFinal ? "Last " : "") + pull.status.label
            cell.textField = label(pull.address, NSRect(x: 8, y: 21, width: width - 173, height: 19),
                                   Theme.Font.listTitle, Theme.Color.textPrimary)
            label(state, NSRect(x: width - 165, y: 21, width: 156, height: 18), Theme.Font.bodyMedium,
                  pull.status.needsAttention ? Theme.Color.error : Theme.Color.textPrimary).alignment = .right
            _ = label(detail, NSRect(x: 8, y: 3, width: width - 16, height: 17), Theme.Font.caption, Theme.Color.textSecondary)
        }
        return cell
    }
}
