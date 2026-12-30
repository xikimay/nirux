import Foundation

// MARK: - change_setup (ChangeSetupTool)

/// What an agent changed in Nirux's setup, said on its row as long as a fact it kept.
struct SetupChange {
    enum Before {
        case settings([SetupSetting], before: SetupSetting.Values, after: SetupSetting.Values)
        /// One repository's queue, and its place in board.json.
        case board(BoardConfigStore.Slot, before: BoardConfigStore.Entry?, after: BoardConfig)
    }

    let id = UUID().uuidString
    let at = Date().timeIntervalSince1970
    let spaceID: String
    let title: String
    let explanation: String
    var undo: Before
}

/// The last one, and how many more.
struct SidebarSetupChange: Hashable {
    let id: String
    let title: String
    let explanation: String
    let others: Int

    var line: String { "Set up: \(title)" + (others > 0 ? " and \(others) more" : "") }
}

extension NiruxShellView {
    func changeSetup(_ request: LeadChannel.Request, answer: @escaping LeadAnswer) {
        guard let (caller, space) = setupCaller(request, answer: answer) else { return }
        switch ChangeSetupTool.parse(request.argumentObject) {
        case .failure(let problem): answer(problem.message, true)
        case .success(.settings(let asked)): changeSettings(asked, by: caller, in: space, answer: answer)
        case .success(.mergeQueue(let ask)): fillMergeQueue(ask, for: request, in: space, answer: answer)
        }
    }

    private static let undoNote = "The user sees it on your row, with Undo for an hour, while this workspace is open and Nirux runs."

    private func note(_ change: SetupChange, by caller: WorkspaceState) {
        setupChanges[caller.id, default: []].append(change)
        updateSidebar()
    }

    // MARK: Settings

    private func changeSettings(_ asked: [String: Any], by caller: WorkspaceState, in space: WorkspaceProfile, answer: LeadAnswer) {
        let loaded = SpaceDefaultsStore(spaceID: space.id)?.load()
        if let problem = loaded?.problem { return answer("Nothing was changed: \(problem)", true) }
        let before = setupValues(ofSpace: space.id)
        let change: SetupSetting.Change
        switch SetupSetting.apply(asked, to: before, inSpace: space.id) {
        case .failure(let problem): return answer(problem.message, true)
        case .success(let asked): change = asked
        }
        guard !change.changed.isEmpty else { return answer("Nothing to change: it is all set so already.", false) }
        let (saved, problem) = save(change.changed, from: change.values, inSpace: space.id)
        guard !saved.isEmpty else { return answer("Nothing was changed: \(problem ?? "")", true) }
        let lines = saved.map { $0.line(change.values) }
        note(SetupChange(
            spaceID: space.id, title: lines.count == 1 ? lines[0] : "\(lines.count) settings", explanation: lines.joined(separator: "\n"),
            undo: .settings(saved, before: before, after: change.values)
        ), by: caller)
        let scope = saved.contains { !$0.place.isSpaces } ? " Those of Settings are for all of Nirux." : ""
        answer("Set:\n" + saved.map { "- \($0.line(change.values)) (\($0.place.rawValue))" }.joined(separator: "\n")
            + "\n\(Self.undoNote)\(scope)" + (problem.map { "\nThe others weren't: \($0)" } ?? ""), problem != nil)
    }

    private func setupValues(ofSpace spaceID: String) -> SetupSetting.Values {
        .init(space: SpaceDefaultsStore.defaults(forSpace: spaceID), app: .effective(Persistence.load()?.settings))
    }

    /// Writes `settings` as `values` has them, where Settings and Space
    /// Settings do, and has them followed as those do. Those written, and
    /// what stopped the others.
    private func save(
        _ settings: [SetupSetting], from values: SetupSetting.Values, inSpace spaceID: String
    ) -> (saved: [SetupSetting], problem: String?) {
        let old = setupValues(ofSpace: spaceID)
        let (spaces, apps) = (settings.filter(\.place.isSpaces), settings.filter { !$0.place.isSpaces })
        defer { updateSidebar() }
        if !spaces.isEmpty {
            let problem = changeSpaceDefaults(spaceID: spaceID) { defaults in
                var now = SetupSetting.Values(space: defaults, app: old.app)
                spaces.forEach { $0.copy(from: values, to: &now) }
                defaults = now.space
            }
            if let problem { return ([], problem.message) }
            let new = SpaceDefaultsStore.defaults(forSpace: spaceID)
            followSpaceDefaults(new, replacing: old.space, spaceID: spaceID)
            if old.space.groupsResults, !new.groupsResults { typeMissionMessages() }
            refreshSpaceSettingsLead()
            refreshSpaceSettingsSafety()
        }
        if !apps.isEmpty {
            let isSaved = Persistence.updateSettings(liveLayout: persistedState()) { app in
                var now = SetupSetting.Values(space: old.space, app: app)
                apps.forEach { $0.copy(from: values, to: &now) }
                app = now.app
            }
            guard isSaved else { return (spaces, "Nirux couldn’t write its settings file.") }
            follow(setupValues(ofSpace: spaceID).app, replacing: old.app)
        }
        return (settings, nil)
    }

    private func follow(_ settings: PersistedSettings, replacing old: PersistedSettings) {
        animatesInterface = settings.animatesInterface
        interfaceTransparency = settings.interfaceTransparency ?? .defaultValue
        terminalOpacity = settings.terminalOpacity ?? 1
        stuckAgentWaitThreshold = Self.stuckWaitThreshold(minutes: settings.stuckAgentMinutes ?? PersistedSettings.defaultStuckAgentMinutes)
        circlingHintEnabled = settings.agentCirclingHint
        if settings.showCatchUp != old.showCatchUp { setCatchUp(enabled: settings.showCatchUp) }
        if settings.triageCIFailures != old.triageCIFailures { setCITriage(enabled: settings.triageCIFailures) }
        onSettingsSaved?(old, settings)
    }

    // MARK: The merge queue

    private struct QueueFill: Sendable {
        let read: BoardSettingsRead
        let setup: MergeQueueSetup
        let config: BoardConfig
    }

    private func fillMergeQueue(
        _ ask: ChangeSetupTool.MergeQueueAsk, for request: LeadChannel.Request, in space: WorkspaceProfile, answer: @escaping LeadAnswer
    ) {
        guard !BoardSections.repositoryAnchors(space.anchors).isEmpty, let store = BoardConfigStore(spaceID: space.id) else {
            return answer("“\(space.name)” has no repository, so no merge queue: read_setup says how it gets one.", true)
        }
        guard SpaceDefaultsStore.defaults(forSpace: space.id).hasTeam else {
            return answer("The Lead and team are off in this space, and the merge queue with them. Turning them on is the user's click: “Lead and team” "
                + "in Space Settings › Lead.", true)
        }
        let (anchors, gh) = (space.anchors, sideEffects.gitHub)
        Self.offMain({ Result { try Self.queueFill(ask, store: store, anchors: anchors, gh: gh) } }) { [weak self] filled in
            guard let self, let (caller, now) = setupCaller(request, answer: answer) else { return }
            switch filled {
            case .failure(let problem as LeadTools.ArgumentProblem): answer(problem.message, true)
            case .failure(let failure as GitHub.CLI.Failure): answer("Nothing was set. " + ProjectBoard.message(failure), true)
            case .failure(let error): answer("Nothing was set: \(error.localizedDescription)", true)
            case .success(let fill):
                guard now.id == space.id, now.anchors == anchors else { return answer("The space changed meanwhile: call again.", true) }
                save(fill, by: caller, in: now, store: store, answer: answer)
            }
        }
    }

    /// Runs git, then gh: call it off the main thread.
    nonisolated private static func queueFill(
        _ ask: ChangeSetupTool.MergeQueueAsk, store: BoardConfigStore, anchors: [SpaceAnchor], gh: GitHub.CLI.Runner
    ) throws -> QueueFill {
        func refuse(_ message: String) -> LeadTools.ArgumentProblem { .init(message: message) }
        var read = boardSettings(store: store, anchors: anchors, workspaceFolders: [], repository: nil)
        guard read.loaded.isWritable, read.loaded.status != .unreadable else {
            throw refuse("Nothing was set: " + read.loaded.queueStartProblems.joined(separator: " "))
        }
        let names = BoardSections.displayNames(read.sections)
        let (named, remotes) = (ask.repository.flatMap(GitHubRepository.init(ownerAndName:)), read.context.remotes)
        /// On github.com, or an SSH host that stands for it (`git@github-work:…`).
        func hasRemote(_ section: BoardSections.Section) -> Bool {
            guard let named, let own = section.commonDir.flatMap({ remotes[$0] }) else { return false }
            return own.contains { $0.hasOwnerAndName(of: named) && SSHHostAlias.resolve($0.host) == true }
        }
        let asked = read.sections.filter { section in
            guard let name = ask.repository else { return read.sections.count == 1 }
            return [section.name, names[section.id]].contains { $0?.caseInsensitiveCompare(name) == .orderedSame }
                || named != nil && (section.config?.gitHubRepository == named || hasRemote(section))
        }
        guard asked.count == 1, let section = asked.first else {
            throw refuse("Say which repository of this space, as repo: \(read.sections.compactMap { names[$0.id] }.joined(separator: ", ")).")
        }
        if section.id != read.section.id {
            read = boardSettings(store: store, anchors: anchors, workspaceFolders: [], repository: section.id)
        }
        let saved = read.section.config
        // A checkout may have two: the user's fork and what it comes from.
        guard let spelling = saved?.repository ?? (hasRemote(section) ? ask.repository : read.suggestions.repository),
              let repository = GitHubRepository(ownerAndName: spelling) else {
            throw refuse("\(names[section.id] ?? "This repository") has no remote on github.com: Nirux's merge queue works there only.")
        }
        guard !hasRemote(section) || repository == named else {
            throw MergeQueueSetup.alreadySet("Its queue's repository", to: spelling)
        }
        if let base = saved?.baseBranch, let asked = ask.baseBranch, asked != base {
            throw MergeQueueSetup.alreadySet("base_branch", to: base)
        }
        let setup = try MergeQueueSetup.read(repository, named: spelling, baseBranch: saved?.baseBranch ?? ask.baseBranch, gh: gh)
        let config = try setup.fill(saved, checks: ask.checks, postMergeWorkflow: ask.postMergeWorkflow)
        if let refusal = boardSaveRefusal(config, read: read) { throw refuse(refusal) }
        return QueueFill(read: read, setup: setup, config: config)
    }

    private func save(
        _ fill: QueueFill, by caller: WorkspaceState, in space: WorkspaceProfile, store: BoardConfigStore, answer: LeadAnswer
    ) {
        let (read, name) = (fill.read, fill.read.section.name ?? fill.setup.repository)
        let facts = fill.setup.text(fill.config)
        let next = fill.setup.isReady(fill.config) ? "\nIts settings are ready. \(Self.whoStartsQueue(inSpace: space.id))" : ""
        guard fill.config != read.section.config else { return answer("Nothing to change in \(name)'s merge queue:\n\(facts)\(next)", false) }
        if isEditingBoard(ofSpace: space.id) {
            return answer("Nothing was set: the user is changing these settings in Space Settings › Board. Ask them to save or revert, then call again.", true)
        }
        let entries = BoardSections.entries(saving: fill.config, as: read.section, in: read.loaded.entries, context: read.context)
        if case .failure(let error) = store.save(entries: entries, replacing: read.loaded) {
            return answer("Nothing was set: \(error.message)", true)
        }
        note(SetupChange(spaceID: space.id, title: "Merge queue of \(name)", explanation: facts, undo: .board(
            read.section.commonDir.map { .anchor(commonDir: $0) } ?? .legacy,
            before: read.section.config.map { .init(slot: read.section.slot, config: $0) }, after: fill.config
        )), by: caller)
        showSavedBoard(ofSpace: space.id)
        answer("Set, in Space Settings › Board, for \(name):\n\(facts)\n\(Self.undoNote)\(next)", false)
    }

    /// A right given before the queue was set up takes effect with it.
    private static func whoStartsQueue(inSpace spaceID: String) -> String {
        let defaults = SpaceDefaultsStore.defaults(forSpace: spaceID)
        let allowed = [
            defaults.leadCanStartMergeQueue ? "the Lead to start it" : nil, defaults.tasksCanQueuePullRequests ? "tasks to queue their own pull request" : nil,
        ].compactMap(\.self)
        guard !allowed.isEmpty else { return "Starting it is the user's, on the Board." }
        return "The user already allowed \(allowed.joined(separator: " and ")), which takes effect now: tell them."
    }

    private func isEditingBoard(ofSpace spaceID: String) -> Bool {
        boardSettingsPanel.map { $0.spaceID == spaceID && $0.isDirty } ?? false
    }

    private func showSavedBoard(ofSpace spaceID: String) {
        // While it reads, the form is gone and the file may be the one before.
        if boardSettingsPanel?.spaceID == spaceID || isReadingBoardSettings { loadBoardTab(spaceID: spaceID) }
    }

    // MARK: On its row

    func setupChange(of workspace: WorkspaceState, now: TimeInterval) -> SidebarSetupChange? {
        let changes = (setupChanges[workspace.id] ?? []).filter { now - $0.at < KeptFact.news }
        return changes.last.map { SidebarSetupChange(id: $0.id, title: $0.title, explanation: $0.explanation, others: changes.count - 1) }
    }

    /// Puts back what still is as the agent left it. The row keeps the Undo
    /// of what couldn't be.
    func undoSetupChange(_ id: String, workspaceID: String) {
        guard let index = setupChanges[workspaceID]?.firstIndex(where: { $0.id == id }), let change = setupChanges[workspaceID]?[index] else { return }
        let left: SetupChange.Before? = switch change.undo {
        case let .settings(settings, before, after): undo(settings, before: before, after: after, inSpace: change.spaceID)
        case let .board(slot, before, after): undoBoard(slot, before: before, after: after, inSpace: change.spaceID) ? nil : change.undo
        }
        if let left { setupChanges[workspaceID]?[index].undo = left } else { setupChanges[workspaceID]?.remove(at: index) }
        updateSidebar()
    }

    private func undo(
        _ settings: [SetupSetting], before: SetupSetting.Values, after: SetupSetting.Values, inSpace spaceID: String
    ) -> SetupChange.Before? {
        if settings.contains(where: \.place.isSpaces), let problem = SpaceDefaultsStore(spaceID: spaceID)?.load().problem {
            showToast(problem, tone: .error)
            return .settings(settings, before: before, after: after)
        }
        let now = setupValues(ofSpace: spaceID)
        let changed = settings.filter { !$0.isSame(now, after) }
        let (saved, problem) = save(settings.filter { $0.isSame(now, after) }, from: before, inSpace: spaceID)
        if let problem {
            showToast(problem, tone: .error)
            return .settings(settings.filter { setting in !saved.contains { $0.name == setting.name } }, before: before, after: after)
        }
        if !changed.isEmpty { showToast("Changed since, so left as they are: \(changed.map(\.title).joined(separator: ", "))") }
        return nil
    }

    private func undoBoard(_ slot: BoardConfigStore.Slot, before: BoardConfigStore.Entry?, after: BoardConfig, inSpace spaceID: String) -> Bool {
        guard let store = BoardConfigStore(spaceID: spaceID) else { return true }
        guard !isEditingBoard(ofSpace: spaceID) else {
            showToast("You’re changing these settings in Space Settings › Board: save or revert them first.")
            return false
        }
        let loaded = store.load()
        guard loaded.isWritable, loaded.status != .unreadable else {
            showToast(loaded.queueStartProblems.joined(separator: " "), tone: .error)
            return false
        }
        var entries = loaded.entries
        guard let index = entries.firstIndex(where: { [.legacy, slot].contains($0.slot) && $0.config == after }) else {
            showToast("The merge queue’s settings changed since: Space Settings › Board has them.")
            return true
        }
        let now = entries.remove(at: index)
        // Beside another repository's, it keeps the place it has now.
        if let before { entries.insert(entries.isEmpty ? before : .init(slot: now.slot, config: before.config), at: index) }
        if case .failure(let error) = store.save(entries: entries, replacing: loaded, restoring: before?.config) {
            showToast(error.message, tone: .error)
            return false
        }
        showSavedBoard(ofSpace: spaceID)
        return true
    }
}
