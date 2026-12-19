import AppKit

/// A focused file picker that scans the workspace cwd, lists relative paths,
/// and invokes a callback when one is chosen. Uses `NSTableView` so 1000+
/// files render instantly (vs. building one NSView per row up front).
@MainActor
final class FilePickerPanel: NSObject {
    private let searchWindow = SearchPanelWindow(
        size: NSSize(width: 520, height: 380), icon: "doc.text", placeholder: "Find file in workspace…",
        tableInsets: (top: 46, bottom: 0)
    )
    var searchField: NSTextField { searchWindow.field }

    private var allFiles = WorkspaceFileScanner.Files([])
    private var filtered: [String] = []
    private var workspaceCwd: String = ""
    private var onPick: ((String) -> Void)?

    override init() {
        super.init()
        searchWindow.addLine(at: searchWindow.content.bounds.height - 45)
        searchWindow.field.delegate = self
        searchWindow.table.rowHeight = 36
        searchWindow.table.dataSource = self
        searchWindow.table.delegate = self
        searchWindow.table.target = self
        searchWindow.table.doubleAction = #selector(commitSelection)
    }

    /// Show the picker over `window`, scoped to `workspaceCwd`. Calls `onPick`
    /// with an absolute path on selection.
    func show(
        relativeTo window: NSWindow,
        workspaceCwd: String,
        onPick: @escaping (String) -> Void
    ) {
        self.workspaceCwd = workspaceCwd
        self.onPick = onPick

        // Scan happens on a background queue; show the panel immediately so it
        // feels responsive even on large repos.
        searchField.stringValue = ""
        allFiles = WorkspaceFileScanner.Files([])
        filtered = []
        searchWindow.table.reloadData()

        let cwd = workspaceCwd
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let files = WorkspaceFileScanner.Files(WorkspaceFileScanner.scan(cwd: cwd))
            DispatchQueue.main.async {
                // Shown since for another folder: not its files.
                guard let self, self.workspaceCwd == cwd else { return }
                self.allFiles = files
                // What was typed while it scanned.
                self.filter(query: self.searchField.stringValue)
            }
        }

        searchWindow.show(
            over: window,
            onKey: { [weak self] event in
                guard let self else { return event }
                return handleKey(event)
            },
            onClickOutside: { [weak self] in self?.dismiss() }
        )
    }

    func dismiss() {
        searchWindow.close()
    }

    // MARK: - Filtering

    private func filter(query: String) {
        filtered = allFiles.matching(query)
        searchWindow.table.reloadData()
        if !filtered.isEmpty { searchWindow.select(row: 0) }
    }

    // MARK: - Keys

    private func handleKey(_ event: NSEvent) -> NSEvent? {
        switch SearchPanelWindow.Key(event) {
        case .cancel: dismiss()
        case .commit: commitSelection()
        case .move(let step): searchWindow.moveSelection(by: step)
        case nil: return event
        }
        return nil
    }

    @objc private func commitSelection() {
        guard let rel = filtered[safe: searchWindow.table.selectedRow] else { return }
        let abs = (workspaceCwd as NSString).appendingPathComponent(rel)
        dismiss()
        onPick?(abs)
    }
}

// MARK: - NSTextFieldDelegate

extension FilePickerPanel: NSTextFieldDelegate {
    func controlTextDidChange(_ obj: Notification) {
        filter(query: searchField.stringValue)
    }
}

// MARK: - Table data + delegate

extension FilePickerPanel: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { filtered.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("FilePickerCell")
        let cell = (tableView.makeView(withIdentifier: identifier, owner: nil) as? FilePickerCellView)
            ?? FilePickerCellView()
        cell.identifier = identifier
        cell.configure(relativePath: filtered[row])
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        return SearchResultRowView()
    }
}

/// Single row: name on top, parent dir on bottom (greyed).
private final class FilePickerCellView: NSTableCellView {
    private let nameLabel = NSTextField(labelWithString: "")
    private let pathLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        nameLabel.font = .systemFont(ofSize: 13, weight: .medium)
        nameLabel.textColor = .white
        pathLabel.font = .systemFont(ofSize: 11)
        pathLabel.textColor = .secondaryLabelColor
        addSubview(nameLabel)
        addSubview(pathLabel)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        nameLabel.frame = NSRect(x: 16, y: 16, width: bounds.width - 24, height: 16)
        pathLabel.frame = NSRect(x: 16, y: 2, width: bounds.width - 24, height: 14)
    }

    func configure(relativePath: String) {
        let parts = (relativePath as NSString).pathComponents
        nameLabel.stringValue = parts.last ?? relativePath
        if parts.count > 1 {
            pathLabel.stringValue = parts.dropLast().joined(separator: "/")
        } else {
            pathLabel.stringValue = ""
        }
    }
}
