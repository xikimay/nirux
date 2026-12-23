import AppKit

struct ColumnInfo: Hashable {
    let index: Int
    let processName: String?
    var agentLabel: String?
    let abbreviatedCwd: String?
    let isFocused: Bool
    let isWebView: Bool
    let webTitle: String?
    let terminalTitle: String?
    let agentStatus: AgentStatus
    let isEditor: Bool
    let editorFileName: String?
    var isPlanning = false
    var isProjectBoard = false
    var isBranchReview = false
    /// Active editor tab has unsaved changes — rendered as a dirty dot
    /// next to the file name.
    var editorIsDirty: Bool = false
    /// Elapsed time in the agent's current turn — shown for working agents
    /// ("· 12m"). Nil for non-terminal columns / between turns.
    var agentElapsedSeconds: TimeInterval?
    /// Why the agent waits on the user (set with `.needsAttention`).
    var attentionReason: AgentAttentionReason?
    /// A permission request the sidebar can answer (Allow / Deny).
    var permissionApproval: SidebarPermissionApproval?
    /// The dialog the agent in front shows while it doesn't work, whatever
    /// its status: focusing the column, or the app, clears the attention,
    /// not the dialog (`AgentStatusMachine.visibleDialog`).
    var openDialog: AgentAttentionReason?
    /// An agent that won't go on by itself, whatever the status says.
    var stuck: SidebarStuckState?
    /// A restored agent that hasn't resumed yet.
    var deferredAgent: SidebarDeferredAgent?
    /// A Mission question this column's agent waits on.
    var missionQuestion: SidebarMissionQuestion?
    /// The agent may be going in circles in its turn in flight
    /// (`AgentCirclingHint`), which the row says while it works; nil with
    /// the hint turned off in Settings.
    var circling: AgentCirclingHint?
    /// How long its agy at work has said nothing, as shown ("25m"), past
    /// `AgentProgramStatus.quietNotice`.
    var quietFor: String?
    /// The question this column's Claude ended its turn on, while it waits
    /// at a quiet prompt: Yes / No / Reply… answer it from the card.
    var turnQuestion: SidebarTurnQuestion?
    /// When the question that stands in this column was asked, whether or
    /// not its card can take an answer now (subagents at work hide the
    /// buttons): what "Dismiss Question" puts aside.
    var questionAskedAt: TimeInterval?
    /// What the question dialog on screen asks and offers (Claude's
    /// AskUserQuestion): the row shows it, the terminal takes the answers.
    var dialog: AgentDialog?
    /// Mission messages that wait too long for this agent's prompt.
    var waitingMessages: SidebarWaitingMessages?
    /// The column's identity (`ColumnState.id`): a menu's items find it by it.
    var id: UUID?
    /// The Lead's Claude column (`WorkspaceState.leadTerminal`), which
    /// closes only with the Lead.
    var isLeadTerminal = false
    /// Its Claude session at rest costs to go on with: Compact / Fresh start.
    var contextOffer: ContextOffer?

    /// At its prompt, asking nothing: no turn, dialog, permission prompt,
    /// question or failed turn.
    var isAtRest: Bool {
        agentStatus == .idle && permissionApproval == nil && openDialog == nil && turnQuestion == nil && stuck == nil
    }

    /// Hashable is hand-written to compare `agentElapsedSeconds` at the
    /// granularity it's *displayed* ("12m" via shortDuration), not raw
    /// seconds: the sidebar's render-signature gate would otherwise see a
    /// change on every 2s heartbeat while an agent merely gets older. The
    /// terminal title, which the row doesn't show, is left out: a working
    /// agent's spinner retitles its column 4 times a second. The cwd counts:
    /// a row without a branch shows it.
    /// Nothing in the first minute: a time in seconds would rebuild the
    /// sidebar (and drop its tooltips) every heartbeat.
    var elapsedDisplay: String? {
        guard agentStatus == .working, let agentElapsedSeconds, agentElapsedSeconds >= 60 else { return nil }
        return agentElapsedSeconds.shortDuration
    }

    static func == (lhs: ColumnInfo, rhs: ColumnInfo) -> Bool {
        lhs.index == rhs.index
            && lhs.processName == rhs.processName
            && lhs.agentLabel == rhs.agentLabel
            && lhs.abbreviatedCwd == rhs.abbreviatedCwd
            && lhs.isFocused == rhs.isFocused
            && lhs.isWebView == rhs.isWebView
            && lhs.webTitle == rhs.webTitle
            && lhs.agentStatus == rhs.agentStatus
            && lhs.isEditor == rhs.isEditor
            && lhs.editorFileName == rhs.editorFileName
            && lhs.isPlanning == rhs.isPlanning
            && lhs.isProjectBoard == rhs.isProjectBoard
            && lhs.isBranchReview == rhs.isBranchReview
            && lhs.editorIsDirty == rhs.editorIsDirty
            && lhs.elapsedDisplay == rhs.elapsedDisplay
            && lhs.attentionReason == rhs.attentionReason
            && lhs.permissionApproval == rhs.permissionApproval
            && lhs.openDialog == rhs.openDialog
            && lhs.stuck == rhs.stuck
            && lhs.deferredAgent == rhs.deferredAgent
            && lhs.missionQuestion == rhs.missionQuestion
            && lhs.turnQuestion == rhs.turnQuestion
            && lhs.questionAskedAt == rhs.questionAskedAt
            && lhs.dialog == rhs.dialog
            && lhs.circling == rhs.circling
            && lhs.quietFor == rhs.quietFor
            && lhs.waitingMessages == rhs.waitingMessages
            && lhs.isLeadTerminal == rhs.isLeadTerminal
            && lhs.contextOffer == rhs.contextOffer
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(index)
        hasher.combine(processName)
        hasher.combine(agentLabel)
        hasher.combine(abbreviatedCwd)
        hasher.combine(isFocused)
        hasher.combine(isWebView)
        hasher.combine(webTitle)
        hasher.combine(agentStatus)
        hasher.combine(isEditor)
        hasher.combine(editorFileName)
        hasher.combine(isPlanning)
        hasher.combine(isProjectBoard)
        hasher.combine(isBranchReview)
        hasher.combine(editorIsDirty)
        hasher.combine(elapsedDisplay)
        hasher.combine(attentionReason)
        hasher.combine(permissionApproval)
        hasher.combine(openDialog)
        hasher.combine(stuck)
        hasher.combine(deferredAgent)
        hasher.combine(missionQuestion)
        hasher.combine(turnQuestion)
        hasher.combine(questionAskedAt)
        hasher.combine(dialog)
        hasher.combine(circling)
        hasher.combine(quietFor)
        hasher.combine(waitingMessages)
        hasher.combine(isLeadTerminal)
        hasher.combine(contextOffer)
    }
}

/// A question a Mission child asked and nobody answered yet: "Asking
/// <parent>" in grey while the parent may answer, amber once it waits on
/// the user (`handOff`). Either way a click opens the reply popover.
struct SidebarMissionQuestion: Hashable {
    /// Why the question now waits on the user.
    enum HandOff: Hashable {
        case parentClosed
        case parentUnavailable
        /// The parent’s agent took no prompt since it started, and doesn't
        /// say it sits at its prompt.
        case parentNotAtPrompt
        /// The parent’s agent restarted after it took the question.
        case parentRestarted
        /// The parent took the question and ended its turn without `reply`.
        case parentDidNotAnswer
        /// Nobody answered within the stuck-agent threshold.
        case unanswered(minutes: Int)
        /// The parent, a space's Lead or a task's agent, handed it over
        /// (`ask_user`), saying why.
        case handedOver(why: String)
    }

    /// What the parent's column runs now.
    enum Parent {
        /// No workspace or column any more.
        case closed
        /// Anything but an interactive launchable agent in front, or no terminal yet
        /// (a restored agent that hasn't resumed).
        case unavailable
        /// Its agent, whose hooks report, took no prompt since it started
        /// (resumed at a relaunch, say) and doesn't say it sits at its
        /// prompt, so Nirux types nothing into it: a screen no hook reports
        /// may be up (see `AgentStatusMachine.sitsAtFirstPrompt`).
        case notAtPrompt
        /// Its agent started after the question was typed into it: the
        /// one that took it is gone, and a question is typed once.
        case restartedSinceTyped
        /// Its agent took the question and ended its turn, no answer.
        case stoppedWithoutAnswer
        case available
    }

    let questionID: String
    let parentTitle: String
    /// The question, or the answer once `isAnswered`.
    let text: String
    let handOff: HandOff?
    /// Answered, the answer not typed into the child's prompt yet: a
    /// `claude` restarted since takes it once it took a prompt or says it
    /// sits at its first one.
    /// `parentTitle` then names who answered ("you" for the user).
    var isAnswered = false
    /// When the child asked (epoch seconds): its place in ⌘J's queue and
    /// the inbox once handed to the user.
    var askedAt: TimeInterval = 0
    func waitAge(now: Date = Date()) -> String? {
        guard askedAt > 0, handOff == nil, !isAnswered else { return nil }
        return SidebarView.cardAge(since: askedAt, now: now)
    }

    /// What blocks the child, and the answer it recommends (what it needs,
    /// for an access question): see `MissionEvent`.
    var kind: MissionEvent.QuestionKind?
    var recommendation: String?

    /// What Accept sends as the user's answer; nil: no Accept.
    var acceptableRecommendation: String? { MissionEvent.acceptable(recommendation, of: kind) }

    /// "Recommended" or, for an access question, "Needed": the
    /// recommendation's heading.
    var recommendationTitle: String { kind == .access ? "Needed" : "Recommended" }

    /// The recommendation on one line under its heading, for a notification
    /// or a tooltip; nil without one.
    var recommendationLine: String? {
        recommendation.map { "\(recommendationTitle): \($0)" }
    }

    /// The kind's name over the question in the popover; nil for none, or
    /// one this build doesn't know.
    var kindTitle: String? {
        switch kind {
        case .decision?: "Decision"
        case .access?: "Access"
        case .specMismatch?: "Spec mismatch"
        default: nil
        }
    }

    /// Whether a question asked at `askedAt` now waits on the user: at once
    /// when its parent can't take it, else once nobody answered within
    /// `threshold`.
    static func handOff(
        parent: Parent, askedAt: TimeInterval, threshold: TimeInterval, now: TimeInterval
    ) -> HandOff? {
        switch parent {
        case .closed: return .parentClosed
        case .unavailable: return .parentUnavailable
        case .notAtPrompt: return .parentNotAtPrompt
        case .restartedSinceTyped: return .parentRestarted
        case .stoppedWithoutAnswer: return .parentDidNotAnswer
        case .available:
            guard now - askedAt >= threshold else { return nil }
            return .unanswered(minutes: Int(threshold / 60))
        }
    }

    /// What its task's row says once it waits on the user: the question
    /// itself, on the status line and on the card's.
    var needsYouLine: String { "Needs you · \(needsYouDetail)" }

    /// The question, cleaned, on that line.
    var needsYouDetail: String { AgentText.clean(text, maxLength: 300) ?? "a question" }

    /// The popover's line under the question.
    var explanation: String {
        switch handOff {
        case .parentClosed: return "“\(parentTitle)” closed. Answer here."
        case .parentUnavailable: return "“\(parentTitle)” has no supported agent running. Answer here."
        case .parentNotAtPrompt:
            return "Can’t reach “\(parentTitle)” yet. You can answer here."
        case .parentRestarted:
            return "“\(parentTitle)” restarted after receiving the question. Answer here."
        case .parentDidNotAnswer: return "“\(parentTitle)” ended its turn without answering. Answer here."
        case .unanswered(let minutes):
            return "No answer from “\(parentTitle)” in \(minutes) minutes. You can reply."
        case .handedOver(let why):
            return "“\(parentTitle)” passed this one to you: \(why)"
        case nil: return "Waiting for “\(parentTitle)”. You can answer instead."
        }
    }
}

/// What a column row shows of a restored agent that hasn't resumed yet
/// (see `DeferredAgentLaunch`). `columnID` tells a Resume click aimed at
/// it from one that lands on another column after a rebuild.
struct SidebarDeferredAgent: Hashable {
    let agent: CodingAgent
    let summary: String
    let columnID: UUID
    /// `DeferredAgentLaunch.asked`.
    var asked: String? = nil
    /// A Codex opened by a link: only its Resume, which asks its launch mode, starts it.
    var choosesMode = false
    /// `DeferredAgentLaunch.goesOn`: showing its column doesn't resume it.
    var goesOn = false

    var tooltip: String {
        "Not resumed yet: \(summary). Resume starts it here" + (goesOn ? "." : "; showing its column does too.")
    }
}

/// A permission request answerable from the sidebar (see
/// `PermissionApproval`).
struct SidebarPermissionApproval: Hashable {
    let requestID: String
    let toolName: String
    /// Exactly what the call does, as the receiver checked it.
    let text: String
    /// Buttons, the decision on its way, or its failure.
    let display: PermissionApprovalTicket.Display

    init?(_ request: AgentPermissionRequest, now: TimeInterval) {
        guard let ticket = request.approval, let toolName = request.toolName,
              let display = ticket.display(now: now) else { return nil }
        requestID = ticket.requestID
        self.toolName = toolName
        text = ticket.text
        self.display = display
    }
}

/// A kept agent's wake on its row (`AgentWake.line`).
struct SidebarWake: Hashable {
    let state: AgentWake.State
    let line: String
    /// Asleep until then: the day its line says ("Dec 12"), and the moment.
    var when: String?
    var at: TimeInterval = 0
}

/// A kept agent's open question to another (`WorkspaceState.asking`), on its row.
struct SidebarTalk: Hashable {
    let questionID: String
    /// The agent asked, by its name now.
    let answerer: String
    /// `AgentQuestion.line`.
    let line: String
    /// Waits for the user's first Allow between the two.
    var consent: SidebarTalkConsent?
}

/// The card of a kept agent's first question to another: what goes, and
/// what Allow lets go next time, over Not Now and Allow.
struct SidebarTalkConsent: Hashable {
    let questionID: String
    let asker: String
    let answerer: String
    let subject: String
    /// Its fields as the prompt says them; nil: the subject alone.
    let fields: String?
}

/// An agent a kept agent asks without the user's say: Stop Letting… takes it back.
struct SidebarAllowedAsk: Hashable {
    let id: String
    let name: String
}

/// A kept agent's last wake on its row (`AgentLast.line`).
struct SidebarLast: Hashable {
    let line: String
    /// What its turn said it found or did (`AgentLast.words`): the line stands out.
    let words: String?
    /// Not opened since: a dot beside its name.
    let isNew: Bool
}

/// What a kept agent's due wake waits for the user to press, under its row.
enum SidebarWakeOffer: Hashable {
    /// Held past the day's own (`AgentWake.dailyCap`).
    case pastDailyCap
    /// Its terminal is at the user's shell, or runs a program of theirs.
    case closed(AgentWake.CLI)

    /// Nil: nothing of its own to press (over budget, its budget's Continue is under the row).
    init?(_ state: AgentWake.State) {
        switch state {
        case .held(.dailyCap): self = .pastDailyCap
        case .closed(let cli): self = .closed(cli)
        case .next, .waking, .held(.overBudget), .held(.mergeTrain), .failed, .blocked: return nil
        }
    }

    @MainActor var button: String { self == .pastDailyCap ? "Continue" : NiruxShellView.wakeNowTitle }
    func accessibilityLabel(of title: String) -> String { self == .pastDailyCap ? "Continue: wake \(title) now" : "Wake \(title) now" }
    var caption: String {
        switch self {
        case .pastDailyCap: "Waits for midnight"
        case .closed(let cli): "Starts \(cli.name) in its terminal"
        }
    }
    var toolTip: String {
        switch self {
        case .pastDailyCap:
            "A kept agent wakes by itself at most \(AgentWake.dailyCap) times a day. "
                + "Continue lets this wake go, as Wake Now does; the count starts again at midnight."
        case .closed(let cli):
            "Its terminal is at your shell, or runs a program of yours: Nirux starts nothing there by itself. "
                + "Wake Now starts \(cli.name) there and gives it this wake; a program still running has to end first."
        }
    }
}

struct WorkspaceInfo: Hashable {
    /// Stable workspace identity (WorkspaceState.id). Used to re-resolve
    /// `index` when the store may have mutated since this snapshot.
    let id: String
    let index: Int
    let title: String
    let profileID: String
    let isInactive: Bool
    let columnCount: Int
    let focusedColumn: Int
    let gitBranch: String?
    /// What happened while the user was away (`WorkspaceState.notification`).
    let notification: AttentionSignal?
    let isActive: Bool
    let columns: [ColumnInfo]
    let prInfo: PRInfo?
    var pullSummary: SessionPullRequests.Summary?
    /// The open PR's feedback: the card shows the counts only.
    var prFeedback: PRFeedback.Counts?
    /// Why the pull request's red checks look flaky
    /// (`WorkspaceState.ciFlakyReason`); nil: a failure like any other.
    var ciFlakyReason: String?
    let diffStats: String?
    let purpose: String?
    let nextStep: String?
    let blocker: String?
    let phase: WorkspacePhase
    let lastSummary: String?
    let lastActivityAt: TimeInterval?
    var reviewBadges: ReviewBadges? = nil
    /// Its task's Board station (`NiruxShellView.taskStations`): its
    /// icon's ring fills up to it.
    var boardProgress: SidebarBoardProgress?
    var currentBoardProgress: SidebarBoardProgress? {
        guard let boardProgress, let prInfo else { return boardProgress }
        guard boardProgress.number == prInfo.number, prInfo.state != .closed else { return nil }
        if (boardProgress.mergeStep == .merged) != (prInfo.state == .merged) { return nil }
        if boardProgress.mergeStep == .ready,
           prInfo.blocksMerge(hasFeedback: prFeedback != nil, offersTrains: boardProgress.offersTrains) { return nil }
        return boardProgress
    }
    var station: BoardStages.Station? { currentBoardProgress?.station }
    /// What the card shows after "#N merged"; nil shows nothing.
    var mergedCleanup: MergedCleanupOffer?
    /// Its merged pull request, against the running nightly.
    var shipping: ChangelogStore.Shipping?
    /// The space's Lead: first, never moved, dragged or parked.
    var isLead = false
    /// A task kept as an agent (`WorkspaceState.isResident`): under the
    /// Lead; moved among the others only, never dragged or parked.
    var isResident = false
    /// Listed above the Plan and Tasks headers.
    var isPinned: Bool { isLead || isResident }
    /// A kept agent's next wake (`WorkspaceState.nextWake`), as its row says it.
    var wake: SidebarWake?
    /// A wake of its own is noted: Cancel Wake's.
    var hasOwnWake = false
    /// What it keeps an eye on (`AgentWake.watchLine`), on its selected row.
    var watch: String?
    /// A kept agent's last wake (`WorkspaceState.last`), as its row says it.
    var last: SidebarLast?
    /// Its open question to another agent (NiruxShellView+Talk).
    var talk: SidebarTalk?
    /// The agents it asks without the user's say.
    var allowedAsks: [SidebarAllowedAsk] = []
    /// A kept agent's character (`WorkspaceState.character`).
    var character: AgentCharacter?
    /// The Lead of a space that keeps agents: it stands with them, as its star.
    var leadsAgents = false
    /// Its glass character, where its line is one of the agents' pane (docs/kept-agents.md).
    var figure: GlassFigure? {
        if isLead { return leadsAgents ? .lead : nil }
        return isResident ? character.map(GlassFigure.agent) : nil
    }

    /// What its character shows of it, from its row's words.
    @MainActor func characterState(summary: SidebarRowSummary) -> CharacterState {
        switch summary.mark {
        case .needsYou: return .asking
        case .error: return .failed
        case .working: return .working
        default: break
        }
        guard let wake, summary.saysWake, talk == nil else { return .idle }
        return wake.state == .next ? .asleep : .waking
    }

    @MainActor var characterState: CharacterState { characterState(summary: rowSummary) }
    /// The task this one is listed under (a sub-task, or a Mission child):
    /// drawn indented, moved among its siblings only, never dragged.
    var parentTitle: String?
    /// Where the task stands (`WorkspaceState.statusLine`), when rows show
    /// it: the user's summary, else the last turn end's line.
    var statusLine: String?
    /// The last turn end's line alone (`WorkspaceState.turnStatusLine`):
    /// what a finished turn says beside its check.
    var turnStatusLine: String?
    var leadLaunchIssue: LeadLaunchIssue?
    var offersAntigravityRelaunch = false
    /// The Lead's row: what waits there for the user.
    var leadReview = LeadReview()
    /// The Lead's row: its space's last daily pass, for a day after it.
    var dailyPassNote: String?
    /// Its pull request's automatic follow-up, when the row says it.
    var followUp: SidebarFollowUp?
    /// The Lead's messages it holds until other tasks' pull requests merge.
    var heldMessages: SidebarHeldMessages?
    var waitingTask: MergeWait.WaitingState?
    /// What waits in its front editor (`WorkspaceState.frontPill`).
    var frontPill: String?
    /// Its context and its week's spend (`UsageMonitor`).
    var usage: SidebarTaskUsage?
    /// Where it stands while Nirux Cloud holds it, or it moves: said before
    /// anything else.
    var cloud: SidebarCloudLine?
    /// Going on with the other agent at its plan limit.
    var handoff: SidebarHandoffOffer?
    /// Its line sits in a feature of the day plan (SidebarView+Plan).
    var inFeature = false
    /// Its work is over (`NiruxShellView.finish(of:missions:leadIDs:now:)`): listed under Finished, at the end of Tasks.
    var finish: DailyPass.Finish?
    /// A finished task's commits no remote has, and its changes not committed.
    var unpushedCommits = 0
    var hasUncommittedChanges = false

    /// What a finished task still holds, said on its row.
    var workLeft: String? {
        guard finish != nil else { return nil }
        let parts = [
            unpushedCommits > 0 ? "\(unpushedCommits) commit\(unpushedCommits == 1 ? "" : "s") not pushed" : nil,
            hasUncommittedChanges ? "changes not committed" : nil,
            columns.contains(where: \.editorIsDirty) ? "unsaved edits" : nil
        ].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// A program runs in one of its terminals: no shell at its prompt, no agent.
    var runsAProgram: Bool {
        columns.contains { column in column.agentLabel == nil && column.processName.map { !Shell.isShell($0) } == true }
    }
    /// One line in the day plan's list: set where the list is built (SidebarView+Plan), when it fits (`fitsOnOneLine`).
    var showsPlanLine = false
    var showsBlocker = false
    /// In no feature of a day plan that has some (SidebarView+Plan): on screen, its card offers Move to….
    var offersFeatures = false
    /// Its steps in the day plan, in order.
    var planSteps: [SidebarPlanStep] = []
    /// The step its agent works on: the first not done.
    var currentPlanStep: SidebarPlanStep? { planSteps.first { !$0.isDone } }
    var isNested: Bool { parentTitle != nil || inFeature }
    /// A feature's task's sub-task sits two steps in.
    var nestDepth: Int { (parentTitle != nil ? 1 : 0) + (inFeature ? 1 : 0) }
    /// "Sub-task of “<parent>”": the row's tooltip and VoiceOver say it.
    var subtaskText: String? { parentTitle.map(Self.subtaskText(of:)) }

    static func subtaskText(of parentTitle: String) -> String {
        "Sub-task of “\(parentTitle)”"
    }

    /// The blocker and the next step (the user's, or the Lead's), on one
    /// run of text: a row wraps them itself, and a line break in one
    /// would spend its lines on blanks. Nil when empty.
    var blockerText: String? { Self.oneRunOfWords(blocker) }
    var nextStepText: String? { Self.oneRunOfWords(nextStep) }

    /// A text on one run of words; nil when empty.
    static func oneRunOfWords(_ value: String?) -> String? {
        let words = (value ?? "").split(whereSeparator: \.isWhitespace)
        return words.isEmpty ? nil : words.joined(separator: " ")
    }
}

/// What a task's row says of its pull request's follow-up
/// (docs/design/pr-follow-up.md).
enum SidebarFollowUp: Hashable {
    /// A round's turn runs: "Auto follow-up 1/3 · failed checks".
    case round(String)
    /// Handed to the user: the words after "Needs you · ".
    case stopped(String)

    var roundText: String? {
        guard case .round(let text) = self else { return nil }
        return text
    }
}

/// A merged pull request's worktree, offered for clean-up on its card.
enum MergedCleanupOffer: Hashable {
    /// "Clean up": runs "Clean Up Worktree…".
    case available
    /// A clean-up of the worktree is being checked, confirmed or run:
    /// "Cleaning up…", which does nothing.
    case inProgress
}

struct ProfileInfo: Hashable {
    let id: String
    let name: String
    let colorHex: String
    let isActive: Bool
    let workspaceCount: Int
    /// Its workspaces that aren't archived: the space picker's count.
    let taskCount: Int
    /// What its workspaces ask of the user: amber in the space picker
    /// while one waits on the user.
    let attention: AttentionSignal?
    /// What its agents spent over the week (`UsageMonitor`).
    var weekTokens: Double?
}

struct SidebarHitArea {
    let frame: NSRect
    let region: SidebarHitRegion
}

enum SidebarHitRegion {
    /// The space picker at the top: its menu switches spaces.
    case spacePicker
    /// The "+" of the Tasks header.
    case newTask
    /// The "+" of the Plan header: a to-do or a feature.
    case planAdd
    /// The Archived row: folds and unfolds the archived list.
    case archivedToggle
    case product
    case board
    case knowledge
    /// The History row, at the bottom: Session History.
    case history
    /// A day plan feature's row: folds and unfolds its lines.
    case featureFold(String)
    case doneYesterday
    /// The Finished row, at the end of Tasks: folds and unfolds the tasks whose work is over.
    case finishedToggle
    /// The Finished row's Close…: its tasks in a preview (NiruxShellView+FinishedClose).
    case finishedClose
    /// A planned session's Start: the New sheet with it.
    case planStart(String)
    /// A to-do's box or a step of the user's: checks or unchecks it.
    case planCheck(String)
    /// A feature row's "+": a to-do written at the end of the feature.
    case planCompose(featureID: String)
    /// A to-do, a Lead line, a planned session or one of their steps: nothing to press, a right-click menu.
    case planLine(String)
    /// A row that can't be pressed now (the Board row while no task is
    /// open): it takes the click, the drag and the right-click, and does
    /// nothing.
    case inert
    case link(url: String, label: NSTextField)
    case column(workspaceIndex: Int, columnIndex: Int)
    case workspace(Int)
    /// The "⋯" button on a workspace card — opens the workspace action menu.
    case workspaceMenu(Int)
    /// The catch-up card: a task, "N more", another space, or ×.
    case catchUp(SidebarCatchUpAction)
    /// Allow / Deny under a column holding a permission request.
    case permissionDecision(
        workspaceIndex: Int, columnIndex: Int, requestID: String, behavior: PermissionApproval.Behavior
    )
    /// Resume under a column whose turn failed on an API error.
    case agentResume(workspaceIndex: Int, columnIndex: Int, failedAt: TimeInterval)
    /// Interrupt under a column whose turn went silent.
    case agentInterrupt(workspaceIndex: Int, columnIndex: Int, since: TimeInterval)
    /// Compact or Fresh start under a Claude column whose context costs.
    case contextOffer(workspaceIndex: Int, columnIndex: Int, offer: ContextOffer, choice: ContextOffer.Choice)
    /// Continue, Fresh start or Close… under a task past its budget.
    case budgetChoice(workspaceIndex: Int, offer: SidebarBudgetOffer, choice: BudgetChoice)
    /// Resume Here (or Retry…) under a task Nirux Cloud holds.
    case cloudAction(workspaceIndex: Int, offer: SidebarCloudOffer)
    /// Continue or Wake Now under a kept agent whose due wake waits for the user (`SidebarWakeOffer`).
    case wakeOffer(workspaceIndex: Int, workspaceID: String)
    /// Continue with the other agent, or Cancel, at a plan limit (`SidebarHandoffOffer`).
    case handoffOffer(workspaceIndex: Int, offer: SidebarHandoffOffer)
    /// Not Now or Allow on a kept agent's first question to another (`SidebarTalkConsent`).
    case talkChoice(workspaceIndex: Int, questionID: String, allows: Bool)
    /// Type it now on the row of Mission messages waiting for a `claude`
    /// with no prompt yet, since the oldest was sent.
    case missionTypeNow(workspaceIndex: Int, columnIndex: Int, since: TimeInterval)
    /// Resume on the row of a restored agent that hasn't resumed yet.
    case deferredAgentResume(workspaceIndex: Int, columnIndex: Int, columnID: UUID)
    /// Yes, No or Reply… under the question a Claude turn ended on.
    case turnAnswer(workspaceIndex: Int, columnIndex: Int, question: SidebarTurnQuestion, answer: SidebarTurnAnswer)
    /// Reply… or Accept under a Mission question's recommendation.
    case missionAnswer(workspaceIndex: Int, columnIndex: Int, questionID: String, accepts: Bool)
    /// The rest of an Allow / Deny or Resume block: clicks there do nothing
    /// (a press meant for a button that just moved must not reach the card
    /// below).
    case actionBlock(workspaceIndex: Int)

    var isInert: Bool {
        switch self {
        case .inert, .planLine: true
        default: false
        }
    }
}

/// Full parameter set of SidebarView.update(...) — stashed while a
/// drag-reorder is in flight and replayed when the drag ends.
struct SidebarUpdatePayload {
    let profiles: [ProfileInfo]
    let workspaces: [WorkspaceInfo]
}

/// Where a card's menu shows "Clean Up Worktree…".
enum WorktreeCleanupMenuOffer {
    /// The pull request is merged, or the folder is gone: on top, among
    /// what the workspace's state offers.
    case suggested
    /// Any other linked worktree: next to Close Workspace; the checks say
    /// what stands in the way.
    case available
}

enum WorkspaceSidebarAction {
    case startWaitingTask
    case sessionPullRequests
    case moveUp, moveDown, markActive, markInactive
    /// Organize › Keep in Tasks: out of Finished until it moves again (`WorkspaceState.keptInTasksAt`).
    case keepInTasks
    case close, rename, editContext, reviewBranch, resumeWith, promoteToLead, newSubtask, moveOutOfParent
    /// The task menu's Effort (see `WorkspaceState.effort`); nil is Default.
    case setEffort(AgentEffort?)
    /// Promote to Agent…, Demote to Task and What It Knows…
    /// (NiruxShellView+Residents).
    case promoteToResident, demoteResident, whatItKnows
    /// A kept agent's wake (NiruxShellView+Wakes).
    case wakeNow, cancelWake
    /// Its handoff at a plan limit (NiruxShellView+QuotaHandoff).
    case continueWithOtherAgent(SidebarHandoffOffer)
    /// What it keeps an eye on (NiruxShellView+KeepAnEye).
    case keepAnEye, stopKeepingAnEye
    /// Its question to another agent, by its id; the agents it asks
    /// without the user's say, by theirs (NiruxShellView+Talk).
    case allowQuestion(String), declineQuestion(String), withdrawQuestion(String), stopLettingAsk(String)
    /// A finished turn's "Done · See changes".
    case seeChanges
    /// Nirux Cloud (NiruxShellView+CloudHandoff).
    case sendOnline, resumeHere
    /// "Turn Off Lead…": Space Settings › Lead, where the Lead closes.
    case turnOffLead
    case restartLead
    case recoverLead(LeadRecovery)
    case closeColumn(columnIndex: Int)
    case cleanUpWorktree
    /// A task without GitHub (NiruxShellView+LocalMerge).
    case keepInProject, discardTask
    case askWhyCIFailed, rerunFailedCI
    /// "Add Rule to Brief…" (see LearnedRules).
    case addRuleToBrief
}

/// Hover highlight target in the sidebar. Links have their own dedicated
/// hover treatment; this covers the rest.
enum SidebarHoverTarget: Hashable {
    case spacePicker
    /// A feature's row: its "+" shows, lit with the pointer on it.
    case feature(String, onPlus: Bool)
    case newTask
    case planAdd
    case archivedToggle
    case finishedToggle
    case finishedClose
    case product
    case board
    case knowledge
    case history
    case workspaceCard(Int)
    case menuBadge(Int)
    case columnRow(workspaceIndex: Int, columnIndex: Int)
    case approvalButton(workspaceIndex: Int, key: String)

    /// The card containing the target — hovering any sub-region keeps the
    /// whole card lit. Nil for targets outside the workspace list.
    var workspaceIndex: Int? {
        switch self {
        case .spacePicker, .feature, .newTask, .planAdd, .archivedToggle, .finishedToggle, .finishedClose, .product, .board, .knowledge, .history: return nil
        case .workspaceCard(let index), .menuBadge(let index): return index
        case .columnRow(let workspaceIndex, _), .approvalButton(let workspaceIndex, _): return workspaceIndex
        }
    }

    /// Key of an Allow / Deny button's view in `SidebarView.approvalButtonViews`.
    static func approvalButtonKey(requestID: String, behavior: PermissionApproval.Behavior) -> String {
        "\(requestID)|\(behavior.rawValue)"
    }

    /// Key of a Resume button's view, among the approval buttons (hover and
    /// click arming treat them alike). The failure is part of it: a button
    /// for another failure at the same place arms again.
    static func resumeButtonKey(workspaceIndex: Int, columnIndex: Int, failedAt: TimeInterval) -> String {
        "resume|\(workspaceIndex)|\(columnIndex)|\(failedAt)"
    }

    /// Key of an Interrupt button's view, as Resume's: another silence at
    /// the same place arms again.
    static func interruptButtonKey(workspaceIndex: Int, columnIndex: Int, since: TimeInterval) -> String {
        "interrupt|\(workspaceIndex)|\(columnIndex)|\(since)"
    }

    /// Key of a Compact / Fresh start button's view, as Interrupt's: a
    /// later response at the same place arms again.
    static func contextOfferButtonKey(workspaceIndex: Int, columnIndex: Int, offer: ContextOffer, choice: ContextOffer.Choice) -> String {
        "context-offer|\(workspaceIndex)|\(columnIndex)|\(offer.lastResponseAt)|\(choice.rawValue)"
    }

    /// Key of a Nirux Cloud button: its task and action, wherever its row
    /// moves; another action (Retry after Resume Here) arms again.
    static func cloudButtonKey(offer: SidebarCloudOffer) -> String {
        "cloud|\(offer.workspaceID)|\(offer.action)"
    }

    /// Key of Not Now or Allow on a question's card: its question, wherever its row moves.
    static func talkChoiceButtonKey(questionID: String, allows: Bool) -> String {
        "talk|\(questionID)|\(allows ? "allow" : "not-now")"
    }

    /// Key of a due wake's button (`SidebarWakeOffer`): its task, wherever its row moves.
    static func wakeOfferButtonKey(workspaceID: String) -> String {
        "wake-offer|\(workspaceID)"
    }

    /// Key of a handoff's button: its task and what it does, whatever the
    /// estimate beside it becomes.
    static func handoffButtonKey(offer: SidebarHandoffOffer) -> String {
        "handoff|\(offer.workspaceID)|\(offer.handoff.to.rawValue)|\(offer.step)"
    }

    /// Key of a budget choice's button: its task and budget, wherever its
    /// row moves; another task's at that place arms again.
    static func budgetChoiceButtonKey(offer: SidebarBudgetOffer, choice: BudgetChoice) -> String {
        "budget|\(offer.workspaceID)|\(offer.budget)|\(choice.rawValue)"
    }

    /// Key of a Type it now button's view, as Interrupt's: other messages at
    /// the same place arm again.
    static func typeNowButtonKey(workspaceIndex: Int, columnIndex: Int, since: TimeInterval) -> String {
        "type-now|\(workspaceIndex)|\(columnIndex)|\(since)"
    }

    /// Key of a Yes / No / Reply… button, among the approval buttons: its
    /// column and question, wherever the card moves; a later question arms
    /// again.
    static func turnAnswerButtonKey(question: SidebarTurnQuestion, answer: SidebarTurnAnswer) -> String {
        "turn-answer|\(question.columnID.uuidString)|\(question.turnEndedAt)|\(answer.rawValue)"
    }

    /// Key of a Mission question's Reply… or Accept button: its question,
    /// wherever the card moves.
    static func missionAnswerButtonKey(questionID: String, accepts: Bool) -> String {
        "mission-answer|\(questionID)|\(accepts ? "accept" : "reply")"
    }

    /// Key of a not-resumed agent's Resume button: its column, wherever
    /// the row moves.
    static func deferredResumeButtonKey(columnID: UUID) -> String {
        "deferred-resume|\(columnID.uuidString)"
    }
}

/// The question a Claude turn ended on, for its card: the sentence that
/// asks (`AgentStatusMachine.AskedQuestion`), when it was asked, and
/// whether Yes and No may answer it.
struct SidebarTurnQuestion: Hashable {
    let text: String
    let turnEndedAt: TimeInterval
    let isYesNo: Bool
    /// Its column (`ColumnState.id`): a click finds it there, wherever a
    /// rebuild moved the card.
    let columnID: UUID
    /// What it chooses between, when the message lists it right next to
    /// the question (`TurnEndText.choices`): the message's own lines.
    var choices: [TurnEndChoice] = []
}

/// A button under a turn's question: a quick answer, or Dismiss, which
/// answers nothing and takes the question off the card.
enum SidebarTurnAnswer: String, Hashable {
    case yes, no, reply, dismiss

    /// What Yes and No type into the agent's prompt.
    var typedText: String? {
        switch self {
        case .yes: return "yes"
        case .no: return "no"
        case .reply, .dismiss: return nil
        }
    }
}

/// What the sidebar's navigator rows say (docs/design/glass-interface.md,
/// 3.4b): the Board row reads open while the space's Board column shows on
/// screen; it can't be pressed while no task is open (the Board opens
/// beside one). Board and History show once they have something
/// (`NiruxShellView.showsBoard`, `showsKnowledge`, `hasSessionHistory`).
struct SidebarNavigation: Hashable {
    var productShown = false
    var knowledgeShown = false
    /// Bricks waiting for the user in Knowledge.
    var waitingBricks = 0
    var boardShown = false
    var boardAvailable = true
    var hasBoard = true
    var hasKnowledge = true
    var hasHistory = true

    /// The Board's tooltip, on the row and on the folded rail's button.
    var boardTip: String {
        boardAvailable ? "Board (\(NiruxShortcuts.board.chord.display))" : "Open a task to show its space’s Board"
    }
}

struct CloudAnswerLink: Hashable {
    let journal: UUID
    let sequence: Int

    var again = false

    var url: String { "action:\(again ? "cloud-paste-again" : "cloud-answer"):\(journal):\(sequence)" }

    static func parse(_ url: String) -> Self? {
        let parts = url.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "action", ["cloud-answer", "cloud-paste-again"].contains(parts[1]),
              let journal = UUID(uuidString: String(parts[2])), let sequence = Int(parts[3]) else { return nil }
        return Self(journal: journal, sequence: sequence, again: parts[1] == "cloud-paste-again")
    }
}

/// Where a task Nirux Cloud holds, or that moves, stands
/// (NiruxShellView+CloudHandoff): its row says it before anything else, and
/// its worker's terminal says it whole (`CloudTaskOverlay`).
struct SidebarCloudLine: Hashable {
    let mark: SidebarRowMark
    /// "nirux.example.com": where the task runs, or goes.
    let place: String
    /// "On Nirux Cloud", "Coming back"…
    let headline: String
    /// What its agent does there, the step a move is at, or why it failed.
    var detail: String?
    var tone: SidebarStatusLine.Tone = .neutral
    var answer: CloudAnswerLink?
    /// What a click does (Resume Here, Retry, Recheck, Restart Claude); nil
    /// while it moves.
    var action: String?
    /// What the line can't hold.
    var explanation: String?

    /// "On Nirux Cloud · working".
    var text: String { [headline, detail].compactMap { $0 }.joined(separator: " · ") }
}

/// The button under the row of a task Nirux Cloud holds (`SidebarCardAction.cloud`).
struct SidebarCloudOffer: Hashable {
    let workspaceID: String
    /// Resume Here, Retry, Recheck, Restart Claude.
    let action: String
    /// "on nirux.example.com", beside it.
    let place: String
}

/// A task past its space's budget, as its card offers it
/// (`SidebarCardAction.budget`).
struct SidebarBudgetOffer: Hashable {
    let workspaceID: String
    let budget: Int
    /// Fresh start only at rest: it ends the worker's shell.
    let choices: [BudgetChoice]
}
