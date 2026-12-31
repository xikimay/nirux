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
        case .success(.settings(let asked)) where asked.steps.contains(.iPhone):
            Task { [weak self] in
                self?.readSetupPhone()
                let end = ContinuousClock.now + (self?.setupPhonePatience ?? .zero)
                while self?.setupPhone.isReading == true, .now < end { try? await Task.sleep(for: .milliseconds(50)) }
                guard let self, let (caller, space) = setupCaller(request, answer: answer) else { return }
                changeSettings(asked, for: request, by: caller, in: space, answer: answer)
            }
        case .success(.settings(let asked)): changeSettings(asked, for: request, by: caller, in: space, answer: answer)
        case .success(.mergeQueue(let ask)): fillMergeQueue(ask, for: request, in: space, answer: answer)
        }
    }

    private static let undoNote = "The user sees it on your row, with Undo for an hour, while this workspace is open and Nirux runs."

    private func note(_ change: SetupChange, by caller: WorkspaceState) {
        setupChanges[caller.id, default: []].append(change)
        updateSidebar()
    }

    // MARK: Settings

    private func changeSettings(
        _ asked: ChangeSetupTool.SettingsAsk, for request: LeadChannel.Request, by caller: WorkspaceState, in space: WorkspaceProfile, answer: LeadAnswer
    ) {
        let loaded = SpaceDefaultsStore(spaceID: space.id)?.load()
        if let problem = loaded?.problem { return answer("Nothing was changed: \(problem)", true) }
        let before = setupValues(ofSpace: space.id)
        let change: SetupSetting.Change
        switch SetupSetting.apply(asked.values, proposed: asked.proposed, to: before, inSpace: space.id) {
        case .failure(let problem): return answer(problem.message, true)
        case .success(let asked): change = asked
        }
        let isUnread = asked.steps.contains(.iPhone) && setupPhone.isPaired == nil
        // Its card asks for it already: it stays there.
        let isAsked = (try? askBook(ofSpace: space.id))?.shown.contains { $0.ask.lines.contains(SetupAsk.Step.iPhone.line) } == true
        let steps = asked.steps.filter { !isUnread || isAsked || $0 != .iPhone }
        let said: [(text: String, isError: Bool)] = [
            isUnread ? ("Nirux can’t see whether an iPhone is paired. \(unreadPhone) "
                + (isAsked ? "The card still asks for it." : "So it isn’t asked for: call again once that is over."), !isAsked) : nil,
            change.already.isEmpty ? nil : ("Set so already: \(change.already.map { $0.line(before) }.joined(separator: "; ")).", false),
            change.changed.isEmpty ? nil : setNow(change, from: before, by: caller, in: space),
            openSetupAsk(SetupAsk(settings: change.asks, steps: steps), for: request, inSpace: space.id, again: asked.asksAgain),
        ].compactMap(\.self)
        answer(said.map(\.text).joined(separator: "\n\n"), said.contains(where: \.isError))
    }

    private var unreadPhone: String {
        setupPhone.isReading ? "The Keychain or their server hasn’t answered yet." : setupPhone.problem ?? "Its server changed just now."
    }

    private func setNow(
        _ change: SetupSetting.Change, from before: SetupSetting.Values, by caller: WorkspaceState, in space: WorkspaceProfile
    ) -> (text: String, isError: Bool) {
        let (saved, problem) = save(change.changed, from: change.values, inSpace: space.id)
        guard !saved.isEmpty else { return ("Nothing was changed: \(problem ?? "")", true) }
        note(saved, before: before, after: change.values, inSpace: space.id, by: caller)
        let scope = saved.contains { !$0.place.isSpaces } ? " Those of Settings are for all of Nirux." : ""
        return ("Set:\n" + saved.map { "- \($0.line(change.values)) (\($0.place.rawValue))" }.joined(separator: "\n")
            + "\n\(Self.undoNote)\(scope)" + (problem.map { "\nThe others weren't: \($0)" } ?? ""), problem != nil)
    }

    func note(
        _ saved: [SetupSetting], before: SetupSetting.Values, after: SetupSetting.Values, inSpace spaceID: String, by caller: WorkspaceState
    ) {
        let lines = saved.map { $0.line(after) }
        note(SetupChange(
            spaceID: spaceID, title: lines.count == 1 ? lines[0] : "\(lines.count) settings", explanation: lines.joined(separator: "\n"),
            undo: .settings(saved, before: before, after: after)
        ), by: caller)
    }

    func setupValues(ofSpace spaceID: String) -> SetupSetting.Values {
        .init(
            space: spaceDefaults(spaceID), app: .effective(Persistence.load()?.settings), hasLead: leadWorkspace(inSpace: spaceID) != nil,
            rightEnds: rightEnds(inSpace: spaceID)
        )
    }

    /// Writes `settings` as `values` has them, where Settings and Space
    /// Settings do, and has them followed as those do. Those written, and
    /// what stopped the others.
    func save(
        _ settings: [SetupSetting], from values: SetupSetting.Values, inSpace spaceID: String
    ) -> (saved: [SetupSetting], problem: String?) {
        let old = setupValues(ofSpace: spaceID), staffing = settings.filter(\.isStaffing)
        let (spaces, apps) = (settings.filter { $0.place.isSpaces && !$0.isStaffing }, settings.filter { !$0.place.isSpaces })
        var (missed, problems) = ([SetupSetting](), [String]())
        defer { updateSidebar() }
        if !spaces.isEmpty {
            let ends = spaces.compactMap(\.right).map { ($0, values.rightEnds[$0] ?? .distantFuture) }
            let problem = changeSpaceDefaults(spaceID: spaceID, until: Dictionary(uniqueKeysWithValues: ends)) { defaults in
                var now = SetupSetting.Values(space: defaults, app: old.app)
                spaces.forEach { $0.copy(from: values, to: &now) }
                defaults = now.space
            }
            let new = setupValues(ofSpace: spaceID)
            if let problem {
                problems.append(problem.message)
                missed += spaces.filter { !$0.isSame(new, values) }
            }
            followSpaceDefaults(new.space, replacing: old.space, spaceID: spaceID)
            if old.space.groupsResults, !new.space.groupsResults { typeMissionMessages() }
            refreshSpaceSettingsLead()
            refreshSpaceSettingsSafety()
            refreshSpaceSettingsGeneral()
        }
        if !apps.isEmpty {
            let isSaved = Persistence.updateSettings(liveLayout: persistedState()) { app in
                var now = SetupSetting.Values(space: old.space, app: app)
                apps.forEach { $0.copy(from: values, to: &now) }
                app = now.app
                // Choosing answers the offer, as in Settings.
                if apps.contains(where: \.readsTurns) { app.turnReadingOfferDue = nil }
            }
            if isSaved {
                follow(setupValues(ofSpace: spaceID).app, replacing: old.app)
            } else {
                problems.append("Nirux couldn’t write its settings file.")
                missed += apps
            }
        }
        if !staffing.isEmpty {
            var wanted = old
            staffing.forEach { $0.copy(from: values, to: &wanted) }
            if wanted.space.hasTeam != old.space.hasTeam { setTeam(wanted.space.hasTeam, spaceID: spaceID) }
            // Without a team, its Lead closed with it, or the user kept both.
            if wanted.hasLead != old.hasLead, wanted.space.hasTeam { wanted.hasLead ? startLead(spaceID: spaceID) : stopLead(spaceID: spaceID) }
            let now = setupValues(ofSpace: spaceID), kept = staffing.filter { !$0.isSame(now, wanted) }
            problems += kept.prefix(1).map { "“\($0.line(now))” stays." }
            missed += kept
        }
        return (settings.filter { setting in !missed.contains { $0.name == setting.name } }, problems.isEmpty ? nil : problems.joined(separator: " "))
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
        let next = fill.setup.isReady(fill.config) ? "\nIts settings are ready. \(whoStartsQueue(inSpace: space.id))" : ""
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
    private func whoStartsQueue(inSpace spaceID: String) -> String {
        let rights = mergeRights(inSpace: spaceID)
        let allowed = [
            rights.contains(.leadStartsQueue) ? "the Lead to start it" : nil, rights.contains(.tasksQueue) ? "tasks to queue their own pull request" : nil,
        ].compactMap(\.self)
        guard !allowed.isEmpty else {
            return "Starting it is the user's, on the Board. If they want the Lead to, \(MergeRight.leadStartsQueue.rawValue) in settings asks them."
        }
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
