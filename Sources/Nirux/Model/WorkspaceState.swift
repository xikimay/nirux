import AppKit
import WebKit

struct GitContextObservation: Sendable {
    fileprivate let generation: UInt64
    fileprivate let workingDirectory: String
}

struct PullRequestObservation: Sendable {
    let startedAt = Date().timeIntervalSince1970
    fileprivate let generation: UInt64
    fileprivate let context: GitContext
    fileprivate let space: String
}

struct DiffStatsObservation: Sendable {
    fileprivate let generation: UInt64
    fileprivate let workingDirectory: String
    fileprivate let context: GitContext
}

enum GitContextObservationResult: Equatable {
    case stale
    case unchanged
    case changed
}

/// A workspace contains columns on an infinite horizontal strip
@MainActor
final class WorkspaceState {
    let id: String
    let containerView: NSView  // clips content, acts as viewport
    /// What the columns scroll in: all of `containerView`, but for a squad's thread.
    private let rowView = NSView()
    private let stripView: NSView  // holds all columns, slides horizontally
    var columns: [ColumnState] = []
    private var resizeHandles: [ColumnResizeHandle] = []
    var focusedIndex: Int = 0 {
        didSet {
            isThreadFocused = false
            guard focusedIndex != oldValue else { return }
            // Focused, the front column is up; the focus moving in the row
            // brings the row forward.
            if focusedIndex == frontIndex { setFrontShown(true, duration: nil) } else { setFrontShown(false, duration: nil) }
            onFocusedColumnChanged?()
        }
    }
    /// A Lead's, oldest first (`LeadWords`).
    var wordsToGive: [LeadWords] = []
    /// The squad its columns' agents are (docs/design/squads.md).
    var squad: Squad? { didSet { if squad != oldValue { showSquad() } } }
    var squadPosition = SquadPosition()
    /// Its thread, at the left of the row, which scrolls beside it.
    private(set) var thread: SquadThreadView?
    var isThreadOnly: Bool { squad?.sharedBrief != nil }
    var isThreadFocused: Bool {
        get { isThreadOnly || squadPosition.threadSelected }
        set { squadPosition.threadSelected = newValue }
    }
    /// The column the keyboard is in.
    var keyboardIndex: Int? { isThreadFocused ? nil : focusedIndex }
    private(set) var lastCameraX: CGFloat = 0
    /// Where the camera stays while the pointer works on a card; nil: where
    /// the strip wants it.
    var heldCamera: CameraHold?

    /// The editor column in front of the row (docs/workspaces-and-columns.md,
    /// "The front editor"): centred over the row, which dims behind it while
    /// it is up. Last in `columns`, out of the row's layout; it hands the
    /// focus back to `frontReturnIndex`, the row column it came from.
    var front: ColumnState? { columns.last.flatMap { $0.isFront ? $0 : nil } }
    var frontIndex: Int? { front == nil ? nil : columns.count - 1 }
    var frontReturnIndex = 0
    private(set) var isFrontShown = false
    /// The row's columns, first in `columns`: all but the front one.
    var rowCount: Int { front == nil ? columns.count : columns.count - 1 }
    /// What the front column holds that the user hasn't seen yet, opened by
    /// an agent while they typed or looked at another task: shown as a
    /// pill over the row and on the task's sidebar row.
    var frontPill: String? {
        didSet { frontHost.showPill(frontPill) }
    }
    /// The row's columns not on their way out.
    var openRowColumns: [ColumnState] { columns.filter { !$0.isClosing && !$0.isFront } }
    let frontHost = FrontColumnHost()
    /// The card the pointer holds by its header, if any (`beginColumnDrag`).
    private(set) var draggedColumn: ColumnDrag?
    /// Where it works; a waiting task's moves once, to its worktree
    /// (`beginTask`).
    private(set) var cwd: String
    var title: String
    var titleIsManual: Bool = false
    var profileID: String = WorkspaceProfile.defaultID
    var isInactive: Bool = false
    /// Close in flight: `closeWorkspace` keeps the workspace in the store
    /// until its exit animation ends. It no longer counts as remaining and
    /// must not be selected or closed again.
    var isClosing = false
    private(set) var missionID: String?
    /// The task this one is a sub-task of: it lists under it in the
    /// sidebar (see `WorkspaceStore.visibleWorkspaceIndices(in:)`). Set
    /// when it opens: by ⌘N's "Sub-task of", or by the worktree skill's
    /// `parentWorkspace`, Missions on or off, when that one is a task
    /// (`NiruxShellView.isTask`): never the main checkout or a Lead.
    /// Changed by Organize › Move Out of “<task>”.
    var parentWorkspaceID: String?
    /// `parentWorkspaceID` says where it lists, nil at the top level: set
    /// for every workspace this build opens, and at restore once a Mission
    /// child saved before has its parent decided (see
    /// `NiruxShellView.missionChildParents`). Kept across launches.
    let parentIsSettled: Bool
    /// See `NiruxShellView.taskLocation(of:)`.
    var taskLocationCache: (location: FolderIdentity, gitFile: String, gitFileDate: Date)?
    /// Controls mission variables for terminals created after a Settings
    /// change. Already-running shells retain the environment they launched
    /// with and pick up changes after a new terminal or app restart.
    var missionHandoffsEnabled: Bool
    /// A task a space's Lead started (`Mission.reportsToLead`): like the
    /// Lead's, its shells get the Mission variables whatever the setting.
    private(set) var reportsToLead: Bool
    /// A sub-task a task's agent started with its tools
    /// (`Mission.reportsToTask`): its shells get the Mission variables
    /// whatever the setting, as a Lead's task's do.
    let reportsToTask: Bool
    /// Whether new shells get the Mission variables.
    var carriesMissions: Bool { missionHandoffsEnabled || isLead || reportsToLead || reportsToTask }
    /// Opened by a `nirux://` request from outside Nirux (one the user
    /// confirmed, with no launch ID): its shells never get the space's
    /// environment, nor its first agent the setup script (docs/design/projects.md,
    /// section 5). Kept across launches.
    let startedOutsideNirux: Bool
    /// Opened by a `nirux://` request from a Nirux terminal (an agent's: the
    /// worktree skill's, say; a user rarely types one), not by the user from
    /// Nirux: the Lead's `list_tasks` says who started it. Kept across
    /// launches.
    let startedByAgent: Bool
    /// Nil: a waiting task, a workspace not opened as a task (⌘T, a resumed
    /// session, `nirux://new-workspace`, which doesn't say who asks), or a
    /// task an older build started. Kept across launches.
    var taskStart: TaskStart?
    /// Opened by the import list (`showConversationImport`): Nirux didn't
    /// make its checkout, so nothing removes it without the user's click.
    /// The Lead's close_task only closes it; neither the daily pass nor
    /// Clean Up Merged Worktrees… proposes cleaning it. Kept across
    /// launches.
    var isImported = false
    /// A task the user keeps as an agent (Promote to Agent…): it stays
    /// above the tasks, under the Lead, and is never archived, nor closed
    /// by the Lead or proposed by the daily pass, nor its worktree cleaned
    /// up. Its folder, branch, pull request, conversation and terminal stay
    /// as they were. "Resident" in
    /// code: "agent" names Claude Code or Codex, "profile" a space. Kept
    /// across launches.
    var isResident = false
    /// Listed above the space's Plan and Tasks: its Lead, then its
    /// residents.
    var isPinned: Bool { isLead || isResident }
    /// A resident's next wake, noted by its agent (wake_me): Nirux types
    /// its reason into its prompt then (NiruxShellView+Wakes). Kept across
    /// launches; a task let go loses it.
    var wake: AgentWake?
    /// What the user has a resident keep an eye on (Keep an Eye On…), as its
    /// next look: a wake with a rhythm (`AgentWake.every`), noted again
    /// each time it goes, beside its own. Kept across launches; a task let
    /// go loses it.
    var watch: AgentWake?
    /// A message of another agent of its space (`AgentWake.talk`), typed
    /// as a wake is: a question to answer, or what came of its own
    /// (NiruxShellView+Talk). Kept across launches; a task let go loses it.
    var message: AgentWake?
    var isTypingMessage = false
    /// The question it asked another agent of its space, until it ends.
    /// Kept across launches; a task let go loses it.
    var asking: AgentQuestion?
    /// The agents it asks without the user's say, by workspace: the user's
    /// first Allow between them, until they take it back. Kept across
    /// launches, kept or not.
    var mayAsk: Set<String> = []
    /// The turn another agent's question, or what came of its own, started:
    /// it asks no one (`NiruxShellView.isTalkTurn`). Kept across launches,
    /// a kept agent's only, while its Claude's column is: a turn the quit
    /// cut goes on.
    var talkTurn: AgentTalkTurn?
    /// The one of the three that goes first.
    var nextWake: AgentWake? { .first(.first(wake, watch), message) }
    /// In delivery order, including wakes whose terminal may still be busy.
    func dueWakes(now: TimeInterval) -> [AgentWake] {
        [wake, watch, message].compactMap { $0 }.filter { $0.isDue(now: now) }.sorted { $0.precedes($1) }
    }
    /// What a resident's last wake found (`AgentLast`): its row's "Last"
    /// line, with a dot until the user opens it. Kept across launches; a
    /// task let go loses it.
    var last: AgentLast?
    /// A resident's character, drawn from its name when it is kept
    /// (`WorkspaceStore.setResident`): its own under another name, and in
    /// another space unless an agent there has it. Kept across launches; a
    /// task let go loses it.
    var character: AgentCharacter?
    /// When its wakes went by themselves, on the local day of the last:
    /// `AgentWake.dailyCap` of them hold the next (`AgentWake.hold`).
    /// Kept across launches.
    var wokeAt: [TimeInterval] = []
    /// The pull request whose merge its agent was told of with a wake
    /// (`NiruxShellView.mergedNote`). Kept across launches.
    var mergeTold: Int?
    /// The space's Lead (docs/design/spaces.md, "The Lead"): pinned at the top of
    /// its space, one per space, never inactive. Its shells get
    /// `NIRUX_LEAD=1`, fixed when each starts, which gives their Claude the
    /// Lead's instructions (NiruxMCPServer). Cleared when its space is
    /// deleted and it moves to General.
    var isLead: Bool
    /// The agent UUID of a Lead's Claude column (`leadTerminal`): moving
    /// columns doesn't pass the role on.
    var leadAgentUUID: String?
    var leadOptionsCache: (options: LeadLaunchOptions, readAt: TimeInterval)?
    /// The running Lead and the newer options the user leaves it without, until they change again.
    var dismissedLeadOptions: (agent: ProcessInstance, options: LeadLaunchOptions)?
    var mustVerifyMissionFolder = false
    static let legacyMissionCloseNotice = "Folder and branch kept because this Mission was saved before Nirux kept task folders."

    /// The folder Nirux made for a task without a repository
    /// (NewTask+Folder), kept across launches whatever folder its shells
    /// are in: its sub-tasks get their folders there, and it is never a
    /// worktree to clean up. Nil for any other workspace.
    let taskFolder: String?
    var isFolderTask: Bool { taskFolder != nil }
    /// Sent to Nirux Cloud, until it comes back (NiruxShellView+CloudHandoff).
    var cloudTask: CloudTask?
    /// Its journal on Nirux Cloud, once its space showed it there
    /// (NiruxShellView+CloudJournal).
    var cloudJournal: CloudJournal?
    /// What this Mac did while a machine had its session, until the user saw where it is.
    var cloudAside = CloudAside()
    /// Its Claude sessions drive the user's Chrome (the ⌘N sheet's Use
    /// Chrome): every Claude launched here, fresh or resumed, gets it.
    var usesChrome = false
    /// Started from "Explain this project" (`NewTask.Request.readOnly`):
    /// every agent launched here, fresh or resumed, only reads.
    var readOnly = false
    /// What its agents work at (`start_task`'s effort, the ⌘N sheet's): every
    /// Claude Code, Codex or Antigravity launched here, fresh or resumed, gets it. Nil: the
    /// CLI's own.
    var effort: AgentEffort?
    /// Per-task override for quota handoff (nil follows space; `.pinned` keeps
    /// the task's current agent/model). Kept across launches.
    var quotaPreference: TaskQuotaPreference?
    private(set) var gitContext: GitContext?
    private var nonRepositoryDirectory: String?
    var isOutsideGitRepository: Bool {
        guard let nonRepositoryDirectory else { return false }
        return nonRepositoryDirectory == URL(fileURLWithPath: focusedWorkingDirectory).standardizedFileURL.path
    }
    private var gitContextObservationGeneration: UInt64 = 0
    private var gitContextObservation: GitContextObservation?
    var sessionPulls: [SessionPullRequests.Observation] = []
    private var pullRequestSpace: String?
    private(set) var pullRequestReadFailed = false
    private var pullRequestObservationGeneration: UInt64 = 0
    private var pullRequestObservation: PullRequestObservation?
    private var diffStatsObservationGeneration: UInt64 = 0
    var gitBranch: String? { gitContext?.branch }
    var focusedWorkingDirectory: String {
        let column = columns[safe: focusedIndex]
        if column?.isWebView == true,
           let repositoryRoot = gitContext?.identity.repositoryRoot {
            return repositoryRoot
        }
        return Self.resolveWorkingDirectory(
            terminalCwd: column?.pty?.childCwd,
            editorCwd: column?.editorColumn?.workspaceCwd,
            workspaceCwd: cwd
        )
    }
    /// The most urgent of what happened while the user looked elsewhere.
    var notification: AttentionSignal?
    var hasNotification: Bool { notification != nil }
    /// Start of the last successful PR read for this revision, including an empty result.
    private(set) var pullRequestReadAt: TimeInterval?
    /// When the head of `prInfo` was first read.
    private(set) var pullRequestHeadReadAt: TimeInterval?
    var prInfo: PRInfo? {
        didSet {
            if prInfo?.url != oldValue?.url || prInfo?.state != .open { prFeedback = nil }
            // Merged (or first seen merged): what the Lead wrote is over, and
            // nothing tells it. The user's stays.
            if prInfo?.state == .merged, oldValue?.state != .merged { clearLeadContext() }
        }
    }
    /// The open PR's feedback (docs/design/pr-feedback-inbox.md), read after each
    /// PR refresh. Cleared when the PR changes or stops being open.
    var prFeedback: PRFeedback?
    /// Bumped at each feedback read: only the latest one applies.
    var prFeedbackGeneration = 0
    /// The red checks already reported (`CIFailure.reportKey`), and on
    /// which branch. The first call, at launch or on another branch, only
    /// records: a pull request that was already red isn't news.
    private var reportedRedChecks: (branch: String?, keys: Set<String>)?
    /// What the triage made of the pull request's red checks
    /// (docs/design/ci-failure-triage.md), and of which ones (`CITriage.signature`):
    /// a new failure isn't the one it was about. `retryAt` is set while an
    /// answer is still owed (a run `gh` couldn't read, a model that
    /// couldn't run): when to ask again.
    var ciTriage: (signature: String, verdict: CITriage.Verdict, retryAt: TimeInterval?)?

    /// Why the pull request's red checks look flaky, when the triage said
    /// so of the checks that are red now. The verdict first: this is read
    /// at every sidebar refresh, and most red pull requests aren't flaky.
    var ciFlakyReason: String? {
        guard let ciTriage, let reason = ciTriage.verdict.flakyReason, let prInfo,
              ciTriage.signature == CITriage.signature(of: CIFailure.redChecks(prInfo))
        else { return nil }
        return reason
    }
    var diffStats: String?

    // Workspace context. The purpose is the user's. `phase` is a manual
    // override (nil means derive from live state), while automatic agent
    // summaries are allowed only until the user edits one. The next step
    // and blocker are the user's, or the Lead's (`set_task_context`) until
    // the user writes one by hand: see `setContextByLead`.
    var purpose: String?
    var phase: WorkspacePhase?
    var lastSummary: String?
    var lastSummaryIsManual: Bool = false
    /// `lastSummary` is the status line of the task's last turn end
    /// (`settleTurnStatus`), not an agent's report as it came (Codex's
    /// message), nor one from before a turn whose line is unknown.
    var lastSummaryIsStatus = false
    /// The newest turn end whose status line is on its way, and the newest
    /// one settled (its line, "unchanged", or none). In memory only: runs
    /// don't outlive the app.
    private(set) var awaitedTurnStatus: TimeInterval?
    private(set) var settledTurnStatus: TimeInterval?
    var lastActivityAt: TimeInterval?
    /// When the user chose Keep in Tasks: its row stays out of Finished until it moves again (`DailyPass.finish`).
    var keptInTasksAt: TimeInterval?
    /// Its last Finished verdict, saved: it holds until its pull request is read again (a launch), so no row jumps.
    var lastFinish: DailyPass.Finish?
    /// When its pull request merged, as last read and saved: its activity until the pull request is read again after a
    /// launch.
    var lastMergedAt: TimeInterval?
    /// What its branch holds that no remote has: a task with no pull request whose result was sent.
    var unpushed = UnpushedCommits()
    var nextStep: String?
    var blocker: String?
    /// The Lead wrote `nextStep` (or `blocker`), not the user: its next
    /// update may replace it. False for an empty field.
    var nextStepIsFromLead = false
    /// When the user let it spend past its space's budget (Continue or
    /// Fresh start on its card): for `budgetPassLifetime`, no warning and no
    /// pause of its follow-ups.
    var budgetPassedAt: TimeInterval?
    /// As long as the 7 days a budget reads.
    static let budgetPassLifetime: TimeInterval = 7 * 86_400

    func passesBudget(at now: TimeInterval) -> Bool {
        budgetPassedAt.map { now - $0 < Self.budgetPassLifetime } ?? false
    }
    var blockerIsFromLead = false
    var unknownPhaseRawValue: String?
    /// Each review pass's latest run (docs/design/review-badges.md).
    var reviewRuns: [ReviewPass: ReviewRun] = [:]
    /// The passes running now: started by the pass's own event, ended by
    /// events (`noteReviewPasses(of:in:now:)`, `followReviewPasses(_:)`).
    /// Apart from `reviewRuns`, whose run needs a HEAD git may not find.
    /// Not kept across launches: no turn outlives one.
    var reviewsRunning: [RunningPass] = []
    /// What waits on another task's pull request to merge before it acts
    /// here (docs/design/task-dependencies.md). Kept across launches.
    var mergeWaits: [MergeWait] = []

    /// The wait of a waiting task: no worktree, no agent until it starts.
    var waitingStart: MergeWait? { mergeWaits.first { $0.pendingStart != nil } }
    var leadTaskReference: String { LeadTools.taskIDPrefix + id }
    var isWaitingTask: Bool { waitingStart != nil }
    var acceptsColumns: Bool { !isWaitingTask && !isThreadOnly }
    var isStarting: Bool { waitingStart?.startingBranch != nil }

    /// A waiting task starts: its worktree is made, and its Mission, before
    /// its first terminal opens there.
    func beginTask(at cwd: String, mission: Mission?) {
        self.cwd = cwd
        taskStart = TaskStart(at: Date().timeIntervalSince1970, askedBy: mission.map {
            NewTask.MissionParent(workspaceID: $0.parentWorkspaceID, agentUUID: $0.parentAgentUUID)
        })
        self.missionID = mission?.id
        reportsToLead = mission?.reportsToLead == true
        taskLocationCache = nil
    }

    var effectivePhase: WorkspacePhase {
        if let phase { return phase }
        return WorkspacePhase.derived(
            isInactive: isInactive,
            hasBlocker: Self.normalizedContextText(blocker) != nil,
            agentStatuses: columns.map { $0.pty?.cachedAgentState ?? .idle },
            pullRequestState: prInfo?.state
        )
    }

    /// Called by NiruxShellView to wire up sidebar refresh
    var onMetadataChanged: (() -> Void)?
    /// Something its task's thread keeps happened (`TaskThread`): the shell
    /// records it when the workspace is a task.
    var onThreadEvent: ((TaskThread.Event) -> Void)?
    /// A column's agent reported its turn over (`ColumnState.onProgramTurnOver`).
    var onProgramTurnOver: (() -> Void)?
    var onLaunchFailure: ((ColumnState) -> Void)?
    /// The user typed a prompt to a column's agent (`ColumnState.onUserPrompt`).
    var onUserPrompt: ((ColumnState, TimeInterval) -> Void)?
    /// See `PtySession.onUserMessage`.
    var onUserMessage: ((ColumnState, PtySession.UserMessage) -> Void)?
    /// The header follows the terminal title. The sidebar doesn't display it.
    var onColumnTitleChanged: ((ColumnState) -> Void)?
    var onFocusedColumnChanged: (() -> Void)?
    /// The columns were laid out (`layoutAndScroll`), or a drag panned them
    /// (`panDragCamera`): which ones show may have changed.
    var onColumnsLaidOut: (() -> Void)?
    var onGitContextChanged: (() -> Void)?
    /// A terminal link was cmd-clicked — the shell opens a browser column
    /// in this workspace.
    var onTerminalOpenURL: ((WorkspaceState, String, _ isIsolated: Bool) -> Void)?
    var onAttachBrowserCapture: ((
        WorkspaceState,
        BranchReview.BrowserReceipt.Input,
        @escaping @MainActor (Result<Bool, Error>) -> Void
    ) -> Void)?
    var onOpenBranchReview: ((WorkspaceState) -> Void)?
    /// A terminal file: link was cmd-clicked — the shell opens it in an
    /// editor column in this workspace, at the optional line.
    var onTerminalOpenFile: ((WorkspaceState, String, Int?) -> Void)?
    /// A column's agent died mid-turn and the user asked to resume it.
    var onResumeExitedAgent: ((WorkspaceState, ColumnState) -> Void)?
    /// A column's shell is about to start (see `ColumnState.onShellStarting`).
    var onTerminalStarting: ((WorkspaceState, ColumnState) -> Void)?
    /// Bring an existing column of this workspace into view and focus it.
    var onRevealColumn: ((WorkspaceState, Int) -> Void)?
    private lazy var isolatedBrowserDataStore = WKWebsiteDataStore.nonPersistent()
    /// Dev-server proposals — see WorkspaceState+LocalServers.swift.
    var localServers = LocalServerTracking()

    init(
        id: String = UUID().uuidString,
        title: String? = nil,
        cwd: String,
        profileID: String = WorkspaceProfile.defaultID,
        missionID: String? = nil,
        parentWorkspaceID: String? = nil,
        parentIsSettled: Bool = true,
        missionHandoffsEnabled: Bool = false,
        startedOutsideNirux: Bool = false,
        startedByAgent: Bool = false,
        taskStart: TaskStart? = nil,
        isLead: Bool = false,
        reportsToLead: Bool = false,
        reportsToTask: Bool = false,
        taskFolder: String? = nil,
        initialAgentUUID: String = UUID().uuidString,
        firstColumn: ColumnState? = nil,
        createDefaultColumn: Bool = true
    ) {
        self.id = id
        self.taskFolder = taskFolder
        // Before the first column: its shell reads them.
        self.startedOutsideNirux = startedOutsideNirux
        self.startedByAgent = startedByAgent
        self.taskStart = taskStart
        self.isLead = isLead
        self.leadAgentUUID = isLead ? initialAgentUUID : nil
        self.reportsToLead = reportsToLead
        self.reportsToTask = reportsToTask
        self.cwd = cwd
        self.title = title ?? "workspace"
        self.titleIsManual = (title != nil)
        self.profileID = profileID
        self.missionID = missionID
        self.parentWorkspaceID = parentWorkspaceID
        self.parentIsSettled = parentIsSettled
        self.missionHandoffsEnabled = missionHandoffsEnabled

        containerView = NSView()
        containerView.wantsLayer = true
        containerView.clipsToBounds = true

        stripView = NSView()
        stripView.wantsLayer = true
        rowView.wantsLayer = true
        containerView.addSubview(rowView)
        rowView.addSubview(stripView)
        rowView.addSubview(frontHost)

        if let firstColumn {
            insertColumn(firstColumn)
        } else if createDefaultColumn {
            addColumn(agentUUID: initialAgentUUID)
        }
    }
}

extension WorkspaceState {
    /// Trim human-entered context and collapse blank values back to nil so
    /// optional sidebar rows do not consume space for whitespace-only text.
    static func normalizedContextText(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    /// The next step and blocker, which the Lead keeps for its tasks.
    enum ContextField: CaseIterable {
        case nextStep, blocker
    }

    func contextText(_ field: ContextField) -> String? {
        switch field {
        case .nextStep: return nextStep
        case .blocker: return blocker
        }
    }

    func contextIsFromLead(_ field: ContextField) -> Bool {
        switch field {
        case .nextStep: return nextStepIsFromLead
        case .blocker: return blockerIsFromLead
        }
    }

    private func setContext(_ field: ContextField, _ text: String?, by author: TaskThread.Author) {
        let fromLead = author == .lead
        switch field {
        case .nextStep:
            nextStep = text
            nextStepIsFromLead = fromLead && text != nil
        case .blocker:
            blocker = text
            blockerIsFromLead = fromLead && text != nil
        }
        noteThread(field == .nextStep ? .nextStep : .blocker, by: author, text: text)
    }

    /// The goal (`purpose`): what the task delivers.
    func setPurpose(_ text: String?, by author: TaskThread.Author) {
        let value = Self.normalizedContextText(text)
        guard value != purpose else { return }
        purpose = value
        noteThread(.goal, by: author, text: value)
    }

    /// A summary saved from Edit Context…: it stays the user's until
    /// they clear it.
    func setSummaryByHand(_ text: String?) {
        let value = Self.normalizedContextText(text)
        lastSummary = value
        lastSummaryIsManual = value != nil
        lastSummaryIsStatus = false
        noteThread(.status, by: .user, text: value)
    }

    /// Its worker's conversation became its space's Lead: the row says so
    /// until a new worker's turn or the user writes another line.
    func noteConversationMovedToLead(at time: TimeInterval) {
        guard !lastSummaryIsManual else { return }
        let line = NiruxShellView.promotionNoticeLine
        noteThread(.status, by: .nirux, text: line, time: time)
        lastSummary = line
        lastSummaryIsStatus = true
    }

    private func noteThread(_ kind: TaskThread.Kind, by author: TaskThread.Author?, text: String?, time: TimeInterval? = nil) {
        onThreadEvent?(TaskThread.Event(time: time ?? Date().timeIntervalSince1970, kind: kind, by: author, text: text))
    }

    /// A field saved from Edit Context…: one the user changed from
    /// what the panel showed (`presented`) is theirs, and the Lead leaves
    /// it; one they cleared goes back to the Lead. One they didn't touch
    /// keeps what it holds now, which the Lead may have changed meanwhile.
    func setContextByHand(_ field: ContextField, _ text: String, presented: String?) {
        let value = Self.normalizedContextText(text)
        guard value != Self.normalizedContextText(presented) else { return }
        setContext(field, value, by: .user)
    }

    /// Clears the next step and blocker the Lead wrote.
    func clearLeadContext() {
        for field in ContextField.allCases where contextIsFromLead(field) {
            setContext(field, nil, by: .nirux)
        }
    }

    enum LeadContextOutcome: Equatable {
        case set(String)
        case cleared
        case unchanged
        /// The user wrote it by hand: theirs stays.
        case keptUsers(String)
    }

    /// The Lead's update of a field: empty clears it. A field the user
    /// wrote by hand stays theirs until they clear it.
    func setContextByLead(_ field: ContextField, _ text: String) -> LeadContextOutcome {
        let value = Self.normalizedContextText(text)
        let current = Self.normalizedContextText(contextText(field))
        if let current, !contextIsFromLead(field) {
            return value == current ? .unchanged : .keptUsers(current)
        }
        guard value != current else { return .unchanged }
        setContext(field, value, by: .lead)
        return value.map { .set($0) } ?? .cleared
    }

    static func resolveWorkingDirectory(
        terminalCwd: String?,
        editorCwd: String?,
        workspaceCwd: String
    ) -> String {
        terminalCwd ?? editorCwd ?? workspaceCwd
    }

    @discardableResult
    func updateGitContext(_ context: GitContext?) -> Bool {
        nonRepositoryDirectory = nil
        gitContextObservationGeneration &+= 1
        gitContextObservation = nil
        return replaceGitContext(context)
    }

    func beginGitContextObservation(at workingDirectory: String) -> GitContextObservation? {
        let workingDirectory = URL(fileURLWithPath: workingDirectory).standardizedFileURL.path
        guard gitContextObservation?.workingDirectory != workingDirectory else { return nil }
        gitContextObservationGeneration &+= 1
        let observation = GitContextObservation(
            generation: gitContextObservationGeneration,
            workingDirectory: workingDirectory
        )
        gitContextObservation = observation
        return observation
    }

    @discardableResult
    func applyGitContextObservation(
        _ result: GitContextDetectionResult,
        observation: GitContextObservation
    ) -> GitContextObservationResult {
        guard observation.generation == gitContextObservationGeneration,
              gitContextObservation?.generation == observation.generation
        else { return .stale }
        gitContextObservation = nil
        nonRepositoryDirectory = result == .notRepository ? observation.workingDirectory : nil
        switch result {
        case .observed(let context):
            return replaceGitContext(context) ? .changed : .unchanged
        case .notRepository:
            return replaceGitContext(nil) ? .changed : .unchanged
        case .failure:
            return .unchanged
        }
    }

    private func replaceGitContext(_ context: GitContext?) -> Bool {
        let context = preservingKnownUpstreamRepository(in: context)
        guard gitContext != context else {
            // Out of equality, whether a tracked file changed still decides
            // whether diff stats read git.
            if gitContext?.identity.hasTrackedDiff != context?.identity.hasTrackedDiff { gitContext = context }
            return false
        }
        pullRequestObservationGeneration &+= 1
        pullRequestObservation = nil
        diffStatsObservationGeneration &+= 1
        let previousContext = gitContext
        gitContext = context
        let sameRevision = previousContext?.branch == context?.branch
            && previousContext?.identity.repositoryRoot == context?.identity.repositoryRoot
            && previousContext?.identity.head == context?.identity.head
            && previousContext?.upstreamRepositoryObservation
                == context?.upstreamRepositoryObservation
        if !sameRevision || (context?.identity.isDirty == true && Self.isTerminalPullRequest(prInfo)) {
            prInfo = nil
            pullRequestReadAt = nil
            pullRequestHeadReadAt = nil
        }
        diffStats = nil
        if !titleIsManual, let branch = context?.branch, !branch.isEmpty {
            title = branch
        }
        onGitContextChanged?()
        return true
    }

    private func preservingKnownUpstreamRepository(in context: GitContext?) -> GitContext? {
        guard let context,
              context.upstreamRepositoryObservation == .failure,
              let previousContext = gitContext,
              previousContext.branch == context.branch,
              previousContext.identity.repositoryRoot == context.identity.repositoryRoot
        else { return context }
        return GitContext(
            branch: context.branch,
            identity: context.identity,
            upstreamRepositoryObservation: previousContext.upstreamRepositoryObservation
        )
    }

    @discardableResult
    func applyPullRequestInfo(
        _ info: PRInfo?, for context: GitContext, readStartedAt: TimeInterval = Date().timeIntervalSince1970
    ) -> Bool {
        guard gitContext == context,
              !(context.identity.isDirty && Self.isTerminalPullRequest(info))
        else { return false }
        pullRequestReadFailed = false
        pullRequestReadAt = readStartedAt
        if prInfo?.headRefOid != info?.headRefOid { pullRequestHeadReadAt = readStartedAt }
        pullRequestSpace = profileID
        if !isInactive, let info,
           let seen = SessionPullRequests.Observation(info, space: profileID, branch: context.branch,
                                                      date: Date(timeIntervalSince1970: readStartedAt), linked: false) {
            remember(seen)
        }
        if lastMergedAt != info?.mergedAt { lastMergedAt = info?.mergedAt }
        guard prInfo != info else { return false }
        prInfo = info
        return true
    }

    /// The red checks of `prInfo` not reported yet, each once
    /// (docs/design/ci-failure-actions.md).
    func takeNewRedChecks() -> [GitHub.Check] {
        let red = prInfo.map(CIFailure.redChecks) ?? []
        let keys = red.map(CIFailure.reportKey)
        let branch = gitContext?.branch
        guard let reported = reportedRedChecks, reported.branch == branch else {
            reportedRedChecks = (branch, Set(keys))
            return []
        }
        reportedRedChecks = (branch, reported.keys.union(keys))
        return red.filter { !reported.keys.contains(CIFailure.reportKey($0)) }
    }

    func beginPullRequestObservation(for context: GitContext) -> PullRequestObservation? {
        guard gitContext == context,
              pullRequestObservation?.context != context
        else { return nil }
        pullRequestObservationGeneration &+= 1
        let observation = PullRequestObservation(
            generation: pullRequestObservationGeneration,
            context: context, space: profileID
        )
        pullRequestObservation = observation
        return observation
    }

    func isCurrentPullRequestObservation(
        _ observation: PullRequestObservation,
        for context: GitContext
    ) -> Bool {
        observation.space == profileID && observation.generation == pullRequestObservationGeneration
            && pullRequestObservation?.generation == observation.generation
            && observation.context == context
            && gitContext == context
    }

    @discardableResult
    func finishPullRequestObservation(_ observation: PullRequestObservation) -> Bool {
        guard observation.generation == pullRequestObservationGeneration,
              pullRequestObservation?.generation == observation.generation
        else { return false }
        pullRequestObservation = nil
        pullRequestReadFailed = true
        return true
    }

    @discardableResult
    func applyPullRequestInfo(
        _ info: PRInfo?,
        for context: GitContext,
        observation: PullRequestObservation
    ) -> Bool {
        guard isCurrentPullRequestObservation(observation, for: context) else { return false }
        pullRequestObservation = nil
        return applyPullRequestInfo(info, for: context, readStartedAt: observation.startedAt)
    }

    func beginDiffStatsObservation(
        at workingDirectory: String,
        for context: GitContext
    ) -> DiffStatsObservation? {
        let workingDirectory = URL(fileURLWithPath: workingDirectory).standardizedFileURL.path
        let focusedWorkingDirectory = URL(
            fileURLWithPath: self.focusedWorkingDirectory
        ).standardizedFileURL.path
        guard gitContext == context,
              workingDirectory == focusedWorkingDirectory else { return nil }
        diffStatsObservationGeneration &+= 1
        return DiffStatsObservation(
            generation: diffStatsObservationGeneration,
            workingDirectory: workingDirectory,
            context: context
        )
    }

    @discardableResult
    func applyDiffStatsObservation(
        _ result: PRDetect.DiffStatsResult,
        observation: DiffStatsObservation
    ) -> Bool {
        let focusedWorkingDirectory = URL(
            fileURLWithPath: self.focusedWorkingDirectory
        ).standardizedFileURL.path
        guard observation.generation == diffStatsObservationGeneration,
              observation.workingDirectory == focusedWorkingDirectory,
              observation.context == gitContext else { return false }
        let stats: String?
        switch result {
        case .observed(let observedContext, let observedStats):
            guard preservingKnownUpstreamRepository(in: observedContext)
                == observation.context else { return false }
            stats = observedStats
        case .notApplicable:
            stats = nil
        case .failure:
            return false
        }
        guard diffStats != stats else { return false }
        diffStats = stats
        return true
    }

    private static func isTerminalPullRequest(_ info: PRInfo?) -> Bool {
        guard let state = info?.state else { return false }
        return state == .merged || state == .closed
    }

    /// Record meaningful agent activity without overwriting a user-edited
    /// summary. Replayed hook events can be older than persisted context, so
    /// only the newest event is allowed to replace the automatic summary.
    @discardableResult
    func recordAgentActivity(at timestamp: TimeInterval, automaticSummary: String?) -> Bool {
        let isNewest = lastActivityAt.map { timestamp >= $0 } ?? true
        var changed = false
        if lastActivityAt.map({ timestamp > $0 }) ?? true {
            lastActivityAt = timestamp
            changed = true
        }
        guard isNewest, !lastSummaryIsManual,
              let automaticSummary = Self.normalizedContextText(automaticSummary)
        else { return changed }

        let compactSummary = automaticSummary
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        // A Claude line on its way for an older turn would replace it.
        if let awaited = awaitedTurnStatus, awaited < timestamp { awaitedTurnStatus = nil }
        settledTurnStatus = max(settledTurnStatus ?? timestamp, timestamp)
        guard lastSummary != compactSummary || lastSummaryIsStatus else { return changed }
        lastSummary = compactSummary
        lastSummaryIsStatus = false
        return true
    }

    /// A run started for the status line of the turn that ended at
    /// `turnEndedAt`: until it settles, the row shows no line from an
    /// older turn. False for a turn end older than one already known.
    @discardableResult
    func awaitTurnStatus(turnEndedAt: TimeInterval) -> Bool {
        guard turnEndedAt > (awaitedTurnStatus ?? settledTurnStatus ?? -.infinity) else { return false }
        awaitedTurnStatus = turnEndedAt
        return true
    }

    /// A turn ended at `turnEndedAt` with no run for its line (no final
    /// message: another account, a headless run; the option off): the
    /// line from before it says nothing of it. Unless a newer turn end is
    /// known already.
    func forgetTurnStatus(turnEndedAt: TimeInterval) {
        guard turnEndedAt > (awaitedTurnStatus ?? settledTurnStatus ?? -.infinity) else { return }
        awaitedTurnStatus = nil
        settledTurnStatus = turnEndedAt
        lastSummaryIsStatus = false
    }

    /// The run for the turn that ended at `turnEndedAt` answered, if no
    /// newer turn end's run started since: its line goes in `lastSummary`
    /// unless the user wrote it; "unchanged" keeps the line as it was; no
    /// answer leaves the row without a line until the next turn. True when
    /// the row may have changed.
    @discardableResult
    func settleTurnStatus(_ status: TurnStatus?, turnEndedAt: TimeInterval) -> Bool {
        guard awaitedTurnStatus == turnEndedAt else { return false }
        awaitedTurnStatus = nil
        settledTurnStatus = turnEndedAt
        switch status {
        case .line(let line)? where !lastSummaryIsManual:
            noteThread(.status, by: .nirux, text: line, time: turnEndedAt)
            lastSummary = line
            lastSummaryIsStatus = true
        case .unchanged?, .line?:
            break
        case nil:
            lastSummaryIsStatus = false
        }
        return true
    }

    /// The turn of the wake that went at `wokeAt` ended
    /// (`ColumnState.takeWakeTurn`), with this line or none: what its row's
    /// "Last" tells. Not on a task let go meanwhile. True when that changed.
    func wakeTurnEnded(wokeAt: TimeInterval, _ status: TurnStatus?) -> Bool {
        guard isResident else { return false }
        let end: AgentLast.End = switch status {
        case .line(let line)?: .said(line)
        case .unchanged?: .nothingNew
        case nil: .unknown
        }
        let before = last
        last = .after(last, wokeAt: wokeAt, end: end)
        return last != before
    }

    /// The last turn end's status line, once it is known. (Never the
    /// user's summary: writing one clears `lastSummaryIsStatus`.)
    var turnStatusLine: String? {
        lastSummaryIsStatus && awaitedTurnStatus == nil ? lastSummary : nil
    }

    /// The task's line on its row: the summary the user wrote, else the
    /// last status line (still while the next one is on its way). Never an
    /// agent's report as it came, nor a line from before a turn whose line
    /// is unknown. One line.
    var statusLine: String? {
        let line = lastSummaryIsManual ? lastSummary : lastSummaryIsStatus ? lastSummary : nil
        return line.flatMap(Self.normalizedContextText)?
            .components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }

    @discardableResult
    func recordAgentHookActivity(_ event: AgentHookEvent) -> Bool {
        switch event.name {
        // Claude's reminder of a turn already over, its compactions (mostly
        // its own, while idle), a session resumed (as Nirux restores them
        // at launch) or ended: the card's age stays the agent's last real
        // work. A new session's start is work beginning.
        case .notification where event.notificationType == "idle_prompt",
             .sessionStart where event.source == "compact" || event.source == "resume",
             .sessionEnd:
            return false
        case .stop, .turnComplete:
            onThreadEvent?(TaskThread.Event(time: event.timestamp, kind: .turnEnd, detail: event.kind.rawValue))
            return recordAgentActivity(at: event.timestamp, automaticSummary: event.detail)
        case .notification, .permissionRequest, .sessionStart, .userPromptSubmit, .stopFailure:
            return recordAgentActivity(at: event.timestamp, automaticSummary: nil)
        case .preToolUse, .postToolUse, .permissionDenied, .subagentStart, .subagentStop, .approvalResolved:
            return false
        }
    }

    // MARK: - CWD / Git / Title Tracking

    private func setupCwdTracking(for col: ColumnState) {
        col.onCwdChanged = { [weak self, weak col] _ in
            guard let self, let col,
                  self.columns[safe: self.focusedIndex] === col
            else { return }
            let workingDirectory = self.focusedWorkingDirectory
            guard let observation = self.beginGitContextObservation(at: workingDirectory) else { return }
            GitDetect.contextAsync(at: workingDirectory, startFolder: self.cwd) { [weak self] result in
                guard let self else { return }
                let observationResult = self.applyGitContextObservation(
                    result,
                    observation: observation
                )
                guard observationResult != .stale else { return }
                if observationResult == .unchanged { self.onMetadataChanged?() }
            }
        }
    }

    private func setupTitleTracking(for col: ColumnState) {
        col.onTitleChanged = { [weak self, weak col] in
            guard let col else { return }
            self?.onColumnTitleChanged?(col)
        }
    }

    /// A Mission child that asked its parent and ended its turn to wait:
    /// it waits on the parent, not on the user.
    func waitsOnParent(_ col: ColumnState) -> Bool {
        guard let uuid = col.agentUUID else { return false }
        // A prompt the user typed since retires its question (`onUserPrompt`):
        // its transcript line may be unread yet.
        col.pty?.readTranscriptPrompts()
        return MissionStore.shared.isAsking(childWorkspaceID: id, childAgentUUID: uuid)
            || MissionStore.shared.pendingAnswer(childWorkspaceID: id, childAgentUUID: uuid) != nil
    }

    /// Its turn's end is no news for the user: it waits on its parent, or
    /// it is in a squad, whose agents tell them what they need to know.
    func endsTurnQuietly(_ col: ColumnState) -> Bool {
        isInSquad(col) || waitsOnParent(col)
    }

    func isInSquad(_ col: ColumnState) -> Bool {
        col.agentUUID.flatMap { squad?.member($0) } != nil
    }

    /// In a squad, at its prompt after a turn.
    func isBetweenSquadTurns(_ col: ColumnState) -> Bool {
        isInSquad(col) && col.pty?.agentAttentionReason?.isTurnEnd == true
    }

    private func setupAgentAttentionTracking(for col: ColumnState) {
        col.onLaunchFailure = { [weak self] column in self?.onLaunchFailure?(column) }
        col.onProgramTurnOver = { [weak self] in self?.onProgramTurnOver?() }
        col.onUserPrompt = { [weak self, weak col] typedAt in
            guard let self, let col else { return }
            self.onUserPrompt?(col, typedAt)
        }
        col.onUserMessage = { [weak self, weak col] message in
            if let col { self?.onUserMessage?(col, message) }
        }
        col.onAgentAttention = { [weak self, weak col] reason in
            guard let self else { return }
            // A Mission child ends its turn after asking (even in prose).
            if reason?.isTurnEnd == true, let col, self.endsTurnQuietly(col) {
                self.onMetadataChanged?()
                return
            }
            // Its columns show a wait or an error while it lasts, not after.
            self.raiseNotification(.finished)
            self.onMetadataChanged?()
            // Bounce dock icon when app is not active
            if !NSApp.isActive {
                NSApp.requestUserAttention(.informationalRequest)
                // Native notification with click-to-focus routing.
                let processName: String
                if reason == .exitedMidTurn {
                    // The title is the shell's now.
                    processName = col?.pty?.agentMidTurnExit?.agent.rawValue ?? "Agent"
                } else if reason == .didNotStart {
                    processName = col?.shellLaunch?.agent.rawValue ?? "Agent"
                } else if let col, let title = col.terminalTitle, !title.isEmpty, !Shell.isShell(title) {
                    processName = title
                } else {
                    processName = "Agent"
                }
                let columnIndex = col.flatMap { column in self.columns.firstIndex(where: { $0 === column }) }
                NiruxNotifier.shared.postAgentAttention(
                    workspaceID: self.id,
                    workspaceTitle: self.title,
                    columnIndex: columnIndex,
                    processName: processName,
                    reason: reason,
                    quickReply: col.flatMap { Self.quickReplyTarget(of: $0, reason: reason) }
                )
            }
        }
    }

    /// A question the agent's turn asked, still waiting: its notification
    /// takes a reply (`NiruxNotifier.QuickReplyTarget`).
    static func quickReplyTarget(of column: ColumnState, reason: AgentAttentionReason?) -> NiruxNotifier.QuickReplyTarget? {
        guard case .askedInReply = reason, let agentUUID = column.agentUUID, let pty = column.pty,
              let question = pty.agentQuestion(foreground: pty.foregroundProcess(snapshot: ProcessSnapshot()))
        else { return nil }
        return NiruxNotifier.QuickReplyTarget(agentUUID: agentUUID, turnEndedAt: question.since)
    }

    private func setupLinkOpening(for col: ColumnState) {
        col.onOpenURL = { [weak self] url in
            guard let self else { return }
            self.onTerminalOpenURL?(self, url, false)
        }
        col.onOpenFile = { [weak self] path, line in
            guard let self else { return }
            self.onTerminalOpenFile?(self, path, line)
        }
        col.onResumeExitedAgent = { [weak self, weak col] in
            guard let self, let col else { return }
            self.onResumeExitedAgent?(self, col)
        }
    }

    private func setupAllTracking(for col: ColumnState) {
        col.onShellStarting = { [weak self, weak col] in
            guard let self, let col else { return }
            self.onTerminalStarting?(self, col)
        }
        setupCwdTracking(for: col)
        setupTitleTracking(for: col)
        setupAgentAttentionTracking(for: col)
        setupLinkOpening(for: col)
        setupLocalServerDetection(for: col)
    }

    // MARK: - Column Management

    func terminalEnvironment(agentUUID: String) -> [String: String] {
        var environment = Self.makeTerminalEnvironment(
            profileID: profileID,
            workspaceID: id,
            agentUUID: agentUUID,
            missionID: missionID,
            missionHandoffsEnabled: carriesMissions,
            executablePath: Bundle.main.executableURL?.path,
            launchID: NiruxLaunchAuthorization.launchID
        )
        // Where agents edit the space brief when the user asks. Like the rest
        // of this environment, it is fixed when the shell starts.
        if let briefURL = SpaceBrief.briefURL(spaceID: profileID) {
            environment["NIRUX_PROJECT_BRIEF"] = briefURL.path
        }
        // Blank elsewhere: a Nirux started from a Lead's shell must not
        // pass the role on to every terminal it opens.
        environment[LeadChannel.environmentKey] = isLead ? "1" : ""
        // Nor from an SDK run's: its agents would read as headless
        // (`TurnEndText.isHeadless`). Blank, Claude Code sets its own.
        environment["CLAUDE_CODE_ENTRYPOINT"] = ""
        guard !startedOutsideNirux else {
            // Its agents' nirux:// requests ask first, as its own did: they
            // come from outside Nirux too.
            environment[NiruxLaunchAuthorization.environmentKey] = ""
            return environment
        }
        // The space's variables and its Claude models, under Nirux's own:
        // they never replace a NIRUX_ one (SpaceDefaults refuses those names
        // anyway).
        return environment.merging(SpaceDefaultsStore.defaults(forSpace: profileID).shellEnvironment) { nirux, _ in nirux }
    }

    // Pure builder so feature-gating of terminal metadata can be tested
    // without starting a PTY-backed WorkspaceState.
    // The inputs mirror the independently persisted routing identities and
    // optional Mission context; grouping them would obscure that wire contract.
    // swiftlint:disable:next function_parameter_count
    nonisolated static func makeTerminalEnvironment(
        profileID: String,
        workspaceID: String,
        agentUUID: String,
        missionID: String?,
        missionHandoffsEnabled: Bool,
        executablePath: String?,
        launchID: String,
        inherited: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var environment = [
            "NIRUX_PROFILE_ID": profileID,
            "NIRUX_WORKSPACE_ID": workspaceID,
            // Hook events carry this back — see AgentHookCenter.
            "NIRUX_AGENT_UUID": agentUUID,
            // Authorizes nirux:// requests from this terminal's agents.
            NiruxLaunchAuthorization.environmentKey: launchID,
            // A live merge queue is never passed on to the builds an agent
            // runs here: they stay dry runs unless asked for by hand.
            "NIRUX_MERGE_QUEUE_LIVE": "",
            // Nor is a copy's opt-in to the real state (see RealStateGuard).
            "NIRUX_ALLOW_REAL_STATE": "",
            // Nor the canary's token: only its runner drives the app.
            CanaryChannel.tokenKey: ""
        ]
        // Antigravity then says what it does and why it waits
        // (AgentProgramStatus): Nirux doesn't answer its query. A user's own
        // setting stays.
        if inherited["AGY_CLI_OSC7501"] == nil { environment["AGY_CLI_OSC7501"] = "on" }
        if missionHandoffsEnabled {
            environment["NIRUX_MISSION_HANDOFFS"] = "1"
            if let executablePath {
                environment["NIRUX_CLI_PATH"] = executablePath
            }
            if let missionID {
                environment["NIRUX_MISSION_ID"] = missionID
            }
        }
        return environment
    }

    /// Into the row, after its focused column (the one the front column
    /// came from, while that one has the focus), which comes forward.
    private func insertColumn(_ col: ColumnState) {
        let origin = focusedIndex < rowCount ? focusedIndex : frontReturnIndex
        let insertAt = columns.isEmpty ? 0 : min(origin + 1, rowCount)
        columns.insert(col, at: insertAt)
        stripView.addSubview(col.view)
        if front != nil, insertAt <= frontReturnIndex { frontReturnIndex += 1 }
        focusedIndex = insertAt
        makeResizeHandle()
        setFrontShown(false, duration: nil)
    }

    /// The front editor column, made rooted at `workspaceCwd` unless there
    /// is one; nil while the workspace waits to start.
    func addFrontEditorColumn(workspaceCwd: String) -> ColumnState? {
        if let front { return front }
        guard acceptsColumns else { return nil }
        let col = ColumnState(editorWorkspaceCwd: workspaceCwd)
        appendFront(col, returningTo: focusedIndex)
        makeResizeHandle()
        return col
    }

    /// `col`, out of the row, becomes the front column, down, coming back
    /// to row column `index`.
    private func appendFront(_ col: ColumnState, returningTo index: Int) {
        col.isFront = true
        col.widthFraction = ColumnWidth.twoThirds.fraction
        col.view.isHidden = true
        columns.append(col)
        frontHost.addFront(col.view)
        frontReturnIndex = min(index, max(rowCount - 1, 0))
    }

    /// The front column `col`, out of `columns`, goes into the row at
    /// `index`, shown at once, at its row width, else `widthFraction`.
    private func insertIntoRow(_ col: ColumnState, at index: Int, widthFraction: CGFloat) {
        col.isFront = false
        col.widthFraction = col.rowWidthFraction ?? widthFraction
        col.rowWidthFraction = nil
        col.endPass()
        col.view.isHidden = false
        stripView.addSubview(col.view)
        columns.insert(col, at: index)
    }

    /// The front column goes into the row after the column it came from,
    /// at its row width or half the window, with the focus: the row makes
    /// room.
    func dockFront() {
        guard let front, let index = frontIndex else { return }
        setFrontShown(false, duration: nil)
        columns.remove(at: index)
        let to = min(frontReturnIndex + 1, columns.count)
        insertIntoRow(front, at: to, widthFraction: ColumnWidth.half.fraction)
        focusedIndex = to
    }

    /// Row editor column `index` becomes the front column, down until the
    /// shell brings it up; a front column there was takes its place in the
    /// row, at its width. False when it can't (`canBringToFront`).
    @discardableResult
    func bringToFront(_ index: Int) -> Bool {
        guard canBringToFront(index) else { return false }
        setFrontShown(false, duration: nil)
        // A front waiting behind its pill, what an agent showed, takes the
        // focus in the row: it is where sending the new one back lands.
        let focused = frontPill == nil ? columns[safe: focusedIndex] : front
        let column = columns.remove(at: index)
        if let old = front {
            columns.removeLast()
            insertIntoRow(old, at: index, widthFraction: column.widthFraction)
        }
        for view in [column.shadow, column.light] { view?.removeFromSuperview() }
        column.shadow = nil
        column.light = nil
        column.endPass()
        column.view.layer?.removeAnimation(forKey: ColumnState.glideKey)
        column.rowWidthFraction = column.widthFraction
        appendFront(column, returningTo: index)
        // The focus stays on its row column; from the one going up, it
        // goes to the one now in its place.
        if let focused, let at = columns.firstIndex(where: { $0 === focused }), at < rowCount {
            focusedIndex = at
        } else {
            focusedIndex = frontReturnIndex
        }
        return true
    }

    /// Row column `index` can come up as the front column: an editor,
    /// the row keeping a column.
    func canBringToFront(_ index: Int) -> Bool {
        (0..<rowCount).contains(index) && columns[index].isEditor && (front != nil || openRowColumns.count > 1)
    }

    /// The front column comes up over the row, or goes back down: the
    /// shade fades over `duration` (nil: at once). Its card's own pass is
    /// the shell's (`NiruxShellView.showFront`).
    func setFrontShown(_ shown: Bool, duration: CFTimeInterval?) {
        guard front != nil, shown != isFrontShown else { return }
        isFrontShown = shown
        frontHost.setShown(shown, duration: duration)
        if duration == nil { front?.view.isHidden = !shown }
    }

    /// The row column under `point` (in `frontHost`), if any.
    func rowColumnIndex(at point: NSPoint) -> Int? {
        let x = stripView.convert(point, from: frontHost).x
        return columns.prefix(rowCount).firstIndex { $0.view.frame.minX <= x && x < $0.view.frame.maxX }
    }

    /// One resize handle per column (its right edge), always the topmost
    /// strip subviews; only the focused card's two edges show. Closures
    /// resolve the handle back to its CURRENT column index at event time,
    /// so moveColumn/closeColumn can't leave them pointing at the wrong
    /// column.
    private func makeResizeHandle() {
        let handle = ColumnResizeHandle()
        handle.onDragStart = { [weak self, weak handle] in
            guard let self, let handle, let edge = self.resizeHandles.firstIndex(of: handle),
                  edge == self.focusedIndex || edge == self.focusedIndex - 1 else { return nil }
            let widths = self.columns.prefix(self.rowCount).map(\.view.frame.width)
            let centred = Self.centres(widths, focus: self.focusedIndex, viewport: self.rowWidth)
            return (widths, self.stripView.frame.width, self.lastCameraX, self.focusedIndex, centred)
        }
        handle.onDrag = { [weak self, weak handle] start, delta in
            guard let self, let handle, let edge = self.resizeHandles.firstIndex(of: handle) else { return }
            self.drag(edge: edge, from: start, by: delta)
        }
        // Let go: the camera goes where the strip now wants it.
        handle.onDragEnd = { [weak self] in
            guard let self else { return }
            self.heldCamera = nil
            self.layoutAndScroll(viewportWidth: self.containerView.bounds.width, height: self.containerView.bounds.height, animated: true)
        }
        // Double-click: the focused card back to half, by the same share.
        handle.onReset = { [weak self, weak handle] in
            guard let self, let handle, let edge = self.resizeHandles.firstIndex(of: handle),
                  edge == self.focusedIndex || edge == self.focusedIndex - 1 else { return }
            let viewport = self.rowWidth, focus = self.focusedIndex
            let widths = self.columns.prefix(self.rowCount).map(\.view.frame.width)
            let share = Self.share(
                edge: edge, focus: focus, count: widths.count, centred: Self.centres(widths, focus: focus, viewport: viewport)
            )
            self.setColumnWidths(Self.resized(
                widths, focus: focus, to: Self.width(ColumnWidth.half.fraction, in: viewport), share: share,
                first: edge == focus ? focus + 1 : focus - 1, viewport: viewport
            ), viewport: viewport)
        }
        handle.wantsLayer = true
        stripView.addSubview(handle)
        // Over a card passing over its neighbours, as it takes their clicks.
        handle.layer?.zPosition = 2
        resizeHandles.append(handle)
    }

    /// Who pays for the width the focused card takes from an edge: both
    /// neighbours alike while it is centred between them, so that it stays
    /// centred; else the neighbour across the edge; the strip's last edge
    /// grows it alone.
    enum ResizeShare { case both, left, right, none }

    static func share(edge: Int, focus: Int, count: Int, centred: Bool) -> ResizeShare {
        if centred, focus > 0, focus < count - 1 { return .both }
        if edge < focus { return .left }
        return edge < count - 1 ? .right : .none
    }

    /// The widths `widths` take when the focused column `focus` takes
    /// `points` from each column of `asks` in turn (a negative ask gives
    /// back), every one kept between the minimum and the maximum width, the
    /// focused one, when `share` is `.both`, within the viewport: a
    /// column that runs out pays what it can. An ask on `focus` itself
    /// grows it alone.
    static func resized(
        _ widths: [CGFloat], focus: Int, taking asks: [(column: Int, points: CGFloat)], share: ResizeShare, viewport: CGFloat
    ) -> [CGFloat] {
        let low = width(minWidthFraction, in: viewport), high = width(maxWidthFraction, in: viewport)
        let focusHigh = share == .both ? width(1, in: viewport) : high
        var resized = widths
        for ask in asks {
            // What the focused card may take without leaving its range, and
            // the payer its own; a column already outside keeps where it is.
            var lower = min(0, low - resized[focus]), upper = max(0, focusHigh - resized[focus])
            if ask.column != focus {
                lower = max(lower, min(0, resized[ask.column] - high))
                upper = min(upper, max(0, resized[ask.column] - low))
            }
            let paid = min(max(ask.points, lower), upper)
            resized[focus] += paid
            if ask.column != focus { resized[ask.column] -= paid }
        }
        return resized
    }

    /// The focused column `focus` set to `target` wide, its neighbours paying
    /// by `share`: half each when both, `first` paying the odd point, and
    /// one that runs out leaves the rest to the other.
    static func resized(
        _ widths: [CGFloat], focus: Int, to target: CGFloat, share: ResizeShare, first: Int, viewport: CGFloat
    ) -> [CGFloat] {
        let gap = target - widths[focus]
        let asks: [(column: Int, points: CGFloat)] = switch share {
        case .both: [(first, ceil(gap / 2)), (2 * focus - first, floor(gap / 2))]
        case .left, .right: [(first, gap)]
        case .none: [(focus, gap)]
        }
        var resized = Self.resized(widths, focus: focus, taking: asks, share: share, viewport: viewport)
        for ask in asks {
            resized = Self.resized(resized, focus: focus, taking: [(ask.column, target - resized[focus])], share: share, viewport: viewport)
        }
        return resized
    }

    /// The focused card's edge right of column `edge` dragged `delta`
    /// points from `start`, staying under the pointer: the neighbour across
    /// the edge pays what the pointer moved, and the other as much while the
    /// card is centred (`share`); the strip's last edge moves as
    /// `draggedWidth` and `dragCamera` say. A focus moved since the drag
    /// began leaves it there.
    private func drag(edge: Int, from start: ColumnResizeHandle.Start, by delta: CGFloat) {
        let viewport = rowWidth, focus = start.focus
        guard focus == focusedIndex, start.widths.count == rowCount else { return }
        let share = Self.share(edge: edge, focus: focus, count: rowCount, centred: start.centred)
        let pull = edge == focus ? delta : -delta, width = start.widths[focus]
        let near = edge == focus ? focus + 1 : focus - 1, far = edge == focus ? focus - 1 : focus + 1
        // Each side takes half the card's room, so that it stops centred.
        let half = min(max(pull, floor((Self.width(Self.minWidthFraction, in: viewport) - width) / 2)), floor((Self.width(1, in: viewport) - width) / 2))
        let asks: [(column: Int, points: CGFloat)] = switch share {
        case .both: [(near, half), (far, half)]
        case .left, .right: [(near, pull)]
        case .none: [(focus, Self.draggedWidth(start.widths[focus], strip: start.strip, viewport: viewport, by: delta) - start.widths[focus])]
        }
        var widths = Self.resized(start.widths, focus: focus, taking: asks, share: share, viewport: viewport)
        // Near a third, a half or two thirds of the viewport (`cycleWidth`'s
        // stops), it lands there with a tick of the trackpad; the one it
        // started on lets it go at once.
        let stops = [ColumnWidth.third, .half, .twoThirds].map { Self.width($0.fraction, in: viewport) }
        if let stop = stops.first(where: { $0 != width && abs($0 - widths[focus]) <= Self.snapDistance }) {
            let landed = Self.resized(start.widths, focus: focus, to: stop, share: share, first: near, viewport: viewport)
            if landed[focus] == stop { widths = landed }
        }
        if stops.contains(widths[focus]), widths[focus] != columns[focus].view.frame.width {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
        let camera = share == .none
            ? Self.dragCamera(width: start.widths[focus], strip: start.strip, camera: start.camera, viewport: viewport, to: widths[focus])
            : start.camera
        heldCamera = camera.map { CameraHold(x: $0, column: columns[focus].id, isDrag: true) }
        setColumnWidths(widths, viewport: viewport)
    }

    /// The width a column `width` wide on a strip `strip` wide gets from its
    /// right edge dragged `delta` points, the edge staying under the
    /// pointer. A centred strip moves both its ends, so the column grows
    /// twice the pointer's way until it fills the viewport; past that, and
    /// on a strip that started wider, the camera holds (`dragCamera`) and
    /// the column follows the pointer.
    static func draggedWidth(_ width: CGFloat, strip: CGFloat, viewport: CGFloat, by delta: CGFloat) -> CGFloat {
        let slack = viewport - strip
        guard slack > 0 else { return width + delta }
        return width + (delta <= slack / 2 ? delta * 2 : slack + (delta - slack / 2))
    }

    /// Where the camera stays while that edge is dragged to `target`: nil,
    /// the strip centred, while a strip that started narrower than the
    /// viewport still is; at its left end once that strip outgrows it;
    /// where the drag found it on a strip that started wider. Let go, it
    /// goes where the strip wants it.
    static func dragCamera(width: CGFloat, strip: CGFloat, camera: CGFloat, viewport: CGFloat, to target: CGFloat) -> CGFloat? {
        guard strip <= viewport else { return camera }
        return strip - width + target <= viewport ? nil : 0
    }

    /// Where the camera goes when nothing holds it, for cards `widths` wide
    /// in a viewport `viewport` wide, `focus` focused: a strip narrower
    /// than the viewport lies in its middle; a wider one brings the focused
    /// card to the middle, stopping at the strip's ends. A card wider than
    /// the viewport shows from its left edge, with its air.
    static func camera(for widths: [CGFloat], focus: Int, viewport: CGFloat) -> CGFloat {
        let total = widths.reduce(0, +) + columnGap * CGFloat(widths.count - 1) + columnInset * 2
        guard total > viewport else { return -floor((viewport - total) / 2) }
        let left = widths[..<focus].reduce(columnInset) { $0 + $1 + columnGap }, width = widths[focus]
        let camera = width + columnInset * 2 > viewport ? left - columnInset : floor(left + width / 2 - viewport / 2)
        return max(0, min(camera, total - viewport))
    }

    /// Whether that camera centres the focused card.
    static func centres(_ widths: [CGFloat], focus: Int, viewport: CGFloat) -> Bool {
        let left = widths[..<focus].reduce(columnInset) { $0 + $1 + columnGap }
        return abs(left + widths[focus] / 2 - camera(for: widths, focus: focus, viewport: viewport) - viewport / 2) <= 1
    }

    static let minWidthFraction: CGFloat = 0.15
    /// How near a stop (a third, a half, two thirds) a dragged card lands on it.
    static let snapDistance: CGFloat = 10
    static let maxWidthFraction: CGFloat = 2.0

    /// Where the camera stays while the pointer works on a card. A click's
    /// (`NiruxShellView.clickBegan`) lasts until the click is over, while
    /// its card has the focus, within the strip; a dragged edge's, or
    /// swiping fingers', lasts until let go, past the strip's ends too, so
    /// that its last edge dragged in stays under the pointer.
    struct CameraHold {
        var x: CGFloat
        var column: UUID
        var isDrag = false
    }

    /// Holds the camera where the strip shows for the column at `index`: a
    /// slide on its way stops there.
    func holdCamera(for index: Int) {
        guard index < rowCount else { return }
        stripView.frame.origin.x = shownStripX
        stripView.layer?.removeAnimation(forKey: Self.slideKey)
        lastCameraX = -stripView.frame.origin.x
        heldCamera = columns[safe: index].map { CameraHold(x: lastCameraX, column: $0.id) }
    }

    /// Fingers swiping hold the camera at `x` (`StripSwipe`), past the
    /// strip's ends too: a slide on its way stops there.
    func holdCamera(at x: CGFloat) {
        endSlide()
        stripView.frame.origin.x = -x
        lastCameraX = x
        heldCamera = columns[safe: focusedIndex].map { CameraHold(x: x, column: $0.id, isDrag: true) }
    }

    /// Where the camera shows, a slide on its way included.
    var shownCameraX: CGFloat { -shownStripX }

    /// The strip, laid out at its place, glides there on a spring from where
    /// the camera was at `x`, leaving at `velocity` (camera points a
    /// second); while the interface may not `move`, it is there at once.
    /// How long the glide lasts; nil without one.
    @discardableResult
    func glideStrip(fromCamera x: CGFloat, velocity: CGFloat, moves: Bool) -> CFTimeInterval? {
        let offset = -x - stripView.frame.origin.x
        guard moves, let layer = stripView.layer, abs(offset) >= 0.5 else {
            endSlide()
            return nil
        }
        let glide = CASpringAnimation(perceptualDuration: Self.slideDuration, bounce: 0)
        glide.keyPath = "transform.translation.x"
        glide.fromValue = offset
        glide.toValue = 0
        // In lengths of the way a second, toward its end; faster than the
        // spring's own pace, it would pass the card.
        glide.initialVelocity = min(velocity / offset, 2 * .pi / Self.slideDuration)
        glide.duration = glide.settlingDuration
        layer.add(glide, forKey: Self.slideKey)
        return glide.duration
    }

    /// A slide on its way is where it goes at once.
    func endSlide() {
        stripView.layer?.removeAnimation(forKey: Self.slideKey)
    }

    /// Where the strip shows: its place, plus a slide's offset on its way.
    private var shownStripX: CGFloat {
        let offset = stripView.layer?.presentation()?.value(forKeyPath: "transform.translation.x") as? NSNumber
        return stripView.frame.origin.x + (offset.map { CGFloat($0.doubleValue) } ?? 0)
    }

    /// Only the columns whose width changes take a new fraction: the others
    /// keep theirs as they are. Half a point over, so that `width(_:in:)`
    /// floors it back to the same width whatever the rounding.
    private func setColumnWidths(_ widths: [CGFloat], viewport: CGFloat) {
        let laidOut = columns.prefix(rowCount).map(\.view.frame.width)
        guard widths.count == laidOut.count, widths != laidOut else { return }
        for (index, width) in widths.enumerated() where width != laidOut[index] {
            columns[index].widthFraction = min(Self.maxWidthFraction, max(Self.minWidthFraction, (width + Self.columnGap + 0.5) / max(Self.span(viewport), 1)))
        }
        layoutAndScroll(viewportWidth: containerView.bounds.width, height: containerView.bounds.height, animated: false)
    }

    func addColumn(agentUUID: String = UUID().uuidString, cwd: String? = nil) {
        guard acceptsColumns else { return }
        let col = ColumnState(
            cwd: cwd ?? focusedWorkingDirectory,
            environment: terminalEnvironment(agentUUID: agentUUID)
        )
        setupAllTracking(for: col)
        insertColumn(col)
    }

    func addColumn(command: String, agentUUID: String = UUID().uuidString, cwd: String? = nil) {
        guard acceptsColumns else { return }
        let col = ColumnState(
            cwd: cwd ?? focusedWorkingDirectory,
            command: command,
            environment: terminalEnvironment(agentUUID: agentUUID)
        )
        setupAllTracking(for: col)
        insertColumn(col)
    }

    func addColumn(deferredAgent: DeferredAgentLaunch, agentUUID: String, cwd: String?) {
        guard acceptsColumns else { return }
        let environment = terminalEnvironment(agentUUID: agentUUID)
        let col = ColumnState(cwd: cwd ?? focusedWorkingDirectory, deferredAgent: deferredAgent, environment: environment)
        setupAllTracking(for: col)
        insertColumn(col)
    }

    func addColumn(webViewURL: String, isIsolated: Bool = false) {
        guard acceptsColumns else { return }
        let store = isIsolated ? isolatedBrowserDataStore : WebViewColumn.sharedDataStore
        let browser = WebViewColumn(url: webViewURL, dataStore: store, isolatedWorkspaceID: isIsolated ? id : nil)
        if isIsolated {
            browser.onAttachCaptureToBranchReview = { [weak self] input, completion in
                guard let self, let attach = self.onAttachBrowserCapture else {
                    return completion(.failure(BranchReview.BrowserReceipt.Problem.invalidWorkspace))
                }
                attach(self, input, completion)
            }
            browser.onOpenBranchReview = { [weak self] in
                guard let self else { return }
                self.onOpenBranchReview?(self)
            }
        }
        let col = ColumnState(webView: browser)
        insertColumn(col)
        // A browser column on a proposed port makes that proposal moot.
        browser.onURLChanged = { [weak self] in self?.pruneLocalServerProposals() }
        pruneLocalServerProposals()
    }

    /// Insert a Monaco editor column scoped to the provided cwd, defaulting
    /// to this workspace's original cwd. `interactive` forwards to the file
    /// open path — session restore passes false so a binary or huge file in
    /// the persisted tabs can't pop a modal alert at every launch.
    func addEditorColumn(initialFile: String? = nil, workspaceCwd: String? = nil, interactive: Bool = true) {
        guard acceptsColumns else { return }
        let col = ColumnState(editorWorkspaceCwd: workspaceCwd ?? cwd)
        insertColumn(col)
        if let initialFile {
            col.editorColumn?.open(path: initialFile, interactive: interactive)
        }
    }

    /// Insert a Project Board column next to the focused one.
    func addProjectBoardColumn(_ board: ProjectBoardController) {
        guard acceptsColumns else { return }
        insertColumn(ColumnState(projectBoard: board))
    }

    /// Insert a Branch Review column next to the focused one.
    func addBranchReviewColumn(_ review: BranchReviewController) {
        guard acceptsColumns else { return }
        insertColumn(ColumnState(branchReview: review))
    }

    func closeColumn(at index: Int) {
        let closesFront = index == frontIndex
        // The row keeps a column.
        guard closesFront || rowCount > 1 else { return }
        let previouslyFocusedColumn = columns[safe: focusedIndex]
        let previousFocusedIndex = focusedIndex
        let focusWasFront = previousFocusedIndex == frontIndex
        if closesFront {
            setFrontShown(false, duration: nil)
            frontPill = nil
        }
        let col = columns.remove(at: index)
        if let agentUUID = col.agentUUID {
            // The first one runs the setup script, or was to: nobody waits for it now.
            if squad?.members.first?.agentUUID == agentUUID { try? FileManager.default.removeItem(at: SpaceSetupScript.pending(in: id)) }
            squad?.leave(agentUUID: agentUUID)
        }
        col.pty?.markClosed()
        col.view.removeFromSuperview()
        col.light?.removeFromSuperview()
        col.shadow?.removeFromSuperview()
        if resizeHandles.indices.contains(index) {
            let handle = resizeHandles.remove(at: index)
            handle.removeFromSuperview()
        }
        if focusedIndex >= columns.count {
            focusedIndex = columns.count - 1
        }
        if closesFront {
            if focusWasFront { focusedIndex = min(frontReturnIndex, columns.count - 1) }
        } else if front != nil {
            if index < frontReturnIndex { frontReturnIndex -= 1 }
            frontReturnIndex = min(frontReturnIndex, max(rowCount - 1, 0))
            // The row's last column gone, the focus stays in the row.
            if !focusWasFront, focusedIndex >= rowCount { focusedIndex = max(rowCount - 1, 0) }
        }
        if focusedIndex == previousFocusedIndex,
           columns[safe: focusedIndex] !== previouslyFocusedColumn {
            onFocusedColumnChanged?()
        }
    }

    enum MoveDir { case left, right }
    func moveColumn(_ dir: MoveDir) {
        moveColumn(at: focusedIndex, to: focusedIndex + (dir == .left ? -1 : 1))
    }

    /// Moves the column at `from` to `to`, the others keeping their order;
    /// it takes the focus.
    func moveColumn(at from: Int, to: Int) {
        guard (0..<rowCount).contains(from), (0..<rowCount).contains(to) else { return }
        columns.insert(columns.remove(at: from), at: to)
        focusedIndex = to
    }

    // MARK: - Squad

    private func showSquad() {
        for column in columns {
            let member = column.agentUUID.flatMap { squad?.member($0) }
            guard column.seat?.name != member?.name else { continue }
            column.seat = member.map { ($0.name, $0.role, GlassFigure.agent($0.character).image(side: ColumnHeaderView.height)) }
        }
        guard let squad else {
            thread?.removeFromSuperview()
            thread = nil
            isThreadFocused = false
            return
        }
        if let thread { return thread.squad = squad }
        let thread = SquadThreadView(squad: squad)
        if isThreadOnly {
            insertColumn(ColumnState(thread: thread))
        } else {
            containerView.addSubview(thread)
        }
        self.thread = thread
    }

    // MARK: - Layout & Scroll

    /// Air between the columns and around them: each rests on the window
    /// as a card (docs/design/glass-interface.md, depth study P1).
    static let columnGap = Theme.Space.sm
    static let columnInset = Theme.Space.sm
    private static let resizeHandleWidth: CGFloat = 9
    static let slideKey = "colSlide"
    /// The strip's slide to a card.
    static let slideDuration: CFTimeInterval = 0.3

    /// Every column as it shows, whatever the camera shows, frozen at
    /// `scale` (depth study P5's plan); nil before a layout.
    func frozenColumns(scale: CGFloat) -> FrozenView? {
        FrozenView.freeze(stripView, scale: scale)
    }

    /// The strip that holds the columns: its size, and each column's frame
    /// in it.
    var stripSize: NSSize { stripView.frame.size }
    var columnFrames: [NSRect] { columns.prefix(rowCount).map(\.view.frame) }

    /// What a width fraction of 1 spans, its gap included: the viewport
    /// less the air at its edges, plus one gap. Two halves then fill the
    /// viewport exactly, whatever the number of columns.
    static func span(_ viewportWidth: CGFloat) -> CGFloat {
        viewportWidth - columnInset * 2 + columnGap
    }

    /// The width a fraction of the viewport `viewportWidth` gives a column.
    private static func width(_ fraction: CGFloat, in viewportWidth: CGFloat) -> CGFloat {
        max(0, floor(fraction * span(viewportWidth) - columnGap))
    }

    /// The size `layoutAndScroll` gives `column` (outside fit-all) in a
    /// viewport `viewportWidth` by `height`.
    func size(of column: ColumnState, viewportWidth: CGFloat, height: CGFloat) -> NSSize {
        NSSize(width: Self.width(column.widthFraction, in: viewportWidth), height: max(0, height - Self.columnInset * 2))
    }

    /// How wide the row is in a viewport `viewportWidth` wide.
    func rowWidth(in viewportWidth: CGFloat) -> CGFloat {
        thread == nil || isThreadOnly ? viewportWidth : max(0, viewportWidth - SquadThreadView.width(in: viewportWidth))
    }

    private var rowWidth: CGFloat { rowWidth(in: containerView.bounds.width) }

    /// The thread, a card too, then the row.
    private func layoutThread(viewportWidth: CGFloat, height: CGFloat) {
        let row = rowWidth(in: viewportWidth)
        rowView.frame = NSRect(x: viewportWidth - row, y: 0, width: row, height: height)
        rowView.clipsToBounds = thread != nil
        guard !isThreadOnly else { return }
        thread?.frame = NSRect(
            x: Self.columnInset, y: Self.columnInset, width: max(0, viewportWidth - row - Self.columnInset), height: max(0, height - Self.columnInset * 2)
        )
    }

    /// `glides`: a card a neighbour pushed or let go glides to its place.
    func layoutAndScroll(
        viewportWidth: CGFloat, height: CGFloat, animated: Bool,
        fitAll: Bool = false, skipTerminalResize: Bool = false, glides: Bool = false
    ) {
        defer { onColumnsLaidOut?() }
        layoutThread(viewportWidth: viewportWidth, height: height)
        let viewportWidth = rowWidth(in: viewportWidth)
        layoutFront(viewportWidth: viewportWidth, height: height, skipTerminalResize: skipTerminalResize)
        let row = Array(columns.prefix(rowCount))
        guard !row.isEmpty else { return }
        let shown = glides ? row.map(\.shownPlace) : []

        let gap = Self.columnGap, inset = Self.columnInset
        let innerHeight = max(0, height - inset * 2)
        let widths = fitAll
            ? Array(repeating: Self.width(1 / CGFloat(row.count), in: viewportWidth), count: row.count)
            : row.map { size(of: $0, viewportWidth: viewportWidth, height: height).width }
        let totalWidth = widths.reduce(0, +) + gap * CGFloat(row.count - 1) + inset * 2

        NiruxDebugLog.log("layoutAndScroll ws=\(id.prefix(8)) viewportW=\(viewportWidth) h=\(height) "
            + "widths=\(widths.map { Int($0) }) fitAll=\(fitAll)")

        // 2. Position each column, a card with air around it
        var xOffset = inset
        for (index, col) in row.enumerated() {
            // Terminal frames are always set explicitly by layoutWithHeader;
            // autoresizing would push intermediate sizes to Ghostty during a
            // window resize before this layout pass runs (garbled display).
            col.terminalView?.autoresizingMask = []
            // A card passing in or out scales about the middle it had: one
            // that changes size is in place at once.
            if col.view.frame.size != NSSize(width: widths[index], height: innerHeight) {
                col.view.layer?.removeAnimation(forKey: ColumnState.passKey)
            }
            // The card the pointer holds lies under it, over its slot.
            let x = draggedColumn.flatMap { $0.column == col.id ? $0.x : nil } ?? xOffset
            col.view.frame = NSRect(x: x, y: inset, width: widths[index], height: innerHeight)
            col.light?.frame = col.view.frame
            shadow(for: col).frame = col.view.frame
            col.layoutWithHeader(width: widths[index], height: innerHeight, resizeTerminal: !skipTerminalResize)
            if let was = shown[safe: index], was.width == widths[index], !col.isArriving, abs(was.x - x) > 0.5 {
                col.glide(by: was.x - x)
            }
            // Its content clipped to its corners; its border (the focus) is
            // the shell's.
            col.view.layer?.masksToBounds = true
            col.view.layer?.cornerRadius = Theme.Radius.column

            // Resize handle straddling the air at this column's right edge.
            if resizeHandles.indices.contains(index) {
                let handle = resizeHandles[index]
                handle.isHidden = fitAll || draggedColumn != nil || isFrontShown
                    || (index != focusedIndex && index != focusedIndex - 1)
                handle.frame = NSRect(
                    x: xOffset + widths[index] + gap / 2 - Self.resizeHandleWidth / 2,
                    y: 0,
                    width: Self.resizeHandleWidth,
                    height: height
                )
            }

            xOffset += widths[index] + gap
        }
        showShadows()
        // Handles must stay above every column view, whichever order the
        // columns were inserted in.
        for handle in resizeHandles { stripView.addSubview(handle) }
        for handle in resizeHandles.dropFirst(row.count) { handle.isHidden = true }
        stripView.frame = NSRect(x: stripView.frame.origin.x, y: 0, width: totalWidth, height: height)

        // 3. Camera (`camera(for:focus:viewport:)`), unless a hold keeps it
        // (`CameraHold`). A click's hold is over once its card has lost the
        // focus.
        if let held = heldCamera, !held.isDrag, held.column != columns[safe: focusedIndex]?.id { heldCamera = nil }
        let cameraX: CGFloat
        if let held = heldCamera, held.isDrag {
            cameraX = held.x
        } else if let held = heldCamera, totalWidth > viewportWidth {
            cameraX = max(0, min(held.x, totalWidth - viewportWidth))
        } else {
            // The front column leaves the row where it was.
            let rowFocus = focusedIndex < row.count ? focusedIndex : min(frontReturnIndex, row.count - 1)
            cameraX = Self.camera(for: widths, focus: rowFocus, viewport: viewportWidth)
        }

        lastCameraX = cameraX

        // 4. Apply
        let stripX = -cameraX
        let oldX = stripView.frame.origin.x
        // From where it shows: a slide on its way goes on from there.
        let shownX = shownStripX
        stripView.frame.origin.x = stripX
        if animated, let layer = stripView.layer, oldX != stripX {
            let anim = CABasicAnimation(keyPath: "transform.translation.x")
            anim.fromValue = shownX - stripX
            anim.toValue = 0
            anim.duration = Self.slideDuration
            anim.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 0.1, 0.25, 1)
            anim.isRemovedOnCompletion = true
            layer.add(anim, forKey: Self.slideKey)
        }
    }

    /// The front column, centred over the viewport whatever the camera,
    /// at its width fraction and a column's height.
    private func layoutFront(viewportWidth: CGFloat, height: CGFloat, skipTerminalResize: Bool) {
        frontHost.frame = NSRect(x: 0, y: 0, width: viewportWidth, height: height)
        guard let front else { return }
        let size = size(of: front, viewportWidth: viewportWidth, height: height)
        let frame = NSRect(x: floor((viewportWidth - size.width) / 2), y: Self.columnInset, width: size.width, height: size.height)
        if front.view.frame.size != frame.size { front.view.layer?.removeAnimation(forKey: ColumnState.passKey) }
        front.view.frame = frame
        frontHost.place(front: frame)
        front.layoutWithHeader(width: size.width, height: size.height, resizeTerminal: !skipTerminalResize)
        front.view.layer?.masksToBounds = true
        front.view.layer?.cornerRadius = Theme.Radius.column
    }

    /// The column's shadow, made on first use: under every column of the
    /// strip, so that it falls only on the air around them.
    func shadow(for column: ColumnState) -> ColumnShadowView {
        if let shadow = column.shadow { return shadow }
        let shadow = ColumnShadowView(frame: column.view.frame)
        shadow.isCardClear = column.isCardClear
        stripView.addSubview(shadow, positioned: .below, relativeTo: nil)
        column.shadow = shadow
        return shadow
    }

    /// Each column's shadow, hidden while its card comes or goes: the fading
    /// card would show it. The fade's alpha can't tell: an animator sets
    /// the final one at once.
    func showShadows() {
        for column in columns { column.shadow?.isHidden = column.isArriving || column.isClosing }
    }

    /// The column's light (see `EdgeGlowView`), made on first use. It lies
    /// over the column, as its sibling: above the column's focus border,
    /// and never a layer of the terminal's own.
    func light(for column: ColumnState) -> EdgeGlowView {
        if let light = column.light { return light }
        let light = EdgeGlowView(edge: .around)
        light.frame = column.view.frame
        stripView.addSubview(light, positioned: .above, relativeTo: column.view)
        column.light = light
        return light
    }

    /// Whether the viewport shows the column at `index`: enough of it for
    /// its agent to be seen, not an edge sliver (see
    /// `NiruxShellView.showsColumn(left:width:cameraX:viewportWidth:)`).
    /// The one definition of "in view": for the lights, the agents
    /// restored on sight, a branch review.
    func showsColumn(at index: Int) -> Bool {
        if index == frontIndex { return isFrontShown }
        guard let column = columns[safe: index] else { return false }
        let frame = column.view.frame
        return NiruxShellView.showsColumn(
            left: frame.minX, width: frame.width, cameraX: lastCameraX, viewportWidth: rowWidth
        )
    }
}

// MARK: - A card dragged by its header

/// A card the pointer holds by its header (window layout study W7): it lies
/// under the pointer, over the others, which make room where it would land.
struct ColumnDrag {
    let column: UUID
    /// Where it was taken from: Escape, or a drop outside the viewport, puts
    /// it back there.
    let origin: Int
    /// Its left edge in the strip.
    var x: CGFloat
    /// The pointer has come off the viewport's edges since the card was
    /// taken: holding it near one pans (`dragPan`).
    var mayPan = false
}

extension WorkspaceState {
    /// Where a point of the window lies in the strip.
    func stripPoint(fromWindow point: NSPoint) -> NSPoint {
        stripView.convert(point, from: nil)
    }

    /// The pointer takes the card at `index` where it shows: a slide of the
    /// strip, or a glide of the card, on its way stops there. It has the
    /// focus, and the camera holds until it is let go. False for a card on
    /// its way out.
    @discardableResult
    func beginColumnDrag(at index: Int) -> Bool {
        guard let column = columns[safe: index], !column.isClosing else { return false }
        focusedIndex = index
        holdCamera(for: index)
        heldCamera?.isDrag = true
        let x = column.shownPlace.x
        column.cardLayers.forEach { $0.removeAnimation(forKey: ColumnState.glideKey) }
        draggedColumn = ColumnDrag(column: column.id, origin: index, x: x)
        place(column, at: x)
        return true
    }

    /// The pointer holding the card brought its left edge to `x`: the card
    /// follows along the strip, its light and shadow with it, and takes the
    /// slot nearest it, or the one it came from while the pointer is
    /// `outside` the viewport. True when it changed slots: a layout makes
    /// room. A card closed meanwhile recedes where it lies.
    @discardableResult
    func dragColumn(to x: CGFloat, outside: Bool) -> Bool {
        guard var drag = draggedColumn, let from = columns.firstIndex(where: { $0.id == drag.column }), !columns[from].isClosing
        else { return false }
        let column = columns[from]
        drag.x = max(Self.columnInset, min(x, stripView.frame.width - Self.columnInset - column.view.frame.width))
        draggedColumn = drag
        place(column, at: drag.x)
        let to = outside
            ? min(drag.origin, rowCount - 1)
            : Self.slot(nearest: drag.x, among: columns.prefix(rowCount).filter { $0 !== column }.map(\.view.frame.width))
        guard to != from else { return false }
        moveColumn(at: from, to: to)
        return true
    }

    /// Let go, the card keeps the slot it took, or goes back to the one it
    /// came from when `cancelled`, and has the focus, whatever column
    /// opened or closed meanwhile; the camera goes where the strip wants it.
    /// A card closed meanwhile recedes where it lies.
    func endColumnDrag(cancelled: Bool) {
        guard let drag = draggedColumn else { return }
        draggedColumn = nil
        heldCamera = nil
        guard let from = columns.firstIndex(where: { $0.id == drag.column }), !columns[from].isClosing else { return }
        moveColumn(at: from, to: cancelled ? min(drag.origin, columns.count - 1) : from)
    }

    /// The pan the pointer asks for where it lies (`edgePan`), at one of the
    /// drag's events or `isTick` one of its ticks: the camera pans at its
    /// ticks only, at a pace of its own, and only once the pointer has come
    /// off the edges since the card was taken, so that a card taken at an
    /// edge stays.
    func dragPan(_ pan: CGFloat, isTick: Bool) {
        guard var drag = draggedColumn else { return }
        if pan == 0 {
            drag.mayPan = true
            draggedColumn = drag
        } else if isTick, drag.mayPan {
            panDragCamera(by: pan)
        }
    }

    /// The camera a drag holds pans `dx` points, within a strip wider than
    /// the viewport (from where it was, if outside it): the cards out of
    /// view come to the pointer.
    func panDragCamera(by dx: CGFloat) {
        let viewport = rowWidth
        guard draggedColumn != nil, var held = heldCamera, stripView.frame.width > viewport else { return }
        let x = min(max(held.x + dx, min(0, held.x)), max(stripView.frame.width - viewport, held.x))
        guard x != held.x else { return }
        held.x = x
        heldCamera = held
        lastCameraX = x
        stripView.frame.origin.x = -x
        onColumnsLaidOut?()
    }

    /// How far a drag's camera pans at each of its ticks, for a pointer at
    /// `x` in a viewport `width` wide: only within `panEdge` of either
    /// edge, faster nearer it.
    static func edgePan(at x: CGFloat, width: CGFloat) -> CGFloat {
        if x < panEdge { return -panStep * (panEdge - max(x, 0)) / panEdge }
        if x > width - panEdge { return panStep * (min(x, width) - (width - panEdge)) / panEdge }
        return 0
    }

    static let panEdge: CGFloat = 48
    static let panStep: CGFloat = 24

    /// The card, its light and its shadow with their left edge at `x`.
    private func place(_ column: ColumnState, at x: CGFloat) {
        for view in [column.view, column.light, column.shadow].compactMap({ $0 }) { view.frame.origin.x = x }
    }

    /// Among cards `widths` wide, the slot whose left edge lies nearest `x`
    /// for a card put among them.
    static func slot(nearest x: CGFloat, among widths: [CGFloat]) -> Int {
        let edges = widths.reduce(into: [columnInset]) { edges, width in edges.append(edges[edges.count - 1] + width + columnGap) }
        return edges.indices.min { abs(edges[$0] - x) < abs(edges[$1] - x) } ?? 0
    }
}

/// A branch's commits no remote has (`GitDetect.unpushedCommits`): the last read that landed, kept until the next
/// one lands.
struct UnpushedCommits: Equatable {
    /// What a read is read at: a push moves no head, so each pull request read reads again.
    struct Read: Equatable {
        let head: String
        let pullRequestReadAt: TimeInterval?
    }

    var count = 0
    var newest: TimeInterval?
    var landed: Read?
    var asked: Read?
}

extension WorkspaceState {
    func remember(_ reading: SessionPullRequests.Observation) {
        guard reading.space == profileID else { return }
        if let index = sessionPulls.firstIndex(where: { $0.space == profileID && $0.url == reading.url }) {
            let previous = sessionPulls[index]
            guard previous.date <= reading.date else { return }
            var updated = reading
            if reading.status == .open, previous.status == .failed, reading.head != nil, reading.head == previous.head {
                updated = previous
            }
            updated.linked = previous.linked && reading.linked
            sessionPulls[index] = updated
        } else {
            sessionPulls.append(reading)
        }
    }

    var pullInSpace: PRInfo? {
        pullRequestSpace == nil || pullRequestSpace == profileID ? prInfo : nil
    }

    var currentPull: SessionPullRequests.Reading? {
        guard let info = pullInSpace, let key = SessionPullRequests.Key(info.url, number: info.number) else { return nil }
        let head = GitHub.objectID(info.headRefOid)
        let local = GitHub.objectID(gitContext?.identity.head)
        var status = SessionPullRequests.Status.status(info)
        if status.isCI, head == nil || (local != nil && head != local) {
            status = .stale
        }
        return .init(key: key, status: status, date: pullRequestReadAt.map(Date.init(timeIntervalSince1970:)),
                     head: head, branch: gitBranch, source: "GitHub", failed: pullRequestReadFailed)
    }
}
