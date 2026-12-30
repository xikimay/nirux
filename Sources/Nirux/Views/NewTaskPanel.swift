import AppKit

/// The ⌘N sheet, "New in <space>" (docs/design/spaces.md, "One door: ⌘N"): a
/// description, the repository (the space's, "No Repository", one
/// "Choose Repository…" picks, or a project cloned, made or dropped on the
/// sheet: NiruxShellView+NewProject), the agent, the template, and the branch the
/// task gets, which follows the description until the user edits it.
/// These sit in Options, folded under a line that sums them up; it opens by
/// itself when one of them needs an answer.
/// Without a repository the task gets a new folder instead (NewTask+Folder),
/// named the same way. A repository no space has gets a space of its own,
/// or joins one with a repository: that choice shows from the second
/// repository on. The first task asks for its repository.
///
/// Opened from a task's "New Sub-task…", it reads "New Sub-task in
/// <space>", and the task it starts lists under that task, in its
/// repository, while "Sub-task of “<task>”" stays checked; it needs a
/// description then.
///
/// In a space with a Lead, the text goes to it instead (`onTellLead`), with
/// the task on screen, until the user clicks Start Directly.
///
/// Start with a description hands a `NewTask.Request` to the shell and
/// waits: the sheet stays open, with the error, when the worktree or the
/// folder can't be created. Close hides it meanwhile, so the window isn't
/// held up by a long checkout; it comes back if creating fails. Start with
/// nothing typed opens a shell in the repository's main checkout, or the
/// home folder without one. Return starts; ⇧Return adds a line. Cancel
/// leaves the text typed to the space's next sheet (`onDraft`).
@MainActor
final class NewTaskPanel: NSObject, NSTextViewDelegate, NSTextFieldDelegate {
    /// One of the space's repositories or folders (its anchors).
    struct Repository: Equatable {
        let key: String
        let name: String
        /// The repository's main checkout, or the folder.
        let folder: String
        /// A folder anchor: outside git, its tasks get their folder in it.
        var isFolder = false
        /// Picked with "Choose Repository…" while the sheet's space doesn't
        /// have it. Nil: one of the space's.
        var elsewhere: Elsewhere?
    }

    /// Where a repository "Choose Repository…" picked takes its task.
    enum Elsewhere: Equatable {
        /// No space has it: once the task is made it joins `joining`, or a
        /// space named `spaceName` is born from it.
        case newRepository(SpaceAnchor, spaceName: String, joining: Space?)
        /// Another space has it: the task opens there.
        case space(Space)
    }

    /// The space the sheet creates in.
    struct Space: Equatable {
        let id: String
        let name: String
        /// General never has a repository (docs/design/spaces.md).
        let isGeneral: Bool
    }

    /// What the shell read for the selected repository: where its tasks
    /// branch from (nil: none selected, or not in a git repository) and the
    /// space's templates.
    struct ProjectInfo {
        let target: NewTask.Target?
        let templates: [TaskTemplates.Template]
        /// The selected folder has no `.git` in it or above it: surely
        /// outside git, where its tasks get folders of their own. False
        /// when git just couldn't read a repository there.
        var isOutsideGit = false
        /// The selected folder isn't there any more.
        var isGone = false
    }

    /// Asks the shell to read the repository's info off the main thread,
    /// then call `update(repository:info:)`.
    var onRepositorySelected: ((Repository?) -> Void)?
    var onReviewProduct: ((NewTaskPanel, ProductRegister.Delegation) throws -> Bool)?
    /// Creates the task, then calls `finishStarting(_:)`.
    var onStart: ((NewTask.Request) -> Void)?
    /// Nothing typed: opens a shell. The sheet is gone by then.
    var onOpenShell: ((Repository?) -> Void)?
    /// Anchors the suggested repository to the space, then calls
    /// `updateRepositories(_:selecting:)`.
    var onAddSuggested: ((SpaceAnchor) -> Void)?
    /// Picks a folder and anchors its repository to the space, then calls
    /// `updateRepositories(_:selecting:)`.
    var onAddRepository: (() -> Void)?
    /// Reads a repository's suggestions off the main thread, then calls
    /// `update(suggestions:for:)`.
    var onReadSuggestions: ((Repository, BoundedProcess.Cancellation) -> Void)?
    /// Picks a folder over the sheet, then calls `choose(_:)` with its
    /// repository, or `pickFailed(_:)`.
    var onChooseRepository: (() -> Void)?
    /// "Clone from GitHub…" and "New Project…": ask for a link or a name
    /// over the sheet, then clone or make the project, as `onDropProject`.
    var onCloneProject: (() -> Void)?
    var onNewProject: (() -> Void)?
    /// A folder or a GitHub link dropped on the sheet: cloned first for a
    /// link, then `choose(_:)` with its repository, or `pickFailed(_:)`.
    var onDropProject: ((NewProject.Source) -> Void)?
    /// Hands the Lead the text and the title of the task on screen it is
    /// about; false when it can't take them. Nil: no Lead to tell.
    var onTellLead: ((String, String?) -> Bool)?
    /// The task on screen, offered as what the text is about.
    var taskOnScreen: String?
    /// Opens the repository's worktrees. The sheet is gone by then.
    var onExistingBranch: ((Repository?) -> Void)?
    var onDismiss: (() -> Void)?
    /// What the user typed and didn't start, as the sheet closes; nil: nothing
    /// to keep. Not called for a text filled in for them (a proposal, a plan
    /// line, a product) or a sub-task's.
    var onDraft: ((String?) -> Void)?
    /// Those of the space's kept texts that are this sheet's: what it was
    /// filled in with, then what it left.
    var keptDrafts: [String] = []
    var keptText: String { keptDrafts.joined(separator: "\n\n") }

    private(set) var panel: NSPanel?
    private weak var parentWindow: NSWindow?
    private(set) var space = Space(id: WorkspaceProfile.defaultID, name: "", isGeneral: true)
    private(set) var repositories: [Repository] = []
    /// Picked with "Choose Repository…", not the space's.
    private(set) var pickedRepositories: [Repository] = []
    private(set) var selectedRepositoryKey: String?
    /// Nothing picked yet: the first task asks for its repository instead
    /// of starting in a folder of its own.
    private(set) var asksForRepository = false
    /// The folder of the project cloned or made for the sheet
    /// (`awaitProject`), and the sheet's wait for it.
    private var awaited: (folder: String, making: BoundedProcess.Cancellation)?
    var awaitedProject: String? { awaited?.folder }
    private var awaitedDoing = ""
    /// The spaces with a repository, which a new one can join.
    private(set) var joinableSpaces: [Space] = []
    /// The focused terminal's repository, offered while the space has none.
    private(set) var suggestion: SpaceAnchor?
    /// Where a shell opens without a repository.
    private var homeFolder = NSHomeDirectory()
    /// Where a task without a repository gets its folder (Settings ›
    /// General).
    private(set) var tasksFolder = NSHomeDirectory() + "/" + NewTask.defaultTasksFolderName
    /// Whether `tasksFolder` is the default one, which Start makes when
    /// it is missing.
    private(set) var tasksFolderIsDefault = true
    /// No task without a repository started yet: the sheet says that Claude
    /// Code asks to trust each new folder.
    var showsTrustHint = false
    /// The selected repository's info; nil while it is read.
    private(set) var info: ProjectInfo?
    /// The user typed a branch (or folder name) of their own: the
    /// description no longer changes it.
    private(set) var branchIsEdited = false
    /// The field holds a folder's name, not a branch.
    private(set) var namesFolder = false
    /// The name the user typed for the other kind, kept while the field
    /// shows this one: picking a repository again brings it back.
    private var otherEditedName: String?
    private var proposal: LeadProposal?
    var productStart: ProductRegister.Start? { proposal?.options.productStart }
    private var namingAttempt: (description: String, titleLimit: Int, task: Task<TaskNameSuggestion?, Never>)?
    /// Edit was clicked: the branch shows in a field.
    private(set) var isEditingBranch = false
    private(set) var isStarting = false
    /// Closed while the task starts: it shows again if starting fails.
    private(set) var isHidden = false
    /// The fetch failed and the user was told: the next Start goes from
    /// origin's branch as last fetched.
    private(set) var startsWithoutFetch = false
    /// What the empty description offers (see `TaskSuggestion`): "Explain
    /// this project" for a repository, then what the shell read in it.
    private(set) var suggestions: [TaskSuggestion] = []
    private(set) var suggestionButtons: [NSButton] = []
    /// What the last suggestion clicked filled in.
    private var suggestedText: String?
    /// The user or a proposal picked the agent or its model: the destination
    /// space's default no longer replaces them.
    private var choseAgent = false
    /// The repository they were read for: another space chosen for it
    /// reads nothing again.
    private var suggestionsKey: String?
    /// The read in flight: the next one and `dismiss()` cancel it.
    private var suggestionsRead: BoundedProcess.Cancellation?
    /// The template picked, kept while another repository's info is read:
    /// templates are the space's, the same for each.
    private var pickedTemplateName: String?
    /// The agent the task reports to (a Lead's proposal): carried into the
    /// request (see `NewTask.Request.reportsTo`).
    var reportsTo: NewTask.MissionParent? {
        didSet { if let reportsTo, lead == nil { lead = reportsTo } }
    }
    /// The space's Lead: "Report to the Lead" shows, checked (docs/design/spaces.md,
    /// "One door: ⌘N"). Nil: no Lead, no checkbox.
    var lead: NewTask.MissionParent? {
        didSet {
            updateReportCheckbox()
            if lead != nil, oldValue == nil { reportCheckbox.state = .on }
            layout()
        }
    }
    let reportCheckbox = NSButton(checkboxWithTitle: "Report to the Lead", target: nil, action: nil)
    /// The task's agent that proposed this sub-task (`start_task` with
    /// "Starts tasks without asking" off): it reports to that agent while
    /// "Sub-task of" stays checked, and "Report to the Lead" hides
    /// meanwhile.
    var reportsToTaskAgent: NewTask.MissionParent? {
        didSet {
            updateReportCheckbox()
            layout()
        }
    }
    /// The proposal was closed without starting anything: its agent hears so.
    var onDeclineProposal: (() -> Void)?
    /// Who proposed what the sheet holds (`prefill`): the heading keeps
    /// saying so.
    private var proposedBy: String?
    /// The day plan's line the sheet starts a task from (see `NewTask.Request.planLine`).
    var planLine: String?
    private(set) var product: ProductRegister.Delegation?
    /// The day plan's feature the task goes in (see `NewTask.Request.planFeature`).
    var planFeature: String?

    /// "Report to the Lead" shows with a Lead, unless the sub-task a task's
    /// agent proposed is checked: that one reports to the agent.
    private func updateReportCheckbox() {
        let hidden = lead == nil || (reportsToTaskAgent != nil && subtaskParentID != nil) || !opensInSheetSpace || isReadOnly
        reportCheckbox.isHidden = hidden
        reportHint.isHidden = hidden
    }

    /// A task the new one goes under in the sidebar, and where it works:
    /// its sub-tasks work there too.
    struct ParentTask: Equatable {
        enum Place: Equatable {
            /// One of the space's repositories, by key.
            case repository(key: String)
            /// Its own folder, a task without a repository: its sub-tasks
            /// get theirs in it.
            case folder(String)
        }

        let workspaceID: String
        let title: String
        let place: Place

        var repositoryKey: String? {
            if case .repository(let key) = place { return key }
            return nil
        }

        var folder: String? {
            if case .folder(let folder) = place { return folder }
            return nil
        }
    }

    /// "New Sub-task…": "Sub-task of “<title>”" shows, checked. Nil: no
    /// checkbox.
    private(set) var parentTask: ParentTask?
    let subtaskCheckbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)

    /// The parent task while its checkbox is checked.
    var subtaskParentID: String? {
        subtaskCheckbox.state == .on ? parentTask?.workspaceID : nil
    }

    /// The folder of the task without a repository the new one is a
    /// sub-task of, while checked: its folder goes there.
    private var subtaskFolder: String? {
        subtaskParentID == nil ? nil : parentTask?.folder
    }

    /// A sub-task, checked, of a task whose repository the sheet can't
    /// select (it left the space): it never starts in another one.
    private var subtaskLostItsRepository: Bool {
        guard subtaskParentID != nil, let key = parentTask?.repositoryKey else { return false }
        return selectedRepositoryKey != key || selectedRepository == nil
    }


    private let reportHint = NSTextField(wrappingLabelWithString:
        "The Lead tracks this task and answers questions. Amber means it needs you.")

    /// How Start's work ended.
    enum Outcome: Equatable {
        /// The workspace opened: the sheet closes.
        case opened
        /// Nothing was created.
        case failed(String)
        /// Origin's branch couldn't be fetched; nothing was created.
        case fetchFailed(String)
    }

    let headingLabel = NSTextField(labelWithString: "")
    let descriptionView = NewTaskTextView()
    let placeholderLabel = PassThroughLabel(labelWithString: "")
    let repositoryPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    /// Where a new repository goes, once a space has one.
    let spacePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let agentPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let modelPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let listModels: (CodingAgent) async throws -> [AgentModels.Choice]
    private var modelLoad: Task<Void, Never>?
    var selectedModel: String? { modelPopup.selectedItem?.representedObject as? String }
    /// For the agents that take one (see `WorkspaceState.effort`).
    let effortPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    var selectedEffort: AgentEffort? {
        effortPopup.isHidden ? nil : (effortPopup.selectedItem?.representedObject as? String).flatMap(AgentEffort.init(rawValue:))
    }

    let templatePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    /// Start Directly was clicked, or a repository picked from outside.
    private var startsDirectly = false
    var tellsLead: Bool { onTellLead != nil && !startsDirectly }
    /// "Start Directly", or "Tell the Lead" to go back.
    let leadButton = NSButton(title: "", target: nil, action: nil)
    let onScreenCheckbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private var opensOptions = false
    var showsOptions: Bool { opensOptions && !tellsLead }
    let optionsButton = NSButton(title: "Options", target: nil, action: nil)
    private let optionsBox = FlippedView()
    /// What Options holds, while folded.
    let summaryLabel = NSTextField(labelWithString: "")
    /// The branch and where it starts from, where a shell opens, or why no
    /// task can start.
    let lineLabel = NSTextField(labelWithString: "")
    let editBranchButton = NSButton(title: "Edit", target: nil, action: nil)
    let branchField = NSTextField()
    let fromLabel = NSTextField(labelWithString: "")
    /// Under the line, until a task without a repository has started.
    let trustHint = NSTextField(wrappingLabelWithString: "")
    /// Claude Code only (see `WorkspaceState.usesChrome`).
    let chromeCheckbox = NSButton(checkboxWithTitle: "Use Chrome", target: nil, action: nil)
    private var usesChrome: Bool { selectedAgent == .claude && chromeCheckbox.state == .on }
    let errorLabel = NSTextField(wrappingLabelWithString: "")
    let existingBranchButton = NSButton(title: "Existing Branch…", target: nil, action: nil)
    let startButton = NSButton(title: "Start", target: nil, action: nil)
    let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)

    static let noTemplateTitle = "No Template"
    static let noRepositoryTitle = "No Repository"
    static let chooseRepositoryTitle = "Choose Repository…"
    static let cloneProjectTitle = "Clone from GitHub…"
    static let newProjectTitle = "New Project…"
    static let asksText = "The repository names the space. Choose No Repository for a separate folder."
    /// Tags of the repository popup's items that add one instead of
    /// selecting it.
    static let addSuggestedTag = 1
    static let addRepositoryTag = 2
    /// The "No Repository" item: a task in a folder of its own.
    static let noRepositoryTag = 3
    /// "Choose Repository…": picks one, anchored or not.
    static let chooseRepositoryTag = 4
    static let cloneProjectTag = 5
    static let newProjectTag = 6

    private let content = NewTaskContentView()
    private let descriptionBox = FlippedView()
    private let descriptionScroll = NSScrollView()

    private static let width: CGFloat = 620
    private static let margin: CGFloat = 22

    init(listModels: @escaping (CodingAgent) async throws -> [AgentModels.Choice]) {
        self.listModels = listModels
        super.init()
    }

    /// `selectedKey`: the space's default repository, nil for No
    /// Repository; `agent`: the one its tasks start by default;
    /// `asksForRepository`: nothing selected until the user picks.
    func show(
        attachedTo window: NSWindow, space: Space, repositories: [Repository], selectedKey: String?,
        parentTask: ParentTask? = nil, agent: CodingAgent, homeFolder: String, tasksFolder: String,
        tasksFolderIsDefault: Bool = true, joinableSpaces: [Space] = [], asksForRepository: Bool = false
    ) {
        parentWindow = window
        self.space = space
        self.parentTask = parentTask
        self.repositories = repositories
        self.joinableSpaces = joinableSpaces
        self.asksForRepository = asksForRepository
        opensOptions = asksForRepository
        self.homeFolder = homeFolder
        self.tasksFolder = tasksFolder
        self.tasksFolderIsDefault = tasksFolderIsDefault
        selectedRepositoryKey = repositories.contains { $0.key == selectedKey } ? selectedKey : nil
        let panel = buildPanel()
        self.panel = panel
        agentPopup.selectItem(at: CodingAgent.launchable.firstIndex(of: agent) ?? 0)
        reloadModels()
        updateForSubtask()
        rebuildRepositoryPopup()
        // Laid out first: the sheet comes down at its size.
        repositoryChanged()
        window.beginSheet(panel)
        panel.makeFirstResponder(descriptionView)
    }

    func focus() {
        panel?.makeKeyAndOrderFront(nil)
    }

    /// The heading says what the sheet makes, in its space. A sub-task is
    /// new work, where its task works: the Repository popup and Existing
    /// Branch… (see `refresh`) show only without one.
    private func updateForSubtask() {
        if let proposedBy { return headingLabel.stringValue = "Proposed by \(proposedBy) · \(space.name)" }
        if tellsLead { return headingLabel.stringValue = "To the Lead of \(space.name)" }
        headingLabel.stringValue = "\(subtaskParentID == nil ? "New" : "New Sub-task") in \(destinationSpaceName)"
    }

    /// Where the selected repository takes a task of its own; nil for one
    /// of the space's, and for a sub-task, which works where its task does.
    private var selectedElsewhere: Elsewhere? {
        subtaskParentID == nil ? selectedRepository?.elsewhere : nil
    }

    /// The space the task opens in.
    private var destinationSpaceName: String {
        switch selectedElsewhere {
        case .space(let other)?: other.name
        case .newRepository(_, let spaceName, let joining)?: joining?.name ?? spaceName
        case nil: space.name
        }
    }

    /// The task opens in the sheet's space: its Lead and day plan apply.
    private var opensInSheetSpace: Bool {
        switch selectedElsewhere {
        case .space?: false
        case .newRepository(_, _, let joining)?: joining?.id == space.id
        case nil: true
        }
    }

    func dismiss() {
        guard let panel else { return }
        modelLoad?.cancel()
        suggestionsRead?.cancel()
        awaited?.making.cancel()
        panel.sheetParent?.endSheet(panel)
        panel.orderOut(nil)
        self.panel = nil
        namingAttempt?.task.cancel()
        namingAttempt = nil
        isHidden = false
        onDismiss?()
    }

    /// Close while the task starts: the work goes on.
    private func hide() {
        guard let panel, isStarting, !isHidden else { return }
        panel.sheetParent?.endSheet(panel)
        panel.orderOut(nil)
        isHidden = true
    }

    /// Shows the sheet again: ⌘N while it is hidden, or a failure.
    func reshow() {
        guard let panel, isHidden, let parentWindow else { return }
        isHidden = false
        parentWindow.beginSheet(panel)
    }

    // MARK: - Values

    var selectedRepository: Repository? {
        allRepositories.first { $0.key == selectedRepositoryKey }
    }

    /// The space's repositories, then those picked that it doesn't have.
    var allRepositories: [Repository] {
        repositories + pickedRepositories.filter { picked in !repositories.contains { $0.key == picked.key } }
    }

    /// The description, trimmed: empty opens a shell.
    var taskText: String {
        descriptionView.string.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Nil for "No Template", the first item.
    var selectedTemplate: TaskTemplates.Template? {
        let index = templatePopup.indexOfSelectedItem
        return index > 0 ? info?.templates[safe: index - 1] : nil
    }

    var selectedAgent: CodingAgent {
        CodingAgent.launchable[safe: agentPopup.indexOfSelectedItem] ?? .claude
    }

    var branch: String {
        branchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The space's repositories changed while the sheet is open: `added`
    /// was just anchored from its popup ("Add “…”", "Add Repository…"),
    /// the user's choice, selected. Otherwise the user's choice stays: No
    /// Repository, the repository picked, a sub-task's repository (none
    /// once it's gone: the sheet then refuses to start); one picked that
    /// left the space gives way to `fallback`, the space's default.
    func updateRepositories(_ repositories: [Repository], added key: String?, fallback: String?) {
        guard panel != nil else { return }
        self.repositories = repositories
        if !repositories.isEmpty { suggestion = nil }
        let previous = selectedRepositoryKey
        let previousElsewhere = selectedRepository?.elsewhere
        let listed = allRepositories
        let isListed = { (candidate: String) in listed.contains { $0.key == candidate } }
        if subtaskParentID != nil, let parentKey = parentTask?.repositoryKey {
            // A sub-task stays in its task's repository, the popup hidden.
            selectedRepositoryKey = isListed(parentKey) ? parentKey : nil
        } else if let key, isListed(key) {
            selectedRepositoryKey = key
        } else if let previous, !isListed(previous) {
            selectedRepositoryKey = fallback.flatMap { isListed($0) ? $0 : nil } ?? repositories.first?.key
        }
        rebuildRepositoryPopup()
        // A picked repository a space took meanwhile: that space's info.
        if selectedRepositoryKey != previous || selectedRepository?.elsewhere != previousElsewhere || info == nil {
            repositoryChanged()
        } else {
            refresh()
        }
    }

    /// The focused terminal's repository, once git has named it: offered
    /// while the space has none.
    func setSuggestion(_ anchor: SpaceAnchor?) {
        guard panel != nil, repositories.isEmpty, !space.isGeneral else { return }
        suggestion = anchor
        rebuildRepositoryPopup()
        refresh()
    }

    /// The repository "Choose Repository…" picked, selected: one of the
    /// space's, or one it doesn't have (`Repository.elsewhere`), which
    /// gets a space of its own until the user picks one for it to join.
    func choose(_ repository: Repository) {
        guard panel != nil, !isStarting else { return }
        if !repositories.contains(where: { $0.key == repository.key }) {
            pickedRepositories.removeAll { $0.key == repository.key }
            pickedRepositories.append(repository)
        }
        asksForRepository = false
        awaited = nil
        selectedRepositoryKey = repository.key
        startsDirectly = true
        if case .newRepository? = selectedElsewhere, !joinableSpaces.isEmpty { opensOptions = true }
        hideError()
        rebuildRepositoryPopup()
        repositoryChanged()
    }

    /// "Choose Repository…" picked nothing a task can start in: says why.
    func pickFailed(_ message: String) {
        guard panel != nil else { return }
        awaited = nil
        showError(message)
    }

    /// Says what is cloned or made for the sheet ("cloning acme/Widget into
    /// ~/Developer"), and waits for that folder until it is picked, fails,
    /// or the user picks another: typing keeps the line, Start waits.
    func awaitProject(_ folder: String, doing: String, making: BoundedProcess.Cancellation) {
        guard panel != nil else { return }
        awaited = (folder, making)
        awaitedDoing = doing
        startsDirectly = true
        refresh()
        showError(doing.prefix(1).uppercased() + doing.dropFirst() + "…", color: Theme.Color.textSecondary)
    }

    /// What a drop on the sheet names: one folder, or a GitHub link.
    static func project(in pasteboard: NSPasteboard) -> NewProject.Source? {
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            guard urls.count == 1, (try? urls[0].resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { return nil }
            return .folder(urls[0].path)
        }
        return (pasteboard.string(forType: .URL) ?? pasteboard.string(forType: .string))
            .flatMap { NewProject.GitHubLink($0, ownerAndNameAlone: false) }.map { .gitHub($0) }
    }

    /// A drop, as `onDropProject` takes it: not while the task starts, nor
    /// on a Lead's proposal, which offers no repository from outside.
    func drop(_ project: NewProject.Source) {
        guard panel != nil, !isStarting, proposedBy == nil else { return }
        onDropProject?(project)
    }

    /// A line a task starts from (a planned session's Start, Make It a Task): what the task is asked.
    func prefill(_ text: String, planLine: String?, product: ProductRegister.Delegation?) {
        guard panel != nil else { return }
        leaveDraft(draft)
        onTellLead = nil
        self.planLine = planLine
        self.product = product
        if product != nil { planFeature = nil }
        if descriptionView.string != text { descriptionView.string = text }
        hideError()
        refresh()
    }

    /// A proposal (`start_task` with "Starts tasks without asking" off),
    /// from the Lead or a task's agent: its description, and its template,
    /// picked once the repository's templates are read.
    func prefill(_ proposal: LeadProposal, proposedBy: String = "the Lead") {
        guard panel != nil else { return }
        onTellLead = nil
        product = nil
        self.proposal = proposal
        planLine = proposal.planLine
        // It goes where its proposer put it.
        planFeature = nil
        descriptionView.string = proposal.sheetDescription
        if let selection = proposal.selection, let index = CodingAgent.launchable.firstIndex(of: selection.agent) {
            choseAgent = true
            if selectedAgent != selection.agent {
                agentPopup.selectItem(at: index)
                reloadModels()
            }
            selectModel(selection.model)
        }
        effortPopup.select(effortPopup.itemArray.first { $0.representedObject as? String == proposal.options.effort?.rawValue })
        pickedTemplateName = proposal.templateName
        let branch = proposal.options.branch
        if let branch, namesFolder {
            otherEditedName = branch
        } else if let branch {
            branchField.stringValue = branch
            branchIsEdited = true
        }
        self.proposedBy = proposedBy
        opensOptions = true
        // Its Lead hears about tasks in its own space only.
        rebuildRepositoryPopup()
        updateForSubtask()
        hideError()
        refresh()
        // It comes while the user types elsewhere: no field takes the keys,
        // and neither Return nor Escape answers it until they edit
        // something here (a click, or ⌘Return, still does).
        panel?.makeFirstResponder(nil)
        startButton.keyEquivalent = ""
        cancelButton.keyEquivalent = ""
    }

    /// The repository's info, read by the shell. Ignored when another
    /// repository was selected since, or another space chosen for it.
    func update(repository: Repository?, info: ProjectInfo) {
        guard panel != nil, repository?.key == selectedRepositoryKey, repository?.elsewhere == selectedRepository?.elsewhere
        else { return }
        let previousTemplate = selectedTemplate?.name ?? pickedTemplateName
        self.info = info
        hideError()
        startsWithoutFetch = false
        templatePopup.removeAllItems()
        // Menu items, not addItem(withTitle:), which drops a title already
        // there: indexes must match `info.templates`.
        templatePopup.menu?.addItem(NSMenuItem(title: Self.noTemplateTitle, action: nil, keyEquivalent: ""))
        for template in info.templates {
            templatePopup.menu?.addItem(NSMenuItem(title: template.name, action: nil, keyEquivalent: ""))
        }
        templatePopup.selectItem(at: previousTemplate.flatMap { name in
            info.templates.firstIndex { $0.name.caseInsensitiveCompare(name) == .orderedSame }.map { $0 + 1 }
        } ?? 0)
        templatePopup.isEnabled = !isStarting
        if noTaskReason != nil { opensOptions = true }
        refresh()
    }

    /// The repository's suggestions, read by the shell. Ignored when another
    /// repository was selected since.
    func update(suggestions: [TaskSuggestion], for repository: Repository) {
        guard panel != nil, repository.key == selectedRepositoryKey else { return }
        setSuggestions(suggestions)
        refresh()
    }

    private func setSuggestions(_ suggestions: [TaskSuggestion]) {
        self.suggestions = suggestions
        suggestionButtons.forEach { $0.removeFromSuperview() }
        suggestionButtons = suggestions.enumerated().map { index, suggestion in
            let button = NSButton(title: suggestion.title, target: self, action: #selector(suggestionClicked(_:)))
            button.bezelStyle = .push
            button.controlSize = .small
            button.font = Theme.Font.caption
            button.lineBreakMode = .byTruncatingTail
            button.tag = index
            button.toolTip = suggestion.description
            button.setAccessibilityLabel("Suggested task: \(suggestion.title)")
            descriptionBox.addSubview(button)
            return button
        }
    }

    @objc func suggestionClicked(_ sender: NSButton) {
        guard let suggestion = suggestions[safe: sender.tag], !isStarting else { return }
        suggestedText = suggestion.description
        fill(suggestion.description)
    }

    /// A text ready to start or edit: a suggestion's, or the space's draft.
    func fill(_ text: String) {
        descriptionView.string = text
        descriptionView.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        descriptionView.scrollRangeToVisible(descriptionView.selectedRange())
        panel?.makeFirstResponder(descriptionView)
        textDidChange(Notification(name: NSText.didChangeNotification, object: descriptionView))
    }

    private func leaveDraft(_ text: String?) {
        guard proposal == nil, planLine == nil, product == nil, subtaskParentID == nil else { return }
        onDraft?(text)
    }

    /// The text to give back: none when blank, or a suggestion's untouched.
    private var draft: String? {
        taskText.isEmpty || taskText == suggestedText ? nil : descriptionView.string
    }

    /// "Explain this project" as its chip fills it in, word for word: in a
    /// repository, no template, no Lead or parent task waiting on it, for an
    /// agent with a read-only mode (Grok has none). It has nothing to report.
    var isReadOnly: Bool {
        NiruxShellView.startsReadOnly(selectedAgent, description: taskText)
            && selectedRepository?.isFolder == false && selectedTemplate == nil && proposal == nil && subtaskParentID == nil
    }

    /// Called by the shell once Start's work is over.
    func finishStarting(_ outcome: Outcome) {
        isStarting = false
        let message: String
        switch outcome {
        case .opened:
            return dismiss()
        case .failed(let error):
            message = error
            opensOptions = true
        case .fetchFailed(let error):
            let branch = info?.target?.remoteBranchName ?? "origin’s branch"
            message = "Couldn’t fetch \(branch): \(error)\nStart again to start from \(branch) as last fetched."
            startsWithoutFetch = true
        }
        let wasHidden = isHidden
        reshow()
        setControlsEnabled(true)
        showError(message)
        if wasHidden {
            // It comes back while the user types elsewhere: no field takes
            // the keys, and neither Return nor Escape answers it until they
            // edit something here (⌘Return and a click still do).
            panel?.makeFirstResponder(nil)
            startButton.keyEquivalent = ""
            cancelButton.keyEquivalent = ""
        } else {
            // The field being edited lost the focus when it was disabled.
            beginEditingBranch()
        }
    }

    /// The user edits the sheet: Return starts and Escape cancels again.
    private func restoreReturnKey() {
        startButton.keyEquivalent = "\r"
        cancelButton.keyEquivalent = "\u{1b}"
    }

    // MARK: - Actions

    @objc func startAction(_ sender: Any?) {
        guard panel != nil, !isStarting else { return }
        // Not in what was selected before: the project asked for isn't there yet.
        guard awaitedProject == nil else {
            NSSound.beep()
            return showError("Still \(awaitedDoing): start once it’s picked, or pick another repository.", color: Theme.Color.textSecondary)
        }
        if let product {
            do {
                guard try onReviewProduct?(self, product) == true else {
                    return showError("Product or the day plan changed. Review the text and start again.", color: Theme.Color.textSecondary)
                }
            } catch {
                return showError(error.localizedDescription)
            }
        }
        guard !taskText.isEmpty else {
            // A sub-task is a task: nothing to start yet.
            guard subtaskParentID == nil else { return NSSound.beep() }
            let open = onOpenShell
            let repository = selectedRepository
            leaveDraft(nil)
            dismiss()
            open?(repository)
            return
        }
        if tellsLead { return tellLead() }
        guard let request = draftRequest() else { return }
        leaveDraft(nil)
        restoreReturnKey()
        hideError()
        isStarting = true
        setControlsEnabled(false)
        onStart?(request)
    }

    private func tellLead() {
        guard !TypedPromptSanitizer.readsAsCommand(taskText) else {
            return showError("The Lead would run this as a command: start with a word.")
        }
        guard taskText.unicodeScalars.count <= Squad.maxUserTextLength else {
            return showError("A message holds at most \(Squad.maxUserTextLength) characters.")
        }
        guard onTellLead?(taskText, onScreenCheckbox.state == .on ? taskOnScreen : nil) == true else {
            return showError("The Lead isn’t running. Start directly, or open the Lead first.")
        }
        leaveDraft(nil)
        dismiss()
    }

    @objc func leadAction(_ sender: Any?) {
        startsDirectly.toggle()
        awaited = nil
        restoreReturnKey()
        hideError()
        panel?.makeFirstResponder(descriptionView)
        refresh()
    }

    @objc func cancelAction(_ sender: Any?) {
        if isStarting { return hide() }
        let declined = onDeclineProposal
        onDeclineProposal = nil
        leaveDraft(draft)
        dismiss()
        declined?()
    }

    @objc func existingBranchAction(_ sender: Any?) {
        guard !isStarting else { return }
        let open = onExistingBranch
        let repository = selectedRepository
        leaveDraft(draft)
        dismiss()
        open?(repository)
    }

    @objc func editBranchAction(_ sender: Any?) {
        beginEditingBranch()
    }

    @objc func optionsAction(_ sender: Any?) {
        opensOptions.toggle()
        // Not left in a field that is folded away.
        if !showsOptions, let focused = panel?.firstResponder as? NSView, focused.isDescendant(of: optionsBox) {
            panel?.makeFirstResponder(descriptionView)
        }
        refresh()
    }

    @objc func subtaskToggled(_ sender: Any?) {
        restoreReturnKey()
        updateForSubtask()
        updateReportCheckbox()
        layout()
        // Checked again: back in the task's repository.
        if subtaskParentID != nil, let key = parentTask?.repositoryKey, key != selectedRepositoryKey,
           repositories.contains(where: { $0.key == key }) {
            selectedRepositoryKey = key
            selectRepositoryItem()
            repositoryChanged()
        } else {
            refresh()
        }
    }

    @objc func repositoryPopupChanged(_ sender: Any?) {
        guard let item = repositoryPopup.selectedItem else { return }
        switch item.tag {
        case Self.addSuggestedTag:
            selectRepositoryItem()
            if let suggestion { onAddSuggested?(suggestion) }
        case Self.addRepositoryTag:
            selectRepositoryItem()
            onAddRepository?()
        case Self.chooseRepositoryTag:
            selectRepositoryItem()
            onChooseRepository?()
        case Self.cloneProjectTag:
            selectRepositoryItem()
            onCloneProject?()
        case Self.newProjectTag:
            selectRepositoryItem()
            onNewProject?()
        default:
            let key = item.tag == Self.noRepositoryTag ? nil : item.representedObject as? String
            let wasAsking = asksForRepository
            asksForRepository = false
            guard key != selectedRepositoryKey || wasAsking else { return }
            awaited = nil
            selectedRepositoryKey = key
            repositoryChanged()
        }
    }

    /// The new repository joins the space picked, or gets its own: its
    /// templates and Lead are read again.
    @objc func spacePopupChanged(_ sender: Any?) {
        restoreReturnKey()
        guard let index = pickedRepositories.firstIndex(where: { $0.key == selectedRepositoryKey }),
              case .newRepository(let anchor, let spaceName, _)? = pickedRepositories[index].elsewhere
        else { return }
        let id = spacePopup.selectedItem?.representedObject as? String
        pickedRepositories[index].elsewhere = .newRepository(anchor, spaceName: spaceName, joining: joinableSpaces.first { $0.id == id })
        repositoryChanged()
    }

    @objc func templateChanged(_ sender: Any?) {
        restoreReturnKey()
        refresh()
    }

    /// The trust hint is Claude Code's.
    @objc func agentChanged(_ sender: Any?) {
        choseAgent = true
        restoreReturnKey()
        reloadModels()
        refresh()
    }

    /// The default agent of the space the task opens in, unless the user or
    /// a proposal picked one.
    func showDefaultAgent(_ agent: CodingAgent) {
        guard panel != nil, !choseAgent, agent != selectedAgent, let index = CodingAgent.launchable.firstIndex(of: agent) else { return }
        agentPopup.selectItem(at: index)
        reloadModels()
        refresh()
    }

    @objc private func modelChanged(_ sender: Any?) {
        choseAgent = true
        restoreReturnKey()
    }

    @objc private func launchOptionChanged(_ sender: Any?) { restoreReturnKey() }

    private func selectModel(_ model: String?) {
        guard let model else { return modelPopup.selectItem(at: 0) }
        if let item = modelPopup.itemArray.first(where: { $0.representedObject as? String == model }) {
            modelPopup.select(item)
        } else {
            // A proposal can name an unlisted Codex model or a full Claude ID.
            modelPopup.select(addModelItem(title: model, slug: model))
        }
    }

    @discardableResult
    private func addModelItem(title: String, slug: String? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.representedObject = slug
        modelPopup.menu?.addItem(item)
        return item
    }

    private func reloadModels() {
        modelLoad?.cancel()
        modelPopup.removeAllItems()
        modelPopup.addItem(withTitle: "Default")
        let agent = selectedAgent
        modelPopup.toolTip = "Loading models for \(agent.productName)…"
        let status = addModelItem(title: "Loading models…")
        status.isEnabled = false
        modelLoad = Task { [weak self, listModels] in
            guard !Task.isCancelled else { return }
            do {
                let choices = try await listModels(agent)
                guard !Task.isCancelled, let self else { return }
                let selected = selectedModel
                modelPopup.removeAllItems()
                modelPopup.addItem(withTitle: "Default")
                for choice in choices {
                    addModelItem(title: choice.label, slug: choice.slug)
                }
                selectModel(selected)
                modelPopup.toolTip = "Model for \(agent.productName)"
            } catch {
                guard !Task.isCancelled else { return }
                status.title = "Models unavailable"
                status.toolTip = error.localizedDescription
                self?.modelPopup.toolTip = error.localizedDescription
            }
        }
    }

    private func repositoryChanged() {
        if info != nil { pickedTemplateName = selectedTemplate?.name }
        hideError()
        info = nil
        startsWithoutFetch = false
        templatePopup.isEnabled = false
        let readsSuggestions = selectedRepositoryKey != suggestionsKey
        if readsSuggestions {
            suggestionsKey = selectedRepositoryKey
            suggestionsRead?.cancel()
            suggestionsRead = nil
            setSuggestions(selectedRepository.map { $0.isFolder ? [] : [.explainProject] } ?? [])
        }
        refresh()
        onRepositorySelected?(selectedRepository)
        if readsSuggestions, let repository = selectedRepository, !repository.isFolder {
            let read = BoundedProcess.Cancellation()
            suggestionsRead = read
            // After the prefill that follows `show`: a description filled in
            // (a proposal, a plan line) or a sub-task never shows them.
            DispatchQueue.main.async { [weak self] in
                guard let self, !read.isCancelled, ["", keptText].contains(descriptionView.string), subtaskParentID == nil else { return }
                onReadSuggestions?(repository, read)
            }
        }
    }

    /// Where Start makes the task from what is selected.
    enum Destination: Equatable {
        /// A worktree of the repository, on the branch the field names.
        case worktree(NewTask.Target)
        /// A new folder in this one, named as the field says.
        case folder(parent: String)
    }

    /// Nil while the repository is read, or when it can't start there
    /// (`noTaskReason`). Without a repository, or for a sub-task of a task
    /// without one, a folder: in the tasks folder, or in that task's. A
    /// folder of the space surely outside git holds its tasks' folders.
    var destination: Destination? {
        if let subtaskFolder { return .folder(parent: subtaskFolder) }
        if subtaskLostItsRepository { return nil }
        guard let repository = selectedRepository else { return asksForRepository ? nil : .folder(parent: tasksFolder) }
        guard let info else { return nil }
        if let target = info.target { return .worktree(target) }
        return repository.isFolder && info.isOutsideGit ? .folder(parent: repository.folder) : nil
    }

    /// The folder holding the new one is made when missing only for the
    /// default tasks folder: any other is the user's, and gone (a renamed
    /// folder, a volume not mounted, a parent task's folder deleted) means
    /// the task can't start there.
    var makesParentFolder: Bool { tasksFolderIsDefault && subtaskFolder == nil && selectedRepository == nil }

    /// The request for the values on screen, or nil with the reason shown.
    private func draftRequest() -> NewTask.Request? {
        guard info != nil else {
            showError(selectedRepository == nil ? "Reading templates…" : "Reading repository…")
            return nil
        }
        let place: NewTask.Place
        switch destination {
        case nil:
            showError(noTaskReason ?? "No repository to start from.")
            return nil
        case .worktree(let target):
            guard !branch.isEmpty else {
                showError("Name the branch.")
                beginEditingBranch()
                return nil
            }
            place = .worktree(target, branch: branch)
        case .folder(let parent):
            guard let name = NewTask.cleanedFolderName(branch) else {
                showError("Name the folder.")
                beginEditingBranch()
                return nil
            }
            place = .folder(parent: parent, name: name, makesParent: makesParentFolder)
        }
        // A task's agent proposed it: it reports there, as a sub-task only.
        let agentParent = subtaskParentID == nil ? nil : reportsToTaskAgent
        var request = NewTask.Request(
            description: taskText, template: selectedTemplate, agent: selectedAgent, model: selectedModel,
            projectID: space.id, place: place, fetchesFirst: !startsWithoutFetch,
            reportsTo: agentParent ?? (lead != nil && reportCheckbox.state == .on && opensInSheetSpace && !isReadOnly ? (reportsTo ?? lead) : nil),
            parentWorkspaceID: subtaskParentID
        )
        request.route(to: selectedElsewhere)
        request.reportsToTask = agentParent != nil
        request.proposedByTaskAgent = reportsToTaskAgent
        // A plan line is its space's: one opened elsewhere stays planned.
        request.planLine = opensInSheetSpace ? planLine : nil
        request.product = opensInSheetSpace ? product : nil
        request.productStart = opensInSheetSpace ? productStart : nil
        request.planFeature = opensInSheetSpace && planLine == nil && subtaskParentID == nil ? planFeature : nil
        request.usesChrome = usesChrome
        request.effort = selectedEffort
        request.readOnly = isReadOnly
        if let proposal, taskText.firstLine == (proposal.options.title ?? proposal.description.firstLine) {
            request.title = proposal.options.title
            request.goal = proposal.options.goal
            request.askedBy = proposal.parent
        }
        return request
    }

    func nameSuggestion(for request: NewTask.Request, using generate: TaskNameSuggestion.Generator?) -> Task<TaskNameSuggestion?, Never>? {
        guard proposal == nil, !branchIsEdited, let generate else {
            namingAttempt?.task.cancel()
            namingAttempt = nil
            return nil
        }
        let description = request.description
        let limit = request.parentWorkspaceID == nil ? LeadTools.maxTaskTitleLength : LeadTools.maxSubtaskTitleLength
        if let namingAttempt, namingAttempt.description == description, namingAttempt.titleLimit == limit {
            return namingAttempt.task
        }
        namingAttempt?.task.cancel()
        let task = Task { await generate(description, limit) }
        namingAttempt = (description, limit, task)
        return task
    }

    private func beginEditingBranch() {
        guard panel != nil else { return }
        opensOptions = true
        isEditingBranch = true
        refresh()
        panel?.makeFirstResponder(branchField)
        branchField.selectText(nil)
    }

    /// The field follows the description until the user edits it: a
    /// branch for a worktree, a name for a folder. Between the two, each
    /// keeps what the user typed for it.
    private func updateBranchSuggestion() {
        let folder: Bool
        switch destination {
        case .folder: folder = true
        case .worktree: folder = false
        // A repository being read: a branch, as it surely gets.
        case nil: folder = selectedRepository?.isFolder == false ? false : namesFolder
        }
        if folder != namesFolder {
            let typed = branchIsEdited ? branchField.stringValue : nil
            namesFolder = folder
            branchIsEdited = otherEditedName != nil
            if let otherEditedName { branchField.stringValue = otherEditedName }
            otherEditedName = typed
            branchField.placeholderString = folder ? "Folder name" : "feat/… or fix/…"
            branchField.setAccessibilityLabel(folder ? "Folder Name" : "Branch")
            editBranchButton.setAccessibilityLabel(folder ? "Edit Folder Name" : "Edit Branch")
        }
        guard !branchIsEdited else { return }
        if folder {
            branchField.stringValue = NewTask.suggestedFolderName(description: taskText)
        } else if let proposal, let title = proposal.options.title, title != proposal.description.firstLine {
            let lines = taskText.split(maxSplits: 1, whereSeparator: \.isNewline)
            let body = lines.dropFirst().first.map(String.init) ?? taskText
            branchField.stringValue = NewTask.suggestedBranch(description: body, title: taskText.firstLine, templateName: selectedTemplate?.name)
        } else {
            branchField.stringValue = NewTask.suggestedBranch(description: taskText, templateName: selectedTemplate?.name)
        }
    }

    // MARK: - Text

    /// Why a task can't start from what is selected, or nil: a
    /// repository git can't read (its folder gone, say), or a sub-task's
    /// repository no longer in the space.
    var noTaskReason: String? {
        if subtaskLostItsRepository { return "The task’s repository is no longer in this space." }
        if asksForRepository, subtaskParentID == nil { return Self.asksText }
        guard subtaskFolder == nil, let repository = selectedRepository, let info, info.target == nil,
              !(repository.isFolder && info.isOutsideGit) else { return nil }
        if info.isGone { return "“\(repository.name)” is gone: pick another, or No Repository." }
        return repository.isFolder
            ? "Nirux couldn’t read the git repository “\(repository.name)” is in: pick another, or No Repository."
            : "“\(repository.name)” isn’t in a git repository: pick another, or No Repository."
    }

    /// Where a folder goes, after its name.
    private func folderPlaceText(_ parent: String) -> String {
        let place = subtaskFolder == parent ? "“\(parentTask?.title ?? "")”" : parent.tildePath(home: homeFolder)
        return "new folder in \(place), no repository"
    }

    /// Where the branch starts, after the branch.
    private func startText(_ target: NewTask.Target) -> String {
        if let remoteBranch = target.remoteBranchName {
            return startsWithoutFetch ? "from \(remoteBranch) as last fetched" : "from \(remoteBranch)"
        }
        let head = target.checkoutBranch.map { "HEAD (\($0))" } ?? "HEAD"
        return "from the checkout’s \(head): origin has no default branch"
    }

    /// What the Lead does with the text, or what a task gets while Options is
    /// folded, with nothing typed too (the placeholder says that Return opens
    /// a shell). Nil when the line has something else to say: why no task can
    /// start, or that one is starting.
    private func summary(_ destination: Destination?) -> String? {
        if tellsLead { return "The Lead starts a task for it, or passes it to the right one." }
        guard !isStarting, noTaskReason == nil, !taskText.isEmpty || (descriptionView.string.isEmpty && subtaskParentID == nil) else { return nil }
        let place: [String?]
        switch destination {
        case .folder(let parent)?: place = [branchIsEdited ? NewTask.cleanedFolderName(branch) : nil, folderPlaceText(parent)]
        case .worktree(let target)?: place = ["\(branchIsEdited ? branch : "new branch") \(startText(target))"]
        case nil: place = ["reading the repository…"]
        }
        let options = [
            selectedRepository?.name, selectedAgent.productName, selectedModel == nil ? nil : modelPopup.titleOfSelectedItem,
            selectedEffort.map { "\($0.title) effort" }, selectedTemplate?.name, usesChrome ? "Chrome" : nil
        ]
        let limits = [
            isReadOnly ? NiruxShellView.readOnlyModeName(of: selectedAgent) : nil,
            !reportCheckbox.isHidden && reportCheckbox.state == .off ? "not reported to the Lead" : nil
        ]
        return (options + place + limits).compactMap { $0 }.joined(separator: " · ")
    }

    /// The line and what it holds, summed up while Options is folded.
    private func refresh() {
        guard panel != nil else { return }
        updateBranchSuggestion()
        let destination = destination
        placeholderLabel.isHidden = !descriptionView.string.isEmpty
        let asks = tellsLead ? "Tell the Lead what you need" : "Describe a task"
        placeholderLabel.stringValue = asks + (subtaskParentID == nil ? ", or press Return for a shell" : "") + ". ⇧Return adds a line."
        let offers = descriptionView.string.isEmpty && subtaskParentID == nil && !isStarting && !tellsLead
        suggestionButtons.forEach { $0.isHidden = !offers }
        updateForSubtask()
        updateReportCheckbox()
        repositoryPopup.isHidden = subtaskParentID != nil
        updateSpacePopup()
        // Without a repository it opens the focused terminal's worktrees,
        // as Open Worktree… does; a folder of the space has none.
        existingBranchButton.isHidden = subtaskParentID != nil || (selectedRepository?.isFolder == true && {
            if case .folder = destination { return true }
            return false
        }())
        // The space's templates are read with the repository, or alone.
        startButton.isEnabled = !isStarting && (taskText.isEmpty ? subtaskParentID == nil : tellsLead || (destination != nil && info != nil))
        startButton.title = tellsLead && !taskText.isEmpty ? "Send" : "Start"
        optionsButton.isHidden = tellsLead
        leadButton.isHidden = onTellLead == nil
        leadButton.attributedTitle = Self.linkTitle(tellsLead ? "Start Directly" : "Tell the Lead")
        onScreenCheckbox.isHidden = !tellsLead || taskOnScreen == nil
        var showsField = false
        var showsEdit = false
        var showsHint = false
        let secondary = Theme.Color.textSecondary
        if isStarting {
            if case .folder = destination {
                setLine("Creating the folder…", secondary)
            } else {
                let fetching = startsWithoutFetch ? nil : info?.target?.remoteBranchName.map { "Fetching \($0), then creating" }
                setLine((fetching ?? "Creating") + " the worktree… You can close this window. The workspace opens when ready.", secondary)
            }
        } else if taskText.isEmpty, subtaskParentID != nil {
            setLine("Describe the sub-task.", secondary)
        } else if taskText.isEmpty {
            setLine("Start opens a shell in \((selectedRepository?.folder ?? homeFolder).tildePath(home: homeFolder)).", secondary)
        } else if asksForRepository, subtaskParentID == nil {
            setLine(Self.asksText, secondary)
        } else if let reason = noTaskReason {
            setLine(reason, Theme.Color.error)
        } else if case .folder(let parent) = destination {
            let place = folderPlaceText(parent)
            // Claude Code's trust covers the folders inside a trusted one.
            showsHint = showsTrustHint && selectedAgent == .claude && parent == tasksFolder
            if isEditingBranch {
                showsField = true
                fromLabel.stringValue = place
                fromLabel.textColor = secondary
            } else {
                showsEdit = true
                // The name the folder gets, as Start cleans it.
                let name = NewTask.cleanedFolderName(branch)
                let line = NSMutableAttributedString(
                    string: name ?? "No folder name",
                    attributes: [.font: Theme.Font.bodyEmphasized, .foregroundColor: name == nil ? Theme.Color.error : Theme.Color.textPrimary]
                )
                line.append(NSAttributedString(string: "  ·  \(place)", attributes: [.font: Theme.Font.body, .foregroundColor: secondary]))
                lineLabel.attributedStringValue = line
            }
        } else if let target = info?.target {
            let start = startText(target)
            let color = secondary
            if isEditingBranch {
                showsField = true
                fromLabel.stringValue = start
                fromLabel.textColor = color
            } else {
                showsEdit = true
                let line = NSMutableAttributedString(
                    string: branch.isEmpty ? "No branch name" : branch,
                    attributes: [.font: Theme.Font.code, .foregroundColor: branch.isEmpty ? Theme.Color.error : Theme.Color.textPrimary]
                )
                line.append(NSAttributedString(string: "  ·  \(start)", attributes: [.font: Theme.Font.body, .foregroundColor: color]))
                if isReadOnly {
                    line.append(NSAttributedString(string: "  ·  " + NiruxShellView.readOnlyModeName(of: selectedAgent), attributes: [.font: Theme.Font.body, .foregroundColor: color]))
                }
                lineLabel.attributedStringValue = line
            }
        } else {
            setLine("\(branch.isEmpty ? "No branch name" : branch)  ·  reading the repository…", secondary)
        }
        // Only a task's Claude reads it: nothing typed opens a shell.
        chromeCheckbox.isHidden = selectedAgent != .claude || taskText.isEmpty
        effortPopup.isHidden = !AgentEffort.agents.contains(selectedAgent) || taskText.isEmpty
        summaryLabel.attributedStringValue = summary(destination).map { Self.line($0, secondary) } ?? lineLabel.attributedStringValue
        summaryLabel.isHidden = showsOptions
        optionsBox.isHidden = !showsOptions
        optionsButton.image = NSImage(systemSymbolName: showsOptions ? Theme.Symbol.fold : Theme.Symbol.unfold, accessibilityDescription: nil)
        optionsButton.setAccessibilityExpanded(showsOptions)
        lineLabel.isHidden = showsField
        branchField.isHidden = !showsField
        fromLabel.isHidden = !showsField
        editBranchButton.isHidden = !showsEdit
        if showsHint {
            trustHint.stringValue = "Claude Code asks whether to trust each new folder. To stop that, run claude once in "
                + "\(tasksFolder.tildePath(home: homeFolder)) and trust it."
        }
        trustHint.isHidden = !showsHint || tellsLead
        layout()
    }

    private static func linkTitle(_ title: String) -> NSAttributedString {
        NSAttributedString(string: title, attributes: [.font: Theme.Font.body, .foregroundColor: Theme.Color.accent])
    }

    private func setLine(_ text: String, _ color: NSColor) {
        lineLabel.attributedStringValue = Self.line(text, color)
    }

    private static func line(_ text: String, _ color: NSColor) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [.font: Theme.Font.body, .foregroundColor: color])
    }

    /// Git's error can run to pages (a hook's output): its end, which says
    /// why, at most `maxLines` lines. A line longer than `maxLineLength`
    /// loses its middle (a long path, say): its start and end tell what.
    static func lastLines(of message: String, maxLines: Int = 5, maxLineLength: Int = 160) -> String {
        var lines = message.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            guard line.count > maxLineLength else { return String(line) }
            return line.prefix(maxLineLength / 2 - 1) + "…" + line.suffix(maxLineLength / 2)
        }
        if lines.count > maxLines { lines = ["…"] + lines.suffix(maxLines) }
        return lines.joined(separator: "\n")
    }

    private func showError(_ message: String, color: NSColor = Theme.Color.error) {
        errorLabel.stringValue = Self.lastLines(of: message)
        errorLabel.textColor = color
        errorLabel.isHidden = false
        layout()
    }

    /// Not while a project is awaited: its line stays.
    private func hideError() {
        guard !errorLabel.isHidden, awaitedProject == nil else { return }
        errorLabel.isHidden = true
        layout()
    }

    private func setControlsEnabled(_ enabled: Bool) {
        descriptionView.isEditable = enabled
        descriptionView.textColor = enabled ? Theme.Color.textPrimary : Theme.Color.textTertiary
        let controls: [NSControl] = [
            repositoryPopup, spacePopup, agentPopup, effortPopup, modelPopup, templatePopup, branchField, existingBranchButton, chromeCheckbox,
            subtaskCheckbox, reportCheckbox, leadButton
        ]
        for control in controls {
            control.isEnabled = enabled
        }
        if enabled { templatePopup.isEnabled = info != nil }
        cancelButton.title = enabled ? "Cancel" : "Close"
        refresh()
    }

    // MARK: - Repository popup

    /// The space's repositories and those picked, "No Repository", then
    /// "Choose Repository…"; in a space other than General without any,
    /// "No Repository" and the items that add one to it.
    private func rebuildRepositoryPopup() {
        repositoryPopup.removeAllItems()
        guard let menu = repositoryPopup.menu else { return }
        let none = NSMenuItem(title: Self.noRepositoryTitle, action: nil, keyEquivalent: "")
        none.tag = Self.noRepositoryTag
        none.toolTip = "A new folder in \(tasksFolder.tildePath(home: homeFolder)), no git"
        if allRepositories.isEmpty, !space.isGeneral {
            menu.addItem(none)
            menu.addItem(.separator())
            if let suggestion {
                let item = NSMenuItem(title: "Add “\(suggestion.name)”", action: nil, keyEquivalent: "")
                item.tag = Self.addSuggestedTag
                menu.addItem(item)
            }
            let add = NSMenuItem(title: "Add Repository…", action: nil, keyEquivalent: "")
            add.tag = Self.addRepositoryTag
            menu.addItem(add)
        } else {
            let listed = allRepositories
            for repository in listed {
                let item = NSMenuItem(title: repository.name, action: nil, keyEquivalent: "")
                item.representedObject = repository.key
                item.toolTip = repository.folder.abbreviatedPath()
                menu.addItem(item)
            }
            if !listed.isEmpty { menu.addItem(.separator()) }
            menu.addItem(none)
            if proposedBy == nil {
                menu.addItem(.separator())
                for (title, tag) in [
                    (Self.chooseRepositoryTitle, Self.chooseRepositoryTag), (Self.cloneProjectTitle, Self.cloneProjectTag),
                    (Self.newProjectTitle, Self.newProjectTag)
                ] {
                    let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                    item.tag = tag
                    menu.addItem(item)
                }
            }
        }
        selectRepositoryItem()
    }

    /// Back on the selected repository, or No Repository, after an item
    /// that adds one; on "Choose Repository…" while the sheet asks.
    private func selectRepositoryItem() {
        let index = repositoryPopup.itemArray.firstIndex { item in
            if asksForRepository { return item.tag == Self.chooseRepositoryTag }
            return selectedRepositoryKey.map { (item.representedObject as? String) == $0 } ?? (item.tag == Self.noRepositoryTag)
        }
        repositoryPopup.selectItem(at: index ?? 0)
    }

    /// A repository no space has gets a space of its own, or joins one with
    /// a repository: the choice shows once one has.
    private func updateSpacePopup() {
        guard !joinableSpaces.isEmpty, case .newRepository(_, let spaceName, let joining)? = selectedElsewhere
        else { return spacePopup.isHidden = true }
        spacePopup.removeAllItems()
        let born = NSMenuItem(title: "New Space “\(spaceName)”", action: nil, keyEquivalent: "")
        spacePopup.menu?.addItem(born)
        spacePopup.menu?.addItem(.separator())
        for space in joinableSpaces {
            let item = NSMenuItem(title: "Add to “\(space.name)”", action: nil, keyEquivalent: "")
            item.representedObject = space.id
            spacePopup.menu?.addItem(item)
        }
        spacePopup.select(spacePopup.itemArray.first { ($0.representedObject as? String) == joining?.id } ?? born)
        spacePopup.isHidden = false
    }

    // MARK: - Delegates

    func textDidChange(_ notification: Notification) {
        restoreReturnKey()
        hideError()
        refresh()
    }

    func controlTextDidChange(_ notification: Notification) {
        guard (notification.object as? NSTextField) === branchField else { return }
        restoreReturnKey()
        // Cleared: the description names the branch again.
        branchIsEdited = !branch.isEmpty
        if !branchIsEdited { updateBranchSuggestion() }
    }

    /// Return starts, ⇧Return adds a line (⌥Return does too: it asks for
    /// another command), and Tab leaves the description instead of typing a
    /// tab into it.
    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)):
            if descriptionView.keyModifiers.contains(.shift) { return false }
            startAction(nil)
            return true
        case #selector(NSResponder.insertTab(_:)):
            panel?.selectNextKeyView(nil)
            return true
        case #selector(NSResponder.insertBacktab(_:)):
            panel?.selectPreviousKeyView(nil)
            return true
        default:
            return false
        }
    }

    // MARK: - Layout

    /// Places everything from the top; the sheet takes the height it needs.
    /// Views are only moved, so the field being edited keeps the keyboard.
    private func layout() {
        guard let panel else { return }
        let margin = Self.margin
        let inner = Self.width - margin * 2
        var y: CGFloat = 20

        headingLabel.frame = NSRect(x: margin, y: y, width: inner, height: 16)
        y += 16 + 8
        descriptionBox.frame = NSRect(x: margin, y: y, width: inner, height: 108)
        descriptionScroll.frame = descriptionBox.bounds
        placeholderLabel.frame = NSRect(x: 14, y: 10, width: inner - 28, height: 20)
        // Along the description's bottom edge, a third of it at most each.
        var chipX: CGFloat = 10
        for button in suggestionButtons {
            let width = min(ceil(button.fittingSize.width), (inner - 32) / 3)
            button.frame = NSRect(x: chipX, y: 108 - 8 - 20, width: width, height: 20)
            chipX += width + 6
        }
        y += 108 + 14

        if showsOptions {
            let height = layoutOptions(margin: margin, inner: inner)
            optionsBox.frame = NSRect(x: 0, y: y, width: Self.width, height: height)
            y += height
        } else {
            let height = max(18, Self.wrappedHeight(of: summaryLabel, width: inner))
            summaryLabel.frame = NSRect(x: margin, y: y, width: inner, height: height)
            y += height + 12
        }

        if !trustHint.isHidden {
            let height = Self.wrappedHeight(of: trustHint, width: inner)
            trustHint.frame = NSRect(x: margin, y: y - 6, width: inner, height: height)
            y += height + 6
        }

        for checkbox in [subtaskCheckbox, onScreenCheckbox] where !checkbox.isHidden {
            // Its own width: a click beside it doesn't toggle it.
            checkbox.frame = NSRect(x: margin - 2, y: y, width: min(inner, ceil(checkbox.fittingSize.width)), height: 18)
            y += 18 + 12
        }

        if !errorLabel.isHidden {
            let height = Self.wrappedHeight(of: errorLabel, width: inner)
            errorLabel.frame = NSRect(x: margin, y: y, width: inner, height: height)
            y += height + 12
        }

        y += 6
        optionsButton.frame = NSRect(x: margin, y: y + 4, width: ceil(optionsButton.fittingSize.width), height: 22)
        let leadX = optionsButton.isHidden ? margin : optionsButton.frame.maxX + 16
        leadButton.frame = NSRect(x: leadX, y: y + 4, width: ceil(leadButton.fittingSize.width), height: 22)
        startButton.frame = NSRect(x: Self.width - margin - 96, y: y, width: 96, height: 30)
        cancelButton.frame = NSRect(x: startButton.frame.minX - 8 - 96, y: y, width: 96, height: 30)
        y += 30 + 18

        panel.setContentSize(NSSize(width: Self.width, height: y))
        content.frame = NSRect(x: 0, y: 0, width: Self.width, height: y)
        panel.recalculateKeyViewLoop()
    }

    /// Places the options from the top of their box, and returns its height.
    private func layoutOptions(margin: CGFloat, inner: CGFloat) -> CGFloat {
        var y: CGFloat = 0
        for row in [[repositoryPopup, spacePopup, templatePopup], [agentPopup, effortPopup, modelPopup]] {
            let popups = row.filter { !$0.isHidden }
            guard !popups.isEmpty else { continue }
            var x = margin
            let widest = popups.count > 2 ? (inner - 12) / 3 : inner / 2 - 6
            for popup in popups {
                let width = popup === modelPopup ? margin + inner - x : min(max(ceil(popup.fittingSize.width), 120), widest)
                popup.frame = NSRect(x: x - 2, y: y, width: width, height: 26)
                x += width + 6
            }
            y += 26 + 6
        }
        y += 6

        let editWidth = ceil(editBranchButton.fittingSize.width)
        let trailing = !editBranchButton.isHidden ? editWidth + 8 : 0
        let lineHeight = max(18, Self.wrappedHeight(of: lineLabel, width: inner - trailing))
        lineLabel.frame = NSRect(x: margin, y: y + 2, width: inner - trailing, height: lineHeight)
        editBranchButton.frame = NSRect(x: margin + inner - editWidth, y: y, width: editWidth, height: 22)
        let fieldWidth = floor(inner * 0.6)
        branchField.frame = NSRect(x: margin, y: y, width: fieldWidth, height: 22)
        fromLabel.frame = NSRect(x: margin + fieldWidth + 10, y: y + 3, width: inner - fieldWidth - 10, height: 18)
        y += max(22, lineHeight + 4) + 12

        if !chromeCheckbox.isHidden {
            // Its own width: a click beside it doesn't toggle it.
            chromeCheckbox.frame = NSRect(x: margin - 2, y: y, width: min(inner, ceil(chromeCheckbox.fittingSize.width)), height: 18)
            y += 18 + 12
        }

        if !reportCheckbox.isHidden {
            // Its own width: a click beside it doesn't toggle it.
            reportCheckbox.frame = NSRect(x: margin - 2, y: y, width: min(inner, ceil(reportCheckbox.fittingSize.width)), height: 18)
            let hintHeight = Self.wrappedHeight(of: reportHint, width: inner - 20)
            reportHint.frame = NSRect(x: margin + 18, y: y + 20, width: inner - 20, height: hintHeight)
            y += 20 + hintHeight + 12
        }

        if !existingBranchButton.isHidden {
            existingBranchButton.frame = NSRect(x: margin, y: y, width: ceil(existingBranchButton.fittingSize.width), height: 22)
            y += 22 + 12
        }
        return y
    }

    private static func wrappedHeight(of label: NSTextField, width: CGFloat) -> CGFloat {
        label.preferredMaxLayoutWidth = width
        return ceil(label.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 1000)).height ?? 16)
    }

    // MARK: - Construction

    private func buildPanel() -> NSPanel {
        headingLabel.font = Theme.Font.captionEmphasized
        headingLabel.textColor = Theme.Color.textSecondary
        headingLabel.lineBreakMode = .byTruncatingTail

        descriptionBox.wantsLayer = true
        descriptionBox.layer?.cornerRadius = 10
        descriptionBox.layer?.borderWidth = 1
        descriptionBox.layer?.borderColor = Theme.Color.accent.withAlphaComponent(0.6).cgColor
        descriptionBox.layer?.backgroundColor = Theme.Color.canvas.cgColor
        descriptionScroll.drawsBackground = false
        descriptionScroll.hasVerticalScroller = true
        descriptionScroll.autohidesScrollers = true
        descriptionScroll.borderType = .noBorder
        descriptionScroll.autoresizingMask = [.width, .height]
        descriptionView.minSize = NSSize(width: 0, height: 108)
        descriptionView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        descriptionView.isVerticallyResizable = true
        descriptionView.autoresizingMask = [.width]
        descriptionView.textContainer?.widthTracksTextView = true
        descriptionView.textContainerInset = NSSize(width: 9, height: 10)
        descriptionView.drawsBackground = false
        descriptionView.isRichText = false
        descriptionView.allowsUndo = true
        descriptionView.font = Theme.Font.input
        descriptionView.textColor = Theme.Color.textPrimary
        descriptionView.insertionPointColor = Theme.Color.textPrimary
        descriptionView.isAutomaticQuoteSubstitutionEnabled = false
        descriptionView.isAutomaticDashSubstitutionEnabled = false
        descriptionView.isAutomaticTextReplacementEnabled = false
        descriptionView.delegate = self
        descriptionView.setAccessibilityLabel("Task")
        descriptionView.frame = NSRect(x: 0, y: 0, width: Self.width - Self.margin * 2, height: 108)
        descriptionScroll.documentView = descriptionView
        descriptionBox.subviews.forEach { $0.removeFromSuperview() }
        descriptionBox.addSubview(descriptionScroll)
        placeholderLabel.font = Theme.Font.input
        placeholderLabel.textColor = Theme.Color.textTertiary
        placeholderLabel.lineBreakMode = .byTruncatingTail
        descriptionBox.addSubview(placeholderLabel)

        repositoryPopup.target = self
        repositoryPopup.action = #selector(repositoryPopupChanged(_:))
        repositoryPopup.autoenablesItems = false
        repositoryPopup.setAccessibilityLabel("Repository")
        spacePopup.target = self
        spacePopup.action = #selector(spacePopupChanged(_:))
        spacePopup.setAccessibilityLabel("Space")
        spacePopup.isHidden = true
        agentPopup.removeAllItems()
        agentPopup.addItems(withTitles: CodingAgent.launchable.map(\.productName))
        agentPopup.setAccessibilityLabel("Agent")
        agentPopup.target = self
        agentPopup.action = #selector(agentChanged(_:))
        modelPopup.autoenablesItems = false
        modelPopup.setAccessibilityLabel("Model")
        modelPopup.target = self
        modelPopup.action = #selector(modelChanged(_:))
        effortPopup.removeAllItems()
        effortPopup.addItem(withTitle: "Default effort")
        for effort in AgentEffort.allCases {
            effortPopup.addItem(withTitle: "\(effort.title) effort")
            effortPopup.lastItem?.representedObject = effort.rawValue
        }
        effortPopup.setAccessibilityLabel("Effort")
        effortPopup.toolTip = "How hard the agent works on this task. Default: as its own settings say."
        effortPopup.target = self
        effortPopup.action = #selector(launchOptionChanged(_:))
        templatePopup.target = self
        templatePopup.action = #selector(templateChanged(_:))
        templatePopup.removeAllItems()
        templatePopup.menu?.addItem(NSMenuItem(title: Self.noTemplateTitle, action: nil, keyEquivalent: ""))
        templatePopup.isEnabled = false
        templatePopup.setAccessibilityLabel("Template")

        for label in [summaryLabel, lineLabel] {
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 2
            label.cell?.wraps = true
        }
        branchField.font = Theme.Font.code
        branchField.placeholderString = "feat/… or fix/…"
        branchField.usesSingleLineMode = true
        branchField.lineBreakMode = .byTruncatingTail
        branchField.delegate = self
        branchField.setAccessibilityLabel("Branch")
        fromLabel.font = Theme.Font.body
        fromLabel.lineBreakMode = .byTruncatingTail
        for (button, action) in [
            (editBranchButton, #selector(editBranchAction(_:))),
            (existingBranchButton, #selector(existingBranchAction(_:))),
            (optionsButton, #selector(optionsAction(_:))),
            (leadButton, #selector(leadAction(_:)))
        ] {
            button.isBordered = false
            button.attributedTitle = Self.linkTitle(button.title)
            button.target = self
            button.action = action
        }
        editBranchButton.setAccessibilityLabel("Edit Branch")
        optionsButton.imagePosition = .imageTrailing
        optionsButton.contentTintColor = Theme.Color.accent
        trustHint.font = Theme.Font.caption
        trustHint.textColor = Theme.Color.textSecondary
        trustHint.isSelectable = false
        trustHint.isHidden = true

        errorLabel.font = Theme.Font.caption
        errorLabel.textColor = Theme.Color.error
        errorLabel.maximumNumberOfLines = 0
        errorLabel.isHidden = true

        cancelButton.bezelStyle = .rounded
        cancelButton.target = self
        cancelButton.action = #selector(cancelAction(_:))
        cancelButton.keyEquivalent = "\u{1b}"
        startButton.bezelStyle = .rounded
        startButton.target = self
        startButton.action = #selector(startAction(_:))
        startButton.keyEquivalent = "\r"

        content.subviews.forEach { $0.removeFromSuperview() }
        let options: [NSView] = [
            repositoryPopup, spacePopup, agentPopup, effortPopup, modelPopup, templatePopup, lineLabel, editBranchButton,
            branchField, fromLabel, chromeCheckbox, reportCheckbox, reportHint, existingBranchButton
        ]
        options.forEach(optionsBox.addSubview)
        let views: [NSView] = [
            headingLabel, descriptionBox, summaryLabel, optionsBox, trustHint, subtaskCheckbox, onScreenCheckbox, errorLabel,
            optionsButton, leadButton, cancelButton, startButton
        ]
        views.forEach(content.addSubview)
        content.registerForDraggedTypes([.fileURL, .URL, .string])
        content.onDropProject = { [weak self] in self?.drop($0) }
        reportHint.font = Theme.Font.caption
        reportHint.textColor = Theme.Color.textSecondary
        reportHint.isSelectable = false
        reportHint.setAccessibilityElement(false)
        reportCheckbox.setAccessibilityHelp(reportHint.stringValue)
        updateReportCheckbox()
        chromeCheckbox.toolTip = "Claude drives your Chrome with the Claude in Chrome extension. Code Mode is off for this task."
        chromeCheckbox.setAccessibilityHelp(chromeCheckbox.toolTip)
        chromeCheckbox.target = self
        chromeCheckbox.action = #selector(launchOptionChanged(_:))
        subtaskCheckbox.target = self
        subtaskCheckbox.action = #selector(subtaskToggled(_:))
        subtaskCheckbox.lineBreakMode = .byTruncatingMiddle
        subtaskCheckbox.title = parentTask.map { WorkspaceInfo.subtaskText(of: $0.title) } ?? ""
        subtaskCheckbox.state = .on
        subtaskCheckbox.isHidden = parentTask == nil
        onScreenCheckbox.lineBreakMode = .byTruncatingMiddle
        onScreenCheckbox.title = taskOnScreen.map { "About “\($0)”" } ?? ""
        onScreenCheckbox.toolTip = "The Lead reads that it was on screen."
        onScreenCheckbox.state = .on

        let panel = NewTaskSheet(fullHeightSheet: NSSize(width: Self.width, height: 320))
        panel.autorecalculatesKeyViewLoop = true
        panel.contentView = content
        panel.multilineView = descriptionView
        panel.onCommandReturn = { [weak self] in self?.startAction(nil) }
        return panel
    }
}

/// The description: remembers the modifiers of the key it is handling, so
/// Return alone starts and ⇧Return adds a line.
final class NewTaskTextView: NSTextView {
    private(set) var keyModifiers: NSEvent.ModifierFlags = []

    override func keyDown(with event: NSEvent) {
        keyModifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        defer { keyModifiers = [] }
        super.keyDown(with: event)
    }
}

/// A placeholder over the description: clicks reach the text view.
final class PassThroughLabel: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Return in the description goes to it (it starts the task, or adds a line
/// with ⇧ or ⌥, and an input method composing text sees it first), and
/// ⌘Return starts the task from anywhere in the sheet.
final class NewTaskSheet: NSPanel {
    weak var multilineView: NSTextView?
    var onCommandReturn: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if Self.leavesToTextView(event, firstResponder: firstResponder, multilineView: multilineView) {
            return false
        }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if modifiers == .command, event.charactersIgnoringModifiers == "\r" {
            onCommandReturn?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// Return or Enter, alone or with ⇧ or ⌥, while `multilineView` has the
    /// focus, and any key while an input method composes text there.
    static func leavesToTextView(_ event: NSEvent, firstResponder: NSResponder?, multilineView: NSTextView?) -> Bool {
        guard let multilineView, firstResponder === multilineView else { return false }
        if multilineView.hasMarkedText() { return true }
        let modifiers = event.modifierFlags.intersection([.command, .control])
        return modifiers.isEmpty && (event.charactersIgnoringModifiers == "\r" || event.charactersIgnoringModifiers == "\u{3}")
    }
}

/// Takes a folder or a GitHub link dropped on the sheet, outside the
/// description, which keeps its own drops.
private final class NewTaskContentView: FlippedView {
    var onDropProject: ((NewProject.Source) -> Void)?

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        NewTaskPanel.project(in: sender.draggingPasteboard) == nil ? [] : .copy
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard let project = NewTaskPanel.project(in: sender.draggingPasteboard) else { return false }
        onDropProject?(project)
        return true
    }
}

extension NewTask.Request {
    /// To the space of a repository picked outside the sheet's: another
    /// space's, or the one born from a repository no space had once made.
    mutating func route(to elsewhere: NewTaskPanel.Elsewhere?) {
        switch elsewhere {
        case .space(let other)?: projectID = other.id
        case .newRepository(let anchor, let spaceName, let joining)?:
            newRepository = NewTask.NewRepository(anchor: anchor, spaceName: spaceName, joining: joining?.id)
        case nil: break
        }
    }
}
