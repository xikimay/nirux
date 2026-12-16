import AppKit

/// Space Settings › Defaults (docs/design/projects.md, section 5): the agent its
/// tasks preselect, the agent launch modes, the pull request
/// follow-up (docs/design/pr-follow-up.md), whether its tasks manage spaces
/// (SpaceToolCaller), and environment variables for new shells. Each
/// change is written at once (SpaceDefaultsStore); a variable list with a
/// problem isn't, until it's fixed. A launch takes an explicit choice
/// first, then these, then Settings.
@MainActor
final class SpaceSettingsDefaultsPane: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    struct Actions {
        /// Writes the defaults: what the file holds now, or why it failed.
        var save: @MainActor (SpaceDefaults, SpaceDefaultsStore.Loaded) -> Result<SpaceDefaultsStore.Loaded, SpaceDefaultsStore.SaveError> = {
            _, loaded in .success(loaded)
        }
        /// Reads the file again (after a failed save).
        var reload: @MainActor () -> SpaceDefaultsStore.Loaded = { SpaceDefaultsStore.Loaded(defaults: SpaceDefaults(), status: .missing) }
        /// Settings' modes, which "Same as Settings" stands for.
        var settingsClaudeMode: @MainActor () -> ClaudeLaunchMode = { .default }
        var settingsCodexMode: @MainActor () -> CodexLaunchMode = { .default }
        var settingsAgyMode: @MainActor () -> AgyLaunchMode = { .auto }
        /// Why tasks shown in Nirux Cloud can't reach the server.
        var cloudProblem: @MainActor () async -> String? = { nil }
        var conversation: @MainActor () -> String? = { nil }
        var withdrawing: @MainActor () -> URL? = { nil }
        var shareConversation: @MainActor (URL) async -> String? = { _ in nil }
        var stopConversation: @MainActor () -> Void = {}
        var cloudServer: @MainActor () -> URL? = { nil }
        /// Settings › Nirux Cloud, "Show all my spaces": on, this space's
        /// switch stays on.
        var showsAllSpaces: @MainActor () -> Bool = { false }
    }

    static let width: CGFloat = 680
    private static let insets = NSEdgeInsets(top: 20, left: 28, bottom: 24, right: 28)
    private static var contentWidth: CGFloat { width - insets.left - insets.right }
    /// "Same as Settings" in the mode pop-ups.
    static let settingsChoice = ""

    let view = NSView()
    let agentPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let claudePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let budgetPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let codexPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let agyPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let followUpSwitch = NSSwitch()
    let relaunchSwitch = NSSwitch()
    let manageSpacesSwitch = NSSwitch()
    let modelsSwitch = NSSwitch()
    let knowledgeSwitch = NSSwitch()
    let cloudSwitch = NSSwitch()
    let profilesSwitch = NSSwitch()
    let leadProfileSwitch = NSSwitch()
    let conversationSwitch = NSSwitch()
    private let conversationScope = NSTextField(wrappingLabelWithString: "")
    private var choosingPhone: Task<Void, Never>?
    private let leadScope = NSTextField(wrappingLabelWithString: "")
    private var leadServer: URL?
    let tableView = NSTableView()
    let addButton = NSButton(title: "Add Variable", target: nil, action: nil)
    let removeButton = NSButton(title: "Remove", target: nil, action: nil)
    let problemsLabel = NSTextField(wrappingLabelWithString: "")
    let warningsLabel = NSTextField(wrappingLabelWithString: "")
    let bannerLabel = NSTextField(wrappingLabelWithString: "")
    private(set) var cloudProblemRead: Task<Void, Never>?
    let cloudProblemLabel = NSTextField(wrappingLabelWithString: "")

    let spaceID: String
    private(set) var loaded: SpaceDefaultsStore.Loaded
    /// The variables as listed, typed ones included.
    private(set) var rows: [SpaceDefaults.EnvironmentVariable]
    var actions: Actions

    init(spaceID: String, loaded: SpaceDefaultsStore.Loaded, actions: Actions) {
        self.spaceID = spaceID
        self.loaded = loaded
        self.rows = loaded.defaults.environment
        self.actions = actions
        super.init()
        build()
        show(loaded)
    }

    /// Shows what the file holds, dropping typed variables.
    func show(_ loaded: SpaceDefaultsStore.Loaded, message: String? = nil) {
        self.loaded = loaded
        rows = loaded.defaults.environment
        fillPopups()
        tableView.reloadData()
        let writable = loaded.isWritable
        for control in [agentPopup, claudePopup, codexPopup, agyPopup, budgetPopup, followUpSwitch, relaunchSwitch, manageSpacesSwitch, modelsSwitch, knowledgeSwitch, cloudSwitch, addButton, tableView]
            as [NSControl] {
            control.isEnabled = writable
        }
        followUpSwitch.state = loaded.defaults.followsUpPullRequests ? .on : .off
        relaunchSwitch.state = loaded.defaults.resumesWorkOnRelaunch ? .on : .off
        manageSpacesSwitch.state = loaded.defaults.tasksCanManageSpaces(inSpace: spaceID) ? .on : .off
        modelsSwitch.state = loaded.defaults.splitsClaudeModels ? .on : .off
        knowledgeSwitch.state = loaded.defaults.servesKnowledge ? .on : .off
        refreshCloudSwitch()
        updateRemoveButton()
        let banner = message ?? loaded.problem
        bannerLabel.stringValue = banner?.asWarning ?? ""
        bannerLabel.isHidden = banner == nil
        showProblems()
    }

    func refreshCloudSwitch() {
        let everySpace = actions.showsAllSpaces()
        cloudSwitch.state = everySpace || loaded.defaults.showsTasksInCloud ? .on : .off
        cloudSwitch.isEnabled = loaded.isWritable && !everySpace
        cloudSwitch.toolTip = everySpace ? "On for every space: Settings › Nirux Cloud › Show all my spaces" : nil
        profilesSwitch.isEnabled = loaded.isWritable && cloudSwitch.state == .on
        profilesSwitch.state = cloudSwitch.state == .on && loaded.defaults.cloudAgentProfiles == true ? .on : .off
        let current = actions.cloudServer()
        if leadServer != current { cancelChoice() }
        leadServer = current
        let consent = leadServer.map { CloudPresence.leadID(spaceID: spaceID, server: $0) }
        let allowed = consent != nil && loaded.defaults.cloudLeadProfileID == consent
        leadProfileSwitch.state = allowed ? .on : .off
        leadProfileSwitch.isEnabled = loaded.isWritable && NiruxShellView.spaceCanHaveLead(spaceID)
            && (allowed || (cloudSwitch.state == .on && leadServer != nil))
        leadScope.stringValue = leadServer.map { "Paired iPhones on \(CloudSettingsPane.name($0))" } ?? "Connect a server in Settings › Nirux Cloud."
        if allowed && cloudSwitch.state == .off { leadScope.stringValue += " · Paused while space sharing is off" }
        refreshConversation()
        refreshCloudProblem()
    }

    func refreshConversation() {
        let active = actions.conversation()
        let waiting = actions.withdrawing()
        conversationSwitch.state = active != nil ? .on : .off
        conversationSwitch.isEnabled = active != nil || (waiting == nil && choosingPhone == nil && loaded.isRead && loaded.isWritable
            && loaded.defaults.hasTeam && leadServer != nil)
        let server = leadServer.map { CloudSettingsPane.name($0) } ?? "Connect a server in Settings › Nirux Cloud."
        let sharing = active ?? (choosingPhone != nil ? "Checking sharing with the server…" : server)
        if let waiting {
            let name = CloudSettingsPane.name(waiting)
            conversationScope.stringValue = sharing + "\nWaiting for \(name) to confirm removal of the earlier thread."
        } else {
            conversationScope.stringValue = sharing
        }
    }

    private func cancelChoice() {
        choosingPhone?.cancel()
        choosingPhone = nil
    }

    @objc func conversationChanged(_ sender: NSSwitch) {
        cancelChoice()
        guard sender.state == .on else {
            actions.stopConversation()
            return refreshConversation()
        }
        guard sender.isEnabled, let server = leadServer, server == actions.cloudServer() else { return refreshCloudSwitch() }
        choosingPhone = Task { [weak self, share = actions.shareConversation] in
            let problem = await share(server)
            guard !Task.isCancelled, let self else { return }
            choosingPhone = nil
            refreshConversation()
            if let problem { conversationScope.stringValue = problem.asWarning }
        }
        refreshConversation()
    }

    private func refreshCloudProblem() {
        cloudProblemRead?.cancel()
        cloudProblemRead = nil
        cloudProblemLabel.isHidden = true
        if cloudSwitch.state == .on {
            cloudProblemRead = Task { [weak self, read = actions.cloudProblem] in
                let problem = await read()
                guard let self, !Task.isCancelled else { return }
                cloudProblemLabel.stringValue = problem?.asWarning ?? ""
                cloudProblemLabel.isHidden = problem == nil
                cloudProblemRead = nil
            }
        }
    }

    // MARK: - Pop-ups

    private func fillPopups() {
        let defaults = loaded.defaults
        agentPopup.removeAllItems()
        for agent in CodingAgent.launchable {
            agentPopup.addItem(withTitle: agent.productName)
            agentPopup.lastItem?.representedObject = agent.rawValue
        }
        SettingsForm.select(defaults.taskAgent.rawValue, in: agentPopup)

        fill(claudePopup, settings: Self.shortName(actions.settingsClaudeMode().displayName),
             modes: ClaudeLaunchMode.choices(keeping: defaults.claudeLaunchMode).map { ($0.rawValue, $0.displayName) },
             selected: defaults.claudeLaunchMode?.rawValue)
        fill(codexPopup, settings: Self.shortName(actions.settingsCodexMode().displayName),
             modes: CodexLaunchMode.allCases.map { ($0.rawValue, $0.displayName) },
             selected: defaults.codexLaunchMode?.rawValue)
        budgetPopup.removeAllItems()
        let budget = defaults.taskBudget ?? SpaceDefaults.defaultTaskBudget
        for value in Set(SpaceDefaults.taskBudgetChoices + [budget]).sorted() {
            let title = value == 0 ? "Off" : UsageText.tokens(value) + (value == SpaceDefaults.defaultTaskBudget ? " (default)" : "")
            budgetPopup.addItem(withTitle: title)
            budgetPopup.lastItem?.representedObject = value
        }
        budgetPopup.selectItem(at: budgetPopup.indexOfItem(withRepresentedObject: budget))
        fill(agyPopup, settings: Self.shortName(actions.settingsAgyMode().displayName),
             modes: AgyLaunchMode.allCases.map { ($0.rawValue, $0.displayName) },
             selected: defaults.agyLaunchMode?.rawValue)
    }

    private func fill(_ popup: NSPopUpButton, settings: String, modes: [(String, String)], selected: String?) {
        popup.removeAllItems()
        let first = NSMenuItem(title: "Same as Settings (\(settings))", action: nil, keyEquivalent: "")
        first.representedObject = Self.settingsChoice
        popup.menu?.addItem(first)
        popup.menu?.addItem(.separator())
        for (raw, title) in modes {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.representedObject = raw
            popup.menu?.addItem(item)
        }
        SettingsForm.select(selected ?? Self.settingsChoice, in: popup)
    }

    /// "Accept edits (edits and …)" reads "Accept edits".
    static func shortName(_ displayName: String) -> String {
        displayName.components(separatedBy: " (").first ?? displayName
    }

    @objc func agentChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let agent = CodingAgent(launchable: raw)
        else { return }
        var defaults = loaded.defaults
        defaults.agent = agent
        guard defaults != loaded.defaults else { return }
        write(defaults)
    }

    @objc func claudeModeChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String else { return }
        var defaults = loaded.defaults
        defaults.claudeLaunchMode = ClaudeLaunchMode(rawValue: raw)
        guard defaults != loaded.defaults else { return }
        write(defaults)
    }

    @objc func codexModeChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String else { return }
        var defaults = loaded.defaults
        defaults.codexLaunchMode = CodexLaunchMode(rawValue: raw)
        guard defaults != loaded.defaults else { return }
        write(defaults)
    }

    @objc func budgetChanged(_ sender: NSPopUpButton) {
        guard let value = sender.selectedItem?.representedObject as? Int else { return }
        var defaults = loaded.defaults
        // The default is written as nothing.
        defaults.taskBudget = value == SpaceDefaults.defaultTaskBudget ? nil : value
        guard defaults != loaded.defaults else { return }
        write(defaults)
    }

    @objc func agyModeChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String else { return }
        var defaults = loaded.defaults
        defaults.agyLaunchMode = AgyLaunchMode(rawValue: raw)
        guard defaults != loaded.defaults else { return }
        write(defaults)
    }

    @objc func relaunchChanged(_ sender: NSSwitch) {
        var defaults = loaded.defaults
        // On is the default: nothing is written for it.
        defaults.resumeWorkOnRelaunch = sender.state == .on ? nil : false
        guard defaults != loaded.defaults else { return }
        write(defaults)
    }

    @objc func followUpChanged(_ sender: NSSwitch) {
        var defaults = loaded.defaults
        // On is the default: nothing is written for it.
        defaults.prFollowUp = sender.state == .on ? nil : false
        guard defaults != loaded.defaults else { return }
        write(defaults)
    }

    @objc func modelsChanged(_ sender: NSSwitch) {
        var defaults = loaded.defaults
        // On is the default: nothing is written for it.
        defaults.claudeModelSplit = sender.state == .on ? nil : false
        guard defaults != loaded.defaults else { return }
        write(defaults)
    }

    @objc func knowledgeChanged(_ sender: NSSwitch) {
        var defaults = loaded.defaults
        // On is the default: nothing is written for it.
        defaults.knowledgeBricks = sender.state == .on ? nil : false
        guard defaults != loaded.defaults else { return }
        write(defaults)
    }

    @objc func cloudChanged(_ sender: NSSwitch) {
        var defaults = loaded.defaults
        // Off is the default: nothing is written for it.
        defaults.cloudJournal = sender.state == .on ? true : nil
        if sender.state == .off {
            defaults.cloudAgentProfiles = nil
            defaults.cloudLeadProfileID = nil
        }
        guard defaults != loaded.defaults else { return }
        write(defaults)
        refreshCloudSwitch()
    }

    @objc func profilesChanged(_ sender: NSSwitch) {
        guard sender.isEnabled, cloudSwitch.state == .on else { return }
        var defaults = loaded.defaults
        defaults.cloudAgentProfiles = sender.state == .on ? true : nil
        write(defaults)
    }

    @objc func leadProfileChanged(_ sender: NSSwitch) {
        guard sender.isEnabled, let server = leadServer, server == actions.cloudServer(),
              sender.state == .off || cloudSwitch.state == .on else { return refreshCloudSwitch() }
        var defaults = loaded.defaults
        defaults.cloudLeadProfileID = sender.state == .on ? CloudPresence.leadID(spaceID: spaceID, server: server) : nil
        write(defaults)
        refreshCloudSwitch()
    }

    @objc func manageSpacesChanged(_ sender: NSSwitch) {
        var defaults = loaded.defaults
        defaults.setTasksManageSpaces(sender.state == .on, inSpace: spaceID)
        guard defaults != loaded.defaults else { return }
        write(defaults)
    }

    /// Typed variables stay listed: a failed write shows the file again,
    /// with why.
    private func write(_ defaults: SpaceDefaults) {
        switch actions.save(defaults, loaded) {
        case .success(let saved):
            let typed = rows
            loaded = saved
            rows = typed
            bannerLabel.isHidden = true
            showProblems()
        case .failure(let error):
            writeFailed = true
            show(actions.reload(), message: error.message)
        }
    }

    // MARK: - Environment

    @objc func addVariable(_ sender: Any?) {
        rows.append(SpaceDefaults.EnvironmentVariable(name: "", value: ""))
        tableView.reloadData()
        let row = rows.count - 1
        tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        tableView.editColumn(0, row: row, with: nil, select: true)
    }

    @objc func removeVariable(_ sender: Any?) {
        let row = tableView.selectedRow
        guard rows.indices.contains(row) else { return }
        view.window?.makeFirstResponder(nil)
        // Ending the edit may have dropped an empty row.
        guard rows.indices.contains(row) else { return }
        rows.remove(at: row)
        tableView.reloadData()
        commitEnvironment()
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, rows.indices.contains(field.tag) else { return }
        if field.identifier?.rawValue == "name" {
            rows[field.tag].name = field.stringValue.trimmingCharacters(in: .whitespaces)
        } else {
            rows[field.tag].value = field.stringValue
        }
        commitEnvironment()
    }

    /// Variables typed and not written (a problem holds them back).
    var hasUnsavedRows: Bool { rows != loaded.defaults.environment }

    /// Another tab saved the file: it becomes what a save replaces, under
    /// the variables still being typed.
    func rebase(on loaded: SpaceDefaultsStore.Loaded) {
        let typed = rows
        show(loaded)
        rows = typed
        tableView.reloadData()
        showProblems()
    }

    /// Writes the typed variables; false while a problem holds them back,
    /// or when the write failed (the pane then says why).
    func saveRows() -> Bool {
        writeFailed = false
        view.window?.makeFirstResponder(nil)
        commitEnvironment()
        return !writeFailed && !hasUnsavedRows
    }

    /// The last write failed: the pane shows the file again, with why.
    private var writeFailed = false

    /// Writes the list unless a variable has a problem; an empty row goes.
    func commitEnvironment() {
        let before = rows.count
        rows.removeAll { $0.name.isEmpty && $0.value.isEmpty }
        if rows.count != before { tableView.reloadData() }
        var defaults = loaded.defaults
        defaults.environment = rows
        guard defaults.environmentProblems.isEmpty else { return showProblems() }
        guard defaults != loaded.defaults else { return showProblems() }
        write(defaults)
    }

    private func showProblems() {
        var draft = loaded.defaults
        draft.environment = rows
        let problems = draft.environmentProblems
        problemsLabel.stringValue = problems.isEmpty ? "" : (problems + ["Fix them to save the variables."]).joined(separator: "\n")
        problemsLabel.isHidden = problems.isEmpty
        let warnings = draft.environmentWarnings
        warningsLabel.stringValue = warnings.map(\.asWarning).joined(separator: "\n")
        warningsLabel.isHidden = warnings.isEmpty
        updateRemoveButton()
    }

    private func updateRemoveButton() {
        removeButton.isEnabled = loaded.isWritable && rows.indices.contains(tableView.selectedRow)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updateRemoveButton()
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let identifier = tableColumn?.identifier.rawValue, let variable = rows[safe: row] else { return nil }
        let field = NSTextField(string: identifier == "name" ? variable.name : variable.value)
        field.identifier = NSUserInterfaceItemIdentifier(identifier)
        field.tag = row
        field.isBordered = false
        field.drawsBackground = false
        field.isEditable = loaded.isWritable
        field.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        field.lineBreakMode = .byTruncatingTail
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.placeholderString = identifier == "name" ? "NAME" : "value"
        field.delegate = self
        field.setAccessibilityLabel(identifier == "name" ? "Variable name" : "Value of \(variable.name)")
        let cell = NSTableCellView()
        field.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(field)
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
            field.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        return cell
    }

    // MARK: - Construction

    private func build() {
        view.translatesAutoresizingMaskIntoConstraints = false
        for (popup, action, label) in [
            (agentPopup, #selector(agentChanged(_:)), "Agent for new tasks"),
            (claudePopup, #selector(claudeModeChanged(_:)), "Claude Code permission mode"),
            (codexPopup, #selector(codexModeChanged(_:)), "Codex mode"),
            (agyPopup, #selector(agyModeChanged(_:)), "Antigravity mode"),
            (budgetPopup, #selector(budgetChanged(_:)), "Task budget over 7 days")
        ] {
            popup.target = self
            popup.action = action
            popup.setAccessibilityLabel(label)
        }
        let form = NSGridView(views: [
            [Self.formLabel("Agent for new tasks"), agentPopup],
            [Self.formLabel("Claude Code permissions"), claudePopup],
            [Self.formLabel("Codex mode"), codexPopup],
            [Self.formLabel("Antigravity mode"), agyPopup],
            [Self.formLabel("Task budget (7 days)"), budgetPopup]
        ])
        form.rowSpacing = 10
        form.columnSpacing = 10
        form.column(at: 0).xPlacement = .trailing
        form.rowAlignment = .firstBaseline

        let formHint = Self.hint(
            "New Task… preselects this agent; a plain new workspace stays a shell. A launch uses these modes unless "
                + "you choose one for it, and Settings’ modes when they say Same as Settings. A task past its budget warns on "
                + "its row, and its pull request’s follow-ups wait."
        )

        let followUp = switchRow(
            followUpSwitch, action: #selector(followUpChanged(_:)), title: "Follow up on pull requests",
            hint: "When a task’s Claude sits idle, Nirux asks it to fix what keeps its pull request from merging: a conflict "
                + "with the base, a failed check that isn’t a likely flake, new review feedback. Three rounds per pull "
                + "request, then it’s yours. On by default; it spends your Claude usage on its own."
        )
        let relaunch = switchRow(
            relaunchSwitch, action: #selector(relaunchChanged(_:)), title: "Resume work after a relaunch",
            hint: "When Nirux comes back (an update, a crash), the Lead, the tasks that were working and those a "
                + "Mission message waits for start again on their own. Off, each waits for Resume."
        )
        let manageSpaces = switchRow(
            manageSpacesSwitch, action: #selector(manageSpacesChanged(_:)), title: "Tasks can manage spaces",
            hint: "When you ask, a task’s agent lists, creates, edits and deletes spaces and moves tasks between them, as "
                + "a Lead does; deleting a space still asks you first. On by default in General. An agent started while "
                + "it was off gets the tools when it starts again."
        )
        let models = switchRow(
            modelsSwitch, action: #selector(modelsChanged(_:)), title: "Lead on Fable, subagents on Opus",
            hint: "Every subagent of the Claude sessions this space starts runs on Opus, whatever its call asks. A new Lead "
                + "conversation runs on Fable; a resumed one keeps the model it ran. Off, Claude Code picks as usual."
        )
        let knowledge = switchRow(
            knowledgeSwitch, action: #selector(knowledgeChanged(_:)), title: "Give agents the space’s bricks",
            hint: "A fact you validated in Space Memory reaches an agent when it reads or edits a file it concerns, once per "
                + "session and about 750 tokens at most. Nirux rechecks each proof when the base branch moves and every day. "
                + "Off, no agent gets them and nothing is rechecked."
        )
        let cloud = switchRow(
            cloudSwitch, action: #selector(cloudChanged(_:)), title: "Show tasks in Nirux Cloud",
            hint: "Claude and Codex tasks share their title, repository address, branch, status, space, Claude conversation ID, "
                + "tools and targets, updates between calls and final messages. Any screen can answer a turn. A clean prompt takes the answer automatically. "
                + "After Ctrl-G or Ctrl-Z, or with a draft, click Paste it on the task row, then press Enter in Claude when ready. "
                + "Requires a server and token in Settings › Nirux Cloud. Show all my spaces keeps this on for every space. Off by default.",
            note: cloudProblemLabel
        )

        let profiles = switchRow(
            profilesSwitch, action: #selector(profilesChanged(_:)), title: "Include read-only agent profiles on iPhone",
            hint: "In this shared space, show promoted agents even without a conversation. Paired iPhones see the name, space, "
                + "appearance, CLI and status. Profiles share no messages or terminal history and allow no commands. The Lead has a separate switch."
        )
        let lead = switchRow(
            leadProfileSwitch, action: #selector(leadProfileChanged(_:)), title: "Show a read-only Lead card on iPhone",
            hint: "While this space shares tasks and has a Lead, show only “Lead” and the space. "
                + "The card includes no activity, messages or controls. Off by default, even with Show all my spaces.",
            note: leadScope
        )
        let conversation = switchRow(
            conversationSwitch, action: #selector(conversationChanged(_:)), title: "Share the Lead conversation with one iPhone…",
            hint: "Choose a paired iPhone to read new replies, send messages and photos, and answer questions. "
                + "Requires a running Claude or Codex Lead. Other phones get only the card if enabled above.",
            note: conversationScope
        )
        conversation.isHidden = !NiruxShellView.spaceCanHaveLead(spaceID)
        lead.isHidden = !NiruxShellView.spaceCanHaveLead(spaceID)

        let header = NSTextField(labelWithString: "Environment")
        header.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        for (identifier, title, width) in [("name", "Name", CGFloat(200)), ("value", "Value", CGFloat(400))] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(identifier))
            column.title = title
            column.width = width
            tableView.addTableColumn(column)
        }
        tableView.rowHeight = 24
        tableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        tableView.dataSource = self
        tableView.delegate = self
        tableView.setAccessibilityLabel("Environment variables")
        scroll.documentView = tableView

        for (button, action) in [(addButton, #selector(addVariable(_:))), (removeButton, #selector(removeVariable(_:)))] {
            button.bezelStyle = .rounded
            button.target = self
            button.action = action
        }
        let buttons = NSStackView(views: [addButton, removeButton])
        buttons.orientation = .horizontal
        buttons.spacing = 8

        let envHint = Self.hint(
            "Set in new shells of the workspaces you start in this space, not in ones opened from outside Nirux. "
                + "Values are literal: $PATH isn’t expanded. NIRUX_ names are reserved. They are kept in this space’s "
                + "defaults.json, readable only by you: keep secrets in the Keychain or a secret manager instead."
        )
        problemsLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        problemsLabel.textColor = .systemRed
        problemsLabel.isSelectable = false
        problemsLabel.preferredMaxLayoutWidth = Self.contentWidth
        warningsLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        warningsLabel.textColor = .niruxWarning
        warningsLabel.isSelectable = false
        warningsLabel.preferredMaxLayoutWidth = Self.contentWidth
        bannerLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
        bannerLabel.textColor = .niruxWarning
        bannerLabel.isSelectable = false
        bannerLabel.preferredMaxLayoutWidth = Self.contentWidth

        let environment = NSStackView(views: [header, scroll, buttons, problemsLabel, warningsLabel, envHint])
        environment.orientation = .vertical
        environment.alignment = .leading
        environment.spacing = 8

        let stack = NSStackView(views: [bannerLabel, form, formHint, followUp, relaunch, manageSpaces, models, knowledge, cloud, profiles, lead, conversation, environment])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.setCustomSpacing(22, after: formHint)
        stack.setCustomSpacing(22, after: knowledge)
        stack.edgeInsets = Self.insets
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.topAnchor),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            view.widthAnchor.constraint(equalToConstant: Self.width),
            scroll.widthAnchor.constraint(equalToConstant: Self.contentWidth),
            scroll.heightAnchor.constraint(equalToConstant: 150),
            bannerLabel.widthAnchor.constraint(equalToConstant: Self.contentWidth),
            problemsLabel.widthAnchor.constraint(equalToConstant: Self.contentWidth),
            warningsLabel.widthAnchor.constraint(equalToConstant: Self.contentWidth),
            envHint.widthAnchor.constraint(equalToConstant: Self.contentWidth),
            formHint.widthAnchor.constraint(equalToConstant: Self.contentWidth)
        ])
    }

    /// A switch, its title and its hint, which is also its help.
    private func switchRow(_ toggle: NSSwitch, action: Selector, title: String, hint: String, note: NSTextField? = nil) -> NSStackView {
        toggle.target = self
        toggle.action = action
        toggle.setAccessibilityLabel(title)
        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        titleLabel.setAccessibilityElement(false)
        let hintLabel = Self.hint(hint)
        hintLabel.preferredMaxLayoutWidth = Self.contentWidth - 60
        hintLabel.widthAnchor.constraint(equalToConstant: Self.contentWidth - 60).isActive = true
        toggle.setAccessibilityHelp(hint)
        if let note {
            note.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            note.isSelectable = false
            note.preferredMaxLayoutWidth = Self.contentWidth - 60
        }
        let texts = NSStackView(views: [titleLabel, hintLabel] + (note.map { [$0] } ?? []))
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 3
        let row = NSStackView(views: [toggle, texts])
        row.orientation = .horizontal
        row.alignment = .top
        row.spacing = 12
        return row
    }

    private static func formLabel(_ title: String) -> NSTextField {
        let label = NSTextField(labelWithString: title)
        label.alignment = .right
        return label
    }

    private static func hint(_ text: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = .secondaryLabelColor
        label.isSelectable = false
        label.preferredMaxLayoutWidth = contentWidth
        return label
    }
}
