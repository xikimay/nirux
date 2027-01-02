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
    let quotaModePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let quotaDestinationsStack = NSStackView()
    let addQuotaDestinationButton = NSButton(title: "Add Destination…", target: nil, action: nil)
    private let quotaDestinationsHint = NSTextField(wrappingLabelWithString: "")
    let quotaLeadSwitch = NSSwitch()
    let quotaKeptSwitch = NSSwitch()
    let quotaSquadsSwitch = NSSwitch()
    let manageSpacesSwitch = NSSwitch()
    let modelsSwitch = NSSwitch()
    let knowledgeSwitch = NSSwitch()
    let cloudSwitch = NSSwitch()
    let profilesSwitch = NSSwitch()
    let leadProfileSwitch = NSSwitch()
    let conversationSwitch = NSSwitch()
    let conversationScope = NSTextField(wrappingLabelWithString: "")
    private var conversationProblem: String?
    private var choosingPhone: Task<Void, Never>?
    private let leadScope = NSTextField(wrappingLabelWithString: "")
    private var leadServer: URL?
    let tableView = NSTableView()
    private let environmentScroll = NSScrollView()
    var onResize: (() -> Void)?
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
        reloadVariables()
        let writable = loaded.isWritable
        for control in [agentPopup, claudePopup, codexPopup, agyPopup, budgetPopup, quotaModePopup, addQuotaDestinationButton, quotaLeadSwitch, quotaKeptSwitch, quotaSquadsSwitch, followUpSwitch, relaunchSwitch, manageSpacesSwitch, modelsSwitch, knowledgeSwitch, cloudSwitch, addButton, tableView]
            as [NSControl] {
            control.isEnabled = writable
        }
        followUpSwitch.state = loaded.defaults.followsUpPullRequests ? .on : .off
        relaunchSwitch.state = loaded.defaults.resumesWorkOnRelaunch ? .on : .off
        SettingsForm.select(loaded.defaults.effectiveQuotaContinuityMode.rawValue, in: quotaModePopup)
        quotaLeadSwitch.state = loaded.defaults.allowsLeadQuotaContinuity ? .on : .off
        quotaKeptSwitch.state = loaded.defaults.allowsKeptQuotaContinuity ? .on : .off
        quotaSquadsSwitch.state = loaded.defaults.allowsSquadQuotaContinuity ? .on : .off
        reloadQuotaDestinations()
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

    func refreshConversation(problem: String? = nil) {
        if let problem { conversationProblem = problem }
        let active = actions.conversation()
        let waiting = actions.withdrawing()
        conversationSwitch.state = active != nil ? .on : .off
        conversationSwitch.isEnabled = active != nil || (waiting == nil && choosingPhone == nil && loaded.isRead && loaded.isWritable
            && loaded.defaults.hasTeam && leadServer != nil)
        let message: String
        if let active { message = active }
        else if choosingPhone != nil { message = "Checking access…" }
        else if let problem = conversationProblem { message = problem.asWarning }
        else if let problem = loaded.problem { message = problem.asWarning }
        else if !loaded.defaults.hasTeam { message = "Enable the team in Space Settings › Lead first." }
        else { message = leadServer.map { CloudSettingsPane.name($0) } ?? "Connect a server in Settings › Nirux Cloud." }
        let note = message + (waiting.map { "\nWaiting for \(CloudSettingsPane.name($0)) to confirm thread removal." } ?? "")
        guard conversationScope.stringValue != note else { return }
        conversationScope.stringValue = note
        onResize?()
    }

    private func cancelChoice() {
        conversationProblem = nil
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
            refreshConversation(problem: problem)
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

        fill(claudePopup, settings: actions.settingsClaudeMode().displayName.shortModeName,
             modes: ClaudeLaunchMode.choices(keeping: defaults.claudeLaunchMode).map { ($0.rawValue, $0.displayName) },
             selected: defaults.claudeLaunchMode?.rawValue)
        fill(codexPopup, settings: actions.settingsCodexMode().displayName.shortModeName,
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
        fill(agyPopup, settings: actions.settingsAgyMode().displayName.shortModeName,
             modes: AgyLaunchMode.allCases.map { ($0.rawValue, $0.displayName) },
             selected: defaults.agyLaunchMode?.rawValue)
        quotaModePopup.removeAllItems()
        for mode in QuotaContinuityMode.allCases {
            let item = NSMenuItem(title: mode.displayName, action: nil, keyEquivalent: "")
            item.representedObject = mode.rawValue
            quotaModePopup.menu?.addItem(item)
        }
        SettingsForm.select(defaults.effectiveQuotaContinuityMode.rawValue, in: quotaModePopup)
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

    @objc func quotaModeChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let mode = QuotaContinuityMode(rawValue: raw) else { return }
        selectQuotaMode(mode)
    }

    func selectQuotaMode(_ mode: QuotaContinuityMode) {
        var defaults = loaded.defaults
        let isLegacyDefaultList = defaults.quotaContinuityDestinations == nil
            || defaults.quotaContinuityDestinations == QuotaContinuityPolicy.legacyDestinations
        switch mode {
        case .off:
            defaults.quotaContinuityMode = nil
            defaults.continueAtPlanLimit = nil
            if isLegacyDefaultList { defaults.quotaContinuityDestinations = nil }
        case .ask:
            defaults.quotaContinuityMode = .ask
            defaults.continueAtPlanLimit = nil
        case .automatic:
            defaults.quotaContinuityMode = isLegacyDefaultList ? nil : .automatic
            defaults.continueAtPlanLimit = true
        }
        guard defaults != loaded.defaults else { return }
        write(defaults)
        reloadQuotaDestinations()
    }

    func updateQuotaDestinations(_ destinations: [QuotaContinuityDestination]) {
        let normalized = QuotaContinuityPolicy.normalized(destinations)
        var defaults = loaded.defaults
        let isLegacy = normalized == QuotaContinuityPolicy.legacyDestinations
        defaults.quotaContinuityDestinations = isLegacy ? nil : normalized
        if !isLegacy, defaults.effectiveQuotaContinuityMode == .automatic {
            defaults.quotaContinuityMode = .automatic
        }
        guard defaults != loaded.defaults else { return }
        write(defaults)
        reloadQuotaDestinations()
    }

    private static let handoffScope = "The next agent gets a filtered summary of the task and works in the same folder, "
        + "with no more permissions and no pay-per-token API key."

    private func reloadQuotaDestinations() {
        let destinations = loaded.defaults.effectiveQuotaDestinations
        let writable = loaded.isWritable
        quotaDestinationsStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (index, destination) in destinations.enumerated() {
            let title = NSTextField(labelWithString: "\(index + 1). \(destination.displayLabel)")
            title.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            title.lineBreakMode = .byTruncatingTail
            let scope = NSTextField(labelWithString: destination.provider == .agy
                ? (destination.modelGroup.map { "Verified group: \($0)" } ?? "Needs model & group")
                : "Subscription plan · \(destination.provider.vendorName)")
            scope.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            scope.textColor = .secondaryLabelColor

            let up = NSButton(title: "↑", target: self, action: #selector(moveDestinationUp(_:)))
            up.tag = index
            up.bezelStyle = .rounded
            up.controlSize = .small
            up.isEnabled = writable && index > 0
            up.setAccessibilityLabel("Move \(destination.provider.displayName) up")

            let down = NSButton(title: "↓", target: self, action: #selector(moveDestinationDown(_:)))
            down.tag = index
            down.bezelStyle = .rounded
            down.controlSize = .small
            down.isEnabled = writable && index + 1 < destinations.count
            down.setAccessibilityLabel("Move \(destination.provider.displayName) down")

            let remove = NSButton(title: "Remove", target: self, action: #selector(removeDestination(_:)))
            remove.tag = index
            remove.bezelStyle = .rounded
            remove.controlSize = .small
            remove.isEnabled = writable && destinations.count > 1
            remove.setAccessibilityLabel("Remove \(destination.provider.displayName)")

            let row = NSStackView(views: [title, scope, NSView(), up, down, remove])
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 6
            row.widthAnchor.constraint(equalToConstant: Self.contentWidth - 20).isActive = true
            quotaDestinationsStack.addArrangedSubview(row)
        }
        let available = QuotaProvider.allCases.filter { provider in !destinations.contains { $0.provider == provider } }
        addQuotaDestinationButton.isEnabled = writable && !available.isEmpty
        quotaDestinationsHint.stringValue = destinations.contains(where: { $0.provider == .agy })
            ? Self.handoffScope : Self.handoffScope + " Antigravity (Google) also needs a model and its quota group."
        onResize?()
    }

    @objc private func moveDestinationUp(_ sender: NSButton) {
        var list = loaded.defaults.effectiveQuotaDestinations
        let index = sender.tag
        guard index > 0, list.indices.contains(index) else { return }
        list.swapAt(index, index - 1)
        updateQuotaDestinations(list)
    }

    @objc private func moveDestinationDown(_ sender: NSButton) {
        var list = loaded.defaults.effectiveQuotaDestinations
        let index = sender.tag
        guard index + 1 < list.count, list.indices.contains(index) else { return }
        list.swapAt(index, index + 1)
        updateQuotaDestinations(list)
    }

    @objc private func removeDestination(_ sender: NSButton) {
        var list = loaded.defaults.effectiveQuotaDestinations
        let index = sender.tag
        guard list.count > 1, list.indices.contains(index) else { return }
        list.remove(at: index)
        updateQuotaDestinations(list)
    }

    @objc func addQuotaDestination(_ sender: Any?) {
        let current = loaded.defaults.effectiveQuotaDestinations
        let available = QuotaProvider.allCases.filter { provider in !current.contains { $0.provider == provider } }
        guard !available.isEmpty else { return }
        let picker = NSPopUpButton(frame: .zero, pullsDown: false)
        for provider in available {
            let item = NSMenuItem(title: "\(provider.displayName) (\(provider.vendorName))", action: nil, keyEquivalent: "")
            item.representedObject = provider.rawValue
            picker.menu?.addItem(item)
        }
        let modelField = NSTextField()
        modelField.placeholderString = "Model ID (required for Antigravity, e.g. gemini-pro)"
        let groupField = NSTextField()
        groupField.placeholderString = "Quota group (required for Antigravity, e.g. Gemini Models)"
        let box = NSStackView(views: [picker, modelField, groupField])
        box.orientation = .vertical
        box.alignment = .leading
        box.spacing = 6
        box.frame.size = NSSize(width: 340, height: 84)
        modelField.widthAnchor.constraint(equalToConstant: 340).isActive = true
        groupField.widthAnchor.constraint(equalToConstant: 340).isActive = true

        let alert = NSAlert()
        alert.messageText = "Allow another handoff destination?"
        alert.informativeText = "When a plan limit stops a task here, the chosen provider receives a filtered task summary (no drafts or full transcripts) and accesses this folder without broader permissions or API-key fallback."
        alert.accessoryView = box
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Allow Destination")
        while alert.runModal() == .alertSecondButtonReturn {
            guard let raw = picker.selectedItem?.representedObject as? String, let provider = QuotaProvider(rawValue: raw) else { return }
            let model = modelField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let group = groupField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard provider != .agy || !model.isEmpty && !group.isEmpty else {
                alert.informativeText = "Antigravity needs a model and its quota group, as /usage names them in agy."
                continue
            }
            return updateQuotaDestinations(current + [
                QuotaContinuityDestination(provider: provider, model: model.isEmpty ? nil : model, modelGroup: group.isEmpty ? nil : group)
            ])
        }
    }

    @objc func quotaLeadChanged(_ sender: NSSwitch) {
        var defaults = loaded.defaults
        defaults.quotaContinuityLead = sender.state == .on ? true : nil
        guard defaults != loaded.defaults else { return }
        write(defaults)
    }

    @objc func quotaKeptChanged(_ sender: NSSwitch) {
        var defaults = loaded.defaults
        defaults.quotaContinuityKept = sender.state == .on ? true : nil
        guard defaults != loaded.defaults else { return }
        write(defaults)
    }

    @objc func quotaSquadsChanged(_ sender: NSSwitch) {
        var defaults = loaded.defaults
        defaults.quotaContinuitySquads = sender.state == .on ? true : nil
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

    private func reloadVariables() {
        let changesHeight = environmentScroll.isHidden != rows.isEmpty
        environmentScroll.isHidden = rows.isEmpty
        removeButton.isHidden = rows.isEmpty
        tableView.reloadData()
        if changesHeight { onResize?() }
    }

    @objc func addVariable(_ sender: Any?) {
        rows.append(SpaceDefaults.EnvironmentVariable(name: "", value: ""))
        reloadVariables()
        view.window?.layoutIfNeeded()
        environmentScroll.scrollToVisible(environmentScroll.bounds)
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
        reloadVariables()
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
        reloadVariables()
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
        if rows.count != before { reloadVariables() }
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
            (budgetPopup, #selector(budgetChanged(_:)), "Task budget over 7 days"),
            (quotaModePopup, #selector(quotaModeChanged(_:)), "Quota handoff mode")
        ] {
            popup.target = self
            popup.action = action
            popup.setAccessibilityLabel(label)
        }
        let form = NSGridView(views: [
            [Self.formLabel("Agent"), agentPopup],
            [Self.formLabel("Claude Code permissions"), claudePopup],
            [Self.formLabel("Codex mode"), codexPopup],
            [Self.formLabel("Antigravity mode"), agyPopup],
            [Self.formLabel("Task budget (7 days)"), budgetPopup]
        ])
        form.rowSpacing = 6
        form.columnSpacing = 10
        form.column(at: 0).xPlacement = .trailing
        form.rowAlignment = .firstBaseline

        let formHint = Self.hint("Over budget, tasks show a warning and pause pull request follow-ups.")
        let taskHeader = SettingsForm.header("New tasks", help:
            "You can override these defaults in New Task. New workspaces open a shell. "
                + "By default, Nirux follows pull requests and only General lets tasks manage spaces."
        )
        let followUp = switchRow(
            followUpSwitch, action: #selector(followUpChanged(_:)), title: "Follow up on pull requests",
            hint: "Idle Claude tasks can fix conflicts, failed checks (except likely flakes) and review feedback. "
                + "Up to three rounds per pull request, using your Claude quota."
        )
        let relaunch = switchRow(
            relaunchSwitch, action: #selector(relaunchChanged(_:)), title: "Resume work on relaunch",
            hint: "Restarts the Lead, active tasks and tasks with pending Mission messages. "
                + "Also continues Claude replies cut off when your Mac slept or Claude was signed out."
        )
        let quotaHandoff = buildQuotaContinuitySection()
        let manageSpaces = switchRow(
            manageSpacesSwitch, action: #selector(manageSpacesChanged(_:)), title: "Tasks can manage spaces",
            hint: "Agents can list, create and edit spaces and move tasks. Deleting a space needs your approval. "
                + "Restart agents to enable."
        )
        let models = switchRow(
            modelsSwitch, action: #selector(modelsChanged(_:)), title: "Use Fable for new Lead sessions and Opus for all Claude subagents",
            hint: "Resumed Leads keep their model. Turn off to let Claude Code choose."
        )
        let knowledge = switchRow(
            knowledgeSwitch, action: #selector(knowledgeChanged(_:)), title: "Give agents the space’s bricks",
            hint: "Agents get the facts you kept as they start, and those about a file when they open it (up to about 750 tokens per session). "
                + "Turning this off also stops daily checks and checks on base branch changes."
        )
        let delivery = "With a draft or after Ctrl-G or Ctrl-Z, click Paste it, then press Enter in Claude. "
            + "Connect in Settings › Nirux Cloud. Task sharing is off by default unless Show all my spaces is on."
        let cloud = switchRow(
            cloudSwitch, action: #selector(cloudChanged(_:)), title: "Show tasks in Nirux Cloud",
            hint: SpaceDefaults.cloudSharing + " Codex queues replies. Claude accepts them at an empty prompt. Antigravity threads are read-only.",
            details: delivery, note: cloudProblemLabel
        )

        let profiles = switchRow(
            profilesSwitch, action: #selector(profilesChanged(_:)), title: "Show agent profiles on iPhone",
            hint: "Paired iPhones see promoted agents’ names, spaces, appearance, CLI and status. Read-only. "
                + "No messages, terminal history or commands. The Lead is separate."
        )
        let lead = switchRow(
            leadProfileSwitch, action: #selector(leadProfileChanged(_:)), title: "Show Lead card on iPhone",
            hint: "Read-only. Shows just “Lead” and the space, even with Antigravity (agy). Requires task sharing. "
                + "No activity, messages or controls.",
            note: leadScope
        )
        let conversation = switchRow(
            conversationSwitch, action: #selector(conversationChanged(_:)), title: "Share Lead thread…",
            hint: "Choose one paired iPhone for this space’s Claude, Codex or Antigravity Lead. It stays on until you turn it off, "
                + "even after a restart. Read new replies, answer questions and send messages and photos. The card is optional. Antigravity needs an updated iPhone app and takes messages between turns.",
            note: conversationScope
        )
        conversationScope.widthAnchor.constraint(equalToConstant: Self.contentWidth - 60).isActive = true
        conversation.isHidden = !NiruxShellView.spaceCanHaveLead(spaceID)
        lead.isHidden = !NiruxShellView.spaceCanHaveLead(spaceID)

        let header = SettingsForm.header("Environment")
        let scroll = environmentScroll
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
        let buttons = NSStackView(views: [header, addButton, removeButton])
        buttons.orientation = .horizontal
        buttons.spacing = 8

        let envHint = Self.hint(
            "New shells here use literal values ($PATH stays $PATH). NIRUX_ is reserved. Only you can read defaults.json. "
                + "Keep secrets in Keychain or a secret manager."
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

        let environment = NSStackView(views: [buttons, scroll, problemsLabel, warningsLabel, envHint])
        environment.orientation = .vertical
        environment.alignment = .leading
        environment.spacing = 8

        let stack = NSStackView(views: [bannerLabel, taskHeader, form, formHint, followUp, relaunch, manageSpaces, models, knowledge, quotaHandoff,
                                          SettingsForm.header("Nirux Cloud"), cloud, profiles, lead, conversation, environment])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.setCustomSpacing(Theme.Space.lg, after: formHint)
        stack.setCustomSpacing(Theme.Space.lg, after: knowledge)
        stack.setCustomSpacing(Theme.Space.lg, after: quotaHandoff)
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

    private func buildQuotaContinuitySection() -> NSStackView {
        let header = SettingsForm.header("Quota handoff", help:
            "Choose Off, Ask before continuing, or Automatic for local tasks in this space, then order allowed destinations. "
                + "Requires plan usage limits in the title bar. Lead, kept agents and Squads stay separate."
        )
        let modeRow = NSStackView(views: [Self.formLabel("Mode"), quotaModePopup])
        modeRow.orientation = .horizontal
        modeRow.alignment = .firstBaseline
        modeRow.spacing = 10

        quotaDestinationsStack.orientation = .vertical
        quotaDestinationsStack.alignment = .leading
        quotaDestinationsStack.spacing = 4

        addQuotaDestinationButton.bezelStyle = .rounded
        addQuotaDestinationButton.controlSize = .small
        addQuotaDestinationButton.target = self
        addQuotaDestinationButton.action = #selector(addQuotaDestination(_:))

        quotaDestinationsHint.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        quotaDestinationsHint.textColor = .secondaryLabelColor
        quotaDestinationsHint.isSelectable = false
        quotaDestinationsHint.preferredMaxLayoutWidth = Self.contentWidth

        let leadOptIn = switchRow(
            quotaLeadSwitch, action: #selector(quotaLeadChanged(_:)), title: "Allow for Lead",
            hint: "Only while it’s idle. Its tasks, questions and merge queue stay."
        )
        let keptOptIn = switchRow(
            quotaKeptSwitch, action: #selector(quotaKeptChanged(_:)), title: "Allow for kept agents",
            hint: "They continue in place, with their folder and scheduled wakes."
        )
        let squadsOptIn = switchRow(
            quotaSquadsSwitch, action: #selector(quotaSquadsChanged(_:)), title: "Allow for Squad seats",
            hint: "The new agent takes the seat, with its read progress, questions and pending messages. A kept agent’s seat needs both switches."
        )

        let section = NSStackView(views: [header, modeRow, quotaDestinationsStack, addQuotaDestinationButton, quotaDestinationsHint, leadOptIn, keptOptIn, squadsOptIn])
        section.orientation = .vertical
        section.alignment = .leading
        section.spacing = 6
        return section
    }

    /// A switch, its title and its hint, which is also its help.
    private func switchRow(
        _ toggle: NSSwitch, action: Selector, title: String, hint: String, details: String? = nil, note: NSTextField? = nil
    ) -> NSStackView {
        toggle.target = self
        toggle.action = action
        toggle.setAccessibilityLabel(title)
        let titleLabel = details.map { SettingsForm.header(title, help: $0) } ?? SettingsForm.header(title)
        titleLabel.setAccessibilityElement(false)
        let hintLabel = Self.hint(hint)
        hintLabel.setAccessibilityElement(false)
        hintLabel.preferredMaxLayoutWidth = Self.contentWidth - 60
        hintLabel.widthAnchor.constraint(equalToConstant: Self.contentWidth - 60).isActive = true
        toggle.setAccessibilityHelp([hint, details].compactMap { $0 }.joined(separator: " "))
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
