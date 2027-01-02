import AppKit
import GhosttyTerminal

/// Root AppKit view: sidebar + niri-style 2D scrolling viewport
final class NiruxShellView: NSView {
    private static let collapsedSidebarWidth = SidebarView.foldedWidth
    let sidebarResizeHandle = HorizontalResizeHandle<CGFloat>()
    /// The requests waiting for the user, the inbox and the callout (see
    /// NiruxShellView+Requests).
    let requestsState = RequestsState()
    /// Nirux's own cards for the user (`openAsk`).
    let asks = AsksState()
    var rightsStore: GivenRights.Store
    /// Nil while the record can't be read.
    var givenRights: GivenRights? { didSet { waitForRightsEnd() } }
    /// The next end `endRights` is to run at.
    var rightsEnd: Date?
    /// The record as last read or written.
    var storedRights: GivenRights?
    var rightsReadAt = Date()
    /// macOS may be asking the user: nothing else reads the record meanwhile.
    var isReadingRights = false
    var mergeAsks = MergeAsks()
    var inspectingFinishedTasks = false
    /// The user's choice and the window's width (see `SidebarFold`).
    var sidebarFold = SidebarFold()
    /// Whether the sidebar is unfolded; set, the user's choice.
    var isSidebarExpanded: Bool {
        get { sidebarFold.isExpanded }
        set { sidebarFold.choose(newValue) }
    }
    /// Counts sidebar toggles: an expansion's delayed step checks that no
    /// toggle came after it.
    var sidebarToggleGeneration = 0
    /// Counts passes under the rail: a pass's end acts only on its own (see
    /// NiruxShellView+UnderGlass).
    var underGlassGeneration = 0
    /// The workspace whose cards pass under the rail, until its edge closes.
    weak var passingUnderRail: WorkspaceState?
    /// Over the title band while floors play, but for the command bar
    /// (NiruxShellView+UnderBar).
    var titleBandCover: TitleBandCover?
    /// Counts space crossings: a crossing's end acts only on its own, and
    /// its pictures over the viewport (NiruxShellView+SpaceCrossing).
    var spaceCrossingGeneration = 0
    var crossingPictures: [FrozenView] = []
    /// The workspace a crossing brings on screen.
    var crossingWorkspaceID: String?
    var startingProductSessions: Set<String> = []
    private let productGitHub = ProductEvidence.GitHubReads()
    lazy var productLookup: ProductEvidence.Lookup = productGitHub.lookup
    lazy var productCheck: ProductEvidence.Check = productGitHub.check
    var productReads: Set<String> = []
    var nextProductRead: Date = .distantPast
    var productPulls: [String: ProductPullIndex] = [:]
    var productRegister: ProductRegisterView?
    var productSelections: [String: ProductRegisterView.Selection] = [:]
    var knowledgeView: KnowledgeView?
    var knowledgeSelections: [String: KnowledgeView.Selection] = [:]
    /// The space as a plan, while it shows (NiruxShellView+SpacePlan); the
    /// workspaces drawing once before it shows; a count so that a step or a
    /// motion's end acts only on its own.
    var spacePlan: SpacePlanView?
    var planDrawing: Set<String> = []
    var spacePlanGeneration = 0
    /// The pinch on the work under way (NiruxShellView+SpacePlan).
    var pinch = PinchGesture()
    /// The two-finger scroll under way over the columns, and the monitor
    /// that sees it first (NiruxShellView+StripSwipe).
    var stripSwipe: StripSwipe?
    var scrollMonitor: Any?
    /// The size of the workspace on screen, as `relayout` lays it out.
    var workspaceViewportSize: NSSize {
        let statusH = statusBar.hasContent ? StatusBarView.height : 0
        return NSSize(width: bounds.width - sidebarWidth - 1, height: bounds.height - statusH)
    }
    /// The viewport size hidden terminals were last given (see
    /// `resizeTerminalsOffScreen`).
    var offScreenViewportSize = NSSize.zero

    private var sidebarWidth: CGFloat {
        isSidebarExpanded ? sidebarFold.expandedWidth(in: bounds.width) : Self.collapsedSidebarWidth
    }

    let sidebar = SidebarView()
    let divider = NSBox()
    let viewport = NSView()
    let verticalStrip = NSView()
    let columnIndicator = ColumnIndicatorView()
    let statusBar = StatusBarView()
    let edgeGlowLeft = EdgeGlowView(edge: .left)
    let edgeGlowRight = EdgeGlowView(edge: .right)
    let edgeGlowTop = EdgeGlowView(edge: .top)
    let edgeGlowBottom = EdgeGlowView(edge: .bottom)
    /// What the columns' lights and the edge glows show (see
    /// NiruxShellView+AgentLights).
    let agentLights = AgentLightState()
    let sidebarStaleLog = SidebarStaleLogState()
    let workspaceSwitch = WorkspaceSwitchState()
    let workspaceNameCard = WorkspaceNameCard()
    /// Settings › Appearance › "Animate the interface": off, states show
    /// without moving.
    var animatesInterface: Bool {
        didSet { if animatesInterface != oldValue { applyAgentLights() } }
    }
    /// Settings › Appearance: how much of the desktop shows through the
    /// chrome (NiruxShellView+Appearance).
    var interfaceTransparency: InterfaceTransparency {
        didSet { if interfaceTransparency != oldValue { applyInterfaceTransparency() } }
    }
    /// Settings › Appearance › Terminals: the terminals' background opacity,
    /// apart from the interface's level (`TerminalOpacity`).
    var terminalOpacity: Double {
        didSet { if terminalOpacity != oldValue { applyTerminalOpacity() } }
    }

    let workspaceStore = WorkspaceStore()
    let dayPlans = DayPlanFiles()
    let projectStore = ProjectStore()
    /// Each space's agent sessions (see AgentSessionLedger).
    var sessionLedger = AgentSessionLedger()
    /// What the agents spend (`startUsageMonitor`), and its window.
    var usageMonitor: UsageMonitor?
    /// Each space's task budget (`refreshTaskBudgets`), by space ID; none: off.
    var taskBudgets: [String: Int] = [:]
    var usageWindow: UsageWindowController?
    var whatsNewWindow: WhatsNewWindowController?
    /// The nightlies' changelog; nil in a build that doesn't update.
    lazy var changelogStore: ChangelogStore? = makeChangelogStore()
    var whatsNewCard: WhatsNewCardView?
    /// The offer of Sonnet reading turn ends, while it shows.
    var turnReadingOfferCard: WhatsNewCardView?
    /// No offer is due in the saved settings: none comes back.
    var turnReadingOfferIsOver = false
    /// "Try the team in this space?" and the space it asks about.
    var teamOffer: (card: WhatsNewCardView, spaceID: String)?
    /// "Copies for Codex and Antigravity too?", the server and the agents it asks about.
    var copiesOffer: (card: WhatsNewCardView, server: URL, agents: [NiruxCloud.Agent])?
    /// The offer's answers, read from the settings once, and the spaces
    /// found with their team, not asked until Nirux quits.
    var teamOfferAfter: [String: Double]?
    /// Turns both options of Sonnet reading turn ends on (the app); false
    /// when they couldn't be saved.
    var turnOnTurnReading: (() -> Bool)?
    /// The app's part of settings saved outside its Settings window: those
    /// before, then those of now.
    var onSettingsSaved: ((PersistedSettings, PersistedSettings) -> Void)?
    /// "Compact at turn end" waiting for its claude to rest: column ID → task ID.
    var compactsAtTurnEnd: [UUID: String] = [:]
    /// Tasks on their way to the other agent at a plan limit, by task ID.
    var quotaHandoffs: [String: QuotaHandoffProgress] = [:]
    /// The spaces that continue at a plan limit by themselves (`refreshTaskBudgets`).
    var handoffSpaces: Set<String> = []
    /// Per-space quota continuity policy cache (`refreshTaskBudgets`).
    var quotaPolicies: [String: QuotaContinuityPolicy] = [:]
    var quotaHandoffLog = QuotaHandoffLog()
    var transfers = QuotaTransferJournal(url: Persistence.stateDirectory.appendingPathComponent("quota-continuity.json"))
    var quotaPreviews: [String: QuotaPreview] = [:]
    var queuedCodexInputs: [UUID: (process: ProcessInstance, at: TimeInterval)] = [:]
    /// Triggers an immediate fresh quota check (e.g. Antigravity `/usage`) without assuming capacity.
    var triggerQuotaRecheck: (() -> Void)?
    /// Each task's last failed turn, once read about, by task ID.
    var judgedTurnFailures: [String: JudgedTurnFailure] = [:]
    /// The title bar's limits, held forecasts included, and the folder of
    /// their readings log, while the option is on: the Usage window's.
    var usageWindowQuota: (() -> (standings: [PlanStanding], readings: String)?)?
    /// What holds a column's claude (nil: none runs there), for the queued
    /// compactions and their offer; a test sets its own.
    lazy var claudeHoldings: (WorkspaceState, ColumnState, ProcessSnapshot) -> LeadHoldings? = { [weak self] workspace, column, snapshot in
        guard let self, let pty = column.pty, let foreground = pty.foregroundProcess(snapshot: snapshot),
              foreground.interactiveAgent == .claude else { return nil }
        return self.leadHoldings(workspace, column: column, pty: pty, foreground: foreground, snapshot: snapshot)
    }
    /// The update Sparkle found, until it installs.
    var availableUpdate: AvailableUpdate?
    var updatePopover: NSPopover?
    /// Resumes under way, and columns just launched to resume a session.
    let sessionResume = SessionResumeState()
    var workspaces: [WorkspaceState] {
        get { workspaceStore.workspaces }
        set { workspaceStore.replaceWorkspaces(newValue) }
    }
    var activeWSIndex: Int {
        get { workspaceStore.activeWorkspaceIndex }
        set { workspaceStore.selectWorkspace(at: newValue) }
    }
    var profiles: [WorkspaceProfile] {
        get { workspaceStore.profiles }
        set { workspaceStore.replaceProfiles(newValue, activeProfileID: activeProfileID) }
    }
    var activeProfileID: String {
        get { workspaceStore.activeProfileID }
        set { workspaceStore.selectProfile(newValue) }
    }

    // Heartbeat
    lazy var pinnedThreadReader: TaskThreadContentView.Read = { [weak self] id, space, done in
        guard let self else { return done(nil) }
        readThreadTimeline(workspaceID: id, spaceID: space, completion: done)
    }

    var heartbeatTimer: Timer?
    var heartbeatTick: UInt = 0
    /// Event-driven git/PR refresh scheduling (FSEvents + throttles).
    /// Tests give it a clock of their own.
    var gitRefresh = GitRefreshCoordinator()
    /// See scheduleMetadataRefresh(): one process-table scan per window.
    var isMetadataRefreshScheduled = false
    var isMetadataSnapshotInFlight = false
    var isHeartbeatSnapshotInFlight = false
    /// When the last metadata refresh was asked, and when the newest
    /// table on screen had been read: a reading from the background begun
    /// before either is replaced (see `newest(_:)`).
    var metadataRequestedAt: TimeInterval = 0
    var shownReadingAt: TimeInterval = 0
    /// Reads the process table off the main thread; tests hold a reading back.
    var readsProcesses: @Sendable () -> ProcessSnapshot = { ProcessSnapshot() }
    /// At the main thread's pace under load: the heartbeat's tick waits on it.
    static let processSnapshotQueue = DispatchQueue(label: "nirux.process-snapshot", qos: .userInitiated)
    /// Restored agents on screen resume after a wait (see
    /// NiruxShellView+LazyRestore.swift).
    var isOnScreenResumeScheduled = false
    var lastMetadataRefreshAt: TimeInterval = 0

    /// Owned by NiruxApp; nil in tests, which never touch power settings.
    weak var keepAwake: KeepAwakeController?
    weak var titleBarReadout: TitleBarReadout?
    var checksWatch = ChecksWatch()
    /// The power source the away reads ask (`refreshPullRequestsAway`); tests answer for it.
    var isOnACPower: @MainActor () -> Bool = { isOnPowerAdapter() }
    /// The user quit Nirux: the last save says so (`PersistedState.quitByUser`).
    var quitsByUser = false

    /// First-launch checklist state; nil for a user set up before it existed
    /// (see OnboardingChecklist.launchState).
    var onboardingState: OnboardingChecklistState?
    /// Nil for an install from before, which asks at launch (see
    /// PermissionsOnDemand.atLaunch).
    var permissionsOnDemand: PermissionsOnDemand?
    /// A fresh install opens on the first-run screen, once launched.
    var firstRunHelloDue = false
    var firstRunHello: FirstRunHelloView? {
        // The screen is one page; the command bar comes back with the app.
        didSet { commandBarToolbar?.bar.isHidden = firstRunHello != nil }
    }
    /// The terminals Getting Started's Installs run in, by installer, until
    /// their agent starts.
    let installTerminals = NSMapTable<NSString, ColumnState>.strongToWeakObjects()
    /// Those whose command was seen running.
    let startedInstalls = NSHashTable<ColumnState>.weakObjects()

    /// How long a dialog may wait on the user before its agent reads as
    /// stuck (Settings); nil turns the check off.
    var stuckAgentWaitThreshold: TimeInterval? = NiruxShellView.stuckWaitThreshold(
        minutes: NiruxShellView.currentStuckAgentMinutes()
    )
    var cutTurnPace = CutTurnPace()
    var signedOutAlert = SignedOutAlert()
    var lowBatteryWarning = LowBatteryWarning()
    /// Keeps stuck-agent alerts going while the heartbeat is stopped.
    var stuckWatchTimer: Timer?
    /// Reads of Claude's transcript, half a second apart, before an Esc
    /// Nirux sent reads as ignored: a tool can be slow to stop (see
    /// `followInterrupt`).
    var interruptReads = 60
    /// A working agent that may be going in circles says so on its row
    /// (Settings; see `AgentCirclingHint`). Read with the restored state.
    var circlingHintEnabled = PersistedSettings().agentCirclingHint
    /// Rows show their task's status line (Settings → Notifications).
    var turnStatusEnabled = PersistedSettings().showTurnStatus
    /// The card of what happened while the user was away (Settings →
    /// Notifications; see `SidebarCatchUp`).
    var catchUpEnabled = PersistedSettings().showCatchUp
    /// The order of the Board's lines (its switch; saved in the settings).
    var boardOrder = PersistedSettings().boardOrder
    var catchUpState = CatchUpState(tracker: AwayTracker(now: Date().timeIntervalSince1970))
    let catchUpObservers = ObserverBag()
    /// Mission questions handed to the user (the child's card turned
    /// amber), by question ID: the child workspace whose notification they
    /// raised, once.
    var missionQuestionsHandedToUser: [String: String] = [:]
    /// What Nirux saw of each waiting question's parent, by question ID
    /// (see `missionParentGrace`).
    var missionParentWatch: [String: MissionParentWatch] = [:]
    /// The reply popover, and the question it shows.
    var missionReplyPopover: NSPopover?
    var missionReplyQuestionID: String?
    /// The Reply… popover of a turn's question, and that question
    /// (`showTurnReplyPopover`, `closeStaleTurnReply`).
    var turnReplyPopover: NSPopover?
    var turnReplyQuestion: SidebarTurnQuestion?
    /// Nirux's own lines for an agent (a queue's end, the user's answer, a
    /// relaunch's "go on", a proposed sub-task's fate: `tellProposer`), handed
    /// to its waiter hook or typed once its prompt is free (`typeLeadNotices`).
    var pendingLeadNotices: [LeadNotice] = []
    /// Mission messages that wait too long for a prompt (`waitingMissionMessages`).
    var resumingTasks: Set<String> = []
    /// Destinations already reserved by an in-flight quota resume before its journal entry lands.
    var reservingQuotaDestinations: [String: QuotaProvider] = [:]
    /// Tasks on their way to Nirux Cloud or back: one move at a time.
    var cloudMoves: [String: CloudMove] = [:]
    var pendingCloudCleanups: [CloudBranchCleanup] = []
    /// What each task online does on its server, by its id there (`refreshCloudStatuses`).
    var cloudStatuses: [String: NiruxCloud.TaskSummary] = [:]
    /// Where the reading of each task online's journal stands, by its id
    /// there: the next reading goes on from it (`readNews`).
    var cloudJournalRead: [String: NiruxCloud.Reading] = [:]
    /// Tasks online whose last reading's waits are being told: it counts once they are.
    var cloudNewsTelling: Set<String> = []
    var cloudWatches: [URL: CloudJournalWatch] = [:]
    var cloudLivePending = false
    var cloudStatusesRefreshing = false
    var cloudNewsReading = false
    var cloudCleanupRunning = false
    var missionWaits = MissionWaitState()
    /// What merge waits looked up (NiruxShellView+MergeWaits).
    var mergeWaitTracking = MergeWaitTracking()
    /// How a merge wait asks GitHub about a pull request; tests answer for it.
    var taskWorktreesBeingCreated = Set<String>()
    /// The folders "Clone from GitHub…" and "New Project…" are making
    /// (lowercased), and for what.
    var projectsBeingMade: [String: ProjectBeingMade] = [:]
    /// Where the keys of the user's Linear workspaces are. Nil, as in tests: Product reads nothing in Linear.
    var linearKeys: (any LinearKeyStore)?
    var linearTransport: NiruxCloudClient.Transport = NiruxCloudClient.network
    /// By workspace. Here, so that opening Product again doesn't insist.
    var linearFailures: [String: ProductRegisterView.LinearFailure] = [:]
    /// An update can outlive the Product view that sent it.
    var sendingLinearStatus = false
    var mergeWaitLookUp: @Sendable (String) -> Result<MergeWait.LookedUp?, MergeWait.LookUpFailure> = MergeWait.lookUp
    /// How a workspace's pull request is read; tests answer for it.
    var fetchPullRequest: @MainActor (
        _ branch: String, _ cwd: String, _ startFolder: String?, _ context: GitContext,
        _ done: @escaping @MainActor @Sendable (PRDetect.FetchResult) -> Void
    ) -> Void = { PRDetect.fetchAsync(branch: $0, cwd: $1, startFolder: $2, knownContext: $3, completion: $4) }
    /// How a run an agent waits for, or a pull request no workspace is on, is read by its url; tests answer for it.
    var fetchAsked: @Sendable (_ url: String) -> ChecksAsk.Read? = { ChecksAsk.Read(at: $0) }
    /// A Lead's tasks waiting to be proposed in the New sheet, one sheet at
    /// a time, and the timer that shows the next once no sheet is up.
    var pendingLeadProposals: [LeadProposal] = []
    /// The day plan's lines whose task is being made: none starts twice.
    var startingPlanLines: Set<PlannedLine> = []
    var leadProposalTimer: Timer?
    /// Sub-tasks a task's `start_task` is starting (fetching, making the
    /// worktree), by the task's id: they count against its limit before
    /// their workspace exists, so calls made at once can't pass it.
    var pendingSubtaskStarts: [String: Int] = [:]
    /// The same for the squads it opens.
    var pendingSquadStarts: [String: Int] = [:]
    /// The list each repository's queue last got from a Lead
    /// (`queue_merge`), by `<space id> <owner/name>`: the Lead hears of the
    /// end of a queue the user started from it.
    var leadQueueProposals: [String: [Int]] = [:]
    var pendingQueuePreflights: Set<MergeQueueKey> = []
    /// The queues tasks wait for that couldn't leave (`runTaskQueues`).
    var taskQueueHolds: [MergeQueueKey: TaskQueueHold] = [:]
    /// The rules each space's Lead proposed, by space id, read from
    /// RuleProposalStore once and kept current by the app's own changes
    /// (the sidebar asks several times a second).
    var ruleProposals: [String: RuleProposalStore.Loaded] = [:]
    /// Each space's daily pass, by space id, read once and kept by the
    /// app's own changes, for the Lead row's note.
    var dailyPassStates: [String: DailyPassState] = [:]
    /// The spaces whose due pass is being read (GitHub), so a minute's
    /// check doesn't start another.
    var dailyPassChecks: Set<String> = []
    /// The spaces whose due pass waits, after GitHub didn't answer or a
    /// pass couldn't be recorded, until then.
    var dailyPassRetryAt: [String: TimeInterval] = [:]
    /// Reads GitHub may answer next time, in a row, by space.
    var dailyPassRereads: [String: DailyPass.Rereads] = [:]
    /// When the Mac last woke: the user's absence counts from there.
    var dailyPassWokeAt: TimeInterval = 0
    var dailyPassTimer: Timer?
    var knowledgeTimer: Timer?
    var conversationArchiveTimer: Timer?
    /// The bricks that wait for the user, by space id, read once and kept
    /// current by `showWaitingBricks`, as `ruleProposals`.
    var waitingBricks: [String: KnowledgeStore.Loaded.Waiting] = [:]
    /// What agents kept at the user's request, by workspace, oldest first.
    var keptFacts: [String: [KeptFact]] = [:]
    /// What agents changed with `change_setup`, by workspace, oldest first.
    var setupChanges: [String: [SetupChange]] = [:]
    var setupPhone = SetupPhone()
    /// How long a call of an agent's waits for it: the Keychain may be asking a user who is away.
    var setupPhonePatience = Duration.seconds(20)
    /// Spaces whose bricks are being rechecked.
    var knowledgeChecks: Set<String> = []
    var dailyPassWakeObservers: [NSObjectProtocol] = []
    /// The sheet that adds a rule to a space's brief (LearnedRuleSheet).
    var learnedRuleSheet: LearnedRuleSheet?
    var keepAnEyeSheet: KeepAnEyeSheet?
    var promoteCard: PromoteCard?
    /// ⌘P's workspace rows and Next Waiting Task (⌘J).
    let quickSwitch = QuickSwitchState()

    /// Agent launches, the home folder, cookies and modal alerts; tests
    /// replace them (see ShellSideEffects).
    var sideEffects = ShellSideEffects()
    /// The CI failure triage's state (docs/design/ci-failure-triage.md).
    let ciTriageCenter = CITriageCenter()
    let prFollowUpCenter = PRFollowUpCenter()
    let cloudJournalCenter = CloudJournalCenter()
    let screenAccess: LiveScreenAccess
    var screenListeners: [String: ScreenListener] = [:]
    let liveScreens = CloudLiveScreens()

    // Panel references (stored properties must live in main class declaration)
    var nameInputPanel: NameInputPanel?
    var workspaceContextPanel: WorkspaceContextPanel?
    var commandPalette: CommandPalette?
    /// The window's toolbar holding the command bar (step 3.1 of the glass
    /// interface), once `installCommandBar` gave the window one.
    var commandBarToolbar: CommandBarToolbar?
    /// A cookie import is under way, from reading the profiles to its
    /// result: one at a time (see importBrowserCookies).
    var isImportingCookies = false
    /// Its profiles are being read; the import that started the read.
    var isReadingCookieProfiles = false
    var cookieImportGeneration = 0
    var filePickerPanel: FilePickerPanel?
    var searchPanel: EditorSearchPanel?
    var globalSearchPanel: GlobalSearchPanel?
    var sessionHistoryPanel: SessionHistoryPanel?
    var projectMemoryPanel: ProjectMemoryPanel?
    /// Counts "Space Memory…" requests: only the latest one's read shows.
    var projectMemoryRequest = 0
    var worktreeCleanupPanel: WorktreeCleanupPanel?
    var conversationImportPanel: ConversationImportPanel?
    /// Worktrees a "Clean Up Worktree…" is checking or confirming, so a
    /// second click doesn't start another. Their cards say so.
    var worktreeCleanupsInFlight: Set<String> = [] {
        didSet { if worktreeCleanupsInFlight != oldValue { updateSidebar() } }
    }
    /// The toast on screen (see NiruxShellView+Toast), and a count that
    /// tells a pending dismissal whether it still applies.
    var toast: ToastView?
    var toastGeneration = 0
    /// When the user last typed text (a key without Command), as `NSEvent.timestamp`.
    var lastTypedAt: TimeInterval = 0
    /// When an agent's view last closed under the user's keys (see `dropsEscape`).
    var agentLeftAt: TimeInterval?
    var toastShownAt: TimeInterval = 0
    /// The Board tab's form (see NiruxShellView+BoardSettings).
    var boardSettingsPanel: BoardSettingsPanel?
    /// Each task's station by workspace id: its line's on its space's Board
    /// (`noteTaskStations`), drawn or not. No Board, none.
    var taskStations: [String: SidebarBoardProgress] = [:]
    /// The Board tab reading board.json and the checkouts: one read at a
    /// time.
    var isReadingBoardSettings = false
    /// Space Settings, for one space at a time (see
    /// NiruxShellView+SpaceSettings), its setup script sheet, and the
    /// GitHub repositories read for its rows, by anchor key.
    var spaceSettings: SpaceSettingsSection?
    /// Nirux's one Settings window (docs/design/glass-interface.md, 4.1): the
    /// app's panes come from NiruxApp, the space's from here.
    lazy var settingsWindow: SettingsWindow = makeSettingsWindow()
    var setupScriptSheet: (panel: NSPanel, editor: SpaceFileEditorPane)?
    var spaceSettingsGitHub: [String: String] = [:]
    /// What each space's kept conversations take, as last read for General.
    var spaceSettingsConversations: [String: ConversationArchive.Usage] = [:]
    var newTaskPanel: NewTaskPanel?
    /// ⌘N sheets closed while their task starts, set aside for a new one:
    /// each comes back if its start fails.
    var startingTaskPanels: [NewTaskPanel] = []
    /// By space, the texts its next ⌘N sheet shows: left by one closed without starting it, or unread by the Lead.
    var newTaskDrafts: [String: [String]] = [:]
    /// The picture of the ⌘N sheet whose task is opening, until its fold
    /// plays (see NiruxShellView+TaskBirth).
    var pendingTaskSheet: TaskSheetPicture?
    var newSpacePanel: NewSpacePanel?
    /// The window's one banner (see NiruxShellView+Toast), and a count that
    /// tells a pending dismissal whether it still applies.
    var banner: ActionBanner?
    var bannerGeneration = 0
    var bannerShownAt: TimeInterval = 0
    /// `bannerGeneration` when the Undo showing came, and the workspace
    /// whose arrival waits for it to go.
    var undoGeneration: Int?
    var arrivalAfterUndo: String?
    var squadArrivals: [String] = []
    var squadBannerID: String?
    /// Text the Lead's closes left, until the user puts its banner away, and
    /// `bannerGeneration` when that one came.
    var leftTexts: [(task: String, unsent: [UnsentText])] = []
    var leftTextGeneration: Int?
    var finishedCloseUndo: FinishedCloseUndo?
    /// Over the viewport while the active space has no workspace (see
    /// NiruxShellView+EmptySpace).
    let emptySpaceView = EmptySpaceView()
    /// The Project Board's `gh` reads. Tests set a fake before a board opens.
    lazy var projectBoardClient: any ProjectBoardGitHub = GitHubCLIBoardClient.installed
    /// The worktree clean-ups' git, gh and Trash, looked up at each use (gh
    /// may be installed meanwhile). Tests set a stub gh and a Trash of their
    /// own.
    var worktreeCleanupTools: () -> WorktreeCleanup.Tools = { .installed }
    /// How Branch Review columns read their worktree: git and gh, or a
    /// test's fixture.
    lazy var branchReviewReader: BranchReviewController.Reader = BranchReviewController.readWorktree
    /// The review files Branch Review columns open: tests give theirs.
    lazy var branchReviewOpener: BranchReviewController.ReviewOpener = BranchReviewController.openReviewFile
    lazy var branchReviewBranchCheck: BranchReviewController.BranchCheck = BranchReviewController.branchExists
    /// Reloads the boards whose board.json was saved.
    var boardConfigSaveObserver: NSObjectProtocol?
    /// The merge queue's `gh` client. Nil: each new queue gets
    /// `MergeQueue.client()`, a dry run unless Nirux is the notarized
    /// release on the real state. Tests set a fake first.
    var mergeQueueClient: (any MergeQueueGitHub)?
    /// Each project's merge queues, one per repository (see
    /// `mergeQueue(projectID:repository:)`).
    var mergeQueues: [MergeQueueKey: MergeQueueController] = [:]
    /// What the space's Lead last heard of each queue (`noticeLeadOfQueues`):
    /// its phase, and the pull requests that had left a train.
    var mergeQueuesHeard: [ObjectIdentifier: (phase: MergeQueue.Phase, left: Set<Int>)] = [:]
    /// Where live queues lock their repository. Tests use their own.
    var mergeQueueLockFolder = MergeQueueLock.defaultFolder
    /// The merge queue's confirmation sheet: one at a time.
    var mergeQueueConfirmation: MergeQueueConfirmationPanel?
    /// "Send N Comments to Agent", while it shows.
    var reviewSendPanel: ReviewSendPanel?
    /// Queues whose end the user dismissed from the status bar.
    var dismissedMergeQueueNotices: Set<MergeQueueKey> = []
    /// A quit waiting on the running queues: asked, then waiting for them
    /// to stop (see `mergeQueueTerminateReply`).
    var mergeQueueQuit: MergeQueueQuit?

    /// Debounce timer used to nudge TUI agents (claude, codex, vim…) to
    /// redraw after the window stops resizing. Without this, agents that
    /// painted before the resize end up with broken text because their
    /// internal grid still matches the old size.
    private var resizeRedrawTimer: Timer?
    private(set) var cameraReleaseTimer: Timer?
    /// Displays woke or changed since terminals were last told theirs
    /// (see `sendDisplayToTerminals`).
    var needsDisplayResync = false
    /// The app-wide display observers are added once, whatever the windows.
    private var observesDisplays = false
    private weak var observedWindow: NSWindow?
    private var windowObservers: [NSObjectProtocol] = []
    var lastVisibleStripSize: NSSize = .zero

    override convenience init(frame: NSRect) {
        self.init(frame: frame, willRestoreState: false)
    }

    init(
        frame: NSRect, willRestoreState: Bool, screenStore: LiveScreenAccess.Store = .keychain(),
        rightsStore: GivenRights.Store = .file(in: Persistence.stateDirectory)
    ) {
        screenAccess = LiveScreenAccess(store: screenStore)
        self.rightsStore = rightsStore
        givenRights = try? rightsStore.take(at: Date())
        storedRights = givenRights
        // How Nirux looks, from one read of the settings.
        let settings = Persistence.load()?.settings
        animatesInterface = settings?.animatesInterface ?? true
        interfaceTransparency = settings?.interfaceTransparency ?? .defaultValue
        terminalOpacity = settings?.terminalOpacity ?? 1
        super.init(frame: frame)
        // A Board shows its workspace's space, every way a workspace changes space.
        workspaceStore.onWorkspacesChangedSpace = { [weak self] change in
            guard let self else { return }
            boardsFollowTheirWorkspaces(change)
            // An agent's questions and Allows hold within one space.
            if settleTalks(now: Date().timeIntervalSince1970) { checkAgentWakes() }
        }
        workspaceStore.onProfileCreated = { [weak self] space in
            self?.changeSpaceDefaults(spaceID: space) { $0.team = false }
            AgreementLog.shared.begin(spaceIDs: [space])
        }
        wantsLayer = true
        layer?.backgroundColor = Theme.Color.canvas.cgColor
        divider.boxType = .separator
        viewport.wantsLayer = true
        viewport.clipsToBounds = true
        verticalStrip.wantsLayer = true
        viewport.addSubview(verticalStrip)
        viewport.addSubview(emptySpaceView)
        sidebar.show(level: interfaceTransparency, resolveLevel: sideEffects.drawnTransparency)
        addSubview(divider)
        addSubview(viewport)
        // Over the work: the cards pass under the rail (NiruxShellView+UnderGlass).
        addSubview(sidebar)
        wireSidebarResizeHandle()
        sidebar.onRailShownChange = { [weak self] in self?.railMayHaveChanged(animated: true) }
        sidebar.onLandingsDropped = { [weak self] in self?.stillPromotionFlight() }
        addSubview(columnIndicator)
        addSubview(edgeGlowLeft)
        addSubview(edgeGlowRight)
        addSubview(edgeGlowTop)
        addSubview(edgeGlowBottom)
        addSubview(workspaceNameCard)
        addSubview(statusBar)
        statusBar.onContentChange = { [weak self] in self?.relayout(animated: false) }

        if !willRestoreState {
            installInitialHomeWorkspace()
        }
        sidebar.onOpenTaskThread = { [weak self] id, card in
            guard let self else { return }
            let space = activeProfileID
            sidebar.taskPreview.pin(workspaceID: id, card: card) { [weak self, weak card] questionID, text in
                guard let self, let card, sidebar.taskPreview.card === card,
                      sidebar.taskPreview.workspaceID == id, activeProfileID == space,
                      workspaces.contains(where: { $0.id == id && $0.profileID == space && !$0.isClosing })
                else { return .noLongerOpen }
                return replyToThreadQuestion(questionID, in: id, text: text)
            }
            refreshPinnedTaskThread()
        }
        wireSquadNavigation()
        sidebar.onWorkspaceClicked = { [weak self] index in
            guard let self else { return }
            self.switchToWorkspace(index)
            // What an agent showed meanwhile comes up.
            if let workspace = self.workspaces[safe: index], workspace === self.activeWorkspace, workspace.frontPill != nil {
                self.showFront(in: workspace, takeKeyboard: true)
            }
        }
        sidebar.onWorkspaceAction = { [weak self] action, index in self?.handleWorkspaceSidebarAction(action, workspaceIndex: index) }
        sidebar.worktreeCleanupOffer = { [weak self] index in self?.worktreeCleanupOffer(workspaceIndex: index) }
        sidebar.offersLocalMerge = { [weak self] index in self?.localMergeGitDirectory(workspaceIndex: index) != nil }
        sidebar.workspaceIndexForID = { [weak self] id in self?.workspaces.firstIndex { $0.id == id && !$0.isClosing } }
        sidebar.workspaceIDForIndex = { [weak self] index in self?.workspaces[safe: index].flatMap { $0.isClosing ? nil : $0.id } }
        sidebar.columnIndexForID = { [weak self] workspaceID, columnID in
            self?.workspaces.first { $0.id == workspaceID && !$0.isClosing }?.columns.firstIndex { $0.id == columnID && !$0.isClosing }
        }
        sidebar.offersTaskResume = { [weak self] index in
            guard let self, let task = self.workspaces[safe: index] else { return false }
            return !task.isInactive && Self.isTask(task) && !self.cloudHolds(task)
        }
        sidebar.taskEffort = { [weak self] index in self?.workspaces[safe: index]?.effort }
        sidebar.offersTaskEffort = { [weak self] index in
            guard let self, let task = self.workspaces[safe: index] else { return false }
            let snapshot = self.readsProcesses()
            return AgentEffort.reaches(task.columns.compactMap { $0.runningOrDeferredAgent(snapshot: snapshot) })
        }
        sidebar.cloudOffer = { [weak self] index in
            guard let self, let task = self.workspaces[safe: index] else { return nil }
            return self.cloudOffer(for: task)
        }
        sidebar.offersLeadPromotion = { [weak self] index in
            guard let self, let task = self.workspaces[safe: index] else { return false }
            return self.offersLeadPromotion(task)
        }
        sidebar.residentOffer = { [weak self] index in
            guard let self, let task = self.workspaces[safe: index] else { return nil }
            return self.residentOffer(task)
        }
        sidebar.offersSubtask = { [weak self] index in
            guard let self, let workspace = self.workspaces[safe: index], !workspace.isClosing else { return false }
            return self.offersSubtask(workspace)
        }
        sidebar.onWorkspaceReordered = { [weak self] index, position in
            self?.handleWorkspaceReorder(workspaceIndex: index, targetPosition: position)
        }
        sidebar.onProfileClicked = { [weak self] profileID in self?.selectProfile(profileID) }
        sidebar.onCreateProfile = { [weak self] in self?.showNewSpacePanel() }
        sidebar.onShowSpaceSettings = { [weak self] profileID in self?.showSpaceSettings(profileID: profileID) }
        sidebar.onNewWorkspace = { [weak self] in self?.showNewPanel() }
        sidebar.onAddPlanLine = { [weak self] composer, title in
            guard let self else { return nil }
            return addPlanLine(composer, title: title, inSpace: composer.spaceID ?? activeProfileID)
        }
        sidebar.onPlanFieldEnded = { [weak self] in self?.focusActiveTerminal(in: self?.window) }
        sidebar.onCheckPlanLine = { [weak self] id in
            guard let self else { return }
            checkPlanLine(id, inSpace: activeProfileID)
        }
        sidebar.onStartTaskFromLine = { [weak self] id in
            guard let self else { return }
            if let reason = startTask(fromPlanLine: id, inSpace: activeProfileID) { showTransientHint(reason) }
        }
        sidebar.onDeletePlanLine = { [weak self] id in
            guard let self else { return }
            deletePlanLine(id, inSpace: activeProfileID)
        }
        sidebar.onMovePlanItem = { [weak self] item, place, slot in
            guard let self else { return false }
            return movePlanItem(item, to: place, at: slot, inSpace: activeProfileID)
        }
        sidebar.onTaskLeavesFeature = { [weak self] workspaceID in
            guard let self else { return false }
            return takeTaskOutOfFeature(workspaceID, inSpace: activeProfileID)
        }
        sidebar.onShowArchived = { [weak self] in self?.showArchivedTasks() }
        sidebar.onAskClicked = { [weak self] taskID in
            self?.openInbox(choosing: self?.requestsState.requests.first { $0.isAsk && $0.taskID == taskID })
        }
        asks.subjects[MergeVersion.kind] = mergeAskSubject
        asks.subjects[SetupAsk.kind] = setupAskSubject
        asks.subjects[MergeRule.kind] = ruleSubject
        sidebar.header.onOpen = { [weak self] request in
            if request.isAsk { return self?.openInbox(choosing: request) ?? () }
            self?.beginRequestWalk()
            self?.goToRequest(request)
            self?.sidebar.revealActiveRow()
        }
        sidebar.onOpenProductPulls = { [weak self] reference in self?.showProductPullRequests(reference) }
        sidebar.onOpenProduct = { [weak self] in self?.showProductRegister() }
        sidebar.onOpenKnowledge = { [weak self] in self?.showKnowledge() }
        sidebar.onOpenBoard = { [weak self] in self?.openProjectBoard() }
        sidebar.onShowHistory = { [weak self] in self?.showSessionHistory() }
        sidebar.onRailRequest = { [weak self] taskID, icon in self?.openCallout(taskID: taskID, anchor: icon) ?? false }
        sidebar.onDeleteProfile = { [weak self] profileID in self?.confirmDeleteSpace(profileID: profileID) }
        sidebar.onMoveWorkspaceToProfile = { [weak self] workspaceID, profileID in
            self?.moveWorkspaceToSpace(workspaceID: workspaceID, profileID: profileID)
        }
        sidebar.onDiffStatsClicked = { [weak self] index in self?.openDiffInEditor(workspaceIndex: index) }
        sidebar.prFeedbackMenu = { [weak self] workspaceID in self?.prFeedbackMenu(workspaceID: workspaceID) }
        sidebar.onWorkspaceURLClicked = { [weak self] index, url in
            guard let self else { return }
            if self.activeWSIndex != index { self.switchToWorkspace(index) }
            self.openWebView(url: url, in: self.workspaces[index])
        }
        sidebar.onOnboardingAction = { [weak self] action in self?.handleOnboardingAction(action) }
        wireEmptySpaceView()
        sidebar.onPasteCloudAnswer = { [weak self] answer in self?.pasteCloudAnswer(answer) }
        sidebar.onMissionQuestionClicked = { [weak self] wsIndex, colIndex, anchor in
            self?.showMissionReplyPopover(workspaceIndex: wsIndex, columnIndex: colIndex, anchor: anchor)
        }
        sidebar.leadReviewMenu = { [weak self] spaceID in self?.leadReviewMenu(inSpace: spaceID) }
        sidebar.onPermissionDecision = { [weak self] wsIndex, colIndex, requestID, behavior in
            self?.noteCatchUpTaskAnswered(workspaceIndex: wsIndex)
            self?.decidePermission(
                workspaceIndex: wsIndex, columnIndex: colIndex, requestID: requestID, behavior: behavior
            )
        }
        sidebar.onAgentResume = { [weak self] wsIndex, colIndex, failedAt in
            self?.noteCatchUpTaskAnswered(workspaceIndex: wsIndex)
            self?.resumeFailedAgent(workspaceIndex: wsIndex, columnIndex: colIndex, failedAt: failedAt)
        }
        sidebar.onAgentInterrupt = { [weak self] wsIndex, colIndex, since in
            self?.noteCatchUpTaskAnswered(workspaceIndex: wsIndex)
            self?.interruptSilentAgent(workspaceIndex: wsIndex, columnIndex: colIndex, since: since)
        }
        sidebar.onStartAgain = { [weak self] wsIndex, colIndex in
            self?.startLaunchAgain(workspaceIndex: wsIndex, columnIndex: colIndex)
        }
        sidebar.onShowStartup = { [weak self] wsIndex, colIndex in
            self?.showLaunchTerminal(workspaceIndex: wsIndex, columnIndex: colIndex)
        }
        sidebar.onBudgetChoice = { [weak self] workspaceID, choice in
            self?.takeBudgetChoice(choice, workspaceID: workspaceID)
        }
        sidebar.onUndoKept = { [weak self] workspaceID, brick in
            self?.undoKeptFact(brick, workspaceID: workspaceID)
        }
        sidebar.onUndoMerge = { [weak self] answer in self?.takeBackMerges(answer) }
        sidebar.onUndoSetup = { [weak self] workspaceID, change in
            self?.undoSetupChange(change, workspaceID: workspaceID)
        }
        sidebar.onAlways = { [weak self] workspaceID in self?.openOfferedRule(on: workspaceID) }
        sidebar.onContextOffer = { [weak self] wsIndex, colIndex, choice in
            self?.takeContextOffer(choice, workspaceIndex: wsIndex, columnIndex: colIndex)
        }
        sidebar.onMissionTypeNow = { [weak self] wsIndex, colIndex, since in
            self?.typeWaitingMessagesNow(workspaceIndex: wsIndex, columnIndex: colIndex, since: since)
        }
        sidebar.onTurnAnswer = { [weak self] question, answer, button in
            self?.answerFromCard(answer, to: question, button: button)
        }
        sidebar.onMissionAnswer = { [weak self] click, button in self?.answerMission(click, button: button) }
        sidebar.onDismiss = { [weak self] dismissal in self?.dismiss(dismissal) }
        wireDeferredAgentResume()
        wireAgentLights()
        wireAppearance()
        wireSidebarStaleLog()
        sidebar.onCatchUpAction = { [weak self] action in self?.handleCatchUpAction(action) }
        sidebar.onCloseFinished = { [weak self] in self?.closeFinishedTasks() }
        sidebar.onColumnClicked = { [weak self] wsIndex, colIndex in
            guard let self else { return }
            if self.activeWSIndex != wsIndex { self.switchToWorkspace(wsIndex) }
            guard self.activeWSIndex == wsIndex else { return }
            self.activeWorkspace?.columns[safe: colIndex]?.leaveAgent()
            self.goToColumn(colIndex)
        }
        sidebar.onAgentClicked = { [weak self] in self?.show($0) }
        if !willRestoreState {
            updateSidebar()
            relayoutForNewSize()
        }

        startHeartbeat()
    }

    func installInitialHomeWorkspace() {
        let home = NSHomeDirectory()
        let workspace = WorkspaceState(
            title: NewTask.folderTitle(home, home: home),
            cwd: home,
            profileID: activeProfileID,
            missionHandoffsEnabled: Self.currentMissionHandoffsEnabled()
        )
        wireWorkspace(workspace)
        workspaceStore.appendWorkspace(workspace, activate: true)
        verticalStrip.addSubview(workspace.containerView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Heartbeat

    static let heartbeatInterval: TimeInterval = 2
    static let heartbeatTolerance: TimeInterval = 0.2

    func startHeartbeat() {
        guard heartbeatTimer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: Self.heartbeatInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isHeartbeatSnapshotInFlight else { return }
                self.isHeartbeatSnapshotInFlight = true
                let read = self.readsProcesses
                Self.processSnapshotQueue.async { [weak self] in
                    let snapshot = read()
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self else { return }
                            self.isHeartbeatSnapshotInFlight = false
                            guard self.heartbeatTimer != nil else { return }
                            self.runHeartbeatTick(snapshot: self.newest(snapshot))
                        }
                    }
                }
            }
        }
        timer.tolerance = Self.heartbeatTolerance
        heartbeatTimer = timer
    }

    private func runHeartbeatTick(snapshot: ProcessSnapshot) {
        heartbeatTick &+= 1
        // Git and PR reads are event-driven; the tick only starts
        // the ones that are due (see GitRefreshPolicy).
        let now = Date().timeIntervalSince1970
        refreshGitAndPullRequests()
        refreshProductEvidence()
        refreshAsked(now: now)
        sweepMergeWaits(now: now)
        followMergeYeses()
        runTaskQueues(now: now)
        followAsks()
        tellAskers(snapshot: snapshot)
        checkMissionWaits(snapshot: snapshot, now: now)
        refreshMetadata(snapshot: snapshot)
        refreshPinnedTaskThread()
        resumeCutTurns(snapshot: snapshot, now: now)
        if heartbeatTick % 30 == 1 { retryCloudCleanups() }
        if heartbeatTick % 15 == 2 { refreshCloudStatuses() }
        syncCloudJournals(snapshot: snapshot)
        // Save state every ~10s (every 5th tick)
        if heartbeatTick % 5 == 0 {
            AgreementLog.shared.retry()
            saveState(snapshot: snapshot)
            offerTeamIfDue()
            // Picks up an agent CLI installed from a terminal, while
            // the card can be seen (opening the sidebar refreshes too).
            if onboardingState == .pending, isSidebarExpanded {
                refreshOnboardingChecklist()
            }
        }
    }

    func stopHeartbeat() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
    }

    /// Single place that wires a workspace's shell-facing callbacks —
    /// sidebar refresh, terminal link opening. Used by init, addWorkspace
    /// and session restore.
    func wireWorkspace(_ workspace: WorkspaceState) {
        workspace.columns.first?.waitingTask?.onStart = { [weak self, weak workspace] in
            if let workspace { self?.startWaitingTask(workspace, call: nil) }
        }
        wireMetadataAndGitRefresh(workspace)
        wireThread(of: workspace)
        workspace.onLaunchFailure = { [weak self, weak workspace] column in
            if let workspace { self?.recordLaunchFailure(of: column, in: workspace, now: Date().timeIntervalSince1970) }
        }
        workspace.onUserPrompt = { [weak self, weak workspace] column, typedAt in
            guard let self, let workspace else { return }
            self.retireMissionQuestions(of: column, in: workspace, promptedAt: typedAt)
            guard let agentUUID = column.agentUUID, let owner = self.squadOwner(of: workspace, agentUUID: agentUUID) else { return }
            if let member = owner.squad?.member(agentUUID), member.kept != nil,
               !self.matchesSquadConversation(member, column: column, foreground: column.pty?.foregroundProcess(snapshot: ProcessSnapshot())) { return }
            owner.squad?.noteUserPrompt(to: agentUUID, at: typedAt)
            DispatchQueue.main.async { [weak self, weak owner] in
                if let owner { self?.carrySquadMail(in: owner) }
            }
        }
        workspace.onUserMessage = { [weak self, weak workspace] column, message in
            if let workspace { self?.noteUserMessage(message, toAgent: column.agentUUID, in: workspace) }
        }
        workspace.onTerminalOpenURL = { [weak self] targetWorkspace, url, isIsolated in
            self?.openWebView(url: url, in: targetWorkspace, isIsolated: isIsolated)
        }
        workspace.onAttachBrowserCapture = { [weak self] targetWorkspace, input, completion in
            self?.attachBrowserCapture(input, in: targetWorkspace, completion: completion)
        }
        workspace.onOpenBranchReview = { [weak self] targetWorkspace in
            self?.openBranchReview(in: targetWorkspace)
        }
        workspace.onTerminalOpenFile = { [weak self] targetWorkspace, path, line in
            self?.openFileFromTerminal(path: path, line: line, in: targetWorkspace)
        }
        wireFrontColumn(workspace)
        workspace.onResumeExitedAgent = { [weak self] targetWorkspace, column in
            self?.resumeExitedAgent(in: targetWorkspace, column: column)
        }
        workspace.onTerminalStarting = { [weak self] targetWorkspace, column in
            guard !column.hasSurface else { return }
            self?.sizeTerminalOffScreen(column, in: targetWorkspace)
        }
        wireLocalServerProposals(for: workspace)
    }

    /// Iterate every editor column across all workspaces. Used by the
    /// background lifecycle hooks to pause/resume per-editor file watchers.
    func forEachEditorColumn(_ body: (EditorColumn) -> Void) {
        for workspace in workspaces {
            for col in workspace.columns {
                if let editor = col.editorColumn { body(editor) }
            }
        }
    }

    // MARK: - Layout

    func relayout(animated: Bool) {
        endSpaceCrossingIfStale(animated: animated)
        // A pass under the rail goes on through a layout; a travel the
        // layout starts begins another.
        restUnderGlass()
        let sidebarW = sidebarWidth
        // Status bar: only when it has content (update, crash, merge queue)
        statusBar.isHidden = !statusBar.hasContent
        let statusH = statusBar.isHidden ? CGFloat(0) : StatusBarView.height
        let viewportH = bounds.height - statusH; let viewportW = bounds.width - sidebarW - 1
        guard viewportH > 0, viewportW > 0 else { return endUnderGlass() }
        NiruxDebugLog.log(
            "relayout bounds=\(bounds.width)x\(bounds.height) "
                + "window=\(window?.frame.width ?? -1)x\(window?.frame.height ?? -1) "
                + "viewport=\(viewportW)x\(viewportH)"
        )

        // Each edge's view is as deep as its glow.
        let edgeDepth = min(viewportW, viewportH, EdgeGlowView.depth)
        let vpX = sidebarW + 1

        let frames = ChromeFrames(
            sidebar: NSRect(x: 0, y: statusH, width: sidebarW, height: bounds.height - statusH),
            divider: NSRect(x: sidebarW, y: statusH, width: 1, height: bounds.height - statusH),
            viewport: NSRect(x: vpX, y: statusH, width: viewportW, height: viewportH),
            glowLeft: NSRect(x: vpX, y: statusH, width: edgeDepth, height: viewportH),
            glowRight: NSRect(x: vpX + viewportW - edgeDepth, y: statusH, width: edgeDepth, height: viewportH),
            glowTop: NSRect(x: vpX, y: statusH + viewportH - edgeDepth, width: viewportW, height: edgeDepth),
            glowBottom: NSRect(x: vpX, y: statusH, width: viewportW, height: edgeDepth),
            indicator: NSRect(x: vpX, y: 4, width: viewportW, height: 16),
            statusBar: NSRect(x: 0, y: 0, width: bounds.width, height: statusH)
        )
        closeSpacePlanIfStale(viewport: frames.viewport.size)
        // A fold moves the camera too, which is no travel of the columns.
        let sidebarStays = sidebar.frame.width == sidebarW
        applyChromeLayout(frames, animated: animated)
        place?.frame = frames.viewport
        dismissPlaceIfStale()
        railMayHaveChanged(animated: animated)
        layoutToast(frames)
        layOutFloatingCards(frames)
        layOutWorkspaceCard(in: frames.viewport)

        // Each workspace fills the viewport; the strip stacks them and is
        // positioned so the active workspace is the one on screen.
        let totalH = viewportH * CGFloat(visibleWorkspaceIndices.count)
        let activePosition = CGFloat(activeVisibleWorkspacePosition ?? 0)
        let shown = workspaceOnScreenBeforeLayout()
        let camera = activeWorkspace?.lastCameraX
        layoutWorkspaceStrip(StripLayout(
            viewportW: viewportW, totalH: totalH, rowH: viewportH,
            targetY: (activePosition + 1) * viewportH - totalH, animated: animated
        ))

        refreshEmptySpaceView()
        syncTerminalOcclusion()
        // The columns in view changed, or the focused one.
        applyAgentLights()
        scheduleDeferredAgentsOnScreen()
        scheduleBranchReviewsOnScreen()
        refreshStaleBranchReviewsOnScreen()
        // A column opened since takes the terminals' opacity.
        applyTerminalOpacity()
        if !sidebarStays {
            endUnderGlass()
        } else if animated, let workspace = activeWorkspace, workspace === shown, workspace.lastCameraX != camera {
            passUnderRail(workspace, for: WorkspaceState.slideDuration)
        } else {
            keepUnderGlass()
        }
    }

    // MARK: - Terminal Occlusion

    /// Tell each Ghostty terminal whether it's actually on screen. Workspaces
    /// in the vertical strip stay in the view hierarchy even when scrolled
    /// out of view, so the host window's occlusion state isn't enough — every
    /// surface's CVDisplayLink would still hit `waitUntilCompleted` on the
    /// main thread, which freezes the app once a few Claude/Codex sessions
    /// pile up. Only the active workspace is visible.
    func syncTerminalOcclusion() {
        // A minimized or fully covered window reports itself non-visible via
        // occlusionState; without this AND every surface keeps drawing.
        let windowVisible = window.map { sideEffects.windowShows($0) } ?? true
        for (index, workspace) in workspaces.enumerated() {
            let isInActiveProfile = workspace.profileID == activeProfileID
            // The one the strip is leaving too, until it has left (see
            // NiruxShellView+WorkspaceSwitch).
            let visible = windowVisible && isInActiveProfile
                && drawsTerminals(of: workspace, isActive: index == activeWSIndex)
            for col in workspace.columns {
                sideEffects.setSurfaceVisible(col, visible)
            }
        }
    }

    /// Tell every terminal the display it is on: one whose surface was
    /// built while no display was active gets its display link then (see
    /// `TerminalDisplayID`).
    func sendDisplayToTerminals() {
        needsDisplayResync = false
        for workspace in workspaces {
            for column in workspace.columns {
                guard let terminal = column.terminalView, let session = column.pty?.terminalSession else { continue }
                sideEffects.sendTerminalDisplay(session, TerminalDisplayID.display(of: terminal))
            }
        }
    }

    // MARK: - Header Titles

    func refreshHeaderTitles(snapshot: ProcessSnapshot? = nil) {
        guard let workspace = activeWorkspace else { return }
        let snap = snapshot ?? ProcessSnapshot()
        noteShown(snap)
        for col in workspace.columns {
            col.updateHeaderTitle(snapshot: snap)
            col.refreshAgentUsage(snapshot: snap)
        }
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        relayoutForNewSize()
        scheduleRedrawAfterResize()
    }

    /// Coalesce resize events: defer the redraw until ~0.3s after the last
    /// resize tick, so we only nudge TUI agents once at the end of a drag.
    private func scheduleRedrawAfterResize() {
        resizeRedrawTimer?.invalidate()
        resizeRedrawTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.redrawAllTerminals()
            }
        }
    }

    /// Fullscreen transitions can deliver their notification before AppKit and
    /// Ghostty agree on the final backing size. Re-run layout/surface sync on a
    /// few short delays so Claude/Codex get the final PTY dimensions.
    private func scheduleTerminalStabilizationAfterFullscreen() {
        for delay in [0.05, 0.25, 0.75] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                self.relayout(animated: false)
                self.redrawAllTerminals()
            }
        }
    }

    /// A pinch the views under the fingers leave (a terminal does).
    override func magnify(with event: NSEvent) {
        if !pinched(by: event.magnification, phase: event.phase, at: convert(event.locationInWindow, from: nil)) { super.magnify(with: event) }
    }

    /// A scroll the views under the pointer leave (see `contentLeft(at:)`).
    override func scrollWheel(with event: NSEvent) {
        guard place == nil else { return }
        contentLeft(StripSwipe.Scroll(event))
        super.scrollWheel(with: event)
    }

    /// A two-finger double tap the views under the fingers leave.
    override func smartMagnify(with event: NSEvent) {
        let hit = superview.flatMap { hitTest($0.convert(event.locationInWindow, from: nil)) }
        if !fitColumn(over: hit) { super.smartMagnify(with: event) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil, let monitor = scrollMonitor {
            sideEffects.stopWatchingUserInput(monitor)
            scrollMonitor = nil
        } else if window != nil, scrollMonitor == nil {
            scrollMonitor = sideEffects.watchScrolls { [weak self] in self?.scrolled($0) ?? false }
        }
        relayout(animated: false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.scheduleMetadataRefresh() }

        if window !== observedWindow {
            for observer in windowObservers { NotificationCenter.default.removeObserver(observer) }
            windowObservers.removeAll()
            observedWindow = window
            if let window {
                windowObservers.append(NotificationCenter.default.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.relayout(animated: false)
                        self?.scheduleTerminalStabilizationAfterFullscreen()
                    }
                })
                windowObservers.append(NotificationCenter.default.addObserver(forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.relayout(animated: false)
                        self?.scheduleTerminalStabilizationAfterFullscreen()
                    }
                })
                windowObservers.append(NotificationCenter.default.addObserver(
                    forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.syncTerminalOcclusion()
                        // Covered or minimized: no light moves unseen.
                        self?.applyAgentLights()
                        // Uncovered: a stale review reads its branch again.
                        self?.refreshStaleBranchReviewsOnScreen()
                        // Shown, so on a display that is on: told again after a
                        // wake, when the woken display may not have been usable.
                        if self?.window?.occlusionState.contains(.visible) == true, self?.needsDisplayResync == true {
                            self?.sendDisplayToTerminals()
                        }
                    }
                })
                windowObservers.append(NotificationCenter.default.addObserver(
                    forName: NSWindow.didChangeScreenNotification, object: window, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.sendDisplayToTerminals() }
                })
            }
        }
        if window != nil {
            if !observesDisplays {
                observesDisplays = true
                let displayChanges = [
                    (NSWorkspace.shared.notificationCenter, NSWorkspace.screensDidWakeNotification),
                    (NotificationCenter.default, NSApplication.didChangeScreenParametersNotification),
                    (NSWorkspace.shared.notificationCenter, NSWorkspace.sessionDidBecomeActiveNotification)
                ]
                for (center, name) in displayChanges {
                    center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                        MainActor.assumeIsolated {
                            self?.sendDisplayToTerminals()
                            self?.needsDisplayResync = true
                            self?.retryTerminalSurfacesOffScreen()
                        }
                    }
                }
            }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.sidebarStaleLogCameToFront()
                self.presentLeftText()
                self.showTurnReadingOfferIfDue()
                self.clearAllAgentAttention()
                self.resumeGitRefresh()
                self.stopStuckWatch()
                self.stopCloudJournalsAway()
                self.startHeartbeat()
                self.forEachEditorColumn { $0.resumeFileWatch() }
            }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.gitRefresh.isSuspended = true
                // Nobody sees the buttons now: a background subagent's
                // dialog must not wait on them (the heartbeat stops too).
                if AgentHookCenter.shared.approvalsEnabled { self.updateSidebar() }
                self.stopHeartbeat()
                self.startStuckWatch()
                self.followCloudJournalsAway(soon: true)
                self.forEachEditorColumn { $0.pauseFileWatch() }
            }
        }
    }
}

extension NiruxShellView {

    // MARK: - Columns

    func addColumn() {
        guard let ws = activeWorkspace, ws.acceptsColumns else { return }
        ws.addColumn()
        // The strip glides to its new place, a centred one aside; the new
        // column comes in at its own.
        relayout(animated: true)
        arrive(ws.columns[ws.focusedIndex], in: ws)
        updateSidebar()
        focusActiveTerminal(in: window)
    }

    /// A card comes in from the front, a little larger, and leaves
    /// receding (study P8).
    static let arrivalScale: CGFloat = 1.05
    static let arrivalDuration: TimeInterval = 0.38
    static let closeScale: CGFloat = 0.93
    static let closeDuration: TimeInterval = 0.24

    /// A column comes in at its place from the front, over its neighbours:
    /// a little larger and transparent. Its shadow and its light come once
    /// it is in. Nothing moves while the interface may not, nor before the
    /// column is laid out (a viewport with no size yet).
    func arrive(_ column: ColumnState, in workspace: WorkspaceState) {
        let size = column.view.frame.size
        guard agentLightsMayMove, size.width > 0, size.height > 0 else { return }
        column.isArriving = true
        column.updateDepth()
        workspace.showShadows()
        applyAgentLights()
        column.pass(
            from: (Self.arrivalScale, 0), to: 1, alpha: 1, duration: Self.arrivalDuration,
            curve: CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)
        ) { [weak self, weak column, weak workspace] in
            guard let self, let column, let workspace else { return }
            column.isArriving = false
            column.updateDepth()
            workspace.showShadows()
            self.applyAgentLights()
        }
    }

    enum HDir { case left, right }
    func focusColumn(_ dir: HDir) {
        guard let workspace = activeWorkspace else { return }
        if workspace.isThreadFocused { return dir == .right ? focusColumnByIndex(workspace.focusedIndex) : () }
        if let index = adjacentColumnIndex(dir) { return focusColumnByIndex(index) }
        if dir == .left, workspace.thread != nil { return focusThread() }
        relayout(animated: true)
        updateSidebar()
        focusActiveTerminal(in: window, editorTakesKeyboard: true)
    }

    /// The row column beside the focused one in the active workspace, if
    /// any; from the front column, the one it came from.
    func adjacentColumnIndex(_ dir: HDir) -> Int? {
        guard let workspace = activeWorkspace else { return nil }
        if workspace.focusedIndex == workspace.frontIndex { return workspace.frontReturnIndex }
        let index = workspace.focusedIndex + (dir == .left ? -1 : 1)
        return (0..<workspace.rowCount).contains(index) ? index : nil
    }

    func cycleActiveColumnWidth() {
        guard let workspace = activeWorkspace else { return }
        // Up, the front column is the one in view.
        (workspace.isFrontShown ? workspace.front : workspace.columns[safe: workspace.focusedIndex])?.cycleWidth()
        relayout(animated: true)
        redrawTerminalsOnceSettled()
    }

    /// After a column's new width: the terminals redraw once the strip settled.
    func redrawTerminalsOnceSettled() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.redrawAllTerminals()
        }
    }

    func moveColumn(_ dir: WorkspaceState.MoveDir) {
        guard let workspace = activeWorkspace else { return }
        let from = workspace.focusedIndex
        workspace.moveColumn(dir)
        relayout(animated: true)
        if agentLightsMayMove, workspace.focusedIndex != from,
           let moved = workspace.columns[safe: workspace.focusedIndex], let passed = workspace.columns[safe: from] {
            moved.lift(over: passed)
        }
        focusActiveTerminal(in: window)
    }

    // MARK: - Workspace naming

    func showWorkspaceContextPanel(workspaceIndex: Int) {
        guard let window, let workspace = workspaces[safe: workspaceIndex] else { return }
        if workspaceContextPanel == nil {
            workspaceContextPanel = WorkspaceContextPanel()
        }

        let presentedSummary = WorkspaceState.normalizedContextText(workspace.lastSummary)
        let presentedNextStep = workspace.nextStep
        let presentedBlocker = workspace.blocker
        workspaceContextPanel?.onSave = { [weak self, weak workspace] values in
            guard let self, let workspace,
                  self.workspaces.contains(where: { $0 === workspace }) else { return }
            workspace.setPurpose(values.purpose, by: .user)
            workspace.phase = values.phase
            if values.phase != nil {
                workspace.unknownPhaseRawValue = nil
            }
            // What the user typed is theirs: the Lead leaves it.
            workspace.setContextByHand(.nextStep, values.nextStep, presented: presentedNextStep)
            workspace.setContextByHand(.blocker, values.blocker, presented: presentedBlocker)

            if WorkspaceState.normalizedContextText(values.lastSummary) != presentedSummary {
                workspace.setSummaryByHand(values.lastSummary)
            }
            self.updateSidebar()
            self.saveState()
        }

        let configuration = WorkspaceContextPanelConfiguration(
            title: workspace.title,
            cwd: workspace.focusedWorkingDirectory,
            purpose: workspace.purpose,
            phaseOverride: workspace.phase,
            effectivePhase: workspace.effectivePhase,
            lastSummary: workspace.lastSummary,
            lastSummaryIsManual: workspace.lastSummaryIsManual,
            lastActivityAt: workspace.lastActivityAt,
            nextStep: workspace.nextStep,
            blocker: workspace.blocker,
            contextHelp: WorkspaceContextPanel.contextHelp(
                nextStepIsFromLead: workspace.nextStepIsFromLead, blockerIsFromLead: workspace.blockerIsFromLead,
                reportsToLead: workspace.reportsToLead
            ),
            gitBranch: workspace.gitBranch,
            diffStats: workspace.diffStats,
            prInfo: workspace.prInfo,
            agentStatuses: workspace.columns.map { $0.pty?.cachedAgentState ?? .idle }
        )
        workspaceContextPanel?.show(relativeTo: window, configuration: configuration)
    }

    /// A name the user or the Lead gave: kept over the agents' titles.
    func renameWorkspace(_ workspace: WorkspaceState, to title: String) {
        workspace.title = title
        workspace.titleIsManual = true
        updateSidebar()
        saveState()
    }

    /// ⌘P's and the menu bar's Rename, named for what is on screen.
    static func renameTitle(isAgent: Bool) -> String { isAgent ? "Rename Agent" : "Rename Workspace" }

    /// Rename a workspace by index; defaults to the active one (main menu,
    /// command palette). The sidebar context menu passes an explicit index.
    func showRenamePanel(workspaceIndex: Int? = nil) {
        guard let window, let workspace = workspaces[safe: workspaceIndex ?? activeWSIndex] else { return }
        if nameInputPanel == nil {
            nameInputPanel = NameInputPanel()
        }
        nameInputPanel?.onSubmit = { [weak self, weak workspace] newTitle in
            guard let self, let workspace else { return }
            self.renameWorkspace(workspace, to: newTitle)
        }
        nameInputPanel?.show(relativeTo: window, currentValue: workspace.title, placeholder: workspace.isResident ? "Agent name" : "Workspace name")
    }

    // MARK: - Worktree

    /// "Open Worktree": the worktrees of the focused terminal's repository,
    /// that one left out. "Existing Branch…" in the ⌘N sheet: those of
    /// `repositoryFolder`'s repository (a space's anchor), then its
    /// branches that have no worktree, which get one when picked.
    func showWorktreeListPalette(repositoryFolder: String? = nil) {
        guard let window else { return }
        let folder = repositoryFolder ?? activeWorkspace?.focusedWorkingDirectory
        guard let folder, let repoRoot = GitWorktree.repoRoot(at: folder)
        else { return showToast("Not in a git repository: \(folder?.abbreviatedPath() ?? "")") }
        let excluded = repositoryFolder == nil ? repoRoot.comparablePath : nil
        // From the focused terminal, not the active workspace: its folder is
        // where it was opened, not where its terminal is now, and going back
        // to it would do nothing. From the sheet it counts, so picking its
        // worktree goes back to it rather than opening a second one.
        let openWorkspaces = workspaces.filter { !$0.isClosing && (repositoryFolder != nil || $0 !== activeWorkspace) }
            .map { (id: $0.id, cwd: $0.cwd) }

        // List worktrees on background thread, then show palette
        let listsBranches = repositoryFolder != nil
        DispatchQueue.global(qos: .userInitiated).async {
            let worktrees = GitWorktree.list(repoRoot: repoRoot)
            let branches = listsBranches ? GitWorktree.branchesWithoutWorktree(repoRoot: repoRoot, worktrees: worktrees) : []
            let comparablePaths = worktrees.map(\.path.comparablePath)
            // The worktree each workspace is open in (the main checkout may
            // hold the others), and whether at its root.
            let workspaceWorktrees = openWorkspaces.compactMap { workspace in
                let cwd = workspace.cwd.comparablePath
                return ProjectBoard.innermost(of: comparablePaths, holding: cwd).map {
                    (id: workspace.id, path: comparablePaths[$0], isAtRoot: cwd == comparablePaths[$0])
                }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                // Leave out the checkout the palette was opened from
                let entries = zip(worktrees, comparablePaths).filter { _, path in path != excluded }
                guard !entries.isEmpty || !branches.isEmpty else {
                    return self.showToast("No other worktree found in this repository")
                }

                // Build palette actions from worktree entries
                let actions = entries.map { entry, comparablePath in
                    let title = entry.branch ?? URL(fileURLWithPath: entry.path).lastPathComponent
                    let open = self.preferredWorkspace(among: workspaceWorktrees.filter { $0.path == comparablePath })
                    let subtitle = (open.map { self.alreadyOpenNote(for: $0) + " · " } ?? "") + entry.path.abbreviatedPath()
                    let openID = open?.id
                    return PaletteAction(icon: .symbol("folder"), title: title, subtitle: subtitle, shortcut: nil) { [weak self] in
                        self?.openWorktree(path: entry.path, title: title, workspaceID: openID)
                    }
                } + branches.map { branch in
                    PaletteAction(
                        icon: .symbol(Theme.Symbol.branch), title: branch.name,
                        subtitle: "No worktree yet · " + (branch.isRemote ? "origin/\(branch.name)" : "local branch"), shortcut: nil
                    ) { [weak self] in
                        self?.openBranchInNewWorktree(branch.name, repoRoot: repoRoot)
                    }
                }

                self.makeCommandPaletteIfNeeded()
                self.commandPalette?.actions = actions
                self.commandPalette?.show(relativeTo: window, placement: self.commandPalettePlacement)
            }
        }
    }

    /// "Open Worktree" goes back to a workspace already open in the
    /// worktree instead of opening another: one in the active space first,
    /// then a live one before a parked one, then one at the worktree's root
    /// before one in a subfolder; sidebar order last.
    private func preferredWorkspace(among matches: [(id: String, path: String, isAtRoot: Bool)]) -> WorkspaceState? {
        let ranked = matches.compactMap { match -> (workspace: WorkspaceState, rank: [Int])? in
            guard let workspace = workspaces.first(where: { $0.id == match.id && !$0.isClosing }) else { return nil }
            let rank = [workspace.profileID == activeProfileID, !workspace.isInactive, match.isAtRoot]
            return (workspace, rank.map { $0 ? 1 : 0 })
        }
        return ranked.max { $0.rank.lexicographicallyPrecedes($1.rank) }?.workspace
    }

    /// Before the path, in the palette row; the row's title is the branch,
    /// usually the workspace's name too.
    private func alreadyOpenNote(for workspace: WorkspaceState) -> String {
        guard workspace.profileID != activeProfileID,
              let space = profiles.first(where: { $0.id == workspace.profileID })
        else { return "Already open" }
        return "Already open in “\(space.name)”"
    }

    /// A branch without a worktree, picked in "Existing Branch…": its
    /// worktree is made off the main thread (one of origin's tracks it),
    /// then opens as a plain workspace.
    private func openBranchInNewWorktree(_ branch: String, repoRoot: String) {
        let spaceID = activeProfileID
        Self.createBranchWorktree(branch, repoRoot: repoRoot) { [weak self] path, checkedOutBranch, error in
            guard let self else { return }
            guard let path else {
                return self.presentProblem("Couldn’t create worktree “\(branch)”", error ?? "git worktree add failed")
            }
            self.openRoutedWorkspace(title: branch, cwd: path, startedFromSpaceID: spaceID, worktreeBranch: checkedOutBranch)
        }
    }

    /// Off the main thread through a nonisolated function, so the closure
    /// can't inherit this view's main-actor isolation (see NewTask).
    nonisolated private static func createBranchWorktree(
        _ branch: String, repoRoot: String,
        completion: @escaping @MainActor @Sendable (String?, String?, String?) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            // An existing branch: a path, or an error, never both.
            let (path, error) = GitWorktree.create(branch: branch, repoRoot: repoRoot)
            let checkedOutBranch = path.flatMap(GitWorktree.currentBranch(at:))
            DispatchQueue.main.async { @MainActor in completion(path, checkedOutBranch, error) }
        }
    }

    private func openWorktree(path: String, title: String, workspaceID: String?) {
        if let workspaceID, workspaces.contains(where: { $0.id == workspaceID && !$0.isClosing }) {
            focusWorkspace(id: workspaceID)
        } else {
            openRoutedWorkspace(title: title, cwd: path, startedFromSpaceID: activeProfileID)
        }
    }

    // MARK: - Command Palette (Cmd+P)

    func showCommandPalette() {
        guard let window else { return }
        // The palette takes the keyboard and the place under the bar.
        closeInbox(.byClickElsewhere)
        closeCallout(.byClickElsewhere)

        if commandPalette?.isVisible == true {
            commandPalette?.dismiss()
            return
        }

        makeCommandPaletteIfNeeded()
        commandPalette?.actions = columnPaletteActions() + agentPaletteActions() + workspacePaletteActions()
        commandPalette?.show(relativeTo: window, sections: paletteSections(), placement: commandPalettePlacement)
    }

    func makeCommandPaletteIfNeeded() {
        guard commandPalette == nil else { return }
        let palette = CommandPalette()
        palette.onURLSubmit = { [weak self] url in
            self?.openWebView(url: url)
        }
        palette.onDismiss = { [weak self] in
            self?.focusActiveTerminal(in: self?.window)
        }
        // Whether the window with the bar shows, as the shell sees it (a
        // flow test's window never shows on screen).
        palette.windowShows = { [weak self] window in self?.sideEffects.windowShows(window) ?? false }
        commandPalette = palette
    }

    /// Under the command bar once the window has one (a press on its search
    /// segment while ⌘P shows closes it: `CommandPalette.isSearchButtonPress`);
    /// centred otherwise.
    var commandPalettePlacement: CommandPalette.Placement {
        commandBarToolbar.map { .underBar($0.bar, level: $0.bar.level) } ?? .centered
    }

    func showCommandPaletteURLMode() {
        showCommandPalette()
        commandPalette?.switchToURLMode()
    }

    // MARK: - Focus + helpers

    /// Gives the keyboard to the focused column of the active workspace.
    /// An editor column only takes it when the user went to it
    /// (`editorTakesKeyboard`): an agent's open focuses its column but
    /// leaves the keyboard where the user types, and closing a panel later
    /// must not hand that editor the keys.
    func focusActiveTerminal(in window: NSWindow?, editorTakesKeyboard: Bool = false) {
        guard let window else { return }
        if let hello = firstRunHello {
            if (window.firstResponder as? NSView)?.isDescendant(of: hello) != true { window.makeFirstResponder(hello) }
            return
        }
        if let place {
            place.takeFocus()
            return
        }
        guard let col = activeWorkspace?.columns[safe: activeWorkspace?.focusedIndex ?? 0] else {
            // An empty space: its view takes the keyboard, so Return
            // presses New… and no key reaches a terminal hidden behind it.
            if activeWorkspace == nil { window.makeFirstResponder(emptySpaceView) }
            return
        }
        if let thread = activeWorkspace?.thread, activeWorkspace?.isThreadFocused == true { return thread.takeKeyboard() }
        if col.isFindBarOpen {
            // An open find bar keeps the keyboard: text typed for it must
            // reach neither the agent nor the page's shortcuts. A click on
            // the terminal or page takes it back.
            if !col.isEditingFind { col.findBar?.focusField() }
        } else if let webView = col.webViewColumn {
            window.makeFirstResponder(webView.webView)
        } else if let editor = col.editorColumn {
            if editorTakesKeyboard { editor.takeKeyboard() }
        } else if let board = col.projectBoard {
            window.makeFirstResponder(board.view)
        } else if let review = col.branchReview {
            review.view.takeKeyboard()
        } else if let view = col.keyboardView {
            window.makeFirstResponder(view)
        }
    }

    func focusColumnByIndex(_ index: Int) {
        guard let workspace = activeWorkspace, workspace.columns.indices.contains(index) else { return }
        // To the front column it comes up; to the row, the row comes forward.
        if index == workspace.frontIndex { return showFront(in: workspace, takeKeyboard: true) }
        if workspace.isFrontShown { return hideFront(in: workspace, focusing: index) }
        guard workspace.focusedIndex != index || workspace.isThreadFocused else { return }
        workspace.focusedIndex = index
        relayout(animated: true)
        updateSidebar()
        focusActiveTerminal(in: window, editorTakesKeyboard: true)
    }

    /// The pointer went down in the window. The column a click landed on
    /// (`index`) takes the focus without moving the strip, so that the
    /// click, a double-click or a drag land on what was under the pointer;
    /// the strip goes where it wants once the button is up and a
    /// double-click had its chance.
    func clickBegan(onColumn index: Int?) {
        if let index, let workspace = activeWorkspace, workspace.columns.indices.contains(index),
           workspace.focusedIndex != index || workspace.isThreadFocused {
            workspace.holdCamera(for: index)
            focusColumnByIndex(index)
        }
        scheduleCameraRelease()
    }

    /// From the mouse-down, as the local monitor never sees a mouse-up a
    /// button's or a menu's tracking takes; the default run loop mode runs
    /// it once that tracking is over.
    private func scheduleCameraRelease(after delay: TimeInterval = NSEvent.doubleClickInterval) {
        cameraReleaseTimer?.invalidate()
        cameraReleaseTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.releaseHeldCameras() }
        }
    }

    private func releaseHeldCameras() {
        cameraReleaseTimer = nil
        let wait = NSEvent.doubleClickInterval - sideEffects.secondsSinceMouseUp()
        guard wait <= 0 else { return scheduleCameraRelease(after: wait) }
        // A swipe under way keeps its hold.
        let held = workspaces.filter { $0.heldCamera != nil && $0 !== swipedWorkspace }
        guard !held.isEmpty else { return }
        for workspace in held { workspace.heldCamera = nil }
        relayout(animated: true)
    }

    /// Gives the focus to the column of `header`, for the header's ⋯ items
    /// that act on the focused column. False when that column isn't in the
    /// active workspace (gone, or in a workspace sliding away).
    func focusColumn(withHeader header: ColumnHeaderView) -> Bool {
        guard let workspace = activeWorkspace,
              let index = workspace.columns.firstIndex(where: { $0.header === header && !$0.isClosing })
        else { return false }
        focusColumnByIndex(index)
        return true
    }

    /// Focuses column `index` of the active workspace at the user's request
    /// (Cmd+1…9, the sidebar). An agent's open focuses its editor column
    /// without the keyboard: going to it then hands the keyboard over.
    func goToColumn(_ index: Int) {
        guard let workspace = activeWorkspace, workspace.columns.indices.contains(index) else { return }
        if workspace.focusedIndex == index, workspace.columns[index].isEditor, !workspace.columns[index].isFront {
            focusActiveTerminal(in: window, editorTakesKeyboard: true)
        } else {
            focusColumnByIndex(index)
        }
    }

    var activeWorkspace: WorkspaceState? { workspaceStore.activeWorkspace }
    var activeWorkspaceForKeyIntercept: WorkspaceState? { activeWorkspace }

    var isOverlayActive: Bool {
        if place != nil { return true }
        if firstRunHello != nil { return true }
        if commandPalette?.isVisible == true { return true }
        // The space's plan takes the keys over hidden terminals; diving, it
        // leaves them to the workspace it goes to, which shows under it.
        if let spacePlan, !spacePlan.isDiving { return true }
        if NSApp.keyWindow is NSPanel { return true }
        // A line written into the day plan in the sidebar.
        if let editor = window?.firstResponder as? NSTextView, (editor.delegate as AnyObject?) === sidebar.planField { return true }
        if let body = sidebar.taskPreview.pinnedBody, let responder = window?.firstResponder as? NSView,
           responder.isDescendant(of: body) { return true }
        // A popover hanging from the window has the keyboard (the Mission
        // reply's field): AppKit keeps the window key, gives it the
        // popover's first responder and hands it the keys. Not once that
        // popover is gone.
        if let responder = window?.firstResponder as? NSView, let owner = responder.window,
           owner !== window, owner.isVisible {
            return true
        }
        return false
    }
}
