import AppKit

/// Workspace-wide text search. Wraps `rg` (preferred) or `grep` and streams
/// matches into a virtualized table. Picking a row opens the file in the
/// active editor column at the matched line.
@MainActor
final class EditorSearchPanel: NSObject {

    struct Result {
        let relativePath: String
        let line: Int
        let column: Int
        let text: String
    }

    private let searchWindow = SearchPanelWindow(
        size: NSSize(width: 720, height: 480), icon: "magnifyingglass", placeholder: "Search workspace…",
        tableInsets: (top: 46, bottom: 0)
    )

    private var results: [Result] = []
    private var workspaceCwd: String = ""
    private var onPick: ((_ absolutePath: String, _ line: Int) -> Void)?

    private var currentProcess: Process?
    private var searchDebounce: DispatchWorkItem?
    /// Bumped by every cancel: lines a superseded search still has in
    /// flight are dropped instead of joining the next one's results.
    private var searchGeneration = 0

    private static let maxResults = 500
    private static let minQueryLength = 2

    override init() {
        super.init()
        searchWindow.addLine(at: searchWindow.content.bounds.height - 45)
        searchWindow.field.delegate = self
        searchWindow.table.rowHeight = 38
        searchWindow.table.dataSource = self
        searchWindow.table.delegate = self
        searchWindow.table.target = self
        searchWindow.table.doubleAction = #selector(commitSelection)
    }

    /// Show the search panel over `window`, scoped to `workspaceCwd`. Calls
    /// `onPick` with absolute path + line number on selection.
    func show(
        relativeTo window: NSWindow,
        workspaceCwd: String,
        onPick: @escaping (String, Int) -> Void
    ) {
        // Shown again while open: the search under way belongs to the old query.
        cancelSearch()
        self.workspaceCwd = workspaceCwd
        self.onPick = onPick

        searchWindow.field.stringValue = ""
        results = []
        searchWindow.table.reloadData()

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
        cancelSearch()
        searchWindow.close()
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
        guard let result = results[safe: searchWindow.table.selectedRow] else { return }
        let abs = (workspaceCwd as NSString).appendingPathComponent(result.relativePath)
        dismiss()
        onPick?(abs, result.line)
    }

    // MARK: - Search

    private func scheduleSearch(query: String) {
        searchDebounce?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.runSearch(query: query)
        }
        searchDebounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: work)
    }

    private func cancelSearch() {
        searchGeneration += 1
        searchDebounce?.cancel()
        searchDebounce = nil
        if let p = currentProcess, p.isRunning {
            p.terminate()
        }
        currentProcess = nil
    }

    private func runSearch(query: String) {
        cancelSearch()
        results = []
        searchWindow.table.reloadData()

        guard query.count >= Self.minQueryLength else { return }

        let process = Process()
        // Never a pipe nobody reads: a search printing enough warnings
        // (unreadable directories, say) would fill it and stall.
        process.standardError = FileHandle.nullDevice
        process.currentDirectoryURL = URL(fileURLWithPath: workspaceCwd)

        let usesRipgrepJSON: Bool
        if let rg = Self.findRipgrep() {
            usesRipgrepJSON = true
            process.executableURL = URL(fileURLWithPath: rg)
            process.arguments = [
                "--json", "--smart-case",
                "--max-count", "100",
                "--max-filesize", "2M",
                "--", query, "."
            ]
        } else {
            usesRipgrepJSON = false
            process.executableURL = URL(fileURLWithPath: "/usr/bin/grep")
            process.arguments = [
                "-rIn", "--include=*", "--exclude-dir=.git", "--exclude-dir=node_modules",
                "--exclude-dir=.build", "--exclude-dir=DerivedData",
                "--", query, "."
            ]
        }

        let generation = searchGeneration
        do {
            try Self.run(process) { [weak self] line in
                let result = usesRipgrepJSON
                    ? Self.parseRipgrepJSONLine(line)
                    : Self.parseLine(line)
                guard let result else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.searchGeneration == generation else { return }
                    self.append(result)
                }
            }
            currentProcess = process
        } catch {
            NSLog("[EditorSearchPanel] failed to launch search: %@", error.localizedDescription)
        }
    }

    /// Runs `process` and calls `onLine` with each full line it prints, on a
    /// background queue, until its output closes. Not until it exits: a
    /// search can exit before its output is read, and stopping then lost
    /// every result now and then (an empty table on a slow CI runner).
    nonisolated static func run(_ process: Process, onLine: @escaping @Sendable (String) -> Void) throws {
        let pipe = Pipe()
        process.standardOutput = pipe
        // FileHandle.readabilityHandler is invoked serially on a private
        // dispatch queue; wrap the line buffer in a class so Swift 6 sees a
        // shared reference instead of treating the var capture as a data race.
        let buffer = LineBuffer()
        let handle = pipe.fileHandleForReading
        handle.readabilityHandler = { reader in
            let chunk = reader.availableData
            guard !chunk.isEmpty else {
                // End of output. Capturing `handle` kept the read end open
                // once the process and its pipe were released; this ends it.
                handle.readabilityHandler = nil
                return
            }
            buffer.drainLines(adding: chunk, onLine)
        }
        do {
            try process.run()
        } catch {
            handle.readabilityHandler = nil
            throw error
        }
    }

    private func append(_ result: Result) {
        guard results.count < Self.maxResults else { return }
        let wasEmpty = results.isEmpty
        results.append(result)
        searchWindow.table.reloadData()
        if wasEmpty {
            searchWindow.select(row: 0)
        }
    }

    /// Parses a single rg/grep output line in the format
    /// `path:line:[col:]matched-text`. Returns nil when the line doesn't fit
    /// the expected shape (e.g. context-only output from grep variants).
    /// Nonisolated so it can run on the readabilityHandler's background
    /// queue without bouncing through MainActor.
    nonisolated static func parseLine(_ line: String) -> Result? {
        // Split into max 4 parts — the matched text often contains colons.
        let parts = line.split(separator: ":", maxSplits: 3, omittingEmptySubsequences: false)
            .map(String.init)
        guard parts.count >= 3, let lineNum = Int(parts[1]) else { return nil }

        // ripgrep --column emits 4 fields: path, line, column, text.
        if parts.count == 4, let col = Int(parts[2]) {
            return Result(relativePath: normalizeRelativePath(parts[0]), line: lineNum, column: col, text: parts[3])
        }
        // Plain grep -n emits 3 fields: path, line, text. The text may have
        // contained a colon that got captured into the third element here.
        let text = parts[2]
        return Result(relativePath: normalizeRelativePath(parts[0]), line: lineNum, column: 1, text: text)
    }

    /// Parses one ripgrep `--json` JSON Lines message. Only `match` messages
    /// become visible results; begin/end/context/summary messages are ignored.
    nonisolated static func parseRipgrepJSONLine(_ line: String) -> Result? {
        guard let data = line.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["type"] as? String == "match",
              let payload = object["data"] as? [String: Any],
              let pathObject = payload["path"] as? [String: Any],
              let rawPath = pathObject["text"] as? String,
              let linesObject = payload["lines"] as? [String: Any]
        else { return nil }

        let lineNumber: Int
        if let n = payload["line_number"] as? Int {
            lineNumber = n
        } else if let n = payload["line_number"] as? NSNumber {
            lineNumber = n.intValue
        } else {
            return nil
        }

        var column = 1
        if let submatches = payload["submatches"] as? [[String: Any]],
           let first = submatches.first {
            if let start = first["start"] as? Int {
                column = start + 1
            } else if let start = first["start"] as? NSNumber {
                column = start.intValue + 1
            }
        }

        let text = linesObject["text"] as? String ?? ""
        return Result(
            relativePath: normalizeRelativePath(rawPath),
            line: lineNumber,
            column: column,
            text: text
        )
    }

    private nonisolated static func normalizeRelativePath(_ path: String) -> String {
        path.hasPrefix("./") ? String(path.dropFirst(2)) : path
    }

    private static func findRipgrep() -> String? {
        let candidates = [
            "/opt/homebrew/bin/rg",
            "/usr/local/bin/rg",
            "/usr/bin/rg"
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}

// MARK: - NSTextFieldDelegate

extension EditorSearchPanel: NSTextFieldDelegate {
    func controlTextDidChange(_ obj: Notification) {
        scheduleSearch(query: searchWindow.field.stringValue)
    }
}

// MARK: - Table data + delegate

extension EditorSearchPanel: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { results.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("EditorSearchCell")
        let cell = (tableView.makeView(withIdentifier: identifier, owner: nil) as? SearchResultCellView)
            ?? SearchResultCellView()
        cell.identifier = identifier
        cell.configure(result: results[row])
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        SearchResultRowView()
    }
}

private final class SearchResultCellView: NSTableCellView {
    private let pathLabel = NSTextField(labelWithString: "")
    private let lineLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        pathLabel.font = .systemFont(ofSize: 12, weight: .medium)
        pathLabel.textColor = NSColor.white.withAlphaComponent(0.85)
        pathLabel.lineBreakMode = .byTruncatingMiddle
        addSubview(pathLabel)
        lineLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        lineLabel.textColor = NSColor.white.withAlphaComponent(0.55)
        lineLabel.lineBreakMode = .byTruncatingTail
        addSubview(lineLabel)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        pathLabel.frame = NSRect(x: 16, y: 18, width: bounds.width - 24, height: 16)
        lineLabel.frame = NSRect(x: 16, y: 2, width: bounds.width - 24, height: 14)
    }

    func configure(result: EditorSearchPanel.Result) {
        pathLabel.stringValue = "\(result.relativePath):\(result.line)"
        lineLabel.stringValue = result.text.trimmingCharacters(in: .whitespaces)
    }
}

/// Serial line accumulator for the search subprocess's stdout. The
/// `FileHandle.readabilityHandler` queue invokes us serially, so unchecked
/// Sendable is safe here — we just need a class to satisfy Swift 6's
/// concurrency checker for the captured buffer.
private final class LineBuffer: @unchecked Sendable {
    private var data = Data()

    /// Appends `chunk` and invokes `handler` for every complete line drained
    /// from the buffer. Called on a single background queue per FileHandle.
    func drainLines(adding chunk: Data, _ handler: (String) -> Void) {
        data.append(chunk)
        while let nl = data.firstIndex(of: 0x0A) {
            let lineData = data.prefix(upTo: nl)
            data = Data(data.suffix(from: nl + 1))
            if let line = String(data: lineData, encoding: .utf8) {
                handler(line)
            }
        }
    }
}

final class SearchResultRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        if selectionHighlightStyle != .none {
            Theme.Color.accent.withAlphaComponent(0.18).setFill()
            let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 6, dy: 2), xRadius: 6, yRadius: 6)
            path.fill()
        }
    }
    override var isEmphasized: Bool { get { true } set {} }
}
