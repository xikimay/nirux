import AppKit

/// Decorative layers in the sidebar should not steal events from the
/// registered workspace/column hit regions.
final class SidebarBackgroundView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Laid over a sidebar row that acts as one control: the Archived row,
/// the space picker. It hands mouse events on up the responder chain to
/// the sidebar's hit regions; VoiceOver sees it as the row's button. The
/// Archived row's takes the first click on a window in the background, so
/// that click toggles instead of only bringing the window forward.
final class SidebarSectionToggleView: NSView {
    var onPress: (() -> Void)?
    var takesKeyboard = false
    override var acceptsFirstResponder: Bool { takesKeyboard }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { bounds.fill() }
    override var canBecomeKeyView: Bool { takesKeyboard && !isHiddenOrHasHiddenAncestor }
    override func keyDown(with event: NSEvent) {
        if takesKeyboard, event.keyCode == 49 || event.isReturn, !event.isARepeat { onPress?() }
        else { super.keyDown(with: event) }
    }
    var acceptsFirstClick = true
    var role: NSAccessibility.Role = .button

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { acceptsFirstClick }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { role }
    override func isAccessibilityEnabled() -> Bool { onPress != nil }
    override func accessibilityPerformPress() -> Bool {
        guard let onPress else { return false }
        onPress()
        return true
    }
}

/// Sidebar: folded, the icon rail (SidebarView+IconRail); unfolded, the
/// workspace cards, views in the scrollable document view with their hit
/// areas for click, drag, right-click and hover.
final class SidebarView: NSView {
    // Note: card drags don't move the window even so — the drag-reorder
    // tracking loop (SidebarView+Drag) consumes the mouse events before
    // the window-move machinery sees them.
    override var mouseDownCanMoveWindow: Bool { true }
    var onWorkspaceClicked: ((Int) -> Void)?
    var onColumnClicked: ((Int, Int) -> Void)?  // (workspaceIndex, columnIndex)
    /// Allow / Deny clicked: (workspaceIndex, columnIndex, request ID, decision).
    var onPermissionDecision: ((Int, Int, String, PermissionApproval.Behavior) -> Void)?
    /// Resume clicked: (workspaceIndex, columnIndex, the failure it was for).
    var onAgentResume: ((Int, Int, TimeInterval) -> Void)?
    /// Interrupt clicked under a silent turn: workspace, column, and the
    /// silence it aims at.
    var onAgentInterrupt: ((Int, Int, TimeInterval) -> Void)?
    /// Start again under an agent that didn't start: workspace and column indices.
    var onStartAgain: ((Int, Int) -> Void)?
    /// Show under a launch still in its shell's startup files: workspace and column indices.
    var onShowStartup: ((Int, Int) -> Void)?
    var onContextOffer: ((Int, Int, ContextOffer.Choice) -> Void)?
    var onBudgetChoice: ((String, BudgetChoice) -> Void)?
    /// Type it now clicked on a row of waiting Mission messages:
    /// (workspaceIndex, columnIndex, since).
    var onMissionTypeNow: ((Int, Int, TimeInterval) -> Void)?
    /// (question, answer, the button): Yes, No or Reply… under a turn's
    /// question.
    var onTurnAnswer: ((SidebarTurnQuestion, SidebarTurnAnswer, NSView?) -> Void)?
    /// Reply… or Accept under a Mission question's recommendation, and the
    /// button, if a rebuild kept it.
    var onMissionAnswer: ((SidebarMissionAnswerClick, NSView?) -> Void)?
    /// "Dismiss Question" in a row's menu: (column id, when the question
    /// was asked).
    var onQuestionDismissed: ((UUID, TimeInterval) -> Void)?
    /// Resume on the row of a restored agent that hasn't resumed yet:
    /// (workspaceIndex, columnIndex, column id).
    var onDeferredAgentResume: ((Int, Int, UUID) -> Void)?
    var onDiffStatsClicked: ((Int) -> Void)?
    var onPasteCloudAnswer: ((CloudAnswerLink) -> Void)?
    /// A card's Mission question row: the workspace, the column, and the
    /// row's label to anchor the reply popover to.
    var onMissionQuestionClicked: ((Int, Int, NSView) -> Void)?
    /// What the Lead row's Review offers, by space id: the rows may have
    /// moved since it was drawn. A single item is taken at once.
    var leadReviewMenu: ((String) -> NSMenu?)?
    /// The menu of the card's PR feedback line, by workspace id; nil when
    /// there's nothing.
    var prFeedbackMenu: ((String) -> NSMenu?)?
    /// A card's PR link clicked: (workspaceIndex, url).
    var onWorkspaceURLClicked: ((Int, String) -> Void)?
    var onWorkspaceAction: ((WorkspaceSidebarAction, Int) -> Void)?
    /// Where the workspace's menu offers "Clean Up Worktree…", nil outside
    /// a linked worktree. Asked on each menu.
    var worktreeCleanupOffer: ((Int) -> WorktreeCleanupMenuOffer?)?
    /// Whether the workspace's menu offers Keep and Discard: a task without
    /// GitHub. Asked on each menu.
    var offersLocalMerge: ((Int) -> Bool)?
    /// Whether the workspace's menu offers "New Sub-task…". Asked on each
    /// menu.
    var offersTaskResume: ((Int) -> Bool)?
    /// See `WorkspaceState.effort`. Asked on each menu.
    var taskEffort: ((Int) -> AgentEffort?)?
    /// Whether the task's agents take an effort (`AgentEffort.reaches`).
    var offersTaskEffort: ((Int) -> Bool)?
    /// What the menu offers about Nirux Cloud, if anything.
    var cloudOffer: ((Int) -> WorkspaceSidebarAction?)?
    var offersLeadPromotion: ((Int) -> Bool)?
    /// Promote to Agent… or Demote to Task, if anything. Asked on each
    /// menu.
    var residentOffer: ((Int) -> NiruxShellView.ResidentOffer?)?
    var offersSubtask: ((Int) -> Bool)?
    /// The store index of the open workspace with this id, nil once it is
    /// gone: a menu's items act on the workspace it was built for.
    var workspaceIndexForID: ((String) -> Int?)?
    /// The id of the open workspace at this store index.
    var workspaceIDForIndex: ((Int) -> String?)?
    /// The index of the open column with this id in that workspace, nil once
    /// it is gone: a column row's menu acts on that column.
    var columnIndexForID: ((String, UUID) -> Int?)?
    /// Drag-reorder drop: (store index of dragged workspace, target
    /// position within its active/inactive group).
    var onWorkspaceReordered: ((Int, Int) -> Void)?
    var onProfileClicked: ((String) -> Void)?
    /// "New Space…": the sheet (see NewSpacePanel).
    var onCreateProfile: (() -> Void)?
    /// (space id): Space Settings….
    var onShowSpaceSettings: ((String) -> Void)?
    var onDeleteProfile: ((String) -> Void)?
    /// (workspace id, space id). By id: a close that finishes while the menu
    /// is open can leave a card's index stale.
    var onMoveWorkspaceToProfile: ((String, String) -> Void)?
    /// The Tasks header's "+", the rail's.
    var onNewWorkspace: (() -> Void)?
    /// The rail's archived tasks: the shell unfolds the sidebar on them
    /// (`showInactiveSection`).
    var onShowArchived: (() -> Void)?
    var onOpenProduct: (() -> Void)?
    var onOpenProductPulls: ((String) -> Void)?
    var productWarnings: [SidebarPullWarnings.Row] = []
    /// The rail's Board.
    var onOpenBoard: (() -> Void)?
    var onOpenKnowledge: (() -> Void)?
    /// A click on an amber rail icon: (task id, its icon). True when the
    /// shell shows its request there; false, the click goes to the task.
    var onRailRequest: ((String, NSView) -> Bool)?
    /// The History row: the Session History panel.
    var onShowHistory: (() -> Void)?
    /// What the navigator rows say (set by the shell; `update` or
    /// `renderIfChanged` rebuilds the rows).
    var navigation = SidebarNavigation() {
        didSet {
            guard navigation != oldValue else { return }
            iconRail.boardButton.isSelected = navigation.boardShown
            iconRail.boardButton.isEnabled = navigation.boardAvailable
            iconRail.boardButton.toolTip = navigation.boardTip
            iconRail.boardButton.isHidden = !navigation.hasBoard
            iconRail.needsLayout = true
        }
    }
    /// Folded, the sidebar is this rail (see SidebarView+IconRail).
    let iconRail = IconRail(level: .opaque)
    /// Settings › Appearance's level, which the rail draws, and the level
    /// drawn for the one picked: made opaque where macOS asks
    /// (`ShellSideEffects.drawnTransparency`). Set together (`show(level:resolveLevel:)`).
    private(set) var level: InterfaceTransparency = .opaque
    private(set) var resolveLevel: @MainActor (InterfaceTransparency) -> InterfaceTransparency = { $0.effectiveNow() }

    func show(level: InterfaceTransparency, resolveLevel: @escaping @MainActor (InterfaceTransparency) -> InterfaceTransparency) {
        self.level = level
        self.resolveLevel = resolveLevel
        iconRail.resolveLevel = resolveLevel
        iconRail.level = level
        showBackground()
    }
    var isExpanded: Bool = false {
        didSet {
            if !isExpanded { finishComposing() }
            if isExpanded != oldValue { taskPreview.dismissHover() }
            railFade = nil
            isRailHidden = false
            // Reset on each switch so the new mode follows the active
            // workspace instead of staying at whatever offset was left.
            lastFollowedActiveIndex = Int.min
            if isExpanded {
                // Births the rail played don't start again on the rows.
                rowOpensAt = rowOpensAt.filter { !railBirthsPlayed.contains($0.key) }
            } else {
                // The rail shows none of the rows' moments: none replays
                // when the list opens again.
                forgetRowMoments()
                // Births the rows played don't start again on the rail,
                // part-way.
                railBirthsPlayed.formUnion(rowOpensAt.filter { $0.value <= clock() }.keys)
                // An unfold asked for with the archived list open didn't
                // come (folded again meanwhile): the list goes back as it was.
                if revealsInactiveSectionOnNextBuild {
                    revealsInactiveSectionOnNextBuild = false
                    if inactiveSectionOpenedForUnfold { isInactiveSectionCollapsed = true }
                }
            }
            // Before the rebuild: it lays the rows out at the width left.
            updateScrollerVisibility()
            rebuildContent()
            onRailShownChange?()
        }
    }

    lazy var taskPreview = SidebarTaskPreview(sidebar: self)
    /// Called synchronously while the preview is still attached to its window.
    var onOpenTaskThread: ((_ workspaceID: String, _ card: TaskPreviewCard) -> Void)?
    var lastInfos: [WorkspaceInfo] = []
    private var openBlockID: String?

    func toggleBlock(_ id: String) {
        openBlockID = openBlockID == id ? nil : id
        renderNow()
        if openBlockID != nil, let frame = builtRows().first(where: { $0.id == id })?.frame {
            scrollToRow(frame)
        }
    }

    /// The space's day plan while it is on (SidebarView+Plan).
    var plan: Plan? {
        didSet { if plan == nil { finishComposing() } }
    }
    /// The line being written into the plan (SidebarView+PlanWriting).
    var planComposer: PlanComposer?
    /// What the user wrote: the line's id, nil when Nirux refused it.
    var onAddPlanLine: ((PlanComposer, String) -> String?)?
    /// The field went with the keyboard: it goes back where the user types.
    var onPlanFieldEnded: (() -> Void)?
    /// A to-do or a step of the user's, checked or unchecked by them.
    var onCheckPlanLine: ((String) -> Void)?
    /// A face flying to its row has no row to land on any more: another
    /// space, or the rail (`characterLands`).
    var onLandingsDropped: (() -> Void)?
    /// One field, kept across renders, so the keyboard stays in it.
    lazy var planField: NSTextField = makePlanField()
    /// Each feature row's "+", lit while its row is hovered.
    var featurePlusViews: [String: SidebarBadgeView] = [:]
    /// The Lead island shows the Lead's open lines: they leave its row.
    var leadLinesInIsland = false
    /// A planned session's Start, or Make It a Task: the New sheet with the line, whose place its task takes.
    var onStartTaskFromLine: ((String) -> Void)?
    /// Delete, on a line's right-click menu.
    var onDeletePlanLine: ((String) -> Void)?
    /// A line, or a task's row, moved to another place of the plan, in the slot given there.
    var onMovePlanItem: ((SidebarPlanDrag.Item, Plan.Place, SidebarPlanSlot) -> Bool)?
    /// A task's row dropped among the tasks in no feature: it leaves its feature.
    var onTaskLeavesFeature: ((String) -> Bool)?
    /// The feature the user opened (nil: they folded it) while `onScreen` was the task on screen; another task on
    /// screen gives the list back to its own feature (SidebarView+Plan).
    struct FeatureFold: Hashable {
        var open: String?
        var onScreen: String?
    }

    var featureFold: FeatureFold?
    var doneYesterday: [Plan.DayLine] = []
    var showsDoneYesterday = false
    private var planSpaceID: String?
    private var planDay: Plan.Day?

    func showPlan(_ reading: Plan.DayReading?, inSpace id: String) {
        if id != planSpaceID || reading?.day != planDay || reading?.yesterday.isEmpty != false { showsDoneYesterday = false }
        planSpaceID = id
        planDay = reading?.day
        doneYesterday = reading?.yesterday ?? []
        plan = reading?.active
    }

    func toggleDoneYesterday() {
        showsDoneYesterday.toggle()
        renderNow()
    }

    /// The tasks under Finished are listed: folded again in another space, or once none is left.
    var showsFinished = false
    /// The tasks under Finished, as last built: they don't drag, and Move Up and Down step among them alone.
    var finishedIDs: Set<String> = []

    /// Close… on the Finished row.
    var onCloseFinished: (() -> Void)?

    func toggleFinished() {
        showsFinished.toggle()
        renderNow()
    }
    /// Tasks listed in a feature: they drag in the plan (SidebarView+PlanDrag), not among the tasks in no feature.
    var inFeatureIDs: Set<String> = []
    var lastProfiles: [ProfileInfo] = []
    /// The workspace each row of the last build stands for, by the index
    /// its hit area carries: `lastInfos` is already the next build's when
    /// a rebuild reads where the list was (`scrollAnchor`).
    var builtRowIDs: [Int: String] = [:]
    /// The size the rows were last built for, and a rebuild asked of the
    /// next layout pass whatever the size: idle passes build nothing.
    var lastLayoutSize: NSSize?
    var isRebuildAsked = false
    /// The last build's cards, by task; and while a build runs (from its
    /// start to its end, `rebuildContent`), the previous build's it may still
    /// take back: a card whose key holds moves instead of being drawn again.
    var builtCards: [String: BuiltCard] = [:]
    var reusableCards: [String: BuiltCard] = [:]

    /// First-launch checklist, shown below the workspaces while set; nil
    /// hides it. Owned by NiruxShellView.
    var onboardingChecklist: OnboardingChecklist? {
        didSet {
            guard onboardingChecklist != oldValue else { return }
            if onboardingChecklist == nil { revealsOnboardingCardOnNextBuild = false }
            lastRenderSignature = nil
            if isExpanded { rebuildContent() }
        }
    }
    var onOnboardingAction: ((OnboardingChecklistAction) -> Void)?
    /// What happened while the user was away, above the task list (see
    /// `SidebarCatchUp`); nil shows nothing. Set before `update`, or
    /// followed by `refreshCatchUpCard`.
    var catchUp: SidebarCatchUp? {
        didSet {
            guard catchUp != oldValue else { return }
            if let catchUp, let oldValue, !catchUp.isExpanded, !oldValue.isExpanded, catchUp.count == oldValue.count { return }
            // It and the rows under it moved: no press acts until they
            // have stood a moment (the click that activated Nirux, a
            // double click).
            catchUpChangedAt = clock()
        }
    }
    var onCatchUpAction: ((SidebarCatchUpAction) -> Void)?
    /// When the card last changed (`clock`).
    var catchUpChangedAt: CFTimeInterval = -.infinity
    var revealsCatchUpOnNextBuild = false
    /// How long the card's presses wait after it changed.
    static let catchUpArming: CFTimeInterval = 0.6

    /// The card changed outside a refresh (the user just came back);
    /// `reveal` brings it into view.
    func refreshCatchUpCard(reveal: Bool = false) {
        revealsCatchUpOnNextBuild = reveal && isExpanded && catchUp != nil
        let signature = renderSignature()
        guard signature != lastRenderSignature else { return }
        lastRenderSignature = signature
        rebuildContent()
    }
    /// Kept across rebuilds (see OnboardingChecklistView).
    var onboardingCardView: OnboardingChecklistView?
    /// Set by `revealOnboardingCard()` while the card isn't laid out yet.
    var revealsOnboardingCardOnNextBuild = false
    /// Set by `showInactiveSection()` while the sidebar is folded; and
    /// whether that opened the list, which a fold before the cards come
    /// closes again.
    var revealsInactiveSectionOnNextBuild = false
    var inactiveSectionOpenedForUnfold = false
    /// Archived (inactive) workspaces are finished work: their list starts
    /// folded at every launch and only `toggleInactiveSection` (the Archived
    /// row, View ▸ Show Archived, ⌘P) unfolds it — not the workspace on
    /// screen (see `listsWorkspace`), not a refresh. Unfolding is a look at
    /// this space's list: `update` folds it back on a space switch or once
    /// the list is empty, so it never reappears unfolded. Not saved.
    private(set) var isInactiveSectionCollapsed = true
    /// The last render's views, in their built order: the next one tears them
    /// down, but for the cards it takes back.
    var expandedViews: [NSView] = []
    var hitAreas: [SidebarHitArea] = []

    // Workspace drag-reorder state; the tracking logic lives in
    // SidebarView+Drag.swift (stored properties can't go in extensions).
    var workspaceDrag: SidebarWorkspaceDrag?
    /// A line or a task dragged in the day plan (SidebarView+PlanDrag).
    var planDrag: SidebarPlanDrag?
    /// Updates and rebuilds wait while a row drags: its drop is measured on the rows as built.
    var isDraggingRow: Bool { workspaceDrag != nil || planDrag != nil }
    /// The rows of Plan and of Tasks as last built, top down, with their frames: what a drag in the day plan measures.
    var builtPlanRows: [(row: PlanRow, frame: NSRect)] = []
    var builtTaskRows: [(row: PlanRow, frame: NSRect)] = []
    /// Where the Plan section's rows and Tasks' start, as last built: what goes first there.
    var planTop: CGFloat = 0
    var tasksTop: CGFloat = 0
    var builtLeadLines: [(id: String, frame: NSRect)] = []
    var dragGhostView: NSView?
    var dragDimView: NSView?
    var dragInsertionView: NSView?
    /// Sidebar data that arrived mid-drag; applied when the drag ends so
    /// rebuilds don't tear down rows under the captured drag geometry.
    var deferredDragUpdate: SidebarUpdatePayload?
    /// A rebuild was suppressed mid-drag (a layout, the rows' motion, the
    /// catch-up card): the drag's end makes it, unless the update it
    /// applies already rebuilt.
    var rebuildSkippedDuringDrag = false
    /// Whether the press a row gesture tracks still holds: its window
    /// shows and the button is down. Tests say: events posted to the app
    /// move no button, and a drag made of them is lost once it holds
    /// still for a quarter of a second.
    var rowPressHolds: @MainActor (NSWindow) -> Bool = HeldPress.leftButtonHolds

    /// Active workspace the sidebar last auto-scrolled to. Used by
    /// `rebuildContent` so we only follow the active workspace when it
    /// actually changes — not on every periodic refresh, which would yank
    /// the viewport back while the user is dragging the scroller.
    var lastFollowedActiveIndex: Int = Int.min
    /// `NSEvent.timestamp` of the release that last made an Allow / Deny /
    /// Resume act (see `isLeftoverPress`).
    var lastButtonActionAt: TimeInterval = -.infinity
    /// The row a single press landed on, and when: the double-click's
    /// second press renames it, wherever the rows moved meanwhile.
    var lastRowPress: (workspaceIndex: Int, at: TimeInterval)?

    // Hover-highlight backing views registered per rebuild (workspace index
    // → view), plus the current target. Tinting is applied/cleared directly
    // so no rebuild is needed as the pointer moves.
    var cardHoverViews: [Int: NSView] = [:]
    var menuBadgeViews: [Int: SidebarBadgeView] = [:]
    /// Each row's time, hidden while its "⋯" shows in its place.
    var trailingLabels: [Int: NSView] = [:]
    var columnHoverViews: [Int: [Int: NSView]] = [:]
    var approvalButtonViews: [String: SidebarBadgeView] = [:]
    /// Kept across rebuilds: see `refreshApprovalArming`.
    var approvalButtonArming: [String: SidebarApprovalButtonArming] = [:]
    var spacePickerHoverView: NSView?
    var newTaskButton: SidebarBadgeView?
    var planAddButton: SidebarBadgeView?
    var archivedRowHoverView: NSView?
    var finishedRowHoverView: NSView?
    var finishedDisclosure: SidebarSectionToggleView?
    var finishedCloseButton: NSButton?
    var productRowHoverView: NSView?
    var boardRowHoverView: NSView?
    var knowledgeRowHoverView: NSView?
    var historyRowHoverView: NSView?
    var hoveredTarget: SidebarHoverTarget?

    /// The rail faded out for an expansion: rebuilds leave it hidden until
    /// the cards come in.
    var isRailHidden = false {
        didSet { if isRailHidden != oldValue { onRailShownChange?() } }
    }
    /// The rail started or stopped showing (`showsRail`).
    var onRailShownChange: (() -> Void)?
    /// Where the drag ghost started, in the document view.
    var dragGhostOriginY: CGFloat = 0

    private var hoveredLabel: NSTextField?
    private var trackingArea: NSTrackingArea?

    static let accentColor: NSColor = Theme.SidebarColor.accent

    let shortcuts = SidebarShortcuts()
    /// Scrollable container for the cards.
    let contentScrollView = SidebarScrollView()
    // A constant viewport keeps the same document point under the pointer as shortcuts change.
    var listFrame: NSRect {
        var frame = bounds
        if isExpanded { frame.size.height = max(0, frame.height - SidebarShortcuts.height) }
        return frame
    }
    let contentDocumentView = NSView()
    /// The width the rows were last laid out at: what the clip shows. A
    /// legacy scroller (the Mac's "Show scroll bars: Always", or a mouse)
    /// sits beside them, as in Finder's sidebar; an overlay one takes none.
    var listWidth: CGFloat = 0
    /// The sidebar resizes its scroll view or shows its scroller itself:
    /// the rebuild that follows lays the rows out at the width left.
    private var isTilingScrollView = false
    /// Measures the Getting Started card at a width without touching the
    /// one shown; never on screen.
    let onboardingCardMeasure = OnboardingChecklistView()

    /// Add a child to the scrollable document view. Used by SidebarView+Rendering
    /// so that rebuilt content scrolls when the workspace list overflows.
    func addSubviewDoc(_ view: NSView) {
        contentDocumentView.addSubview(view)
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        showBackground()

        contentScrollView.drawsBackground = false
        contentScrollView.hasHorizontalScroller = false
        contentScrollView.autohidesScrollers = true
        contentScrollView.documentView = contentDocumentView
        contentScrollView.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(clipResized), name: NSView.frameDidChangeNotification, object: contentScrollView.contentView
        )
        contentScrollView.onScrollerStyleChange = { [weak self] in self?.updateScrollerVisibility() }
        updateScrollerVisibility()
        addSubview(contentScrollView)
        addSubview(shortcuts)
        shortcuts.onCoverageChange = { [weak self] in self?.listScrolled() }
        shortcuts.onReveal = { [weak self] in self?.revealActiveRow() }
        contentScrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(listScrolled), name: NSView.boundsDidChangeNotification, object: contentScrollView.contentView
        )
        wireIconRail()
        NotificationCenter.default.addObserver(self, selector: #selector(taskPreviewWindowResigned(_:)),
                                               name: NSWindow.didResignKeyNotification, object: nil)
        contentScrollView.onScrollWheel = { [weak self] in self?.notePointer(.scroll) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @objc private func taskPreviewWindowResigned(_ note: Notification) {
        if note.object as? NSWindow === window { taskPreview.dismissHover() }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        taskPreview.dismiss()
        super.viewWillMove(toWindow: newWindow)
    }

    @objc private func listScrolled() {
        restartApprovalArming()
        updateShortcuts()
    }

    override func layout() {
        super.layout()
        if contentScrollView.frame != listFrame {
            isTilingScrollView = true
            contentScrollView.frame = listFrame
            isTilingScrollView = false
        }
        guard isRebuildAsked || bounds.size != lastLayoutSize else { return }
        rebuildContent()
    }

    /// The cards show the Mac's scroller. Folded, the cards' scroll view
    /// goes: the rail scrolls by itself, without scrollers.
    func updateScrollerVisibility() {
        contentScrollView.isHidden = !isExpanded
        shortcuts.isHidden = !isExpanded
        if !isExpanded { shortcuts.closeRequests() }
        if contentScrollView.frame != listFrame {
            isTilingScrollView = true
            contentScrollView.frame = listFrame
            isTilingScrollView = false
        }
        let shows = isExpanded
        guard contentScrollView.hasVerticalScroller != shows else { return }
        isTilingScrollView = true
        contentScrollView.hasVerticalScroller = shows
        isTilingScrollView = false
    }

    /// A legacy scroller came or went under rows already laid out (the
    /// Mac's "Show scroll bars" setting changed, or a mouse came): they
    /// take the width it leaves.
    @objc private func clipResized() {
        guard !isTilingScrollView, contentScrollView.frame.size == listFrame.size,
              contentScrollView.contentSize.width != listWidth else { return }
        isRebuildAsked = true
        needsLayout = true
    }

    func update(profiles: [ProfileInfo], workspaces: [WorkspaceInfo]) {
        lastUpdateAt = clock()
        guard !isDraggingRow else {
            deferredDragUpdate = SidebarUpdatePayload(profiles: profiles, workspaces: workspaces)
            return
        }
        let spaceChanged = profiles.first(where: \.isActive)?.id != lastProfiles.first(where: \.isActive)?.id
        if spaceChanged || !workspaces.contains(where: \.isInactive) {
            isInactiveSectionCollapsed = true
            // Another space's list, or none: nothing to bring into view.
            revealsInactiveSectionOnNextBuild = false
        }
        if let id = openBlockID, spaceChanged || workspaces.first(where: { $0.id == id })?.rowSummary.mark != .blocked {
            openBlockID = nil
        }
        let spacesChanged = profiles != lastProfiles
        // Before the rows change: what happened to them, in the same space.
        if spaceChanged {
            showsFinished = false
            taskPreview.dismiss()
            // Another space's rows: what played for the last one stops.
            forgetRowMoments()
        } else if !lastProfiles.isEmpty || !lastInfos.isEmpty {
            noteRowMoments(from: lastInfos, to: workspaces)
            noteResidentMoves(from: lastInfos, to: workspaces)
            noteAgentMoments(from: lastInfos, to: workspaces)
            noteCharacterChanges(from: lastInfos, to: workspaces)
        }
        lastProfiles = profiles
        lastInfos = workspaces
        // Another task on screen gives the list back to its own feature.
        if let featureFold, featureFold.onScreen != onScreenTaskID { self.featureFold = nil }
        // What was typed goes into the space it was typed in, the rows now another space's.
        if spaceChanged { finishComposing() }
        if spacesChanged { NotificationCenter.default.post(name: Self.spacesDidChangeNotification, object: self) }
        // The 2s heartbeat calls this even when nothing visible changed.
        // Rebuilding then is not just wasted work: it tears down every
        // row's tooltip tracking rect (the system tooltip delay never
        // elapses) and blanks the hover highlight under a stationary
        // cursor. Skip when the rendered output would be identical.
        // (A row whose check starts changed its mark: the rebuild follows.)
        settleOwedTurnEnds()
        renderIfChanged()
    }

    /// Rebuilds the rows if what they show changed.
    func renderIfChanged() {
        let signature = renderSignature()
        guard signature != lastRenderSignature else { return }
        lastRenderSignature = signature
        rebuildContent()
    }

    /// Everything the sidebar renders, at display granularity —
    /// time-derived text (relative ages, elapsed durations) is hashed as
    /// its formatted string so the signature only changes when a label
    /// actually would.
    private var lastRenderSignature: Int?

    /// The merge's moments on a row (see SidebarView+Merge), by workspace
    /// and on the `clock`: when its checks passed, when its pull request
    /// was merged; the rows that just left the list; when the Archived
    /// count last went up; and that count's label, in the rows as they
    /// are now.
    var readyAt: [String: CFTimeInterval] = [:]
    var mergedAt: [String: CFTimeInterval] = [:]
    var folds: [Fold] = []
    /// The rows that just joined the pinned ones or left them (see
    /// SidebarView+Residents).
    var residentMoves: [ResidentMove] = []
    /// A kept agent fell asleep, woke, asked or was answered (see
    /// SidebarView+Wakes), by workspace.
    var agentMoments: [String: AgentMoment] = [:]
    /// What the Lead's and the agents' characters showed a moment ago, by
    /// workspace, while the change plays (see SidebarView+Characters).
    var characterChanges: [String: CharacterChange] = [:]
    /// The characters the rows show, by workspace.
    var characterViews: [String: AgentCharacterView] = [:]
    /// The agents asleep on the line they share, as built: none has a row of its own.
    var groupedSleeperIDs: Set<String> = []
    var blinkTimer: Timer?
    /// Between two blinks; tests set it.
    var blinkPause: () -> TimeInterval = { .random(in: 2.6...6.4) }
    var archivedBumpAt: CFTimeInterval?
    weak var archivedCountLabel: NSTextField?

    /// When a task's row opens (`clock`), by workspace, while its birth
    /// plays: with a spring (see SidebarView+Birth).
    var rowOpensAt: [String: CFTimeInterval] = [:]
    /// The births the folded rail already plays (its icons outlive
    /// rebuilds, so each is added once).
    var railBirthsPlayed: Set<String> = []

    /// The clock the rows' movements are timed from; tests set it.
    var clock: () -> CFTimeInterval = { CACurrentMediaTime() }
    /// The wall clock the cards' ages read; tests set it.
    var wallClock: () -> Date = { Date() }

    /// For the stale-rows log (see SidebarView+StaleLog), on the `clock`:
    /// when the rows were last rebuilt, when an update last came, when
    /// the pointer last moved, pressed, scrolled or right-clicked on the
    /// sidebar.
    var lastRebuildAt: CFTimeInterval?
    var lastUpdateAt: CFTimeInterval?
    var lastPointerAt: CFTimeInterval?
    /// The pointer came back to the sidebar (`notePointer`): the gesture,
    /// and how long it had left the sidebar alone.
    var onPointerReturn: ((SidebarStaleLog.Trigger, CFTimeInterval?) -> Void)?

    /// When a row began to draw its turn end's check (`clock`), by
    /// workspace: its mark draws it for
    /// `SidebarWorkspaceCardRenderer.checkDuration`, across rebuilds.
    private(set) var turnEndNotedAt: [String: CFTimeInterval] = [:]
    /// The turn ends noted while their row still read "working", and when:
    /// Codex's closing output reads as work for a few seconds, and another
    /// agent of the task may work on. The check is owed for
    /// `turnEndGrace`, and draws if the row turns grey meanwhile.
    private(set) var owedTurnEnds: [String: CFTimeInterval] = [:]
    static let turnEndGrace: CFTimeInterval = 5

    /// The turns that just ended in these workspaces: each of their rows
    /// that shows the grey dot now draws its check, if rows may move. A
    /// row still at work is owed its check for a moment (`owedTurnEnds`).
    /// Nothing is kept for a row that says something else (a wait, a pull
    /// request's state), nor for the rail: a check never shows up late,
    /// and nothing is rebuilt for nothing.
    func noteTurnEnded(workspaceIDs: Set<String>) {
        let now = clock()
        turnEndNotedAt = turnEndNotedAt.filter { now - $0.value < SidebarWorkspaceCardRenderer.checkDuration }
        guard animates, isExpanded, !workspaceIDs.isEmpty else { return }
        var draws = false
        for row in lastInfos where workspaceIDs.contains(row.id) && showsTurnEnds(on: row) {
            switch row.rowSummary.mark {
            case let mark where SidebarWorkspaceCardRenderer.drawsTurnEnd(over: mark):
                turnEndNotedAt[row.id] = now
                draws = true
            case .working:
                owedTurnEnds[row.id] = now
            default:
                break
            }
        }
        if draws { rebuildContent() }
    }

    /// A row draws turn ends: a task's full row in the list, not hidden
    /// under a folded feature or Finished (see `SidebarWorkspaceCardRenderer.showsTurnEnds`).
    private func showsTurnEnds(on row: WorkspaceInfo) -> Bool {
        listsWorkspace(row) && SidebarWorkspaceCardRenderer.showsTurnEnds(row) && !isHiddenUnderFold(row)
    }

    /// At a refresh: a row that turned grey while its turn end was owed
    /// draws its check now, from the start. One that says something else
    /// by now, or that took too long, draws none.
    private func settleOwedTurnEnds() {
        guard !owedTurnEnds.isEmpty else { return }
        guard animates, isExpanded else {
            owedTurnEnds = [:]
            return
        }
        let now = clock()
        for (id, notedAt) in owedTurnEnds {
            let isInTime = now - notedAt < Self.turnEndGrace
            let row = lastInfos.first { $0.id == id }
            let mark = row.flatMap { showsTurnEnds(on: $0) ? $0.rowSummary.mark : nil }
            if mark == .working, isInTime { continue }
            owedTurnEnds[id] = nil
            if let mark, SidebarWorkspaceCardRenderer.drawsTurnEnd(over: mark), isInTime { turnEndNotedAt[id] = now }
        }
    }

    /// The rows move: a line of light under a working one, a check at a
    /// turn's end, the rail's breathing icons; false: states show steady.
    /// The shell decides (`NiruxShellView.agentLightsMayMove`): Reduce
    /// motion, the setting, a window nobody sees.
    var animates = true {
        didSet {
            guard animates != oldValue else { return }
            lastRenderSignature = renderSignature()
            rebuildContent()
        }
    }

    private func renderSignature() -> Int {
        var hasher = Hasher()
        hasher.combine(lastProfiles)
        hasher.combine(lastInfos)
        hasher.combine(isExpanded)
        hasher.combine(openBlockID)
        hasher.combine(isInactiveSectionCollapsed)
        hasher.combine(onboardingChecklist)
        // The rail draws no card.
        if isExpanded {
            hasher.combine(productWarnings)
            hasher.combine(catchUp)
            hasher.combine(plan)
            hasher.combine(featureFold)
            hasher.combine(doneYesterday)
            hasher.combine(showsDoneYesterday)
            hasher.combine(showsFinished)
            hasher.combine(leadLinesInIsland)
            hasher.combine(planComposer)
        }
        hasher.combine(animates)
        hasher.combine(navigation)
        let date = wallClock()
        for workspace in lastInfos {
            if let question = WorkspaceInfo.questionColumn(in: workspace.columns)?.missionQuestion {
                hasher.combine(question.waitAge(now: date))
            }
            if let lastActivityAt = workspace.lastActivityAt {
                hasher.combine(Self.cardAge(since: lastActivityAt, now: date))
            }
        }
        hasher.combine(bounds.width)
        hasher.combine(bounds.height)
        return hasher.finalize()
    }

    private var railFade: CALayer? {
        didSet { oldValue?.removeFromSuperlayer() }
    }

    /// The sidebar widens empty and the cards come in once it's wide.
    func fadeOutRail(
        afterCommit: @MainActor (CFTimeInterval, @escaping @MainActor () -> Void) -> Void = { ColumnState.afterCommit($0, $1) },
        completion: @escaping @MainActor () -> Void
    ) {
        guard animates, let layer, let bitmapRep = bitmapImageRepForCachingDisplay(in: bounds) else { return completion() }
        cacheDisplay(in: bounds, to: bitmapRep)

        let fadeLayer = CALayer()
        fadeLayer.frame = bounds
        fadeLayer.contents = bitmapRep.cgImage
        // The picture may leave out the sidebar's own colour (the window's,
        // behind the rail), which the cards' takes over at once.
        fadeLayer.backgroundColor = layer.backgroundColor
        railFade = fadeLayer
        layer.addSublayer(fadeLayer)

        // Hide the rail so it doesn't show behind the fade, nor come back
        // while the sidebar widens.
        isRailHidden = true
        rebuildContent()

        let anim = CABasicAnimation(keyPath: "opacity")
        anim.fromValue = 1.0
        anim.toValue = 0.0
        anim.duration = 0.15
        anim.fillMode = .forwards
        anim.isRemovedOnCompletion = false
        fadeLayer.add(anim, forKey: "fadeOut")
        afterCommit(anim.duration) { [weak self, weak fadeLayer] in
            guard let self, let fadeLayer, railFade === fadeLayer else { return }
            railFade = nil
            completion()
        }
    }

    var displayedWorkspaceInfos: [WorkspaceInfo] {
        var rows = lastInfos.filter { !$0.isInactive } + lastInfos.filter { $0.isInactive }
        if let openBlockID, let index = rows.firstIndex(where: { $0.id == openBlockID }) {
            rows[index].showsBlocker = true
        }
        return rows
    }

    /// The space's Lead, above the Tasks header (docs/design/spaces.md).
    var leadInfos: [WorkspaceInfo] {
        displayedWorkspaceInfos.filter { !$0.isInactive && $0.isLead }
    }

    /// The tasks kept as agents, under the Lead.
    var residentInfos: [WorkspaceInfo] {
        displayedWorkspaceInfos.filter { !$0.isInactive && $0.isResident }
    }

    /// The rows of Tasks, the pinned ones aside.
    var activeTaskInfos: [WorkspaceInfo] {
        displayedWorkspaceInfos.filter { !$0.isInactive && !$0.isPinned }
    }

    // MARK: - Click handling

    override func mouseDown(with event: NSEvent) {
        notePointer(.press)
        // Click areas are registered in the scrollable document view's
        // coordinate space, so we hit-test there (which automatically
        // accounts for the current scroll offset).
        let docLocation = contentDocumentView.convert(event.locationInWindow, from: nil)
        if Self.isLeftoverPress(clickCount: event.clickCount, at: event.timestamp, after: lastButtonActionAt) {
            return
        }

        // A double-click renames the row its first click landed on: that
        // click selected it, and the rows moved (the selected row is taller).
        if event.clickCount == 2, let first = lastRowPress, isShown(docLocation),
           event.timestamp - first.at <= NSEvent.doubleClickInterval {
            lastRowPress = nil
            onWorkspaceClicked?(first.workspaceIndex)
            onWorkspaceAction?(.rename, first.workspaceIndex)
            return
        }
        if let area = hitArea(at: docLocation) {
            // The catch-up card just came, went or changed: what is under
            // the pointer moved (see `catchUpChangedAt`).
            guard clock() - catchUpChangedAt >= Self.catchUpArming else { return }
            // Workspace rows don't click on mouseDown: run the drag
            // tracking loop, which decides between click and reorder.
            if case .workspace(let workspaceIndex) = area.region {
                if event.clickCount == 2 {
                    onWorkspaceClicked?(workspaceIndex)
                    onWorkspaceAction?(.rename, workspaceIndex)
                    return
                }
                lastRowPress = event.clickCount == 1 ? (workspaceIndex, event.timestamp) : nil
                if let dragged = planDragItem(at: area.region) {
                    trackPlanDrag(dragged.item, title: dragged.title, area: area, startPoint: docLocation)
                } else {
                    trackWorkspaceDrag(workspaceIndex: workspaceIndex, rowFrame: area.frame, startPoint: docLocation)
                }
                return
            }
            lastRowPress = nil
            if let dragged = planDragItem(at: area.region) {
                return trackPlanDrag(dragged.item, title: dragged.title, area: area, startPoint: docLocation)
            }
            if Self.armedButtonKey(for: area.region) != nil {
                trackApprovalClick(area.region, event: event)
                return
            }
            handleHit(area.region, event: event)
            return
        }
        super.mouseDown(with: event)
    }

    // MARK: - Hover handling

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInActiveApp],
            owner: self, userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        notePointer(.move)
        turnCharacters(to: event.locationInWindow)
        let point = contentDocumentView.convert(event.locationInWindow, from: nil)

        trackTaskPreview(at: point)

        // The checklist's buttons track their own hover and cursor.
        if isShown(point), let card = onboardingCardView, card.superview != nil, card.frame.contains(point) {
            clearHover()
            setHoverTarget(nil)
            if !card.hasButton(at: point) { NSCursor.arrow.set() }
            return
        }

        guard let area = hitArea(at: point) else {
            clearHover()
            setHoverTarget(nil)
            NSCursor.arrow.set()
            return
        }

        switch area.region {
        case .link(_, let label):
            // A card's link keeps its card lit (and its "⋯" shown).
            setHoverTarget(cardIndex(at: point).map { .workspaceCard($0) })
            NSCursor.pointingHand.set()
            if hoveredLabel !== label {
                clearHover()
                applyUnderline(to: label)
                hoveredLabel = label
            }
        case .spacePicker, .newTask, .planAdd, .archivedToggle, .product, .board, .knowledge, .history, .doneYesterday, .finishedToggle, .finishedClose, .featureFold,
             .planCompose:
            clearHover()
            setHoverTarget(Self.hoverTarget(of: area.region))
            NSCursor.pointingHand.set()
        case .planCheck:
            // A step's box in a card keeps its card lit.
            clearHover()
            setHoverTarget(cardIndex(at: point).map { .workspaceCard($0) })
            NSCursor.pointingHand.set()
        case .catchUp, .planStart:
            clearHover()
            setHoverTarget(nil)
            NSCursor.pointingHand.set()
        case .planLine:
            clearHover()
            setHoverTarget(nil)
            NSCursor.arrow.set()
        case .workspace(let workspaceIndex):
            clearHover()
            setHoverTarget(.workspaceCard(workspaceIndex))
            NSCursor.pointingHand.set()
        case .workspaceMenu(let workspaceIndex):
            clearHover()
            setHoverTarget(.menuBadge(workspaceIndex))
            NSCursor.pointingHand.set()
        case .column(let workspaceIndex, let columnIndex):
            clearHover()
            setHoverTarget(.columnRow(workspaceIndex: workspaceIndex, columnIndex: columnIndex))
            NSCursor.pointingHand.set()
        case .permissionDecision(let workspaceIndex, _, _, _), .agentResume(let workspaceIndex, _, _),
             .agentInterrupt(let workspaceIndex, _, _), .missionTypeNow(let workspaceIndex, _, _),
             .deferredAgentResume(let workspaceIndex, _, _), .turnAnswer(let workspaceIndex, _, _, _),
             .missionAnswer(let workspaceIndex, _, _, _), .contextOffer(let workspaceIndex, _, _, _),
             .budgetChoice(let workspaceIndex, _, _), .cloudAction(let workspaceIndex, _),
             .wakeOffer(let workspaceIndex, _), .handoffOffer(let workspaceIndex, _), .talkChoice(let workspaceIndex, _, _):
            clearHover()
            if let key = Self.armedButtonKey(for: area.region) {
                setHoverTarget(.approvalButton(workspaceIndex: workspaceIndex, key: key))
            }
            NSCursor.pointingHand.set()
        case .actionBlock(let workspaceIndex):
            clearHover()
            setHoverTarget(.workspaceCard(workspaceIndex))
            NSCursor.arrow.set()
        case .inert:
            clearHover()
            setHoverTarget(nil)
            NSCursor.arrow.set()
        }
    }

    /// The area under `point`, in the list's coordinates, where the list
    /// shows: over the title bar, document points still fall on rows
    /// scrolled out of view.
    func hitArea(at point: NSPoint) -> SidebarHitArea? {
        guard isShown(point) else { return nil }
        return hitAreas.first { $0.frame.contains(point) }
    }

    var visibleList: NSRect {
        var visible = contentScrollView.documentVisibleRect
        visible.size.height = max(0, visible.height - shortcuts.coveredHeight)
        return visible
    }

    func isShown(_ point: NSPoint) -> Bool { visibleList.contains(point) }

    private func handleHit(_ region: SidebarHitRegion, event: NSEvent) {
        switch region {
        case .spacePicker:
            showSpacePicker()
        case .newTask:
            newTaskPressed()
        case .planAdd:
            addToPlanPressed()
        case .archivedToggle:
            toggleInactiveSection()
        case .doneYesterday:
            toggleDoneYesterday()
        case .finishedToggle:
            toggleFinished()
        case .finishedClose:
            onCloseFinished?()
        case .featureFold(let id):
            toggleFeature(id)
        case .planStart(let id):
            onStartTaskFromLine?(id)
        case .planLine:
            break
        case .planCheck(let id):
            onCheckPlanLine?(id)
        case .planCompose(let featureID):
            compose(PlanComposer(kind: .toDo, featureID: featureID))
        case .product:
            lastButtonActionAt = event.timestamp
            onOpenProduct?()
        case .board:
            // A double-click's second press would focus the Board it opened.
            lastButtonActionAt = event.timestamp
            onOpenBoard?()
        case .knowledge:
            lastButtonActionAt = event.timestamp
            onOpenKnowledge?()
        case .history:
            lastButtonActionAt = event.timestamp
            onShowHistory?()
        case .catchUp(let action):
            // Its second press lands on what moved under the pointer.
            lastButtonActionAt = event.timestamp
            onCatchUpAction?(action)
        case .link(let url, let label):
            if let issue = LeadLaunchIssue.allCases.first(where: { url.hasPrefix(Self.leadRecoveryURL($0, workspaceID: "")) }) {
                let id = String(url.dropFirst(Self.leadRecoveryURL(issue, workspaceID: "").count))
                if let index = currentIndex(ofWorkspace: id) { onWorkspaceAction?(.recoverLead(.launchIssue(issue)), index) }
            } else if let answer = CloudAnswerLink.parse(url) {
                onPasteCloudAnswer?(answer)
            } else if let target = Self.missionQuestionTarget(url) {
                onMissionQuestionClicked?(target.workspaceIndex, target.columnIndex, label)
            } else if let target = Self.columnTarget(url, prefix: Self.startAgainActionPrefix) {
                onStartAgain?(target.workspaceIndex, target.columnIndex)
            } else if let target = Self.columnTarget(url, prefix: Self.showStartupActionPrefix) {
                onShowStartup?(target.workspaceIndex, target.columnIndex)
            } else if let workspaceIndex = Self.actionWorkspaceIndex(url, prefix: Self.diffActionPrefix) {
                onDiffStatsClicked?(workspaceIndex)
            } else if let workspaceIndex = Self.actionWorkspaceIndex(url, prefix: Self.cleanupActionPrefix) {
                onWorkspaceAction?(.cleanUpWorktree, workspaceIndex)
            } else if let workspaceIndex = Self.actionWorkspaceIndex(url, prefix: Self.seeChangesActionPrefix) {
                onWorkspaceAction?(.seeChanges, workspaceIndex)
            } else if url.hasPrefix(Self.leadReviewActionPrefix) {
                guard let menu = leadReviewMenu?(String(url.dropFirst(Self.leadReviewActionPrefix.count))) else { return }
                if menu.items.count == 1 {
                    menu.performActionForItem(at: 0)
                } else {
                    menu.popUp(positioning: nil, at: convert(event.locationInWindow, from: nil), in: self)
                }
            } else if let target = Self.resumeTarget(url) {
                onDeferredAgentResume?(target.workspaceIndex, target.columnIndex, target.columnID)
            } else if url.hasPrefix(Self.moveToFeatureActionPrefix) {
                featureMenu(moving: String(url.dropFirst(Self.moveToFeatureActionPrefix.count)))
                    .popUp(positioning: nil, at: convert(event.locationInWindow, from: nil), in: self)
            } else if url.hasPrefix(Self.blockPrefix) {
                lastButtonActionAt = event.timestamp
                toggleBlock(String(url.dropFirst(Self.blockPrefix.count)))
            } else if url.hasPrefix(Self.sessionPullsPrefix) {
                let id = String(url.dropFirst(Self.sessionPullsPrefix.count))
                openSessionPulls(id)
            } else if let workspaceID = Self.prFeedbackActionWorkspaceID(url) {
                prFeedbackMenu?(workspaceID)?.popUp(positioning: nil, at: convert(event.locationInWindow, from: nil), in: self)
            } else if let (workspaceIndex, url) = Self.openActionTarget(url),
                      case .web = TerminalLinkTarget.parse(url) {
                onWorkspaceURLClicked?(workspaceIndex, url)
            }
        case .column(let workspaceIndex, let columnIndex):
            onColumnClicked?(workspaceIndex, columnIndex)
        case .workspace(let workspaceIndex):
            onWorkspaceClicked?(workspaceIndex)
        case .workspaceMenu(let workspaceIndex):
            let point = convert(event.locationInWindow, from: nil)
            workspaceActionMenu(workspaceIndex: workspaceIndex, columnIndex: nil)
                .popUp(positioning: nil, at: point, in: self)
        case .permissionDecision, .agentResume, .agentInterrupt, .missionTypeNow, .deferredAgentResume, .turnAnswer, .missionAnswer,
             .contextOffer, .budgetChoice, .cloudAction, .wakeOffer, .handoffOffer, .talkChoice, .actionBlock, .inert:
            break // buttons go through trackApprovalClick; the block is inert
        }
    }

    /// Pops the space picker's menu up under the picker, left-aligned with
    /// it, as a pull-down does.
    func showSpacePicker() {
        guard let frame = hitAreas.first(where: { if case .spacePicker = $0.region { true } else { false } })?.frame
        else { return }
        spacePickerMenu().popUp(
            positioning: nil, at: NSPoint(x: frame.minX, y: frame.minY - Theme.Space.xs), in: contentDocumentView
        )
    }

    /// Posted when `lastProfiles` changes: the menu bar's Space menu
    /// (`SpaceListMenu`) follows, so ⌥⌘1…⌥⌘9 match the picker before that
    /// menu ever opens.
    static let spacesDidChangeNotification = Notification.Name("NiruxSidebarSpacesDidChange")

    /// Shared with the menu bar's Space › New Space…, which runs the same
    /// `onCreateProfile`.
    static let newSpaceTitle = "New Space…"

    override func menu(for event: NSEvent) -> NSMenu? {
        notePointer(.menu)
        // Right-click on the space picker mirrors its left-click menu —
        // every region that advertises a menu answers both buttons.
        let docLocation = contentDocumentView.convert(event.locationInWindow, from: nil)
        switch hitArea(at: docLocation)?.region {
        case .spacePicker?: return spacePickerMenu()
        case .planLine(let id)?, .planStart(let id)?, .featureFold(let id)?, .planCompose(let id)?: return planLineMenu(id)
        // A task's own step keeps its task's menu.
        case .planCheck(let id)? where cardIndex(at: docLocation) == nil: return planLineMenu(id)
        default: break
        }
        guard let target = menuTarget(at: event) else { return super.menu(for: event) }
        return workspaceActionMenu(workspaceIndex: target.workspaceIndex, columnIndex: target.columnIndex)
    }

    /// Per-workspace action menu, shared by right-click and the "⋯" button:
    /// what the workspace's state offers first (Review Branch, failed CI,
    /// Dismiss Question, Clean Up once merged), then New Sub-task… and
    /// Organize, then Rename,
    /// its context and Close (with Clean Up before it, not merged yet).
    /// `columnIndex` non-nil when invoked from a column row — adds the
    /// column-level actions on top.
    ///
    /// Its items act on the workspace it was built for, found by id when
    /// one is picked, and do nothing once it is gone: the store may change
    /// while the menu is open (a worktree arriving moves the cards below its
    /// task), and an index would then name another card, which Close
    /// Workspace would close.
    func workspaceActionMenu(workspaceIndex: Int, columnIndex: Int?) -> NSMenu {
        let workspace = lastInfos.first { $0.index == workspaceIndex }
        // The card shown; else (a workspace of another space) the store's.
        let workspaceID = workspace?.id ?? workspaceIDForIndex?(workspaceIndex)
        let act: (WorkspaceSidebarAction) -> Void = { [weak self] action in
            guard let self, let index = self.currentIndex(ofWorkspace: workspaceID) else { return }
            self.onWorkspaceAction?(action, index)
        }

        let menu = NSMenu()
        menu.autoenablesItems = false

        if let waiting = workspace?.waitingTask {
            menu.addClosureItem(title: "Start Now") { act(.startWaitingTask) }.isEnabled = waiting != .starting
            // Never kept before it starts: only a refusal comes.
            if case .refused(let reason)? = residentOffer?(workspaceIndex) { addRefusedPromotion(reason, to: menu) }
            menu.addClosureItem(title: "Close Workspace") { act(.close) }.isEnabled = waiting != .starting
            return menu
        }
        if let columnIndex {
            // The column too, by id: one closing meanwhile shifts the others.
            let columnInfo = workspace?.columns.first { $0.index == columnIndex }
            let columnID = columnInfo?.id
            let column = { [weak self] () -> (workspace: Int, column: Int)? in
                guard let self, let workspaceID, let columnID, let index = self.currentIndex(ofWorkspace: workspaceID),
                      let column = self.columnIndexForID?(workspaceID, columnID)
                else { return nil }
                return (index, column)
            }
            menu.addClosureItem(title: "Focus Column") { [weak self] in
                guard let target = column() else { return }
                self?.onColumnClicked?(target.workspace, target.column)
            }
            // Wording and ⌘W match the main menu's Column ▸ Close Column.
            let close = menu.addClosureItem(title: "Close Column", keyEquivalent: "w") { [weak self] in
                guard let target = column() else { return }
                self?.onWorkspaceAction?(.closeColumn(columnIndex: target.column), target.workspace)
            }
            close.isEnabled = (workspace?.columnCount ?? 0) > 1 && columnInfo?.isLeadTerminal != true
            if columnInfo?.isLeadTerminal == true { close.toolTip = NiruxShellView.leadStaysText }
            menu.addItem(.separator())
        }

        let cleanup = worktreeCleanupOffer?(workspaceIndex)
        // A kept agent is called an agent, and has a branch only once its folder is a repository.
        let isAgent = workspace?.isResident == true
        if !isAgent || workspace?.gitBranch != nil { menu.addClosureItem(title: "Review Branch") { act(.reviewBranch) } }
        menu.addClosureItem(title: "Session Pull Requests…") { act(.sessionPullRequests) }
        addCIFailureItems(to: menu, pullRequest: workspace?.prInfo, flakyReason: workspace?.ciFlakyReason, act: act)
        // The card's own Dismiss, for each question the row says: also
        // while its card has no buttons to put it next to.
        // From a column's own menu, that column's alone.
        let asked = (workspace?.columns ?? []).compactMap { column -> (column: UUID, at: TimeInterval)? in
            guard columnIndex == nil || column.index == columnIndex, let id = column.id, let at = column.questionAskedAt
            else { return nil }
            return (id, at)
        }
        if !asked.isEmpty {
            menu.addClosureItem(title: Self.dismissQuestionTitle) { [weak self] in
                for question in asked { self?.onQuestionDismissed?(question.column, question.at) }
            }
        }
        if cleanup == .suggested { addWorktreeCleanupItem(to: menu, act: act) }
        if workspace?.isLead != true, offersLocalMerge?(workspaceIndex) == true {
            menu.addClosureItem(title: NiruxShellView.keepTitle) { act(.keepInProject) }
            // Discarding cleans up: never where a kept agent works.
            if cleanup != nil { menu.addClosureItem(title: NiruxShellView.discardTitle) { act(.discardTask) } }
        }
        menu.addItem(.separator())
        // The Lead stays on top of its space, and in it.
        if workspace?.isLead != true {
            if offersTaskResume?(workspaceIndex) == true {
                menu.addClosureItem(title: "Resume with…") { act(.resumeWith) }
                if offersTaskEffort?(workspaceIndex) == true { menu.addItem(effortItem(current: taskEffort?(workspaceIndex), act: act)) }
            }
            switch cloudOffer?(workspaceIndex) {
            case .sendOnline?: menu.addClosureItem(title: Self.sendOnlineTitle) { act(.sendOnline) }
            case .resumeHere?: menu.addClosureItem(title: Self.resumeHereTitle) { act(.resumeHere) }
            default: break
            }
            if offersLeadPromotion?(workspaceIndex) == true {
                menu.addClosureItem(title: NiruxShellView.promoteToLeadTitle) { act(.promoteToLead) }
            }
            let resident = residentOffer?(workspaceIndex)
            switch resident {
            case .promote?:
                menu.addClosureItem(title: NiruxShellView.promoteToAgentTitle) { act(.promoteToResident) }
            case .refused(let reason)?:
                addRefusedPromotion(reason, to: menu)
            case .demote?:
                menu.addClosureItem(title: NiruxShellView.whatItKnowsTitle) { act(.whatItKnows) }
                if workspace?.watch == nil {
                    menu.addClosureItem(title: NiruxShellView.keepAnEyeTitle) { act(.keepAnEye) }
                } else {
                    menu.addClosureItem(title: NiruxShellView.stopKeepingAnEyeTitle) { act(.stopKeepingAnEye) }
                }
            case nil:
                break
            }
            if workspace?.wake != nil { menu.addClosureItem(title: NiruxShellView.wakeNowTitle) { act(.wakeNow) } }
            if workspace?.hasOwnWake == true { menu.addClosureItem(title: NiruxShellView.cancelWakeTitle) { act(.cancelWake) } }
            if let talk = workspace?.talk {
                menu.addClosureItem(title: NiruxShellView.withdrawQuestionTitle(to: talk.answerer)) { act(.withdrawQuestion(talk.questionID)) }
            }
            if let workspace, resident == .demote {
                for allowed in workspace.allowedAsks {
                    let asker = NiruxURLRequest.displaySafe(workspace.title, limit: 40)
                    menu.addClosureItem(title: NiruxShellView.stopLettingAskTitle(asker, allowed.name)) { act(.stopLettingAsk(allowed.id)) }
                }
            }
            if resident == .demote {
                menu.addClosureItem(title: NiruxShellView.demoteToTaskTitle) { act(.demoteResident) }
            }
            if offersSubtask?(workspaceIndex) == true {
                menu.addClosureItem(title: Self.newSubtaskTitle) { act(.newSubtask) }
            }
            menu.addItem(organizeItem(workspaceIndex: workspaceIndex, workspace: workspace, act: act))
            menu.addItem(.separator())
        }
        menu.addClosureItem(title: isAgent ? Self.renameAgentTitle : "Rename Workspace") { act(.rename) }
        menu.addClosureItem(title: Self.contextTitle) { act(.editContext) }
        menu.addClosureItem(title: Self.addRuleTitle) { act(.addRuleToBrief) }
        // Apart, so a click aimed at the context doesn't close the workspace.
        menu.addItem(.separator())
        if cleanup == .available { addWorktreeCleanupItem(to: menu, act: act) }
        if workspace?.isLead == true {
            if workspace?.leadLaunchIssue == .olderOptions {
                menu.addClosureItem(title: "Relaunch with New Options…") { act(.recoverLead(.launchIssue(.olderOptions))) }
            } else if workspace?.offersAntigravityRelaunch == true {
                menu.addClosureItem(title: "Relaunch with Current Options…") { act(.recoverLead(.relaunchAntigravity)) }
            }
            menu.addClosureItem(title: NiruxShellView.restartLeadTitle) { act(.restartLead) }
            menu.addClosureItem(title: Self.turnOffLeadTitle) { act(.turnOffLead) }
        } else {
            menu.addClosureItem(title: isAgent ? Self.closeAgentTitle : "Close Workspace") { act(.close) }
                .isEnabled = WorkspaceClosePolicy.canClose(totalWorkspaceCount: totalWorkspaceCount)
        }
        return menu
    }

    static let renameAgentTitle = "Rename…"
    static let closeAgentTitle = "Close Agent…"

    /// Where the workspace a menu was built for is now (`workspaceIndexForID`);
    /// nil once it is gone, or when it can't be told: never another card.
    private func currentIndex(ofWorkspace id: String?) -> Int? {
        id.flatMap { workspaceIndexForID?($0) }
    }

    static let contextTitle = "Edit Context…"
    static let newSubtaskTitle = "New Sub-task…"
    static let sendOnlineTitle = "Send Online…"
    static let resumeHereTitle = "Resume Here"
    static let turnOffLeadTitle = "Turn Off Lead…"
    static let addRuleTitle = "Add Rule to Brief…"
    static let dismissQuestionTitle = "Dismiss Question"
    static let keepInTasksTitle = "Keep in Tasks"

    /// "Move Out of “<task>”": a sub-task becomes a task of its own.
    static func moveOutTitle(parentTitle: String) -> String {
        "Move Out of “\(parentTitle)”"
    }

    /// The card's moves: up, down, out from under its task, to another
    /// space, to Archived and back.
    private func organizeItem(
        workspaceIndex: Int, workspace: WorkspaceInfo?, act: @escaping (WorkspaceSidebarAction) -> Void
    ) -> NSMenuItem {
        let submenu = NSMenu()
        submenu.addClosureItem(title: "Move Up") { act(.moveUp) }
        submenu.addClosureItem(title: "Move Down") { act(.moveDown) }
        if let parentTitle = workspace?.parentTitle {
            submenu.addClosureItem(title: Self.moveOutTitle(parentTitle: parentTitle)) { act(.moveOutOfParent) }
        }
        if let item = moveToSpaceItem(workspaceIndex: workspaceIndex) { submenu.addItem(item) }
        submenu.addItem(.separator())
        // Never archived; a closing one has no offer, but its row says.
        let isKept = workspace?.isResident ?? (residentOffer?(workspaceIndex) == .demote)
        if let workspace, finishedIDs.contains(workspace.id) {
            submenu.addClosureItem(title: Self.keepInTasksTitle) { act(.keepInTasks) }
        }
        if workspace?.isInactive == true {
            submenu.addClosureItem(title: "Unarchive") { act(.markActive) }
        } else if !isKept {
            submenu.addClosureItem(title: "Archive") { act(.markInactive) }
        }
        let item = NSMenuItem(title: "Organize", action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    /// Promote to Agent… dimmed, saying why.
    private func addRefusedPromotion(_ reason: String, to menu: NSMenu) {
        let item = menu.addClosureItem(title: NiruxShellView.promoteToAgentTitle) {}
        item.isEnabled = false
        item.toolTip = reason
    }

    /// Workspace count across every space — the sidebar only lists the
    /// active space's workspaces, but `closeWorkspace` guards on the global
    /// count, so the Close item must too.
    private var totalWorkspaceCount: Int {
        let profileTotal = lastProfiles.reduce(0) { $0 + $1.workspaceCount }
        return max(profileTotal, lastInfos.count)
    }

    private struct MenuTarget {
        let workspaceIndex: Int
        let columnIndex: Int?
    }

    private func menuTarget(at event: NSEvent) -> MenuTarget? {
        let docLocation = contentDocumentView.convert(event.locationInWindow, from: nil)
        guard isShown(docLocation) else { return nil }
        for area in hitAreas where area.frame.contains(docLocation) {
            switch area.region {
            case .column(let workspaceIndex, let columnIndex),
                 .permissionDecision(let workspaceIndex, let columnIndex, _, _),
                 .agentResume(let workspaceIndex, let columnIndex, _),
                 .agentInterrupt(let workspaceIndex, let columnIndex, _),
                 .missionTypeNow(let workspaceIndex, let columnIndex, _),
                 .deferredAgentResume(let workspaceIndex, let columnIndex, _),
                 .turnAnswer(let workspaceIndex, let columnIndex, _, _),
                 .missionAnswer(let workspaceIndex, let columnIndex, _, _),
                 .contextOffer(let workspaceIndex, let columnIndex, _, _):
                return MenuTarget(workspaceIndex: workspaceIndex, columnIndex: columnIndex)
            case .workspace(let workspaceIndex), .workspaceMenu(let workspaceIndex),
                 .actionBlock(let workspaceIndex), .budgetChoice(let workspaceIndex, _, _), .cloudAction(let workspaceIndex, _),
                 .wakeOffer(let workspaceIndex, _), .handoffOffer(let workspaceIndex, _), .talkChoice(let workspaceIndex, _, _):
                return MenuTarget(workspaceIndex: workspaceIndex, columnIndex: nil)
            case .spacePicker, .newTask, .planAdd, .archivedToggle, .product, .board, .knowledge, .history, .doneYesterday, .finishedToggle, .finishedClose, .inert,
                 .link, .catchUp,
                 .featureFold, .planStart,
                 .planCheck, .planCompose, .planLine:
                continue
            }
        }
        return nil
    }

    override func mouseExited(with event: NSEvent) {
        turnCharacters(to: nil)
        if isExpanded, let id = taskPreview.workspaceID { taskPreview.leave(id) }
        clearHover()
        setHoverTarget(nil)
    }

    /// Under the text only, not under a link's icons.
    /// Under the link's words when only some are ("Merged · Clean up":
    /// the accent ones), else under all the text.
    private func applyUnderline(to label: NSTextField) {
        let attr = NSMutableAttributedString(attributedString: label.attributedStringValue)
        let whole = NSRange(location: 0, length: attr.length)
        var linkRanges: [NSRange] = []
        attr.enumerateAttribute(.foregroundColor, in: whole) { color, range, _ in
            if (color as? NSColor) == Theme.SidebarColor.accent { linkRanges.append(range) }
        }
        if linkRanges.isEmpty || linkRanges == [whole] {
            attr.enumerateAttribute(.attachment, in: whole) { attachment, range, _ in
                guard attachment == nil else { return }
                linkRanges.append(range)
            }
        }
        for range in linkRanges {
            attr.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: range)
        }
        label.attributedStringValue = attr
    }

    private func clearHover() {
        guard hoveredLabel != nil else { return }
        dropLinkUnderline()
        NSCursor.arrow.set()
    }

    /// The link under the pointer loses its underline; the cursor stays.
    func dropLinkUnderline() {
        guard let label = hoveredLabel else { return }
        let attr = NSMutableAttributedString(attributedString: label.attributedStringValue)
        attr.removeAttribute(.underlineStyle, range: NSRange(location: 0, length: attr.length))
        label.attributedStringValue = attr
        hoveredLabel = nil
    }

    static func leadRecoveryURL(_ issue: LeadLaunchIssue, workspaceID: String) -> String {
        "action:lead-\(issue.rawValue):\(workspaceID)"
    }

    private static let diffActionPrefix = "action:diff:"
    private static let cleanupActionPrefix = "action:cleanup:"
    private static let seeChangesActionPrefix = "action:see-changes:"
    private static let missionQuestionActionPrefix = "action:mission-question:"
    private static let leadReviewActionPrefix = "action:lead-review:"

    /// The Lead row's "3 bricks proposed · Review", for its space.
    static func leadReviewActionURL(spaceID: String) -> String {
        leadReviewActionPrefix + spaceID
    }

    private static let moveToFeatureActionPrefix = "action:move-to-feature:"

    /// The card's "In no feature · Move to…": a menu of the day plan's features.
    static func moveToFeatureActionURL(workspaceID: String) -> String {
        moveToFeatureActionPrefix + workspaceID
    }

    /// The card's "Asking …" / "Needs you · a question" row.
    static func missionQuestionActionURL(workspaceIndex: Int, columnIndex: Int) -> String {
        missionQuestionActionPrefix + "\(workspaceIndex):\(columnIndex)"
    }

    private static func missionQuestionTarget(_ value: String) -> (workspaceIndex: Int, columnIndex: Int)? {
        columnTarget(value, prefix: missionQuestionActionPrefix)
    }

    private static let startAgainActionPrefix = "action:start-again:"

    /// A row's "… didn't start · Start again".
    static func startAgainActionURL(workspaceIndex: Int, columnIndex: Int) -> String {
        startAgainActionPrefix + "\(workspaceIndex):\(columnIndex)"
    }

    private static let showStartupActionPrefix = "action:show-startup:"

    /// A row's "… waits on your shell's startup · Show".
    static func showStartupActionURL(workspaceIndex: Int, columnIndex: Int) -> String {
        showStartupActionPrefix + "\(workspaceIndex):\(columnIndex)"
    }

    private static func columnTarget(_ value: String, prefix: String) -> (workspaceIndex: Int, columnIndex: Int)? {
        guard value.hasPrefix(prefix) else { return nil }
        let parts = value.dropFirst(prefix.count).split(separator: ":")
        guard parts.count == 2, let workspaceIndex = Int(parts[0]), let columnIndex = Int(parts[1]) else { return nil }
        return (workspaceIndex, columnIndex)
    }

    private static let resumeActionPrefix = "action:resume:"

    /// A row's "Paused · Resume": starts the restored agent of that column
    /// without switching rows.
    static func resumeActionURL(workspaceIndex: Int, columnIndex: Int, columnID: UUID) -> String {
        resumeActionPrefix + "\(workspaceIndex):\(columnIndex):\(columnID.uuidString)"
    }

    private static func resumeTarget(_ value: String) -> (workspaceIndex: Int, columnIndex: Int, columnID: UUID)? {
        guard value.hasPrefix(resumeActionPrefix) else { return nil }
        let parts = value.dropFirst(resumeActionPrefix.count).split(separator: ":")
        guard parts.count == 3, let workspaceIndex = Int(parts[0]), let columnIndex = Int(parts[1]),
              let columnID = UUID(uuidString: String(parts[2])) else { return nil }
        return (workspaceIndex, columnIndex, columnID)
    }

    static func diffActionURL(workspaceIndex: Int) -> String {
        diffActionPrefix + String(workspaceIndex)
    }

    /// The card's "Clean up", shown next to a merged pull request.
    static func cleanupActionURL(workspaceIndex: Int) -> String {
        cleanupActionPrefix + String(workspaceIndex)
    }

    /// A finished turn's "Done · See changes".
    static func seeChangesActionURL(workspaceIndex: Int) -> String {
        seeChangesActionPrefix + String(workspaceIndex)
    }

    func openSessionPulls(_ id: String) {
        if let index = currentIndex(ofWorkspace: id) { onWorkspaceAction?(.sessionPullRequests, index) }
    }

    static let blockPrefix = "action:show-block:"
    static let sessionPullsPrefix = "action:session-pulls:"

    static func prFeedbackActionURL(workspaceID: String) -> String {
        "action:pr-feedback:\(workspaceID)"
    }

    /// Opens `url` in a browser column of the card's workspace.
    static func openActionURL(workspaceIndex: Int, url: String) -> String {
        "action:open:\(workspaceIndex):\(url)"
    }

    private static func actionWorkspaceIndex(_ value: String, prefix: String) -> Int? {
        guard value.hasPrefix(prefix) else { return nil }
        return Int(value.dropFirst(prefix.count))
    }

    private static func prFeedbackActionWorkspaceID(_ value: String) -> String? {
        let prefix = "action:pr-feedback:"
        guard value.hasPrefix(prefix) else { return nil }
        return String(value.dropFirst(prefix.count))
    }

    private static func openActionTarget(_ value: String) -> (Int, String)? {
        let prefix = "action:open:"
        guard value.hasPrefix(prefix) else { return nil }
        let rest = value.dropFirst(prefix.count)
        guard let colon = rest.firstIndex(of: ":"), let workspaceIndex = Int(rest[..<colon]) else { return nil }
        return (workspaceIndex, String(rest[rest.index(after: colon)...]))
    }
}

// MARK: - Archived list

extension SidebarView {
    /// Whether the sidebar lists a workspace. The folded archived list
    /// still lists the archived workspace on screen, alone, until the user
    /// moves to another one, and those whose agent waits on the user or
    /// broke (`asksUser`) — the list itself stays folded.
    func listsWorkspace(isInactive: Bool, isActive: Bool, asksUser: Bool = false) -> Bool {
        !isInactive || isActive || asksUser || !isInactiveSectionCollapsed
    }

    func listsWorkspace(_ workspace: WorkspaceInfo) -> Bool {
        listsWorkspace(isInactive: workspace.isInactive, isActive: workspace.isActive, asksUser: workspace.asksUser)
    }

    var hasInactiveWorkspaces: Bool { lastInfos.contains(where: \.isInactive) }

    /// The Archived row's hit area, in document coordinates.
    var inactiveSectionHeaderFrame: NSRect? {
        hitAreas.first { if case .archivedToggle = $0.region { true } else { false } }?.frame
    }

    /// The rail's archived tasks, or Show Archived while the sidebar is
    /// folded: the list unfolded, its header brought into view as soon as
    /// the cards are in. No-op without an archived task.
    func showInactiveSection() {
        guard hasInactiveWorkspaces else { return }
        guard isExpanded else {
            if !revealsInactiveSectionOnNextBuild { inactiveSectionOpenedForUnfold = isInactiveSectionCollapsed }
            isInactiveSectionCollapsed = false
            revealsInactiveSectionOnNextBuild = true
            lastRenderSignature = nil
            return
        }
        if isInactiveSectionCollapsed {
            toggleInactiveSection()
        } else if let header = inactiveSectionHeaderFrame {
            contentDocumentView.scrollToVisible(header)
        }
    }

    /// A day plan feature opens, folding the open one, or folds (SidebarView+Plan).
    func toggleFeature(_ id: String) {
        featureFold = FeatureFold(open: openFeatureID == id ? nil : id, onScreen: onScreenTaskID)
        renderNow()
    }

    /// Rebuilds at once, for a change made here (a fold, the plan's field).
    func renderNow() {
        lastRenderSignature = nil
        rebuildContent()
        lastRenderSignature = renderSignature()
    }

    /// No-op without an inactive workspace: an unfold nobody sees would
    /// show up later, when one is parked.
    func toggleInactiveSection() {
        guard hasInactiveWorkspaces else { return }
        isInactiveSectionCollapsed.toggle()
        lastRenderSignature = nil
        // Mid-drag the rebuild is deferred to the drag's end.
        guard !isDraggingRow else {
            rebuildContent()
            return
        }
        // Keep the toggle under the pointer for the next click. The
        // Archived row sits at the bottom with its list growing above it:
        // it keeps its distance to the bottom, which the rebuild's own
        // anchor (the top, or the topmost row) would give up.
        let clip = contentScrollView.contentView
        let originFromBottom = clip.bounds.origin.y
        rebuildContent()
        let highestOrigin = max(0, contentDocumentView.frame.height - clip.bounds.height)
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: min(max(0, originFromBottom), highestOrigin)))
        contentScrollView.reflectScrolledClipView(clip)
        // From the menu or ⌘P the header may be out of view.
        if let header = inactiveSectionHeaderFrame { contentDocumentView.scrollToVisible(header) }
        // The rebuild read the pointer before the rows moved under it.
        setHoverTarget(nil)
        refreshHoverTargetFromMouse()
        lastRenderSignature = renderSignature()
    }
}
