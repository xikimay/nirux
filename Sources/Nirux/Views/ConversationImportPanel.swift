import AppKit

/// The import list (`NiruxShellView.showConversationImport`): the
/// conversations and worktrees found, by repository, each with a checkbox.
/// A sheet on the main window; the rows arrive once the scan is read.
@MainActor
final class ConversationImportPanel: NSObject {
    struct Row: Equatable {
        let id: String
        let title: String
        let detail: String
        /// Why it can't come in: its checkbox is off.
        let unavailable: String?
        let isPreselected: Bool
    }

    struct Section: Equatable {
        let title: String
        let toolTip: String?
        let rows: [Row]
    }

    /// The checked rows' ids, in list order.
    var onImport: (([String]) -> Void)?
    var onDismiss: (() -> Void)?

    private(set) var sections: [Section] = []
    /// What the list says when it has no row.
    private var emptyText = ""
    private(set) var checkedIDs: Set<String> = []
    private(set) var isLoaded = false
    private(set) var panel: NSPanel?
    private weak var parentWindow: NSWindow?
    private var listView: FlippedListView?
    private var statusLabel: NSTextField?
    private var importButton: NSButton?

    private static let size = NSSize(width: 680, height: 560)
    private static let headerHeight: CGFloat = 30
    private static let rowHeight: CGFloat = 44

    var isVisible: Bool { panel != nil }

    func show(attachedTo window: NSWindow) {
        parentWindow = window
        let panel = buildPanel()
        self.panel = panel
        setStatus("Reading your conversations and worktrees…")
        updateControls()
        window.beginSheet(panel)
    }

    func focus() {
        panel?.makeKeyAndOrderFront(nil)
    }

    func load(_ sections: [Section], status: String, emptyText: String) {
        self.sections = sections
        self.emptyText = emptyText
        isLoaded = true
        checkedIDs = Set(sections.flatMap(\.rows).filter { $0.isPreselected && $0.unavailable == nil }.map(\.id))
        renderList()
        setStatus(status)
        updateControls()
    }

    func dismiss() {
        guard let panel else { return }
        parentWindow?.endSheet(panel)
        panel.orderOut(nil)
        self.panel = nil
        onDismiss?()
    }

    private var checkedRows: [String] {
        sections.flatMap(\.rows).map(\.id).filter(checkedIDs.contains)
    }

    private func updateControls() {
        let count = checkedRows.count
        importButton?.title = count == 1 ? "Open 1 Task" : count == 0 ? "Open Tasks" : "Open \(count) Tasks"
        importButton?.isEnabled = count > 0
    }

    // MARK: - Construction

    private func buildPanel() -> NSPanel {
        let size = Self.size
        let panel = ImportSheet(
            contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.appearance = Theme.appearance
        panel.backgroundColor = Theme.Color.base

        let container = NSView(frame: NSRect(origin: .zero, size: size))
        let heading = NSTextField(labelWithString: "Bring Back Your Conversations and Worktrees")
        heading.font = Theme.Font.display
        heading.textColor = Theme.Color.textPrimary
        heading.frame = NSRect(x: 24, y: size.height - 46, width: size.width - 48, height: 22)
        container.addSubview(heading)

        let explanation = NSTextField(wrappingLabelWithString:
            "Each checked conversation becomes a task and picks up where it left off, in the folder or worktree it "
            + "ran in, brought back if it was removed. A worktree comes as it is, with its newest conversation. Nirux "
            + "reads the conversations Claude Code and Codex keep on this Mac, and never changes them.")
        explanation.font = Theme.Font.caption
        explanation.textColor = Theme.Color.textSecondary
        explanation.frame = NSRect(x: 24, y: size.height - 110, width: size.width - 48, height: 56)
        container.addSubview(explanation)

        let listFrame = NSRect(x: 16, y: 64, width: size.width - 32, height: size.height - 64 - 122)
        let scroll = NSScrollView(frame: listFrame)
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = Theme.Radius.card
        scroll.layer?.backgroundColor = Theme.Color.surface.cgColor
        scroll.layer?.borderWidth = 1
        scroll.layer?.borderColor = Theme.Color.line.cgColor
        let list = FlippedListView(frame: NSRect(origin: .zero, size: listFrame.size))
        scroll.documentView = list
        container.addSubview(scroll)

        let status = NSTextField(wrappingLabelWithString: "")
        status.font = Theme.Font.caption
        status.textColor = Theme.Color.textSecondary
        status.maximumNumberOfLines = 2
        status.cell?.truncatesLastVisibleLine = true
        status.frame = NSRect(x: 24, y: 24, width: size.width - 24 - 290, height: 16)
        container.addSubview(status)

        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelAction))
        cancel.bezelStyle = .rounded
        cancel.keyEquivalent = "\u{1b}"
        cancel.frame = NSRect(x: size.width - 262, y: 17, width: 96, height: 30)
        container.addSubview(cancel)
        let open = NSButton(title: "Open Tasks", target: self, action: #selector(importAction))
        open.bezelStyle = .rounded
        open.keyEquivalent = "\r"
        open.frame = NSRect(x: size.width - 160, y: 17, width: 136, height: 30)
        container.addSubview(open)

        panel.contentView = container
        listView = list
        statusLabel = status
        importButton = open
        return panel
    }

    /// Up to two lines, centred on the buttons.
    private func setStatus(_ text: String) {
        guard let status = statusLabel else { return }
        status.stringValue = text
        let height = ceil(status.sizeThatFits(NSSize(width: status.frame.width, height: .greatestFiniteMagnitude)).height)
        status.frame = NSRect(x: status.frame.minX, y: 32 - height / 2, width: status.frame.width, height: height)
    }

    private func renderList() {
        guard let list = listView, let scroll = list.enclosingScrollView else { return }
        list.subviews.forEach { $0.removeFromSuperview() }
        let width = list.frame.width
        var top: CGFloat = 4
        for section in sections {
            let header = NSTextField(labelWithString: section.title)
            header.font = Theme.Font.captionEmphasized
            header.textColor = Theme.Color.textSecondary
            header.toolTip = section.toolTip
            header.lineBreakMode = .byTruncatingMiddle
            header.frame = NSRect(x: 14, y: top + 10, width: width - 28, height: 16)
            list.addSubview(header)
            top += Self.headerHeight
            for row in section.rows {
                let checkbox = NSButton(checkboxWithTitle: row.title, target: self, action: #selector(toggle(_:)))
                checkbox.identifier = NSUserInterfaceItemIdentifier(row.id)
                checkbox.attributedTitle = NSAttributedString(string: row.title, attributes: [
                    .font: Theme.Font.listTitle,
                    .foregroundColor: row.unavailable == nil ? Theme.Color.textPrimary : Theme.Color.textTertiary
                ])
                checkbox.lineBreakMode = .byTruncatingTail
                checkbox.isEnabled = row.unavailable == nil
                checkbox.state = checkedIDs.contains(row.id) ? .on : .off
                checkbox.frame = NSRect(x: 14, y: top + 4, width: width - 28, height: 18)
                list.addSubview(checkbox)
                let detail = NSTextField(labelWithString: row.detail)
                detail.font = Theme.Font.caption
                detail.textColor = row.unavailable == nil ? Theme.Color.textSecondary : Theme.Color.textTertiary
                detail.lineBreakMode = .byTruncatingTail
                detail.toolTip = detail.stringValue
                detail.frame = NSRect(x: 34, y: top + 23, width: width - 48, height: 16)
                list.addSubview(detail)
                top += Self.rowHeight
            }
        }
        if sections.isEmpty {
            let empty = NSTextField(labelWithString: emptyText)
            empty.font = Theme.Font.body
            empty.textColor = Theme.Color.textSecondary
            empty.alignment = .center
            empty.frame = NSRect(x: 0, y: scroll.contentSize.height / 2 - 10, width: width, height: 18)
            list.addSubview(empty)
        }
        list.setFrameSize(NSSize(width: width, height: max(scroll.contentSize.height, top + 4)))
    }

    @objc private func toggle(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        if sender.state == .on { checkedIDs.insert(id) } else { checkedIDs.remove(id) }
        updateControls()
    }

    @objc private func cancelAction() {
        dismiss()
    }

    @objc private func importAction() {
        let checked = checkedRows
        guard !checked.isEmpty else { return }
        dismiss()
        onImport?(checked)
    }
}

private final class FlippedListView: NSView {
    override var isFlipped: Bool { true }
}

/// A Return held since the first-run screen's See What I Found never
/// presses Open, the default button: the preselected conversations would
/// resume unchosen. The window's own sendEvent asks here first too.
private final class ImportSheet: NSPanel {
    override func performKeyEquivalent(with event: NSEvent) -> Bool { event.isHeldReturn || super.performKeyEquivalent(with: event) }
}
