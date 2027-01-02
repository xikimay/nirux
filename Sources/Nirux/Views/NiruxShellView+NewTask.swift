import AppKit

// MARK: - The ⌘N sheet (see NewTask)

extension NiruxShellView {
    /// ⌘N, the sidebar's "+" and "New…" in the palette: the sheet opens on
    /// the active space, its default repository selected
    /// (docs/design/spaces.md, "One door: ⌘N").
    /// `spaceID` and `selectedKey` (a Lead's proposal) override the active
    /// space and its default repository; `withoutRepository` selects No
    /// Repository. `parentTask` ("New Sub-task…"): the task it starts lists
    /// under that one, in its repository or its folder.
    @discardableResult
    func showNewPanel(
        spaceID requestedSpaceID: String? = nil, selectedKey: String? = nil, withoutRepository: Bool = false,
        parentTask: NewTaskPanel.ParentTask? = nil
    ) -> NewTaskPanel? {
        guard let window else { return nil }
        // Another sheet is up (an alert, Board Settings): a second one would
        // wait unseen behind it, and one waiting there would come up loose.
        if let sheet = window.attachedSheet, sheet !== newTaskPanel?.panel {
            NSSound.beep()
            sheet.makeKeyAndOrderFront(nil)
            return nil
        }
        if let panel = newTaskPanel {
            guard panel.isHidden else {
                panel.focus()
                return nil
            }
            // Closed while its task starts: it comes back by itself if
            // starting fails, and ⌘N opens a new sheet meanwhile.
            startingTaskPanels.append(panel)
            newTaskPanel = nil
        }
        let spaceID = requestedSpaceID ?? activeProfileID
        guard let space = profiles.first(where: { $0.id == spaceID }) else { return nil }
        let listModels = sideEffects.listTaskModels
        let environment = SpaceDefaultsStore.defaults(forSpace: spaceID).effectiveEnvironment
        let panel = NewTaskPanel { try await listModels($0, environment) }
        newTaskPanel = panel
        // Started while a feature's task is on screen (as the sidebar lists it), or from a sub-task sheet of one, it goes
        // in that feature; a sub-task, in none (`NewTaskPanel.draftRequest`).
        if spaceID == activeProfileID {
            panel.planFeature = parentTask.map { sidebar.featureID(holding: $0.workspaceID) } ?? sidebar.onScreenFeatureID
        }
        let stateDirectory = Persistence.stateDirectory
        // Capture lists in the inner closures too: they are @Sendable, and
        // Swift 6.1 rejects one reading a weak var it didn't capture itself.
        panel.onRepositorySelected = { [weak self, weak panel] repository in
            let (infoSpaceID, readsBoard) = self?.taskSpace(of: repository, fromSpace: spaceID) ?? (spaceID, true)
            let anchors = self?.profiles.first { $0.id == infoSpaceID }?.anchors ?? []
            // Its agent follows, as its templates do.
            if let agent = self?.defaultTaskAgent(forSpace: infoSpaceID) { panel?.showDefaultAgent(agent) }
            Self.readNewTaskInfo(
                spaceID: infoSpaceID, folder: repository?.folder, anchors: anchors, readsBoard: readsBoard,
                stateDirectory: stateDirectory
            ) { [weak panel] info in
                panel?.update(repository: repository, info: info)
            }
        }
        panel.onReadSuggestions = { [weak self, weak panel] repository, cancellation in
            guard let listOpenIssues = self?.sideEffects.listOpenIssues else { return }
            Self.readTaskSuggestions(folder: repository.folder, listOpenIssues: listOpenIssues, cancellation: cancellation) { [weak panel] suggestions in
                panel?.update(suggestions: suggestions, for: repository)
            }
        }
        panel.onReviewProduct = { [weak self] panel, previous in
            try self?.reviewProduct(in: panel, previous: previous) ?? false
        }
        panel.onStart = { [weak self, weak panel] request in
            guard let self, let panel else { return }
            let settings = PersistedSettings.effective(Persistence.load()?.settings)
            let names = panel.nameSuggestion(for: request, using: settings.generateTaskNames ? self.sideEffects.generateTaskNames : nil)
            self.startTask(request, names: names) { [weak self, weak panel] outcome in
                // Its picture, before it closes: it folds toward the
                // task's row.
                if case .opened = outcome, let panel { self?.takeTaskSheetPicture(of: panel) }
                panel?.finishStarting(outcome)
            }
        }
        // No Repository: the home folder, as the sheet says, not the
        // space's default folder.
        let homeFolder = sideEffects.homeDirectory()
        let settings = Persistence.load()?.settings
        panel.onOpenShell = { [weak self] repository in
            guard let self else { return }
            // In the space the heading named.
            let target = self.openingSpace(of: repository, fromSpace: spaceID) ?? spaceID
            self.openPlainWorkspace(spaceID: target, folder: repository?.folder ?? homeFolder)
        }
        panel.onAddSuggested = { [weak self] anchor in
            self?.runFromRunLoop { [weak self] in self?.addAnchor(anchor, toSpace: spaceID, pickedInSheet: true) }
        }
        panel.onAddRepository = { [weak self, weak panel] in
            self?.addRepository(toSpace: spaceID, sheet: panel?.panel)
        }
        panel.onChooseRepository = { [weak self, weak panel] in
            guard let self, let panel else { return }
            self.chooseRepository(for: panel, spaceID: spaceID)
        }
        panel.onCloneProject = { [weak self, weak panel] in
            guard let self, let panel else { return }
            self.pickProject(self.askGitHubLink(), for: panel)
        }
        panel.onNewProject = { [weak self, weak panel] in
            guard let self, let panel else { return }
            self.pickProject(self.askProjectName(), for: panel)
        }
        panel.onDropProject = { [weak self, weak panel] source in
            guard let self, let panel else { return }
            self.pickProject(source, for: panel)
        }
        panel.onExistingBranch = { [weak self] repository in
            self?.showWorktreeListPalette(repositoryFolder: repository?.folder)
        }
        // In front of the Lead, its own prompt is there.
        let onScreen = activeWorkspace.flatMap { $0.profileID == spaceID ? $0 : nil }
        if parentTask == nil, onScreen?.isLead != true, leadTakingWords(inSpace: spaceID) != nil {
            panel.taskOnScreen = onScreen.map { MissionPromptText.quoted($0.title) }
            panel.onTellLead = { [weak self] in self?.tellLead($0, onScreen: $1, inSpace: spaceID) ?? false }
        }
        giveBackStrandedWords(inSpace: spaceID)
        panel.keptDrafts = parentTask == nil ? newTaskDrafts[spaceID] ?? [] : []
        panel.onDraft = { [weak self, weak panel] text in
            guard let self, let panel else { return }
            // What came while this sheet was open stays for the next one.
            let kept = (newTaskDrafts[spaceID] ?? []).filter { !panel.keptDrafts.contains($0) } + [text].compactMap(\.self)
            newTaskDrafts[spaceID] = kept.isEmpty ? nil : kept
            panel.keptDrafts = [text].compactMap(\.self)
            saveState()
        }
        panel.onDismiss = { [weak self, weak panel] in
            guard let self else { return }
            if self.newTaskPanel === panel { self.newTaskPanel = nil }
            self.startingTaskPanels.removeAll { $0 === panel }
            self.focusActiveTerminal(in: self.window)
        }
        let repositories = newTaskRepositories(of: space)
        // Before it shows: the sheet comes down at its size.
        panel.lead = leadMissionParent(inSpace: space.id)
        panel.showsTrustHint = !(settings?.startedFolderTask ?? false)
        // A sub-task's repository (none for a task without one), No
        // Repository when asked, else the one asked for, the default, the
        // first.
        let selected: String?
        if let parentTask {
            selected = parentTask.repositoryKey
        } else if withoutRepository {
            selected = nil
        } else {
            selected = [selectedKey, space.anchors.defaultAnchor?.key].compactMap { $0 }
                .first { key in repositories.contains { $0.key == key } } ?? repositories.first?.key
        }
        let isGeneral = space.id == WorkspaceProfile.defaultID
        panel.show(
            attachedTo: window,
            space: NewTaskPanel.Space(id: space.id, name: space.name, isGeneral: isGeneral),
            repositories: repositories,
            selectedKey: selected,
            parentTask: parentTask,
            agent: defaultTaskAgent(forSpace: space.id),
            homeFolder: homeFolder,
            tasksFolder: tasksFolder(settings).path,
            tasksFolderIsDefault: tasksFolder(settings).isDefault,
            joinableSpaces: profiles.filter { $0.id != WorkspaceProfile.defaultID && $0.anchors.contains(where: \.isKnown) }
                .map { NewTaskPanel.Space(id: $0.id, name: $0.name, isGeneral: false) },
            asksForRepository: isGeneral && parentTask == nil && !withoutRepository && selectedKey == nil
                && isFirstTask(settings)
        )
        if repositories.isEmpty, space.id != WorkspaceProfile.defaultID {
            suggestRepository(to: panel)
        }
        // Kept until the user starts or clears it: a proposal or a plan line
        // may take its place in this sheet.
        if !panel.keptDrafts.isEmpty { panel.fill(panel.keptText) }
        return panel
    }

    /// No repository in any space and no task yet: the first task asks for
    /// its repository instead of starting in a folder of its own. The tasks
    /// folder's folders tell tasks started before `startedTask` existed.
    func isFirstTask(_ settings: PersistedSettings?) -> Bool {
        guard !hasAnchors, settings?.startedTask != true, settings?.startedFolderTask != true,
              !workspaces.contains(where: \.isFolderTask)
        else { return false }
        let folders = (try? FileManager.default.contentsOfDirectory(atPath: tasksFolder(settings).path)) ?? []
        return folders.allSatisfy { $0.hasPrefix(".") }
    }

    /// A space has a repository or a folder.
    var hasAnchors: Bool { profiles.contains { $0.anchors.contains(where: \.isKnown) } }

    /// Once a task started, no other asks for its repository first (see
    /// `isFirstTask`), even once the spaces lose theirs.
    private func recordStartedTask() {
        guard Persistence.load()?.settings?.startedTask != true else { return }
        _ = Persistence.updateSettings(liveLayout: persistedState()) { $0.startedTask = true }
    }

    /// "Choose Repository…": picks a folder over the sheet and selects its
    /// repository: the space's, another space's (the task opens there), or
    /// one no space has (a space is born from it at Start).
    func chooseRepository(for panel: NewTaskPanel, spaceID: String) {
        sideEffects.chooseFolder("Choose", panel.panel ?? window) { [weak self, weak panel] folder in
            guard let self, let panel, let folder else { return }
            self.pickRepository(folder, for: panel, spaceID: spaceID)
        }
    }

    /// Selects `folder`'s repository in the sheet, as "Choose Repository…";
    /// `awaited`: only while the sheet still waits for that project.
    func pickRepository(_ folder: String, for panel: NewTaskPanel, spaceID: String, awaited: Bool = false) {
        pickRepository(folder, fromSpace: spaceID) { [weak self, weak panel] pick in
            guard let self else { return }
            // The sheet stopped waiting while the folder was read.
            if awaited, panel.map({ $0.panel == nil || $0.isStarting || $0.awaitedProject != folder }) ?? true {
                return projectReady(folder)
            }
            switch pick {
            case .picked(let repository):
                panel?.choose(repository)
            case .notARepository(let name):
                panel?.pickFailed("“\(name)” isn’t in a git repository: pick a repository, or No Repository.")
            case .failed(let message):
                panel?.pickFailed(message)
            }
        }
    }

    enum RepositoryPick {
        case picked(NewTaskPanel.Repository)
        /// The folder's name.
        case notARepository(String)
        case failed(String)
    }

    /// The repository holding `folder`, read off the main thread, as a
    /// task takes it from `spaceID`: the space's own, another space's (the
    /// task opens there), or one no space has (a space is born from it at
    /// the start).
    func pickRepository(_ folder: String, fromSpace spaceID: String, completion: @escaping @MainActor @Sendable (RepositoryPick) -> Void) {
        Self.pickAnchor(folder, asRepository: true) { [weak self] pick in
            guard let self else { return }
            switch pick {
            case .missing(let folder):
                completion(.failed("That folder is gone: \(folder.abbreviatedPath())"))
            case .notARepository(let folder):
                completion(.notARepository((folder as NSString).lastPathComponent))
            case .anchor(let anchor):
                guard let key = anchor.key, let folder = anchor.folder else {
                    return completion(.failed("“\(anchor.name)” has no checkout to start a task in."))
                }
                let elsewhere: NewTaskPanel.Elsewhere?
                if let owner = spaceHolding(anchor) {
                    elsewhere = owner.id == spaceID ? nil : .space(NewTaskPanel.Space(id: owner.id, name: owner.name, isGeneral: false))
                } else if projectStore.availability == .writable {
                    let name = emptySpace(named: anchor.name)?.name ?? workspaceStore.uniqueProfileName(anchor.name)
                    elsewhere = .newRepository(anchor, spaceName: name, joining: nil)
                } else {
                    return completion(.failed(Self.anchorsLockedMessage))
                }
                completion(.picked(NewTaskPanel.Repository(key: key, name: anchor.name, folder: folder, elsewhere: elsewhere)))
            }
        }
    }

    /// The space whose templates, board and default agent `repository`'s
    /// task takes: another space's; for one no space has, the space it
    /// joins or an empty one of its name, else `spaceID`, and no board.
    func taskSpace(of repository: NewTaskPanel.Repository?, fromSpace spaceID: String) -> (id: String, readsBoard: Bool) {
        switch repository?.elsewhere {
        case .space(let other)?: (other.id, true)
        case .newRepository(_, let spaceName, let joining)?: (joining?.id ?? emptySpace(named: spaceName)?.id ?? spaceID, false)
        case nil: (spaceID, true)
        }
    }

    /// "Explain this project" starts in its agent's read-only mode, for an
    /// agent that has one.
    static func startsReadOnly(_ agent: CodingAgent, description: String) -> Bool {
        readOnlyAgents.contains(agent) && description == TaskSuggestion.explainProject.description
    }

    static func readOnlyModeName(of agent: CodingAgent) -> String { agent == .codex ? "read-only sandbox" : "plan mode" }

    /// A task whose repository no space had opens where
    /// `placeNewRepository` puts that repository.
    private func placingNewRepository(_ request: NewTask.Request) -> NewTask.Request {
        guard let new = request.newRepository, let spaceID = placeNewRepository(new) else { return request }
        return request.placed(inSpace: spaceID)
    }

    /// The space that holds `anchor`'s repository as routing finds it: one
    /// listing it, or a folder around its checkout (see
    /// `SpaceRouting.anchoringSpace`).
    func spaceHolding(_ anchor: SpaceAnchor) -> WorkspaceProfile? {
        guard case .gitRepository(let commonDir) = anchor.kind, let folder = anchor.folder else { return nil }
        let identity = FolderIdentity(path: folder, commonDir: commonDir, topLevel: folder)
        return SpaceRouting.anchoringSpace(of: identity, in: profiles).flatMap { id in profiles.first { $0.id == id } }
    }

    /// The space of a repository the sheet picked that no space had, once
    /// its task is made or its shell opens: the one that took it meanwhile,
    /// the one it joins, else the space born from it (an empty one of that
    /// name, as New Space… reuses). Nil, said, when anchors can't change.
    func placeNewRepository(_ new: NewTask.NewRepository) -> String? {
        if let owner = spaceHolding(new.anchor) { return owner.id }
        guard new.anchor.key != nil, canChangeAnchors() else { return nil }
        let spaceID: String
        if let joining = new.joining, workspaceStore.addAnchor(new.anchor, toProfile: joining) {
            spaceID = joining
        } else if let empty = emptySpace(named: new.spaceName) {
            workspaceStore.setAnchors([new.anchor], forProfile: empty.id)
            spaceID = empty.id
        } else {
            spaceID = workspaceStore.createProfile(named: new.spaceName, anchors: [new.anchor], select: false).id
        }
        if let joining = new.joining, joining != spaceID {
            showToast("The space picked is gone: “\(new.anchor.name)” has a space of its own", tone: .error)
        }
        updateSidebar()
        spaceSettingsSpacesChanged()
        refreshNewTaskPanelRepositories()
        return spaceID
    }

    /// The space `repository` opens in, made when none has it. Nil, said,
    /// when it can't be.
    func openingSpace(of repository: NewTaskPanel.Repository?, fromSpace spaceID: String) -> String? {
        switch repository?.elsewhere {
        case .space(let other)?: other.id
        case .newRepository(let anchor, let spaceName, let joining)?:
            placeNewRepository(.init(anchor: anchor, spaceName: spaceName, joining: joining?.id))
        case nil: spaceID
        }
    }

    /// "New Sub-task…": the sheet in the task's space and repository (see
    /// `subtaskRepositoryKey`), under it. A task without a repository has
    /// its sub-tasks' folders in its own.
    @discardableResult
    func showNewSubtaskPanel(under parent: WorkspaceState) -> NewTaskPanel? {
        if let folder = parent.taskFolder, !parent.isLead {
            guard NiruxURLRequest.directoryExists(folder) else {
                NSSound.beep()
                return nil
            }
            return showNewPanel(
                spaceID: parent.profileID,
                parentTask: NewTaskPanel.ParentTask(workspaceID: parent.id, title: parent.title, place: .folder(folder))
            )
        }
        guard let repositoryKey = subtaskRepositoryKey(of: parent) else {
            NSSound.beep()
            return nil
        }
        return showNewPanel(
            spaceID: parent.profileID,
            parentTask: NewTaskPanel.ParentTask(workspaceID: parent.id, title: parent.title, place: .repository(key: repositoryKey))
        )
    }

    /// Where a task without a repository gets its folder (NewTask+Folder):
    /// the one picked in Settings › General, else `defaultTasksFolder`,
    /// the only one made when missing (`isDefault`).
    func tasksFolder(_ settings: PersistedSettings? = Persistence.load()?.settings) -> (path: String, isDefault: Bool) {
        settings?.tasksFolder.map { ($0, false) } ?? (defaultTasksFolder, true)
    }

    /// `~/Nirux Tasks`, made when missing.
    var defaultTasksFolder: String {
        (sideEffects.homeDirectory() as NSString).appendingPathComponent(NewTask.defaultTasksFolderName)
    }

    /// The menu bar's New Sub-task…, for the workspace in front. Not while
    /// a sheet is up: ⌘N's would come forward without the parent.
    var activeWorkspaceOffersSubtask: Bool {
        window?.attachedSheet == nil && (activeWorkspace.map(offersSubtask) ?? false)
    }

    /// The space's Lead as a Mission parent: its workspace and the column
    /// its agent runs in (or will, once a restored one resumes).
    func leadMissionParent(inSpace spaceID: String) -> NewTask.MissionParent? {
        guard let lead = leadWorkspace(inSpace: spaceID) else { return nil }
        let snapshot = ProcessSnapshot()
        let terminals = lead.columns.filter { !$0.isClosing && $0.agentUUID != nil && ($0.pty != nil || $0.deferredAgent != nil) }
        func canParent(_ column: ColumnState) -> Bool {
            column.isRestartingShell || column.runningOrDeferredAgent(snapshot: snapshot)?.isLaunchable == true
        }
        let designated = lead.leadTerminal
        let parent = designated.flatMap { canParent($0) ? $0 : nil } ?? terminals.first(where: canParent)
            ?? designated ?? terminals.first
        guard let agentUUID = parent?.agentUUID else { return nil }
        return NewTask.MissionParent(workspaceID: lead.id, agentUUID: agentUUID)
    }

    /// The agent a space's tasks start with unless the sheet says otherwise:
    /// its default (Space Settings › Defaults), else Claude Code, or who
    /// stands in for it at its plan limit.
    func defaultTaskAgent(forSpace spaceID: String) -> CodingAgent {
        defaultTaskSelection(forSpace: spaceID).agent
    }

    func defaultTaskSelection(forSpace spaceID: String) -> TaskAgentSelection {
        agentSelectionForNewTasks(SpaceDefaultsStore.defaults(forSpace: spaceID))
    }

    /// The space's repositories and folders the sheet can start from: those
    /// with a folder (a bare repository has no main checkout to find).
    func newTaskRepositories(of space: WorkspaceProfile) -> [NewTaskPanel.Repository] {
        space.anchors.compactMap { anchor in
            guard let key = anchor.key, let folder = anchor.folder else { return nil }
            var isFolder = false
            if case .folder = anchor.kind { isFolder = true }
            return NewTaskPanel.Repository(key: key, name: anchor.name, folder: folder, isFolder: isFolder)
        }
    }

    /// The sheet of a space whose repositories changed: `key` was just
    /// anchored from it, and is selected (see
    /// `NewTaskPanel.updateRepositories`).
    func refreshNewTaskPanelRepositories(selecting key: String? = nil) {
        guard let panel = newTaskPanel, panel.panel != nil,
              let space = profiles.first(where: { $0.id == panel.space.id })
        else { return }
        panel.updateRepositories(newTaskRepositories(of: space), added: key, fallback: space.anchors.defaultAnchor?.key)
    }

    /// Offers the focused terminal's repository to a space that has none,
    /// unless another space has it (as New Space… does).
    private func suggestRepository(to panel: NewTaskPanel) {
        guard projectStore.availability == .writable, let folder = activeWorkspace?.focusedWorkingDirectory else { return }
        Self.identifyOffMain(folder, timeout: max(1, sideEffects.routingTimeout)) { [weak self, weak panel] identity in
            guard let self, let panel, let identity, identity.commonDir != nil,
                  identity.anchor.key.flatMap(self.workspaceStore.profile(anchoring:)) == nil
            else { return }
            panel.setSuggestion(identity.anchor)
        }
    }

    /// Return with nothing typed: a shell in the repository's main checkout,
    /// else where a plain workspace of the space opens (its default folder,
    /// else the home folder). Named after its folder, then its branch.
    func openPlainWorkspace(spaceID: String, folder: String?) {
        let cwd = folder.flatMap { NiruxURLRequest.directoryExists($0) ? $0 : nil } ?? defaultFolder(forSpace: spaceID)
        addWorkspace(cwd: cwd, profileID: spaceID)
        saveState()
    }

    /// Fetches origin's branch, creates the worktree (or the folder, for a
    /// task without a repository) and writes the handover off the main
    /// thread, then opens the workspace and launches the agent.
    /// `completion` says how it ended; when the sheet was closed meanwhile,
    /// it comes back to show a failure. `opened` follows `.opened`, once the
    /// workspace is there, with its id and what was made.
    func startTask(
        _ request: NewTask.Request, names: Task<TaskNameSuggestion?, Never>? = nil,
        completion: @escaping @MainActor @Sendable (NewTaskPanel.Outcome) -> Void,
        opened: (@MainActor (_ workspaceID: String, _ created: CreatedTask) -> Void)? = nil
    ) {
        // Its line taken or being made a task meanwhile: nothing starts. Without the plan (off, unreadable) it
        // starts without the line.
        let line = request.planLine.flatMap { planLine($0, inSpace: request.projectID) }
        let planned = line.map { PlannedLine(spaceID: request.projectID, id: $0.id) }
        if let line, let planned {
            guard line.canBecomeTask, !startingPlanLines.contains(planned) else { return completion(.failed("A task started from this line meanwhile.")) }
            guard !line.isChecked else { return completion(.failed("“\(line.title)” was checked meanwhile: uncheck it to make it a task.")) }
            startingPlanLines.insert(planned)
        }
        createTask(request, names: names) { [weak self] named, result in
            guard let self else { return }
            if let planned { self.startingPlanLines.remove(planned) }
            switch result {
            case .failed(let message):
                completion(.failed(message))
            case .fetchFailed(let message):
                completion(.fetchFailed(message))
            case .created(let created):
                completion(.opened)
                self.recordStartedTask()
                let workspaceID = self.openTaskWorkspace(self.placingNewRepository(named), created)
                if !named.startedByLead, !named.startedByTaskAgent, let task = self.workspaces.first(where: { $0.id == workspaceID }) {
                    self.noteUserWords(toAgent: nil, in: task)
                }
                opened?(workspaceID, created)
            }
        }
    }

    /// In the space its repository belongs to, else the sheet's
    /// (docs/design/spaces.md, "Routing"). A folder has no repository: its parent's
    /// space, else the sheet's, whatever space anchors a folder above it.
    @discardableResult
    private func openTaskWorkspace(_ request: NewTask.Request, _ created: CreatedTask) -> String {
        let bornAt = Date()
        var decision = decideSpace(
            identity: created.identity, parentWorkspaceID: request.parentWorkspaceID ?? request.reportsTo?.workspaceID,
            startedFromSpaceID: request.projectID
        )
        // A task a Lead starts comes from its space's repository: it opens
        // in that space, as its parent, even when another space anchors its
        // folder (its setup script then doesn't run).
        if request.startedByLead,
           let lead = (request.reportsTo ?? request.askedBy).flatMap({ parent in workspaces.first { $0.id == parent.workspaceID && $0.isLead } }),
           decision.spaceID != lead.profileID {
            decision = decideSpace(identity: nil, parentWorkspaceID: lead.id, startedFromSpaceID: lead.profileID)
        }
        // The space picked on the iPhone, whose sharing the user agreed to.
        if request.phoneStart != nil, decision.spaceID != request.projectID {
            decision = decideSpace(identity: nil, parentWorkspaceID: nil, startedFromSpaceID: request.projectID)
        }
        let childWorkspaceID = request.productStart?.workspace ?? request.phoneStart?.asked.id.uuidString ?? UUID().uuidString
        let childAgentUUID = UUID().uuidString
        // The branch, or the folder's name as it was made.
        let label = created.checkedOutBranch ?? created.folderName ?? request.name
        let title = request.workspaceTitle ?? label
        // A Mission names its child by its branch: a folder task has none,
        // so its title stands in ("Fix login", not "Fix login (branch Fix
        // login 2)"), and `--mission tell --branch` takes that title.
        let mission = request.reportsTo.flatMap { parent in
            createMission(
                parent: parent, childWorkspaceID: childWorkspaceID, childAgentUUID: childAgentUUID,
                agent: request.agent, branch: created.folderName == nil ? label : title, reportsToTask: request.reportsToTask,
                startedByParent: request.startedByLead || request.startedByTaskAgent
            )
        }
        let asked = NewTask.askedNames(title: request.title, description: request.description, branch: request.suggestedBranch)
        OwnAct(
            kind: .start, title: title, names: [label, request.name] + asked, workspaceID: childWorkspaceID, spaceID: decision.spaceID, call: request.call
        ).note()
        addWorkspace(
            title: title,
            purpose: request.goal,
            cwd: created.workingDirectory,
            agent: request.squad == nil ? request.agent : nil, agentModel: request.model,
            usesChrome: request.usesChrome,
            profileID: decision.spaceID,
            workspaceID: childWorkspaceID,
            initialAgentUUID: childAgentUUID,
            missionID: mission?.id,
            parentWorkspaceID: request.parentWorkspaceID,
            reportsToLead: mission?.reportsToLead == true,
            reportsToTask: mission?.reportsToTask == true,
            deliveredHandover: created.handoverError == nil,
            // A folder's name is as stable as a branch: it names the
            // session too (see `SessionName`).
            worktreeBranch: created.checkedOutBranch ?? created.folderName,
            readOnly: request.readOnly,
            effort: request.effort,
            // The Lead's list_tasks says another agent started it.
            startedByAgent: request.startedByTaskAgent,
            taskStart: TaskStart(at: bornAt.timeIntervalSince1970, askedBy: request.askedBy),
            setupScript: request.squad == nil ? setupScript(for: decision) : nil,
            taskFolder: created.folderName == nil ? nil : created.path,
            activate: request.opensInFront,
            fadesBackdrop: pendingTaskSheet != nil
        )
        if let born = workspaces.first(where: { $0.id == childWorkspaceID }) {
            if request.quotaPinned { born.quotaPreference = .pinned }
            recordRequest(request, of: born, bornAt: bornAt)
            if let seats = request.squad {
                openSquad(
                    seats, in: born, handover: created.handoverError == nil ? HandoverFile.filename(for: request.agent) : nil,
                    worktreeBranch: created.checkedOutBranch ?? created.folderName, setupScript: setupScript(for: decision)
                )
            }
            if let start = request.phoneStart, let agent = NiruxCloud.Agent(rawValue: request.agent.rawValue) {
                born.cloudJournal = CloudJournal(server: start.server, title: title, agent: agent, line: .init(key: start.asked.id), cwd: born.cwd)
            }
            playTaskBirth(of: born)
        }
        if let task = request.productStart?.task ?? request.inheritedProduct ?? request.product?.id, decision.spaceID == request.projectID {
            saveState()
            do { try recordProductStart(childWorkspaceID, title: title, task: task, in: request.projectID) }
            catch { showToast(error.localizedDescription, tone: .error) }
        }
        // Opened in another space, it leaves the line planned.
        if let line = request.planLine, decision.spaceID == request.projectID {
            linkPlanLine(line, toWorkspace: childWorkspaceID, title: title, inSpace: request.projectID)
        } else if let feature = request.planFeature, decision.spaceID == request.projectID,
                  dayPlans.reading(ofSpace: request.projectID)?.active.line(feature) != nil {
            // The plan off or the feature gone meanwhile, it lists with the tasks in no feature, Move to… on its card.
            movePlanItem(.task(workspaceID: childWorkspaceID), to: .under(feature), at: .last, inSpace: request.projectID)
        }
        // The agent that proposed it hears what the user started.
        if let proposer = request.proposedByTaskAgent {
            tellProposer(proposer, mission?.reportsToTask == true
                ? "The user started the sub-task you proposed, “\(MissionPromptText.quoted(title))”, under your task: it reports to you."
                : "The user started the task you proposed, “\(MissionPromptText.quoted(title))”, but not as your sub-task: "
                    + "it doesn't report to you.")
        }
        // The sheet's trust hint has done its job once a Claude Code task
        // started in the tasks folder, where the hint applies.
        // The cheap checks first: the settings are read only for such a task.
        if case .folder(let parent, _, _) = request.place, created.folderName != nil, request.agent == .claude,
           request.opensInFront, request.parentWorkspaceID == nil {
            let settings = Persistence.load()?.settings
            if settings?.startedFolderTask != true, parent == tasksFolder(settings).path {
                _ = Persistence.updateSettings(liveLayout: persistedState()) { $0.startedFolderTask = true }
            }
        }
        saveState()
        // A hook prints its reason last.
        let gitWarning = created.gitWarning.map {
            "git reported a problem: the worktree may be incomplete.\n\n" + NewTaskPanel.lastLines(of: $0, maxLines: 12)
        }
        if request.phoneStart != nil {
            if let gitWarning { tellOfPhoneStart("“\(label)”: \(gitWarning)", workspaceID: childWorkspaceID) }
        } else if let handoverError = created.handoverError {
            NSLog("[NewTask] Handover not written in \(created.workingDirectory): \(handoverError)")
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(created.handover, forType: .string)
            presentProblem(
                "The task wasn’t handed over for “\(label)”",
                "The \(created.folderName == nil ? "worktree" : "folder") is open and the agent started without it. "
                    + "The task is on the clipboard: paste it in. "
                    + handoverError.explanation + (gitWarning.map { "\n\n" + $0 } ?? "")
            )
        } else if let gitWarning {
            presentProblem("“\(label)” is open and the agent started", gitWarning)
        }
        return childWorkspaceID
    }

    struct CreatedTask: Sendable {
        /// The worktree, or the task's folder.
        let path: String
        /// The worktree, or the space's folder in it (`Target.subdirectory`);
        /// the task's folder.
        let workingDirectory: String
        let checkedOutBranch: String?
        /// A task without a repository: its folder's name, as made (`name 2`
        /// when the name was taken).
        var folderName: String?
        let handover: String
        let handoverError: HandoverFile.TransferError?
        /// git's error, when it failed after creating the worktree.
        let gitWarning: String?
        /// `workingDirectory`'s repository, for routing.
        let identity: FolderIdentity?
    }

    enum TaskResult: Sendable {
        case fetchFailed(String)
        case created(CreatedTask)
        case failed(String)
    }

    /// Off the main thread through nonisolated functions, so the closures
    /// can't inherit this view's main-actor isolation (see `runOffMain` in
    /// the worktree cleanup). `stateDirectory` is read on the main thread:
    /// a test's environment may be gone by the time this runs.
    nonisolated static func readNewTaskInfo(
        spaceID: String,
        folder: String?,
        anchors: [SpaceAnchor],
        readsBoard: Bool = true,
        stateDirectory: URL,
        completion: @escaping @MainActor @Sendable (NewTaskPanel.ProjectInfo) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            // Each repository's board base; one the board doesn't set up
            // starts from its origin's default branch.
            let baseBranch = readsBoard ? folder.flatMap {
                boardBaseBranch(for: $0, spaceID: spaceID, anchors: anchors, stateDirectory: stateDirectory)
            } : nil
            let target = folder.flatMap { NewTask.resolveTarget(folder: $0, baseBranch: baseBranch) }
            let templates = TaskTemplates.load(spaceID: spaceID, stateDirectory: stateDirectory)
            let isOutsideGit = target == nil && folder.map(NewTask.isOutsideGit) == true
            let isGone = folder.map { !NiruxURLRequest.directoryExists($0) } ?? false
            DispatchQueue.main.async { @MainActor in
                completion(NewTaskPanel.ProjectInfo(target: target, templates: templates, isOutsideGit: isOutsideGit, isGone: isGone))
            }
        }
    }

    /// A repository's suggestions for the sheet (see `TaskSuggestion`), read
    /// off the main thread: its open issues, then its FIXMEs and TODOs, two
    /// at most. The grep keeps what it found by its 5 s or 64 KB. Once
    /// `cancellation` is cancelled, nothing more runs and nothing comes back.
    nonisolated static func readTaskSuggestions(
        folder: String, listOpenIssues: @escaping @Sendable (String) -> Data?, cancellation: BoundedProcess.Cancellation,
        completion: @escaping @MainActor @Sendable ([TaskSuggestion]) -> Void
    ) {
        DispatchQueue.global(qos: .utility).async {
            guard !cancellation.isCancelled else { return }
            let issues = listOpenIssues(folder).map(TaskSuggestion.issues(json:)) ?? []
            let grep = issues.count < 2 && !cancellation.isCancelled ? BoundedProcess.execute(
                executableURL: URL(fileURLWithPath: "/usr/bin/git"), arguments: TaskSuggestion.gitGrepArguments,
                currentDirectoryURL: URL(fileURLWithPath: folder), environment: .inherited(adding: GitDetect.readOnlyEnvironment.merging(["GIT_NO_LAZY_FETCH": "1"]) { _, new in new }),
                timeout: 5, maxStandardOutputBytes: 64 * 1024, cancellation: cancellation
            ) : nil
            let comments = grep.map { String(decoding: $0.standardOutput, as: UTF8.self) }
            let suggestions = TaskSuggestion.offered(issues: issues, todos: comments.map(TaskSuggestion.todos(gitGrep:)) ?? [])
            DispatchQueue.main.async { @MainActor in
                guard !cancellation.isCancelled else { return }
                completion(suggestions)
            }
        }
    }

    /// `isWanted`: read once more before anything is made.
    func createTask(
        _ request: NewTask.Request, isWanted: @escaping @MainActor @Sendable () -> Bool = { true },
        completion: @escaping @MainActor @Sendable (TaskResult) -> Void
    ) {
        createTask(request, names: nil, isWanted: isWanted) { _, result in completion(result) }
    }

    private func createTask(
        _ request: NewTask.Request, names: Task<TaskNameSuggestion?, Never>?, isWanted: @escaping @MainActor @Sendable () -> Bool = { true },
        completion: @escaping @MainActor @Sendable (NewTask.Request, TaskResult) -> Void
    ) {
        Task {
            if request.fetchesFirst, let target = request.target, let remote = target.remoteBranch {
                let error = await withCheckedContinuation { continuation in
                    Self.offMain({ GitWorktree.fetch(branch: remote, repoRoot: target.repository) }) {
                        continuation.resume(returning: $0)
                    }
                }
                if let start = request.phoneStart, !cloudStartOffer(on: start.server).takes(start.asked) {
                    return completion(request, .failed("This Mac stopped taking sessions from iPhones there."))
                }
                if let error { return completion(request, .fetchFailed(error)) }
            }
            let applied = request.applying(await names?.value)
            let named: NewTask.Request
            do {
                named = try briefed(applied)
            } catch {
                return completion(applied, .failed(error.localizedDescription))
            }
            guard isWanted() else { return completion(named, .failed("It was closed.")) }
            let destination = named.target.map { $0.repository + "." + named.name.replacingOccurrences(of: "/", with: "-").lowercased() }
            if let destination, !taskWorktreesBeingCreated.insert(destination).inserted {
                return completion(named, .failed("Another task is creating this worktree. Try again once it opens."))
            }
            let routes = routesByAnchor
            Self.offMain({
                Self.createTask(named, handoverFilename: HandoverFile.filename(for: named.agent), routesByAnchor: routes)
            }) { [weak self] result in
                if let destination { self?.taskWorktreesBeingCreated.remove(destination) }
                completion(named, result)
            }
        }
    }

    nonisolated private static func createTask(
        _ request: NewTask.Request, handoverFilename: String, routesByAnchor: Bool
    ) -> TaskResult {
        switch request.place {
        case .worktree(let target, let branch):
            makeTaskWorktree(request, target: target, branch: branch, handoverFilename: handoverFilename, routesByAnchor: routesByAnchor)
        case .folder(let parent, let name, let makesParent):
            makeTaskFolder(request, parent: parent, name: name, makesParent: makesParent, handoverFilename: handoverFilename)
        }
    }

    /// A new folder, never one already there (see `NewTask.makeFolder`),
    /// with the handover. Nothing else: no git, no setup script.
    nonisolated private static func makeTaskFolder(
        _ request: NewTask.Request, parent: String, name: String, makesParent: Bool, handoverFilename: String
    ) -> TaskResult {
        // Checked before the folder is made, with the longest name it may
        // get: a refusal leaves nothing behind.
        let longest = NewTask.folderHandover(
            description: request.asked, title: request.title, template: request.template,
            folder: (parent as NSString).appendingPathComponent("\(name) \(NewTask.maxFolderAttempts)")
        )
        guard longest.utf8.count <= HandoverFile.maxBytes else {
            return .failed("The task and its template are longer than 1 MB: shorten them.")
        }
        // Never inside a git repository (a dotfiles home holds the default
        // tasks folder, say, or a parent task's agent ran `git init`): the
        // agent would work in that repository. Two short lines: the sheet
        // cuts a long one in its middle.
        if !NewTask.isOutsideGit(NewTask.nearestFolder(holding: parent) ?? parent) {
            let name = (parent as NSString).lastPathComponent
            return .failed(request.parentWorkspaceID == nil
                ? "“\(name)” is inside a git repository, where a task without one doesn’t belong.\n"
                    + "Pick another folder for these tasks in Settings › General."
                : "“\(name)” is inside a git repository now, where a task without one doesn’t belong.\n"
                    + "Uncheck “Sub-task of” to give it a folder of its own.")
        }
        let folder: String
        switch NewTask.makeFolder(named: name, in: parent, makesParent: makesParent) {
        case .success(let path): folder = path
        case .failure(let error): return .failed(error.message)
        }
        let handover = NewTask.folderHandover(
            description: request.asked, title: request.title, template: request.template, folder: folder
        )
        var handoverError: HandoverFile.TransferError?
        if case .failure(let failure) = HandoverFile.deliver(handover, toDirectory: folder, filename: handoverFilename) {
            handoverError = failure
        }
        return .created(CreatedTask(
            path: folder, workingDirectory: folder, checkedOutBranch: nil, folderName: (folder as NSString).lastPathComponent,
            handover: handover, handoverError: handoverError, gitWarning: nil, identity: nil
        ))
    }

    nonisolated private static func makeTaskWorktree(
        _ request: NewTask.Request, target: NewTask.Target, branch: String, handoverFilename: String, routesByAnchor: Bool
    ) -> TaskResult {
        let start: NewTask.Start
        if let name = target.remoteBranchName {
            start = request.fetchesFirst ? .fetched(name) : .lastFetched(name)
        } else {
            start = .checkoutHead(repository: target.repository, branch: target.checkoutBranch)
        }
        let handover = NewTask.handover(
            description: request.asked, title: request.title, template: request.template, branch: branch,
            start: start, subdirectory: target.subdirectory
        )
        guard handover.utf8.count <= HandoverFile.maxBytes else {
            return .failed("The task and its template are longer than 1 MB: shorten them.")
        }
        let (path, error) = GitWorktree.create(branch: branch, repoRoot: target.repository, newBranchFrom: target.startPoint)
        guard let path else { return .failed(error ?? "git worktree add failed") }
        GitWorktree.ensureExcluded(HandoverFile.filenames, repoRoot: target.repository)
        let workingDirectory = NewTask.workingDirectory(in: path, subdirectory: target.subdirectory)
        // Where the agent starts: its prompt names the file, not a path.
        var handoverError: HandoverFile.TransferError?
        if case .failure(let failure) = HandoverFile.deliver(handover, toDirectory: workingDirectory, filename: handoverFilename) {
            handoverError = failure
        }
        return .created(CreatedTask(
            path: path,
            workingDirectory: workingDirectory,
            // Read back from the checkout: the session is named after the
            // branch it will actually work on (see `SessionName`).
            checkedOutBranch: GitWorktree.currentBranch(at: path),
            handover: handover,
            handoverError: handoverError,
            gitWarning: error,
            identity: routesByAnchor
                ? FolderIdentity.identify(workingDirectory, timeout: FolderIdentity.backgroundRoutingTimeout) : nil
        ))
    }
}
