import AppKit

private extension NSTextField {
    /// Why a sheet can't go on, until something in it changes.
    static func problem() -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: "")
        label.isSelectable = true
        (label.font, label.textColor, label.isHidden) = (Theme.Font.caption, Theme.Color.error, true)
        return label
    }

    func tell(_ problem: String?) { (stringValue, isHidden) = (problem ?? "", problem == nil) }
}

/// One agent in a sheet: its face, drawn from its name as it is typed, its
/// name, its role and its CLI.
@MainActor
final class SquadSeatRow: NSStackView, NSTextFieldDelegate {
    var onChange: () -> Void = {}
    var onRemove: (() -> Void)? { didSet { remove.isHidden = onRemove == nil } }

    let name = NSTextField()
    let role = NSTextField()
    let agent = NSPopUpButton()
    /// Its CLI and model as given: the model goes with that CLI alone.
    private let given: TaskAgentSelection
    private let candidates: [SquadCandidate]?
    var selectedAgent: CodingAgent? {
        candidates == nil ? SquadTools.agents[safe: agent.indexOfSelectedItem] : candidate?.agent
    }
    var candidate: SquadCandidate? { candidates?[safe: agent.indexOfSelectedItem - 1] }
    private let faceHost = NSView()
    private lazy var remove = ColumnHeaderButton(symbol: "minus.circle", toolTip: "Remove")

    init(_ seat: SquadSeat, defaultAgent: CodingAgent, existing: [SquadCandidate]? = nil) {
        candidates = existing
        given = TaskAgentSelection(agent: seat.agent ?? defaultAgent, model: seat.model)
        super.init(frame: .zero)
        name.stringValue = seat.name
        role.stringValue = seat.role
        (name.placeholderString, role.placeholderString) = ("Name", "What it does")
        (name.font, role.font) = (Theme.Font.bodyEmphasized, Theme.Font.body)
        for field in [name, role] {
            field.delegate = self
            field.cell?.isScrollable = true
            field.cell?.usesSingleLineMode = true
        }
        name.setAccessibilityLabel("Name")
        role.setAccessibilityLabel("Role")
        if let existing {
            agent.addItem(withTitle: seat.keptID == nil ? "Select agent…" : "Unavailable")
            for candidate in existing {
                agent.menu?.addItem(withTitle: candidate.label, action: nil, keyEquivalent: "")
            }
            if let index = existing.firstIndex(where: { $0.id == seat.keptID }) {
                agent.selectItem(at: index + 1)
                agent.toolTip = existing[index].label
            }
        } else {
            for choice in SquadTools.agents {
                agent.addItem(withTitle: choice == given.agent ? given.label : choice.productName)
                agent.lastItem?.representedObject = choice.rawValue
            }
            agent.selectItem(at: SquadTools.agents.firstIndex(of: given.agent) ?? 0)
        }
        agent.controlSize = .small
        agent.font = Theme.Font.caption
        agent.setAccessibilityLabel("Agent")
        (agent.target, agent.action) = (self, #selector(agentChosen))
        remove.target = self
        remove.action = #selector(removePressed)
        remove.isHidden = true
        spacing = Theme.Space.sm
        [faceHost, name, role, agent, remove].forEach(addArrangedSubview)
        NSLayoutConstraint.activate([
            faceHost.widthAnchor.constraint(equalToConstant: 26), faceHost.heightAnchor.constraint(equalToConstant: 26),
            name.widthAnchor.constraint(equalToConstant: 92), agent.widthAnchor.constraint(equalToConstant: existing == nil ? 118 : 176),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Nil while its name or its role is missing.
    var seat: SquadSeat? {
        guard let name = AgentText.clean(name.stringValue, maxLength: SquadTools.maxNameLength),
              let role = AgentText.clean(role.stringValue, maxLength: SquadTools.maxRoleLength) else { return nil }
        if candidates != nil { return candidate.map { SquadSeat(name: name, role: role, keptID: $0.id) } }
        let chosen = selectedAgent
        return SquadSeat(name: name, role: role, agent: chosen, model: chosen == given.agent ? given.model : nil)
    }

    /// Its face, apart from `taken`.
    func showFace(apartFrom taken: [AgentCharacter]) -> AgentCharacter {
        let character = candidate?.character ?? AgentCharacter.drawn(from: name.stringValue, apartFrom: taken)
        faceHost.subviews.forEach { $0.removeFromSuperview() }
        faceHost.addSubview(AgentCharacterView(.agent(character), state: .idle, side: 26, moves: false))
        return character
    }

    func controlTextDidChange(_ notification: Notification) { onChange() }
    @objc private func agentChosen() {
        if let candidate {
            name.stringValue = AgentText.clean(candidate.title, maxLength: SquadTools.maxNameLength) ?? ""
            agent.toolTip = candidate.label
        }
        onChange()
    }
    @objc private func removePressed() { onRemove?() }
}

/// New Squad…: what its agents share, where they work and who they are.
/// Nirux suggests, the user changes it all.
@MainActor
final class NewSquadSheet: NSPanel, NSTextFieldDelegate, NSTextViewDelegate {
    struct Choice: Equatable {
        var shares: String
        var brief: String
        var seats: [SquadSeat]
        /// Nil: a new folder.
        var repository: NewTaskPanel.Repository?
    }

    let recovery: SquadRecoveryMenu
    var onCreate: (Choice) -> Void = { _ in }

    let shares = NSTextField()
    let brief = NSTextView()
    let place = NSPopUpButton()
    private(set) var rows: [SquadSeatRow] = []
    private let list = NSStackView()
    private let repositories: [NewTaskPanel.Repository]
    private let defaultAgent: CodingAgent
    private let candidates: [SquadCandidate]
    private var otherRows: [SquadSeatRow] = []
    private lazy var whereLabel = heading("Where?")
    private(set) lazy var source = NSSegmentedControl(
        labels: ["New agents", "Existing agents"], trackingMode: .selectOne, target: self, action: #selector(changeSource)
    )
    private var existing: Bool { source.selectedSegment == 1 }
    private lazy var create = NSButton.sheetButton("Create Squad", target: self, action: #selector(createPressed), key: "\r")
    let problem = NSTextField.problem()
    private let note = NSTextField(
        wrappingLabelWithString: "They talk to each other without asking you. Nirux tells them to ask you before they publish, pay or send."
    )
    private lazy var more = NiruxButton(title: "Add an Agent", kind: .secondary, target: self, action: #selector(addRow))

    let proposed = NSTextField(labelWithString: "")

    init(_ choice: Choice, repositories: [NewTaskPanel.Repository], defaultAgent: CodingAgent, candidates: [SquadCandidate] = [], requestedBy: String? = nil,
         unavailable: [SquadChoices.Unavailable] = [], selectingExisting: Bool = false) {
        recovery = SquadRecoveryMenu(unavailable)
        self.candidates = candidates
        (self.repositories, self.defaultAgent) = (repositories, defaultAgent)
        super.init(contentRect: NSRect(x: 0, y: 0, width: 540, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        appearance = Theme.appearance
        backgroundColor = Theme.Color.base
        proposed.isHidden = requestedBy == nil
        proposed.stringValue = requestedBy.map { "Requested by \($0)" } ?? ""
        proposed.toolTip = proposed.stringValue
        proposed.lineBreakMode = .byTruncatingMiddle
        shares.stringValue = choice.shares
        shares.placeholderString = "Online shop"
        shares.delegate = self
        shares.setAccessibilityLabel("What they share")
        brief.string = choice.brief
        brief.font = Theme.Font.body
        brief.delegate = self
        brief.keepTextAsTyped()
        brief.textContainerInset = NSSize(width: 2, height: 6)
        brief.setAccessibilityLabel("What they do")
        // One item each: `addItems(withTitles:)` would merge two repositories of the same name.
        for title in repositories.map(\.name) + ["New Folder"] { place.menu?.addItem(withTitle: title, action: nil, keyEquivalent: "") }
        place.selectItem(at: choice.repository.flatMap(repositories.firstIndex) ?? repositories.count)
        place.setAccessibilityLabel("Where they work")
        (place.target, place.action) = (self, #selector(placeChosen))
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = Theme.Space.xs
        source.selectedSegment = selectingExisting || choice.seats.first?.keptID != nil ? 1 : 0
        contentView = makeContent()
        choice.seats.forEach(insert)
        check()
    }

    // MARK: Values

    var choice: Choice? {
        guard let shares = AgentText.clean(shares.stringValue, maxLength: LeadTools.maxTitleLength), !brief.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        let seats = rows.compactMap(\.seat)
        guard seats.count == rows.count, Squad.sizes.contains(seats.count), Squad.problem(withNames: seats.map(\.name)) == nil else { return nil }
        if existing {
            guard SquadTools.problemWithKept(seats, brief: brief.string) == nil,
                  Set(rows.compactMap { $0.candidate?.kept.workspaceID }).count == seats.count else { return nil }
        }
        return Choice(shares: shares, brief: brief.string, seats: seats, repository: existing ? nil : repositories[safe: place.indexOfSelectedItem])
    }

    private func insert(_ seat: SquadSeat) {
        let row = SquadSeatRow(seat, defaultAgent: defaultAgent, existing: existing ? candidates : nil)
        row.onChange = { [weak self] in self?.check() }
        row.onRemove = { [weak self, weak row] in
            guard let self, let row else { return }
            self.rows.removeAll { $0 === row }
            row.removeFromSuperview()
            self.check()
        }
        append(row)
    }

    private func append(_ row: SquadSeatRow) {
        rows.append(row)
        list.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
    }

    private func check() {
        problem.tell(nil)
        recovery.isHidden = !existing || recovery.numberOfItems < 2
        whereLabel.isHidden = existing
        place.isHidden = existing
        more.title = existing ? "Add Existing Agent" : "Add an Agent"
        if existing {
            note.stringValue = candidates.isEmpty ? "No available kept agents. " + SquadTools.unavailable
                : "Every member can read the brief and all messages. Joining can start paid turns. Private chats stay separate."
            let picked = rows.compactMap { $0.candidate?.kept.workspaceID }
            if Set(picked).count < picked.count {
                problem.tell("Choose each kept agent once.")
            } else if brief.string.unicodeScalars.count > Squad.maxUserTextLength {
                problem.tell("Shorten the shared brief to \(Squad.maxUserTextLength) characters.")
            }
        } else {
            note.stringValue = "They talk to each other without asking you. Nirux tells them to ask you before they publish, pay or send."
        }
        if rows.contains(where: { $0.selectedAgent == .agy }) { note.stringValue += SquadTools.agySetup }
        _ = rows.reduce(into: [AgentCharacter]()) { $0.append($1.showFace(apartFrom: $0)) }
        more.isEnabled = rows.count < min(Squad.sizes.upperBound, existing ? candidates.count : Squad.sizes.upperBound)
        create.isEnabled = choice != nil
        create.toolTip = choice == nil ? "Say what they share and do, and give each agent a name of its own and a role." : nil
    }

    @objc private func changeSource() {
        let saved = otherRows
        otherRows = rows
        rows.forEach { $0.removeFromSuperview() }
        rows = []
        if !saved.isEmpty { saved.forEach(append) }
        else if existing { for _ in 0..<Squad.sizes.lowerBound { insert(SquadSeat(name: "", role: "")) } }
        else { SquadTools.suggested.forEach(insert) }
        check()
    }

    @objc func addRow() {
        insert(SquadSeat(name: "", role: ""))
        check()
        makeFirstResponder(existing ? rows.last?.agent : rows.last?.name)
    }

    @objc private func placeChosen() { check() }

    @objc func createPressed() {
        guard let choice else { return }
        problem.tell(nil)
        create.isEnabled = false
        onCreate(choice)
    }

    /// Stays open, with what was typed, and says why.
    func refuse(_ why: String) {
        check()
        problem.tell(why)
    }

    @objc private func cancelPressed() { closeSheet() }
    override func cancelOperation(_ sender: Any?) { closeSheet() }

    func controlTextDidChange(_ notification: Notification) { check() }
    func textDidChange(_ notification: Notification) { check() }

    // MARK: Views

    private func heading(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = Theme.Font.title
        return label
    }

    private func makeContent() -> NSView {
        let scroll = NSScrollView()
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        scroll.documentView = brief
        brief.isVerticallyResizable = true
        brief.autoresizingMask = [.width]
        brief.textContainer?.widthTracksTextView = true
        note.font = Theme.Font.caption
        note.textColor = Theme.Color.textSecondary
        note.isSelectable = true
        let cancel = NSButton.sheetButton("Cancel", target: self, action: #selector(cancelPressed), key: "\u{1b}")
        let foot = NSStackView(views: [NSView(), cancel, create])
        let stack = NSStackView(views: [
            proposed, heading("What do they share?"), shares, heading("What do they do?"), scroll, source, whereLabel, place,
            heading("Who is in it?"), list, NSStackView(views: [more, recovery]), note, problem, foot,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = Theme.Space.sm
        stack.edgeInsets = NSEdgeInsets(top: Theme.Space.lg, left: Theme.Space.xl, bottom: Theme.Space.lg, right: Theme.Space.xl)
        for view in [shares, scroll, place, foot] as [NSView] { stack.setCustomSpacing(Theme.Space.lg, after: view) }
        let width = -Theme.Space.xl * 2
        NSLayoutConstraint.activate([
            stack.widthAnchor.constraint(equalToConstant: 540),
            scroll.heightAnchor.constraint(equalToConstant: 84),
        ] + [proposed, shares, scroll, list, note, problem, foot].map { $0.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: width) })
        return stack
    }
}

/// Add an Agent…, to a squad at work.
@MainActor
final class SquadAgentSheet: NSPanel {
    let recovery: SquadRecoveryMenu
    var onAdd: (SquadSeat) -> Void = { _ in }

    let row: SquadSeatRow
    private let squad: Squad
    private let note = NSTextField(wrappingLabelWithString: SquadTools.agySetup)
    private lazy var add = NSButton.sheetButton("Add", target: self, action: #selector(addPressed), key: "\r")
    private let problem = NSTextField.problem()

    init(squad: Squad, defaultAgent: CodingAgent, existing: [SquadCandidate]? = nil,
         unavailable: [SquadChoices.Unavailable] = [], selecting: SquadSeat? = nil) {
        recovery = SquadRecoveryMenu(unavailable)
        self.squad = squad
        row = SquadSeatRow(selecting ?? SquadSeat(name: "", role: ""), defaultAgent: defaultAgent, existing: existing)
        super.init(contentRect: NSRect(x: 0, y: 0, width: 540, height: 120), styleMask: [.titled], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        appearance = Theme.appearance
        backgroundColor = Theme.Color.base
        let title = NSTextField(labelWithString: "Who joins “\(squad.shares)”?")
        title.font = Theme.Font.title
        let foot = NSStackView(views: [
            NSView(), NSButton.sheetButton("Cancel", target: self, action: #selector(cancelPressed), key: "\u{1b}"), add,
        ])
        note.font = Theme.Font.caption
        note.isSelectable = true
        let stack = NSStackView(views: [title, row, recovery, note, problem, foot])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = Theme.Space.lg
        stack.edgeInsets = NSEdgeInsets(top: Theme.Space.lg, left: Theme.Space.xl, bottom: Theme.Space.lg, right: Theme.Space.xl)
        NSLayoutConstraint.activate(
            [stack.widthAnchor.constraint(equalToConstant: 540)]
                + [row, note, problem, foot].map { $0.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -Theme.Space.xl * 2) }
        )
        contentView = stack
        row.onChange = { [weak self] in self?.check() }
        check()
    }

    /// Only a returning member can take its old name.
    var seat: SquadSeat? {
        guard let seat = row.seat else { return nil }
        if let candidate = row.candidate {
            return squad.canJoin(candidate.kept, agentUUID: candidate.agentUUID, name: seat.name) ? seat : nil
        }
        return Squad.problem(withNames: squad.members.map(\.name) + [seat.name]) == nil ? seat : nil
    }

    private func check() {
        problem.tell(nil)
        note.isHidden = row.selectedAgent != .agy && row.candidate == nil
        note.stringValue = (row.candidate == nil ? "" : "The shared brief can start a paid turn. All members can read the thread.")
            + (row.selectedAgent == .agy ? SquadTools.agySetup : "")
        _ = row.showFace(apartFrom: squad.members.map(\.character))
        add.isEnabled = seat != nil
    }

    @objc func addPressed() {
        guard let seat else { return }
        problem.tell(nil)
        add.isEnabled = false
        onAdd(seat)
    }

    /// Stays open and says why.
    func refuse(_ why: String) {
        check()
        problem.tell(why)
    }

    @objc private func cancelPressed() { closeSheet() }
    override func cancelOperation(_ sender: Any?) { closeSheet() }
}

final class SquadRecoveryMenu: NSPopUpButton {
    var onCopy: ((SquadChoices.Unavailable) -> Void)?

    init(_ entries: [SquadChoices.Unavailable]) {
        super.init(frame: .zero, pullsDown: true)
        controlSize = .small
        let label = "Unavailable (\(entries.count))"
        addItem(withTitle: label)
        setAccessibilityLabel(label)
        isHidden = entries.isEmpty
        menu?.autoenablesItems = false
        for entry in entries {
            let item = NSMenuItem(title: entry.title, action: nil, keyEquivalent: "")
            item.isEnabled = false
            if #available(macOS 14.4, *) { item.subtitle = entry.reason }
            else { item.title += " · " + entry.reason }
            item.setAccessibilityLabel("\(entry.title), \(entry.reason)")
            menu?.addItem(item)
            if entry.resumeAgy != nil {
                menu?.addClosureItem(title: "Copy Resume Command for \(entry.title)") { [weak self] in self?.onCopy?(entry) }
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}
