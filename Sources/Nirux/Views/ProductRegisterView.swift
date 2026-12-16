import AppKit

final class ProductRegisterView: NSView, NSSearchFieldDelegate {
    typealias Item = ProductRegister.Item
    struct Selection {
        var id: UUID?
        var query = ""
        var byPriority = false
        var pinned: Terminal?
        var drafts: [Terminal: String] = [:]
        var collapsed = false
    }

    struct Terminal: Hashable {
        let workspace: String
        let column: UUID
    }

    struct Session: Equatable {
        let title: String
        let terminal: Terminal?
        let agentColumns: Set<UUID>
        let question: SidebarMissionQuestion?
        let blocker: String?
        let pullRequest: PRInfo?
        let standing: Item.Evidence.Session
    }

    weak var shell: NiruxShellView?
    let space: WorkspaceProfile
    let origin: String?
    let store: ProductRegister.Store
    private(set) var register: ProductRegister
    var selection: Selection
    var selected: Item? { selection.id.flatMap(register.item) }
    private(set) var visible: [Item] = []
    private(set) var sessions: [String: Session] = [:]
    private(set) var day: Plan?
    var lookUps = LookUps()
    var linear = LinearSight()
    /// Why the last note of a pull request couldn't be saved.
    var unsaved: String?
    private var lastSize: NSSize = .zero
    var compactDetail = false
    let search = NSSearchField()
    let list = ProductScroll()
    let inspector = ProductScroll()
    let content = ProductPane()
    let terminalText = NSTextField(labelWithString: "")
    let prompt = NSTextField(string: "")
    var preview: Terminal?
    var reading: Terminal?
    var rowFrames: [UUID: NSRect] = [:]

    init(shell: NiruxShellView, space: WorkspaceProfile, store: ProductRegister.Store, selection: Selection) throws {
        self.shell = shell
        self.space = space
        self.origin = shell.activeWorkspace?.id
        self.store = store
        self.register = try store.load()
        self.selection = selection
        super.init(frame: shell.viewportRestFrame)
        wantsLayer = true
        layer?.backgroundColor = Theme.Color.canvas.cgColor
        setAccessibilityLabel("Product tasks")
        search.placeholderString = "Search tasks     /"
        search.setAccessibilityLabel("Search product tasks")
        search.stringValue = selection.query
        search.sendsSearchStringImmediately = true
        search.delegate = self
        terminalText.font = Theme.Font.code
        terminalText.maximumNumberOfLines = 4
        terminalText.lineBreakMode = .byClipping
        terminalText.textColor = Theme.Color.textPrimary
        prompt.font = Theme.Font.code
        prompt.placeholderString = "Message this agent"
        prompt.setAccessibilityLabel("Message the displayed agent")
        prompt.target = self
        prompt.action = #selector(sendPrompt)
        prompt.cell?.sendsActionOnEndEditing = false
        [content, search, list, inspector, terminalText, prompt].forEach { addSubview($0) }
        (linear.readings, linear.sync) = (LinearReadings(contentsOf: linearCopy), LinearSync(contentsOf: linearSyncFile))
        refreshSessions(force: true)
    }

    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func layout() {
        super.layout()
        if bounds.size != lastSize { render(reveal: true) }
    }

    func takeFocus() {
        guard let window, window.attachedSheet == nil, search.currentEditor() == nil, prompt.currentEditor() == nil else { return }
        window.makeFirstResponder(self)
    }

    func accept(_ saved: ProductRegister) {
        register = saved
        forgetAgreements()
    }

    func show(_ saved: ProductRegister, selecting id: UUID) {
        if linked(in: saved) != linked(in: register), lookUps.next != .distantFuture { lookUps.next = .distantPast }
        if saved.items.map(\.brief.linear) != register.items.map(\.brief.linear) { (linear.troubles, linear.next) = ([:], .distantPast) }
        if !linear.sync.teams.isEmpty, saved.items.map(\.stage) != register.items.map(\.stage) { linear.next = .distantPast }
        accept(saved)
        if let item = register.item(id), !item.matches(selection.query) {
            search.stringValue = ""
            selection.query = ""
        }
        selection.id = id
        compactDetail = true
        refreshSessions(force: true)
    }

    private func linked(in register: ProductRegister) -> Set<String> { Set(register.items.flatMap { $0.sessions.map(\.id) }) }

    func refreshSessions(force: Bool = false, snapshot: ProcessSnapshot = ProcessSnapshot()) {
        guard let shell, shell.activeProfileID == space.id else { return }
        let day = shell.dayPlans.reading(ofSpace: space.id)?.active
        let linked = linked(in: register)
        var current: [String: Session] = [:]
        for task in shell.workspaces where linked.contains(task.id) && task.profileID == space.id && !task.isClosing {
            let question = task.columns.lazy.compactMap { shell.requestsState.handedOff[$0.id] }
                .first { $0.workspaceID == task.id && !$0.question.isAnswered }?.question
            let columns = task.columns.filter { !$0.isClosing && $0.cloudOverlay == nil && $0.pty?.hasExited == false }
            let agents = columns.filter { $0.agentUUID != nil && $0.pty?.acceptsTypedPrompts(snapshot: snapshot) == true }
            let focused = task.columns[safe: task.focusedIndex]
            let target = columns.first { $0 === focused } ?? columns.first
            current[task.id] = Session(
                title: task.title, terminal: target.map { Terminal(workspace: task.id, column: $0.id) },
                agentColumns: Set(agents.map(\.id)), question: question, blocker: task.blocker, pullRequest: task.prInfo,
                standing: standing(of: task, question: question, snapshot: snapshot)
            )
        }
        if force || current != sessions || day != self.day {
            sessions = current
            self.day = day
            notePullRequests()
            rebuild(reveal: force)
        } else {
            readPreview()
        }
        lookUpPullRequests()
        readLinear()
    }

    /// An empty process table tells nothing of the agents: they stay as last read.
    private func standing(of task: WorkspaceState, question: SidebarMissionQuestion?, snapshot: ProcessSnapshot) -> Item.Evidence.Session {
        if let question { return .init(title: task.title, state: .needsUser(question: question.text)) }
        if snapshot.isEmpty, let last = sessions[task.id]?.standing { return last }
        return .init(title: task.title, agents: shell?.agentReadings(of: task, snapshot: snapshot) ?? [])
    }

    func waiting(_ item: Item) -> Bool {
        !item.isClosed && item.sessions.contains { sessions[$0.id]?.question != nil }
    }

    func group(_ item: Item) -> String {
        if item.isDropped { return "Dropped" }
        if selection.byPriority { return item.brief.priority.rawValue.capitalized }
        return reading(item).state == .needsUser ? "Yours" : item.stage.rawValue.capitalized
    }

    func rebuild(reveal: Bool = true) {
        let priorities = ProductRegister.Priority.allCases
        let stages: [Item.Stage] = [.proof, .build, .brief, .delivered]
        func rank(_ item: Item) -> Int {
            if item.isDropped { return .max }
            if selection.byPriority { return priorities.firstIndex(of: item.brief.priority) ?? priorities.count }
            if reading(item).state == .needsUser { return -1 }
            return stages.firstIndex(of: item.stage) ?? stages.count
        }
        visible = register.items.filter { $0.matches(selection.query) }.map { ($0, rank($0)) }.sorted { $0.1 < $1.1 }.map(\.0)
        if !visible.contains(where: { $0.id == selection.id }) { selection.id = visible.first?.id }
        render(reveal: reveal)
    }

    func select(_ id: UUID) {
        guard visible.contains(where: { $0.id == id }) else { return }
        selection.id = id
        compactDetail = true
        inspector.page.scroll(.zero)
        window?.makeFirstResponder(self)
        render(reveal: true)
    }

    func render(reveal: Bool = false) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        lastSize = bounds.size
        content.frame = bounds
        content.subviews = []
        let compact = bounds.width < 670
        let detail = selected != nil && (!compact || compactDetail)
        let split = detail && !compact ? floor(bounds.width - min(max(324, bounds.width * 0.41), 500)) : bounds.width
        let short = bounds.height < 500
        let bottom = bounds.height - (short ? 0 : 32)
        drawChrome(short: short, back: compact && detail)
        list.isHidden = compact && detail
        inspector.isHidden = !detail
        terminalText.isHidden = true
        if list.isHidden {
            prompt.isHidden = true
            setPreview(nil)
        } else {
            let y = drawTerminal(width: split, top: 98, short: short)
            drawList(width: split, top: y, bottom: bottom, reveal: reveal)
        }
        if detail, let selected {
            let x = compact ? 0 : split
            drawInspector(selected, x: x, width: bounds.width - x, bottom: bottom)
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        selection.query = search.stringValue
        compactDetail = false
        rebuild()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)) || selector == #selector(NSResponder.moveDown(_:)) {
            if let id = selection.id { select(id) }
            return true
        }
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            window?.makeFirstResponder(self)
            search.stringValue = ""
            controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
            return true
        }
        return false
    }

    override func cancelOperation(_ sender: Any?) {
        if bounds.width < 670 && compactDetail {
            compactDetail = false
            render(reveal: true)
        } else { shell?.dismissProduct() }
    }

    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return super.keyDown(with: event) }
        switch event.keyCode {
        case 53: return cancelOperation(nil)
        case 125, 126:
            guard let index = visible.firstIndex(where: { $0.id == selection.id }) else { return }
            let next = min(max(0, index + (event.keyCode == 125 ? 1 : -1)), visible.count - 1)
            select(visible[next].id)
            return
        default: break
        }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "/": window?.makeFirstResponder(search)
        case "n": edit(nil)
        case "s": toggleSort()
        case "p": if let selected { cyclePriority(selected) }
        case "a": if let selected { today(selected) }
        case "d": if let selected { delegate(selected) }
        case "v": if let selected { verify(selected) }
        case "t": if let preview { openTerminal(preview) }
        case "\r": if let id = selection.id { select(id) }
        default: super.keyDown(with: event)
        }
    }

    func toggleSort() {
        selection.byPriority.toggle()
        rebuild()
    }
}
