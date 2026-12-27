import AppKit

/// The Knowledge place: a space's bricks as piles, what waits for the user
/// on top (docs/design/knowledge-bricks.md, "Shown in Knowledge").
final class KnowledgeView: NSView, NSSearchFieldDelegate, ShellPlace {
    typealias Bricks = SpaceKnowledge.Bricks

    /// What is kept of the place while it is closed.
    @MainActor
    struct Selection {
        /// A brick, a proposal or a flag.
        var id: String?
        var query = ""
        var unfolded: Set<Fold> = []
        let undo = UndoManager()
    }

    enum Fold { case flags, retired }

    /// Where the last decision stands: written, then read again.
    private enum Deciding { case no, writing, reading }

    /// Where the arrows stop: a brick, or those folded behind a count.
    struct Stop {
        let ids: [String]
        let frame: NSRect
    }

    weak var shell: NiruxShellView?
    let space: WorkspaceProfile
    let origin: String?
    private(set) var selection: Selection {
        didSet { if selection.id != oldValue.id { inspector.page.scroll(.zero) } }
    }
    /// Nil until read.
    private(set) var bricks: Bricks?
    private var deciding = Deciding.no
    var stops: [Stop] = []
    private var reading: Task<Void, Never>?
    private var lastSize: NSSize = .zero
    private var showsDetail = false
    /// The selection the list was last scrolled to.
    private var scrolledTo: String?
    let search = NSSearchField()
    let list = ProductScroll()
    let inspector = ProductScroll()
    let content = ProductPane()

    init(shell: NiruxShellView, space: WorkspaceProfile, selection: Selection) {
        self.shell = shell
        self.space = space
        self.origin = shell.activeWorkspace?.id
        self.selection = selection
        super.init(frame: shell.viewportRestFrame)
        wantsLayer = true
        layer?.backgroundColor = Theme.Color.canvas.cgColor
        setAccessibilityLabel("Knowledge")
        search.placeholderString = "Search bricks     /"
        search.setAccessibilityLabel("Search bricks")
        search.stringValue = selection.query
        search.sendsSearchStringImmediately = true
        search.delegate = self
        [content, search, list, inspector].forEach { addSubview($0) }
        read()
    }

    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func layout() {
        super.layout()
        if bounds.size != lastSize { render() }
    }

    func takeFocus() {
        guard let window, window.attachedSheet == nil, search.currentEditor() == nil else { return }
        window.makeFirstResponder(self)
    }

    /// Reads the bricks again; a read under way is dropped for this one, what
    /// it was to select kept.
    func read(selecting id: String? = nil) {
        if let id { (selection.id, scrolledTo) = (id, nil) }
        reading?.cancel()
        let spaceID = space.id
        reading = Task { [weak self] in
            let bricks = await Task.detached(priority: .userInitiated) { SpaceKnowledge.bricks(spaceID: spaceID) }.value
            guard !Task.isCancelled else { return }
            self?.show(bricks ?? .empty)
        }
    }

    private func show(_ bricks: Bricks) {
        self.bricks = bricks
        if deciding == .reading { deciding = .no }
        if !bricks.knows(selection.id) { selection.id = bricks.first }
        render()
    }

    /// As the user asks for it by name: found whatever was searched.
    func reveal(_ id: String) {
        search.stringValue = ""
        selection.query = ""
        showsDetail = true
        window?.makeFirstResponder(self)
        read(selecting: id)
    }

    /// None other is taken until the last one shows.
    var isDeciding: Bool { deciding != .no }

    var selectedCard: Bricks.Card? { bricks.flatMap { bricks in selection.id.flatMap(bricks.card) } }

    func select(_ id: String, inDetail: Bool = true) {
        selection.id = id
        showsDetail = inDetail || showsDetail
        window?.makeFirstResponder(self)
        render()
    }

    func toggle(_ fold: Fold) {
        selection.unfolded.formSymmetricDifference([fold])
        render()
    }

    private var isCompact: Bool { bounds.width < 670 }
    /// Narrow, a brick is read over the piles.
    private var coversPiles: Bool { isCompact && showsDetail && selectedCard != nil }

    func render() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        // A button that has the keyboard is drawn again too, and loses it.
        let keyboard = window?.firstResponder as? NSView
        defer { if let keyboard, keyboard.window == nil { window?.makeFirstResponder(self) } }
        if bounds.size != lastSize { scrolledTo = nil }
        lastSize = bounds.size
        content.frame = bounds
        content.subviews = []
        let card = selectedCard
        let split = card != nil && !isCompact ? floor(bounds.width - min(max(300, bounds.width * 0.36), 420)) : bounds.width
        let isShort = bounds.height < 500
        let bottom = bounds.height - (isShort ? 0 : 32)
        content.header("Knowledge", back: coversPiles ? "Bricks" : "Close", search: search, right: bounds.width - 10) { [weak self] in
            self?.cancelOperation(nil)
        }
        if !isShort {
            content.footer(keys: ["↑ ↓ ← →   Browse"] + (isCompact && !coversPiles ? ["↩   Read"] : [])
                + ["V   Validate", "X   Dismiss", "⌘Z   Undo", "/   Search", "Esc   \(coversPiles ? "Back" : "Close")"])
        }
        list.isHidden = coversPiles
        inspector.isHidden = card == nil || isCompact && !coversPiles
        guard let bricks else { return }
        // Under a brick too: the arrows and the keys go by its stops.
        stops = drawList(bricks, width: split, bottom: bottom)
        let stop = stops.first { $0.ids.contains(selection.id ?? "") }
        if let stop, scrolledTo != selection.id { list.page.scrollToVisible(stop.frame.insetBy(dx: 0, dy: -Theme.Space.lg)) }
        scrolledTo = stop == nil ? nil : selection.id
        if !inspector.isHidden, let card {
            let x = isCompact ? 0 : split
            drawInspector(card, in: bricks, x: x, width: bounds.width - x, bottom: bottom)
        }
    }

    // MARK: Deciding

    /// The user's alone: no agent's tool reaches it.
    func decide(_ decision: NiruxShellView.BrickDecision, on card: Bricks.Card) {
        let spaceID = space.id
        change(card.id, done: decision.done(card.title)) { shell, completion in
            shell.decideBrick(decision, card.id, inSpace: spaceID, completion: completion)
        }
    }

    /// The user writes how a fact reads now: a brick of theirs replaces it.
    func askWhatChanged(_ id: String, _ brick: KnowledgeBrick) {
        guard !isDeciding, let shell else { return }
        var (sentence, problem) = (brick.sentence, String?.none)
        while true {
            let alert = NSAlert()
            alert.messageText = "What is true now about “\(brick.title)”?"
            alert.informativeText = problem ?? "A new brick replaces this one, with your words as its proof. Undo brings this one back."
            let form = ProductForm()
            let text = form.text("In one sentence", sentence)
            alert.accessoryView = form
            alert.addButton(withTitle: "Replace")
            alert.addButton(withTitle: "Cancel")
            alert.window.initialFirstResponder = text
            guard shell.runModal(alert) == .alertFirstButtonReturn else { return }
            sentence = text.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard sentence != brick.sentence else { return }
            let changed = KnowledgeBrick(
                sentence: sentence, subject: brick.subject, scope: brick.scope, proofs: [.written(day: LearnedRules.dayText(Date()))], replaces: id
            )
            problem = changed.problem
            guard problem == nil else { continue }
            let spaceID = space.id
            return change(id, done: "Replaced “\(brick.title)”") { shell, completion in
                shell.replaceFact(id, by: changed, inSpace: spaceID, completion: completion)
            }
        }
    }

    private func change(
        _ id: String, done: String,
        _ write: (NiruxShellView, @escaping @MainActor (Result<KnowledgeChange, any Error>) -> Void) -> Void
    ) {
        guard !isDeciding, let shell else { return }
        deciding = .writing
        render()
        takeFocus()
        let (undo, spaceID) = (selection.undo, space.id)
        write(shell) { [weak self, weak shell] result in
            guard let shell else { return }
            if case .success(let change) = result {
                undo.registerUndo(withTarget: shell) { shell in
                    MainActor.assumeIsolated { shell.undoKnowledge(change, of: id, inSpace: spaceID) }
                }
                undo.setActionName(done)
                // ⌘Z may have taken it back before the click.
                shell.presentUndo(done) { if undo.undoActionName == done { undo.undo() } }
            }
            self?.deciding = .reading
        }
    }

    /// What ⌘Z takes back.
    var decisions: UndoManager? { isDeciding ? nil : selection.undo }

    // MARK: Keyboard

    func controlTextDidChange(_ obj: Notification) {
        selection.query = search.stringValue
        showsDetail = false
        render()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.moveDown(_:)):
            if let first = stops.first?.ids.first { select(first) }
        case #selector(NSResponder.cancelOperation(_:)):
            window?.makeFirstResponder(self)
            search.stringValue = ""
            controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        default: return false
        }
        return true
    }

    override func cancelOperation(_ sender: Any?) {
        if coversPiles {
            (showsDetail, scrolledTo) = (false, nil)
            render()
        } else { shell?.dismissKnowledge() }
    }

    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return super.keyDown(with: event) }
        if event.keyCode == 53 { return cancelOperation(nil) }
        if let direction = Direction(keyCode: event.keyCode) {
            if let next = Self.next(from: selection.id, toward: direction, among: stops) { select(next, inDetail: false) }
            return
        }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "/": window?.makeFirstResponder(search)
        case "v": if !event.isARepeat { decideProposal(.validate) }
        case "x": if !event.isARepeat { decideProposal(.dismiss) }
        case "\r": if let id = selection.id { select(id) }
        default: super.keyDown(with: event)
        }
    }

    /// A key decides a proposal on screen only: never a brick that stands.
    private func decideProposal(_ decision: NiruxShellView.BrickDecision) {
        guard let card = selectedCard, card.isProposal, stops.contains(where: { $0.ids.contains(card.id) }) else { return }
        decide(decision, on: card)
    }

    enum Direction {
        case up, down, left, right

        init?(keyCode: UInt16) {
            switch keyCode {
            case 126: self = .up
            case 125: self = .down
            case 123: self = .left
            case 124: self = .right
            default: return nil
            }
        }
    }

    /// The nearest stop that way, one across the way counting double; ← and →
    /// go through the bricks of a fold first.
    static func next(from id: String?, toward direction: Direction, among stops: [Stop]) -> String? {
        guard let id, let here = stops.first(where: { $0.ids.contains(id) }), let place = here.ids.firstIndex(of: id) else {
            return stops.first?.ids.first
        }
        let step = direction == .right ? 1 : direction == .left ? -1 : 0
        if step != 0, let folded = here.ids[safe: place + step] { return folded }
        func distance(to frame: NSRect) -> CGFloat? {
            let from = here.frame
            let across = max(0, frame.minX - from.maxX, from.minX - frame.maxX)
            let along = max(0, frame.minY - from.maxY, from.minY - frame.maxY)
            return switch direction {
            case .up: frame.maxY <= from.minY ? along + 2 * across : nil
            case .down: frame.minY >= from.maxY ? along + 2 * across : nil
            case .left: frame.maxX <= from.minX ? across + 2 * along : nil
            case .right: frame.minX >= from.maxX ? across + 2 * along : nil
            }
        }
        return stops.compactMap { stop in distance(to: stop.frame).map { (stop, $0) } }.min { $0.1 < $1.1 }?.0.ids.first
    }
}

extension SpaceKnowledge.Bricks {
    static var empty: Self { .init(loaded: .init(), reach: [:], serves: true, now: 0, macOS: SpaceKnowledge.macOS) }

    /// What the inspector shows of an id.
    enum Card {
        case proposal(BrickProposal)
        case brick(id: String, KnowledgeBrick, BrickStatus)
        case flag(KnowledgeFlag)

        var id: String {
            switch self {
            case .proposal(let proposal): proposal.id
            case .brick(let id, _, _): id
            case .flag(let flag): flag.id
            }
        }

        var title: String {
            switch self {
            case .proposal(let proposal): proposal.brick.title
            case .brick(_, let brick, _): brick.title
            case .flag(let flag): flag.title
            }
        }

        var brick: KnowledgeBrick? {
            switch self {
            case .proposal(let proposal): proposal.brick
            case .brick(_, let brick, _): brick
            case .flag: nil
            }
        }

        var isProposal: Bool {
            if case .proposal = self { return true }
            return false
        }
    }

    func card(_ id: String) -> Card? {
        if let proposal = loaded.pending.first(where: { $0.id == id }) { return .proposal(proposal) }
        if let brick = loaded.bricks[id], let status = status(of: id) { return .brick(id: id, brick, status) }
        return flags.first { $0.id == id }.map(Card.flag)
    }

    func knows(_ id: String?) -> Bool { id.flatMap(card) != nil }

    var piles: [KnowledgePile] { loaded.piles(now: now, macOS: macOS) }
    var retired: [(id: String, brick: KnowledgeBrick)] { loaded.ordered.filter { loaded.state(of: $0.id).closedAt != nil }.reversed() }
    /// Those no brick's card tells.
    var looseFlags: [KnowledgeFlag] { flags.filter { $0.brick == nil } }

    /// What waits for the user, else the pile on top.
    var first: String? { loaded.pending.first?.id ?? piles.first?.id }
}

extension KnowledgeBrick {
    var title: String { subject.titled }
}

extension KnowledgeFlag {
    var title: String { about.titled }
}

private extension String {
    /// "keyDown" stays as written; "backing layer" starts with a capital.
    var titled: String { dropFirst().contains(where: \.isUppercase) ? self : prefix(1).uppercased() + dropFirst() }
}
