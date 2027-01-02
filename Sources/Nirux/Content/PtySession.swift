import AppKit
import Foundation
import GhosttyTerminal
import os

/// Bridges libghostty's InMemoryTerminalSession to a real PTY + shell.
/// The .inMemory backend correctly routes special keys (backspace, arrows)
/// via TerminalHardwareKeyRouter.directControlInputForAppKit.
final class PtySession: @unchecked Sendable {
    let terminalSession: InMemoryTerminalSession
    // Store fd in a sendable wrapper so closures can capture it
    private let state = PtyState()
    var screenRevision: UInt64 { state.screenRevision.withLock { $0 } }
    /// One read of the PTY at a time: a turn of it, and all that was written is in.
    let readQueue = DispatchQueue(label: "com.xikimay.nirux.pty-read", qos: .userInteractive)
    /// Called when the shell reports a new working directory (via OSC 7)
    var onCwdChanged: ((String) -> Void)? {
        get { state.onCwdChanged }
        set { state.onCwdChanged = newValue }
    }

    /// Called when the terminal title changes (via OSC 0/2)
    var onTitleChanged: ((String) -> Void)? {
        get { state.onTitleChanged }
        set { state.onTitleChanged = newValue }
    }

    /// Called when an OSC 9 notification is received AND this session has
    /// no hook coverage — hooked sessions get the same turn-complete signal
    /// from the Stop hook, so firing both would double-count.
    var onOsc9Received: (() -> Void)? {
        get { state.onOsc9Received }
        set { state.onOsc9Received = newValue }
    }

    /// What Antigravity or Codex reported of itself (OSC 7501), on the main
    /// queue: give it to `applyProgramStatus` or `noteCodexStatus` once it
    /// is known to come from the agent in front.
    var onProgramStatus: ((AgentProgramStatus) -> Void)? {
        get { state.onProgramStatus }
        set { state.onProgramStatus = newValue }
    }

    /// The time its agent's status is read at; a test moves it.
    var clock: @Sendable () -> Date {
        get { state.clock }
        set { state.clock = newValue }
    }

    /// A test shortens it.
    var offerSettleTime = ClaudePromptScreen.settleTime

    /// Takes in Antigravity's status: the reason to alert with, if any (see
    /// `AgentStatusMachine.noteProgramStatus`).
    func applyProgramStatus(
        _ status: AgentProgramStatus, from process: ProcessInstance?, isUserFocused: Bool
    ) -> AgentAttentionReason? {
        state.machine.noteProgramStatus(status, from: process, isUserFocused: isUserFocused, now: state.now)
    }

    /// A sign-in wait past its grace, once (see
    /// `AgentStatusMachine.takeLateSignInAlert`).
    func takeLateSignInAlert(isUserFocused: Bool) -> AgentAttentionReason? {
        state.machine.takeLateSignInAlert(isUserFocused: isUserFocused, now: state.now.timeIntervalSince1970)
    }

    /// Takes in Codex's status (see `AgentStatusMachine.codexQueueRefusal`).
    func noteCodexStatus(_ status: AgentProgramStatus, from process: ProcessInstance?) {
        state.machine.noteCodexStatus(status, from: process, now: state.now.timeIntervalSince1970)
    }

    /// See `AgentStatusMachine.agentsAtWork`.
    func agentsAtWork(foreground: ForegroundProcess?) -> [SessionAgent] { state.machine.agentsAtWork(foreground: foreground) }

    /// The session's agents: empty when its main one is alone. `shown` stays listed once it ended.
    func sidebarAgents(foreground: ForegroundProcess?, main: AgentActivity, shown: SidebarAgent? = nil) -> [SidebarAgent] {
        let waiting = Set(state.machine.waitingDialogs(foreground: foreground).map(\.agentID))
        let asks = waiting.contains(nil) || mainAsks(foreground: foreground, main: main)
        let isAtWork = state.machine.isMainAtWork ?? (main.status == .working)
        // Without Claude's hooks, only the main agent is known to wait.
        let waits = state.machine.isMainAtWork == nil && main.status == .needsAttention && agentAttentionReason.map { !$0.isTurnEnd && !$0.isFailure } == true
        return SidebarAgent.session(
            started: agentsAtWork(foreground: foreground), shown: shown, waiting: waiting,
            main: asks || waits ? .needsYou : isAtWork ? .working : .atRest
        )
    }

    /// The file Codex keeps of an agent it started, while that one works.
    func codexRollout(of agent: String) -> String? { state.codexAgents?.rollout(of: agent) }

    /// Whether its session works on past its main turn's end: an agent it
    /// started does, and nothing waits on the user.
    func goesOn(foreground: ForegroundProcess?, main: AgentActivity) -> Bool {
        (agentAttentionReason?.isTurnEnd ?? (main.status == .idle)) && agentTurnFailure == nil && programStatus(of: foreground)?.state != .error
            && agentVisibleDialog(foreground: foreground) == nil && !mainAsks(foreground: foreground, main: main)
            && !agentsAtWork(foreground: foreground).isEmpty
    }

    private func mainAsks(foreground: ForegroundProcess?, main: AgentActivity) -> Bool {
        main.codexChoice != nil || agentQuestion(foreground: foreground) != nil
            || foreground.map { agyDialogWaits(of: $0.instance) } == true
    }

    /// Antigravity's hooks tell its agents, not its status.
    func noteAgents(of event: AgentHookEvent) {
        var agents = state.machine.agents
        agents.apply(event)
        state.machine.noteAgents(agents)
    }

    /// What `codex` runs, as last read.
    private func codexAgents(of codex: ProcessInstance) -> CodexAgents {
        state.codexAgents.flatMap { $0.process == codex ? $0 : nil } ?? CodexAgents(process: codex)
    }

    /// What to read them from, unless a read is on its way: a later one could land first.
    func beginCodexAgentsRead(of codex: ProcessInstance) -> CodexAgents? {
        guard !state.codexAgentsReadInFlight else { return nil }
        state.codexAgentsReadInFlight = true
        return codexAgents(of: codex)
    }

    /// Whether the agents at work changed.
    func noteCodexAgents(_ read: CodexAgents) -> Bool {
        state.codexAgentsReadInFlight = false
        state.codexAgents = read
        let agents = SessionAgents(atWork: read.atWork)
        guard agents != state.machine.agents else { return false }
        state.machine.noteAgents(agents)
        return true
    }

    func codexStatus(of process: ProcessInstance) -> AgentProgramStatus? {
        guard let report = state.machine.codexStatus, report.isFrom(process) else { return nil }
        return report.status
    }

    func programStatus(of foreground: ForegroundProcess?) -> AgentProgramStatus? {
        guard let foreground else { return nil }
        switch foreground.agent {
        case .codex: return codexStatus(of: foreground.instance)
        case .agy:
            guard let report = state.machine.programStatus, report.isFrom(foreground.instance) else { return nil }
            return report.status
        default: return nil
        }
    }

    /// Called on the main queue when the output shows a local dev-server
    /// URL (`http://localhost:5173/`). Throttled per port.
    var onLocalServerURL: ((LocalServerURL) -> Void)? {
        get { state.onLocalServerURL }
        set { state.onLocalServerURL = newValue }
    }

    /// Called on the main queue when the shell process exits.
    var onProcessExit: (() -> Void)? {
        get { state.onProcessExit }
        set { state.onProcessExit = newValue }
    }

    /// True after the shell process exited. The session can be restarted
    /// with another `start(...)` call — the terminal surface (and its
    /// scrollback) survives.
    var hasExited: Bool { state.hasExited }

    /// Its column closed: no shell starts in it any more.
    var isClosed: Bool { state.isClosed }

    /// Last applied grid size — the right starting size for a restart.
    var lastSize: (cols: Int, rows: Int) { (state.lastCols, state.lastRows) }

    /// The shell's pid while it runs.
    var shellPID: pid_t? { state.childPid > 0 ? state.childPid : nil }

    func runningCall(_ id: String, sessionID: String) -> AgentStatusMachine.RunningCall? {
        state.machine.runningCall(id, sessionID: sessionID)
    }

    /// Start of the agent's current turn (drives the "working · 12m"
    /// display in the sidebar). Nil between turns.
    var agentTurnStartedAt: Date? {
        state.machine.turnStartedAt.map { Date(timeIntervalSince1970: $0) }
    }

    /// Why the agent waits on the user, while it does.
    var agentAttentionReason: AgentAttentionReason? { state.machine.attentionReason }

    /// The turn end the agent reported at `time` is done and still stands
    /// (see `AgentStatusMachine.isTurnDone`).
    func isAgentTurnDone(endedAt time: TimeInterval) -> Bool {
        state.machine.isTurnDone(endedAt: time)
    }

    /// See `AgentStatusMachine.circlingHint`.
    var agentCirclingHint: AgentCirclingHint? { state.machine.circlingHint }

    /// See `AgentStatusMachine.agyQuietFor`.
    var agentQuietFor: TimeInterval? { state.machine.agyQuietFor(now: state.now.timeIntervalSince1970) }

    /// A Claude turn end that hasn't alerted (see
    /// `AgentStatusMachine.isQuietTurnEnd`): no Dock badge.
    var isQuietTurnEnd: Bool { state.machine.isQuietTurnEnd }
    /// Why Nirux may not press Esc in the agent's turn now (see
    /// `AgentStatusMachine.interruptRefusal`).
    func interruptRefusal(snapshot: ProcessSnapshot) -> AgentInterruptRefusal? {
        readTranscriptPrompts()
        return state.machine.interruptRefusal(foreground: foregroundProcess(snapshot: snapshot))
    }

    /// Esc, as the key, but no draft (see `noteInterruptSent`), into the turn
    /// of `process` while it is in front: the prompt whose turn it interrupts.
    func sendInterrupt(keepingInFront process: ProcessInstance) -> TimeInterval? {
        guard let promptAt = agentLastPromptAt, pressEsc(keepingInFront: process) else { return nil }
        return promptAt
    }

    /// The same, in a turn whose prompt no hook told.
    func pressEsc(keepingInFront process: ProcessInstance) -> Bool {
        let turn = (rests: saidRests, endedAt: agentLastTurnEndedAt)
        guard press(0x1B, keepingInFront: process) else { return false }
        escTurn = turn
        state.machine.noteUserInput(now: state.now)
        state.machine.noteInterruptSent(now: state.now.timeIntervalSince1970)
        return true
    }

    /// See `AgentStatusMachine.noteInterruptIgnored`.
    func noteInterruptIgnored(promptAt: TimeInterval) {
        state.machine.noteInterruptIgnored(promptAt: promptAt)
    }

    /// See `AgentStatusMachine.notePromptGivenBack`.
    func notePromptGivenBack() { state.machine.notePromptGivenBack(now: state.now.timeIntervalSince1970) }

    /// Claude confirmed the interrupt of `promptAt`'s turn: it is over.
    func noteInterrupted(promptAt: TimeInterval) -> Bool {
        state.machine.noteInterrupted(promptAt: promptAt, now: state.now.timeIntervalSince1970)
    }

    /// Codex stopped at Nirux's Esc, and `goesOn` with a message it held:
    /// that turn may be stopped too.
    func noteCodexStopped(goesOn: Bool) {
        if goesOn { escTurn = nil } else { state.machine.noteCodexStopped(now: state.now.timeIntervalSince1970) }
    }

    var agentLastPromptAt: TimeInterval? { state.machine.lastPromptAt }
    /// When a key or paste last reached the terminal.
    var lastInputAt: TimeInterval { state.machine.lastInputAt }
    /// The same, for the user's keys only (Esc, a prompt), none Nirux typed.
    var lastUserInputAt: TimeInterval { state.machine.lastUserInputAt }
    /// The same, for what may sit in the prompt (scrolled arrows too).
    var lastDraftInputAt: TimeInterval { state.machine.lastDraftInputAt }
    /// The same, for keys that may have left words there.
    var lastTextInputAt: TimeInterval { state.machine.lastTextInputAt }

    /// See `AgentStatusMachine.hold`.
    var agentHold: AgentHold? {
        state.recordPendingTerminalInput()
        return state.machine.hold
    }

    /// A dialog that keys would answer is open.
    var dialogWaitsForKeys: Bool { state.machine.dialogWaitsForKeys }

    /// The question the foreground `claude`'s last turn ended on (see
    /// `AgentStatusMachine.askedQuestion`).
    func agentAskedQuestion(foreground: ForegroundProcess?) -> AgentAttentionReason? {
        agentQuestion(foreground: foreground).map { .askedInReply($0.text) }
    }

    /// The same, with when it was asked and whether a yes or no answers it.
    func agentQuestion(foreground: ForegroundProcess?) -> AgentStatusMachine.AskedQuestion? {
        state.machine.visibleQuestion(foreground: foreground)
    }

    /// See `AgentStatusMachine.noteQuestionSeen`.
    func noteAgentQuestionSeen() {
        state.machine.noteQuestionSeen()
    }

    /// A question its last turn end asked that the user hasn't read yet.
    var agentHasUnseenQuestion: Bool { state.machine.askedQuestion.map { !$0.isSeen } ?? false }

    /// See `AgentStatusMachine.dismissQuestion`.
    @discardableResult
    func dismissAgentQuestion(askedAt since: TimeInterval? = nil) -> Bool {
        state.machine.dismissQuestion(askedAt: since)
    }

    var agentTurnEmitter: ProcessInstance? { state.machine.turnEmitter }

    /// See `AgentStatusMachine.hasBackgroundWork`.
    func agentHasBackgroundWork(of process: ProcessInstance) -> Bool {
        state.machine.hasBackgroundWork && state.machine.turnEmitter.map { $0 == process } ?? true
    }

    /// The agent in front isn't `process`, or opened another conversation
    /// after `since` (`/clear`, `/resume`), which only Claude says.
    func agentChangedConversation(of process: ProcessInstance?, since: TimeInterval, snapshot: ProcessSnapshot) -> Bool {
        guard let foreground = foregroundProcess(snapshot: snapshot), foreground.interactiveAgent != nil else { return false }
        return foreground.instance != process || state.machine.conversationChangedAt > since
    }

    /// See `AgentStatusMachine.reportsHooks`.
    func agentReportsHooks(since startedAt: TimeInterval) -> Bool { state.machine.reportsHooks(since: startedAt) }

    /// The mode the `claude` started at `startedAt` last reported.
    func claudeMode(since startedAt: TimeInterval) -> ClaudeLaunchMode? {
        state.machine.permissionMode.flatMap { $0.at >= startedAt ? ClaudeLaunchMode(rawValue: $0.name) : nil }
    }

    /// When `foreground`'s agent said its last turn failed; nil once another
    /// one started.
    func turnFailedAt(of foreground: ForegroundProcess) -> TimeInterval? {
        if foreground.interactiveAgent == .claude { return agentTurnFailure?.failedAt }
        return programStatus(of: foreground)?.state == .error ? state.machine.codexStatus?.at : nil
    }

    enum TurnFailureCause: Equatable {
        /// The agent named the plan's usage limit as what ended the turn.
        case usageLimit(at: TimeInterval)
        case unverifiedCall
        case other
        /// Codex hasn't written this turn's end, or holds several conversations open.
        case unrecorded
    }

    /// Claude says it in its hook, Codex in the one conversation file it
    /// holds open (its status says only that the turn failed).
    func turnFailureCause(of foreground: ForegroundProcess, snapshot: ProcessSnapshot) -> TurnFailureCause {
        if foreground.interactiveAgent == .claude {
            guard let failure = agentTurnFailure, let emitter = failure.emitter, failure.isRateLimit, failure.reachedUsageLimit,
                  snapshot.ownsEmitter(emitter, foreground: foreground) else { return .other }
            return failure.unverifiedCall ? .unverifiedCall : .usageLimit(at: failure.failedAt)
        }
        let rollouts = Set(NiruxShellView.rollouts(heldBy: foreground.instance, in: snapshot))
        // An end from well before Codex last said it works is an earlier
        // turn's; Nirux may hear that word late.
        guard rollouts.count == 1, let path = rollouts.first, let end = CodexTurnEnd.last(inRolloutAt: path),
              end.at + 5 >= state.machine.codexWorked?.at ?? 0 else { return .unrecorded }
        if end.unverifiedCall { return .unverifiedCall }
        return end.reachedUsageLimit ? .usageLimit(at: end.at) : .other
    }

    /// See `AgentStatusMachine.lastTurnEndedAt`.
    var agentLastTurnEndedAt: TimeInterval { state.machine.lastTurnEndedAt }

    /// See `AgentStatusMachine.turnInterruptedAt`.
    var agentTurnInterruptedAt: TimeInterval { state.machine.turnInterruptedAt }

    /// When Codex last reported `thread`'s turn complete.
    func codexTurnEnd(of thread: String) -> TimeInterval? { state.machine.codexTurnEnds[thread] }

    /// See `AgentStatusMachine.codexTurnOver(awayFrom:)`.
    func codexTurnOver(awayFrom thread: String) -> TimeInterval? { state.machine.codexTurnOver(awayFrom: thread) }

    /// When the last prompt Claude Code didn't mark as a poll event went into
    /// its agent: the user's, or a Mission message (2.1.328 sends no mark,
    /// so every prompt). Nil before one.
    var agentLastUserPromptAt: TimeInterval? { state.machine.lastUserPromptAt }

    /// See `AgentStatusMachine.userPromptRead`.
    func userPromptRead(by time: TimeInterval) -> (at: TimeInterval, sentAt: TimeInterval)? {
        readTranscriptPrompts()
        return state.machine.userPromptRead(by: time)
    }

    var lastUserSubmit: TimeInterval? { state.machine.lastUserSubmit }
    var codexInput: (digest: String, isByNirux: Bool)? { state.machine.codexInput }

    /// See `AgentStatusMachine.lastPromptTyper`.
    var agentLastPromptTyper: AgentStatusMachine.PromptTyper { state.machine.lastPromptTyper }

    /// See `AgentStatusMachine.mayAskParent`.
    func mayAskParent(endingTurnAt turnEndedAt: TimeInterval) -> Bool {
        state.machine.mayAskParent(endingTurnAt: turnEndedAt)
    }

    /// See `AgentStatusMachine.isCurrentTurnEnd`.
    func isCurrentTurnEnd(_ turnEndedAt: TimeInterval) -> Bool {
        state.machine.isCurrentTurnEnd(turnEndedAt)
    }

    /// See `AgentStatusMachine.acceptsQuickAnswer`.
    func acceptsQuickAnswer(to turnEndedAt: TimeInterval, foreground: ForegroundProcess?) -> Bool {
        readTranscriptPrompts()
        return !hasExited && state.machine.acceptsQuickAnswer(to: turnEndedAt, foreground: foreground, now: state.now.timeIntervalSince1970)
    }

    func cloudAnswerNeedsClick(at front: ForegroundProcess?) -> Bool {
        hasPromptDraft || state.machine.usedCloudShortcutThisTurn || showsClaudeOffer(of: front)
    }

    /// Whether `front`, the program in front, is a `claude` that makes an
    /// offer (`ClaudePromptScreen`).
    func showsClaudeOffer(of front: ForegroundProcess?) -> Bool {
        front?.interactiveAgent == .claude && claudePromptScreen?.showsOffer == true
    }

    /// Nil like `claudePromptScreen`, and on a screen that shows more than the box.
    private var claudePromptBox: ClaudePromptBox? {
        TerminalScreenText.activeScreen(terminalSession).flatMap(ClaudePromptBox.init)
    }

    /// What its `claude` in front draws: nil when its terminal has no surface
    /// yet, or shows no prompt box of Claude Code's that Nirux knows.
    private var claudePromptScreen: ClaudePromptScreen? {
        TerminalScreenText.activeScreen(terminalSession).flatMap(ClaudePromptScreen.init)
    }

    func acceptsCloudAnswer(to turn: TimeInterval, foreground: ForegroundProcess, clicked: Bool) -> Bool {
        state.recordPendingTerminalInput()
        readTranscriptPrompts()
        guard !hasExited else { return false }
        if clicked { return state.machine.canAnswerTurn(turn, foreground: foreground) }
        return !state.machine.usedCloudShortcutThisTurn && state.machine.acceptsQuickAnswer(
            to: turn, foreground: foreground, now: state.now.timeIntervalSince1970
        ) && !showsClaudeOffer(of: foreground)
    }

    /// The user's click sends this agent a prompt (see
    /// `AgentStatusMachine.notePromptFromUser`), typed next. `words`: what
    /// they answered, nil for a prompt Nirux wrote.
    func notePromptFromClick(words: String? = nil) {
        tellUserMessage(words, isClicked: true)
        state.machine.notePromptFromUser()
    }

    /// See `AgentStatusMachine.awaitsVerdict`.
    func awaitsTurnEndVerdict(_ request: TurnEndRequest) -> Bool {
        state.machine.awaitsVerdict(request)
    }

    /// See `AgentStatusMachine.applyTurnEndVerdict`.
    func applyTurnEndVerdict(
        _ verdict: TurnEndVerdict,
        for request: TurnEndRequest,
        isUserFocused: Bool
    ) -> AgentAttentionReason? {
        state.machine.applyTurnEndVerdict(verdict, for: request, isUserFocused: isUserFocused)
    }

    /// When the user last typed into this terminal (0: never).
    var lastKeystrokeAt: TimeInterval { state.machine.lastKeystrokeAt }

    /// The oldest dialog (permission, question) the agent may be showing —
    /// even while the column is focused and reads as idle.
    var pendingAgentDialog: AgentPermissionRequest? { state.machine.pendingDialogs.first }

    /// The dialog the foreground `claude` is showing, if any (see
    /// `AgentStatusMachine.visibleDialog`).
    func agentVisibleDialog(foreground: ForegroundProcess?) -> AgentPermissionRequest? {
        state.machine.visibleDialog(foreground: foreground)
    }

    typealias AgentActivity = (status: AgentStatus, codexChoice: AgentAttentionReason?)

    /// Read the foreground Codex's own state between heartbeat ticks, including a dialog over a working turn.
    func taskActivity(foreground: ForegroundProcess?, status: AgentStatus) -> AgentActivity {
        guard let report = state.machine.codexReport(foreground: foreground)?.status else { return (status, nil) }
        if let choice = report.codexChoice { return (.needsAttention, choice) }
        switch report.state {
        case .working: return (.working, nil)
        case .idle: return (.idle, nil)
        case .done: return (agentAttentionReason == .turnFinished ? status : .idle, nil)
        case .blocked, .error: return (status, nil)
        }
    }

    /// The request the sidebar can answer, or whose answer is on its way.
    func sidebarApproval(now: TimeInterval) -> AgentPermissionRequest? {
        state.machine.sidebarApproval(now: now)
    }

    func markApprovalSent(
        requestID: String,
        behavior: PermissionApproval.Behavior,
        now: TimeInterval
    ) -> AgentPermissionRequest? {
        state.machine.markApprovalSent(requestID: requestID, behavior: behavior, now: now)
    }

    func takeUndecidedApprovals(
        where shouldTake: (AgentPermissionRequest) -> Bool = { _ in true }
    ) -> [AgentPermissionRequest] {
        state.machine.takeUndecidedApprovals(where: shouldTake)
    }

    func dropApproval(requestID: String) -> AgentPermissionRequest? {
        state.machine.dropApproval(requestID: requestID)
    }

    // MARK: Stuck agents (see `AgentStuckState`), and Mission `tell`

    func agentStuckState(now: TimeInterval, waitThreshold: TimeInterval?, foreground: ForegroundProcess?) -> AgentStuckState? {
        state.machine.stuckState(
            now: now, waitThreshold: waitThreshold, silence: agentSilence(waitThreshold: waitThreshold), foreground: foreground
        )
    }

    func takeAgentStuckAlert(
        now: TimeInterval,
        waitThreshold: TimeInterval?,
        foreground: ForegroundProcess?
    ) -> AgentAttentionReason? {
        state.machine.takeStuckAlert(
            now: now, waitThreshold: waitThreshold, silence: agentSilence(waitThreshold: waitThreshold), foreground: foreground
        )
    }

    /// What blocks the agent on the user now (see `AgentWait`): a silent
    /// turn past the stuck-agent setting's `waitThreshold` too.
    func agentBlockedWait(now: TimeInterval, waitThreshold: TimeInterval?, foreground: ForegroundProcess?) -> AgentWait? {
        state.machine.blockedWait(now: now, silence: agentSilence(waitThreshold: waitThreshold), foreground: foreground)
    }

    /// The awake clock silences are measured on (`AgentSilence`).
    var awakeClock: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    /// The silence past its threshold, if the transcript's end waits on
    /// Claude's reply: read once per size of it, since nothing grows while
    /// it lasts. Without a transcript, no proof: no silence.
    private func agentSilence(waitThreshold: TimeInterval?) -> AgentSilence? {
        let signs = state.lifeSigns
        guard let since = signs.lastAt, let startedAt = signs.lastWallAt, let transcript = signs.transcript,
              awakeClock() - since >= AgentSilence.threshold(waitThreshold: waitThreshold)
        else { return nil }
        let awaited = transcript.awaited ?? TranscriptLastMessage.awaitedReply(path: transcript.path) ?? .none
        state.lifeSigns.noteAwaited(awaited)
        return awaited == .none ? nil : AgentSilence(since: since, startedAt: startedAt)
    }

    /// What Interrupt would do in the silent turn of `foreground`: refused
    /// where Esc could answer a dialog, open the rewind or close a screen
    /// typed keys left (`silentInterruptRefusal`); else the transcript's
    /// end says whether Claude gives a prompt back. A message Claude took in
    /// mid-turn (a peer's, a poll's) is no prompt of the user's.
    func silentInterruptPlan(foreground: ForegroundProcess?) -> SilentInterruptPlan {
        readTranscriptPrompts()
        if let refusal = state.machine.silentInterruptRefusal(foreground: foreground) { return .refused(refusal) }
        return state.lifeSigns.transcript?.awaited == .prompt ? .givesBackPrompt : .stops
    }

    /// Esc into the turn gone silent at `since` (`AgentSilence.since`), on
    /// the user's click, while it still is (see `silentInterruptPlan`).
    /// A prompt given back ends the turn at once, as the user's draft;
    /// otherwise the turn ends once Claude writes its interrupt (see
    /// `noteInterrupted`).
    func interruptSilentTurn(
        since: TimeInterval, waitThreshold: TimeInterval?, snapshot: ProcessSnapshot, now: TimeInterval
    ) -> SilentInterrupt {
        guard !snapshot.isEmpty else { return .noProcesses }
        let foreground = foregroundProcess(snapshot: snapshot)
        guard case .silent(let silence)? = agentStuckState(now: now, waitThreshold: waitThreshold, foreground: foreground),
              silence.since == since
        else { return .notSilent }
        let plan = silentInterruptPlan(foreground: foreground)
        if case .refused(let refusal) = plan { return .refused(refusal) }
        guard let foreground, let promptAt = sendInterrupt(keepingInFront: foreground.instance) else { return .refused(.notWorking) }
        guard plan == .givesBackPrompt else { return .stopping(promptAt: promptAt) }
        _ = state.machine.noteInterrupted(promptAt: promptAt, now: now)
        state.machine.notePromptGivenBack(now: now)
        return .promptGivenBack
    }

    /// The main thread's turn waits on the model (see
    /// `AgentStatusMachine.awaitsModel`).
    func agentAwaitsModel(foreground: ForegroundProcess?) -> Bool {
        state.machine.awaitsModel(foreground: foreground)
    }

    /// The agent's transcript measures `size` at `now`, epoch seconds (see
    /// `AgentLifeSigns`).
    func noteAgentTranscript(path: String, size: Int64, now: TimeInterval) {
        state.lifeSigns.noteTranscript(path: path, size: size, awake: awakeClock(), wall: now)
    }

    func forgetAgentTranscript() {
        state.lifeSigns.forgetTranscript()
    }

    /// The transcript a silence was read from: where Claude writes the
    /// interrupt an Esc caused.
    var agentTranscriptPath: String? { state.lifeSigns.transcript?.path }

    // MARK: The trust question (see `AgentTrustPrompt`)

    /// Whether to read the screen for the trust question now: the agent
    /// may be asking it, the last read is `readInterval` old, and none is
    /// on its way. True marks a read on its way: end it with
    /// `finishTrustPromptRead`.
    func beginTrustPromptRead(foreground: ForegroundProcess?, now: TimeInterval) -> Bool {
        guard !hasExited, !state.trustPromptReadInFlight, now - state.trustPromptReadAt >= AgentTrustPrompt.readInterval,
              state.machine.watchesForTrustPrompt(foreground: foreground, now: now)
        else { return false }
        state.trustPromptReadInFlight = true
        state.trustPromptReadAt = now
        return true
    }

    /// Reads the rows on screen off the main thread, where Ghostty locks the
    /// terminal for the read, and says on the main thread whether they show
    /// a trust question: nil without a surface to read.
    func readTrustPrompt(completion: @escaping @MainActor @Sendable (Bool?) -> Void) {
        let session = terminalSession
        DispatchQueue.global(qos: .utility).async {
            let shown = session.readViewportText().map(AgentTrustPrompt.isShown(in:))
            DispatchQueue.main.async { @MainActor in completion(shown) }
        }
    }

    func finishTrustPromptRead(shown: Bool?, foreground: ForegroundProcess, now: TimeInterval) {
        state.trustPromptReadInFlight = false
        state.machine.noteTrustPrompt(shown: shown, foreground: foreground, now: now)
    }

    /// The trust question the foreground agent asks, if any.
    func agentTrustPrompt(foreground: ForegroundProcess?) -> AgentTrustPrompt.Sighting? {
        state.machine.visibleTrustPrompt(foreground: foreground)
    }

    var agentMidTurnExit: AgentMidTurnExit? { state.machine.midTurnExit }

    var agentTurnFailure: AgentTurnFailure? { state.machine.turnFailure }

    func noteAgentExited(_ exit: AgentMidTurnExit) {
        state.machine.noteAgentExited(exit)
    }

    func clearAgentMidTurnExit() {
        state.machine.clearMidTurnExit()
    }

    /// Why Resume can't type `continue` now, if it can't (see
    /// `AgentStatusMachine.resumeRefusal`). `foreground` is this terminal's
    /// foreground process in `snapshot`; the failed `claude` may be it or
    /// run under it (a launcher that spawns it).
    func agentResumeRefusal(
        foreground: ForegroundProcess?,
        snapshot: ProcessSnapshot,
        now: TimeInterval
    ) -> AgentResumeRefusal? {
        guard !hasExited, let foreground else { return .notClaude }
        readTranscriptPrompts()
        let refusal = state.machine.resumeRefusal(
            foreground: foreground,
            ownsEmitter: { snapshot.ownsEmitter($0, foreground: foreground) },
            now: now
        )
        guard refusal == nil, agentTurnFailure?.isSignedOut == true else { return refusal }
        // Claude's sign-in screen fires no hook: only an empty box on screen tells.
        return promptShows(nil, of: foreground) ? nil : .notAtPrompt
    }

    /// Resume a turn that failed on an API error: `continue`, typed next,
    /// only when `agentResumeRefusal` allows it. Returns the refusal
    /// otherwise. `byItself`: no click sent it, so the turn stays whoever's
    /// it was (`agentLastPromptTyper`).
    func startResume(snapshot: ProcessSnapshot, now: TimeInterval, byItself: Bool = false) -> AgentResumeRefusal? {
        state.recordPendingTerminalInput()
        let foreground = foregroundProcess(snapshot: snapshot)
        if let refusal = agentResumeRefusal(foreground: foreground, snapshot: snapshot, now: now) { return refusal }
        if !byItself { tellUserMessage(nil) }
        state.machine.markResumeSent(now: now)
        return nil
    }

    /// The Enter of that `continue` went in.
    func noteResumeTyped(byItself: Bool) { state.machine.noteResumeTyped(byItself: byItself) }

    var waitsToGoOn: Bool { agentTurnFailure?.waitsToGoOn == true }

    /// See `AgentStatusMachine.takeSignInProof`.
    func takeSignInProof() -> TimeInterval? { state.machine.takeSignInProof() }

    /// See `AgentTurnFailure.signInHeardAt`.
    func noteSignedIn(at time: TimeInterval, heardAt: TimeInterval) { state.machine.noteSignedIn(at: time, heardAt: heardAt) }

    func leaveCutTurnToUser() { state.machine.leaveCutTurnToUser() }

    /// See `AgentStatusMachine.wentOnAfter`.
    var wentOnAfter: TurnCut? { state.machine.wentOnAfter }

    /// See `AgentStatusMachine.promptFacts`.
    func promptFacts(now: TimeInterval) -> String { state.machine.promptFacts(now: now) }

    /// See `AgentStatusMachine.noteCutTurn`.
    func noteCutTurn(heldBy hold: CutTurnHold) -> Bool { state.machine.noteCutTurn(heldBy: hold) }

    /// What keeps Nirux from sending that turn on by itself: what keeps Resume
    /// from it, or an offer of Claude's on screen, which Enter would accept.
    /// See `AgentStatusMachine.cutTurnHold` too, but for a turn a sign-out cut.
    func cutTurnHold(sleptAt: TimeInterval, snapshot: ProcessSnapshot, now: TimeInterval) -> CutTurnHold? {
        guard offerMayDraw(for: now) == 0 else { return .justEnded }
        if agentTurnFailure?.cut != .signOut, let hold = state.machine.cutTurnHold(sleptAt: sleptAt) { return hold }
        let foreground = foregroundProcess(snapshot: snapshot)
        if let refusal = agentResumeRefusal(foreground: foreground, snapshot: snapshot, now: now) { return .refused(refusal) }
        if saysItShowsADialog(foreground) { return .dialog }
        return showsClaudeOffer(of: foreground) ? .offer : nil
    }

    // MARK: Branch Review comments (docs/design/branch-review.md, section 6.2)

    /// Why a Branch Review's comments can't go into this column's prompt
    /// now, if they can't (see `AgentStatusMachine.reviewSendRefusal`).
    func reviewSendRefusal(snapshot: ProcessSnapshot) -> ReviewSendRefusal? {
        guard !hasExited else { return .noAgent }
        readTranscriptPrompts()
        return state.machine.reviewSendRefusal(foreground: foregroundProcess(snapshot: snapshot))
    }

    /// The folder the agent here works in: the process in front's (where
    /// `claude --worktree` moved it), or else the shell's.
    func agentCwd(snapshot: ProcessSnapshot) -> String? {
        if let instance = foregroundInstance(snapshot: snapshot), instance.pid > 0, instance.pid != state.childPid,
           let folder = Self.cwd(ofExecedProcess: instance.pid) {
            return folder
        }
        return childCwd
    }

    /// The agent running here now, in front or under a program in front (a
    /// launcher: `npx`, `caffeinate`), by the process tree alone: not one
    /// the hooks last named, which may have ended.
    func runningAgent(snapshot: ProcessSnapshot) -> CodingAgent? {
        guard !hasExited, state.childPid > 0 else { return nil }
        if let agent = foregroundProcessName(snapshot: snapshot).flatMap(CodingAgent.init(rawValue:)) { return agent }
        return snapshot.firstDescendantName(of: state.childPid) { CodingAgent(rawValue: $0) != nil }
            .flatMap(CodingAgent.init(rawValue:))
    }

    /// How a paste ended.
    enum PasteOutcome: Equatable, Sendable {
        case pasted
        /// The terminal closed, or refused the rest.
        case closed
        /// Another program came to the front (the agent quit, or was
        /// stopped): the rest isn't written, not to reach a shell.
        case agentLeft
        case cancelled
        /// The agent stopped reading.
        case timedOut
    }

    /// How a paste ended, and how many of its bytes reached the terminal:
    /// none, nothing of it sits anywhere.
    struct PasteResult: Equatable, Sendable {
        let outcome: PasteOutcome
        let written: Int
    }

    /// Writes `text` to the terminal off the main thread: a long paste
    /// fills the terminal's input queue, which empties only as the agent
    /// reads it, so one write would block the app meanwhile, or stop short
    /// of the paste's end. A byte at a time, each once the terminal takes
    /// one (it says so once a byte is free: a longer write could block
    /// past Cancel and the deadline), and only while `process`'s group is
    /// in front: what a shell would read as typed lines never reaches it,
    /// and what the agent left unread is dropped. It counts as typed.
    /// Cancelled, or timed out, the agent still in front, the paste is
    /// ended (`ESC[201~`) if the terminal takes it, so that Claude isn't
    /// left in it. Meanwhile, a wheel scroll's arrows aren't passed on:
    /// inside the paste they would be its text. `done` comes on the main
    /// queue, with when the paste counted as typed (`lastInputAt` then:
    /// later input is someone's).
    func pasteInBackground(
        _ text: String, keepingInFront process: ProcessInstance?, typedByNirux: Bool = false,
        cancelled: @escaping @Sendable () -> Bool,
        done: @escaping @MainActor @Sendable (_ result: PasteResult, _ typedAt: TimeInterval) -> Void
    ) {
        let data = Data(text.utf8)
        // Gone already, it reads as no group: nothing is written.
        let group = process.map { getpgid($0.pid) }
        let fd = hasExited ? nil : state.descriptorForWrite(of: data, byNirux: typedByNirux)
        let typedAt = lastInputAt
        let pasting = state.pasting
        pasting.withLock { $0 += 1 }
        Self.writeInBackground(data, to: fd, group: group, cancelled: cancelled) { result in
            pasting.withLock { $0 -= 1 }
            done(result, typedAt)
        }
    }

    /// The Enter of the user's message, told as theirs. `isAgain`: see `pressEnter`.
    @discardableResult
    func submitPastedPrompt(keepingInFront process: ProcessInstance, isAgain: Bool = false) -> Bool {
        let isTold = !isAgain && tellUserMessage(nil)
        guard pressEnter(keepingInFront: process, isTold: isTold, isAgain: isAgain) else { return false }
        state.machine.notePromptFromUser()
        return true
    }

    /// The Enter of a paste. `isTold`: nobody needs to hear of the user's
    /// message. `isAgain`: the last one did nothing, and counts for both.
    func pressEnter(
        keepingInFront process: ProcessInstance, typedByNirux: Bool = false, isTold: Bool = true, isAgain: Bool = false
    ) -> Bool {
        let enter: UInt8 = 13
        guard press(enter, keepingInFront: process) else { return false }
        if !isAgain { state.noteTypedInput(Data([enter]), byNirux: typedByNirux, isTold: isTold, sendsPaste: true) }
        state.machine.noteUserInput(now: state.now)
        return true
    }

    /// One key, only if `process` is in front as it is written and the
    /// terminal takes it at once.
    private func press(_ key: UInt8, keepingInFront process: ProcessInstance) -> Bool {
        guard !hasExited, !isPasting, !dialogWaitsForKeys, let fd = state.duplicateDescriptor() else { return false }
        defer { close(fd) }
        let group = getpgid(process.pid)
        guard group > 0, tcgetpgrp(fd) == group else { return false }
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { return false }
        defer { _ = fcntl(fd, F_SETFL, flags) }
        return withUnsafeBytes(of: key) { write(fd, $0.baseAddress, 1) } == 1
    }

    /// A long paste is still being written: anything typed now would land
    /// inside it.
    var isPasting: Bool { state.pasting.withLock { $0 > 0 } }

    /// What one write to the terminal surely takes: about what its input
    /// queue holds. A longer text goes through `pasteInBackground`.
    nonisolated static let inputQueueBytes = 1_024

    /// `ESC[200~` and `ESC[201~`.
    private nonisolated static let markerLength = 6

    /// Past this, a paste the agent doesn't read ends.
    nonisolated static let pasteTimeout: TimeInterval = 30

    /// `data` written to `fd`, a descriptor of its own (closed after), off
    /// the main thread; `done` on the main queue.
    private nonisolated static func writeInBackground(
        _ data: Data, to fd: Int32?, group: pid_t?, cancelled: @escaping @Sendable () -> Bool,
        done: @escaping @MainActor @Sendable (PasteResult) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            let result = fd.map { fd in
                defer { close(fd) }
                return writePaste(data, to: fd, group: group, cancelled: cancelled, deadline: Date().addingTimeInterval(pasteTimeout))
            } ?? PasteResult(outcome: .closed, written: 0)
            DispatchQueue.main.async { done(result) }
        }
    }

    /// `data` written to `fd` as the terminal takes it, a byte once
    /// `poll` says one is free (a blocking terminal: a write of more could
    /// block), while `group` (when known) is the terminal's foreground
    /// process group, until `deadline`, unless `cancelled`.
    nonisolated static func writePaste(
        _ data: Data, to fd: Int32, group: pid_t?, cancelled: @Sendable () -> Bool, deadline: Date
    ) -> PasteResult {
        var offset = 0
        let outcome = writePaste(data, to: fd, group: group, cancelled: cancelled, deadline: deadline, offset: &offset)
        return PasteResult(outcome: outcome, written: offset)
    }

    private nonisolated static func writePaste(
        _ data: Data, to fd: Int32, group: pid_t?, cancelled: @Sendable () -> Bool, deadline: Date, offset: inout Int
    ) -> PasteOutcome {
        func writable(_ wait: Int32) -> Bool? {
            var ready = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let count = poll(&ready, 1, wait)
            if count < 0 { return errno == EINTR ? false : nil }
            if ready.revents & Int16(POLLERR | POLLHUP | POLLNVAL) != 0 { return nil }
            return count > 0
        }
        func ended(_ outcome: PasteOutcome) -> PasteOutcome {
            // Still the agent's: its paste ends, rather than wait open; a
            // byte at a time, each the terminal takes at once.
            guard offset > 0, group.map({ tcgetpgrp(fd) == $0 }) ?? true else { return outcome }
            let ending = Date().addingTimeInterval(2)
            var end = Array("\u{1B}[201~".utf8)[...]
            while let byte = end.first, Date() < ending {
                guard let ready = writable(100) else { break }
                if ready, withUnsafePointer(to: byte, { write(fd, $0, 1) }) == 1 { end = end.dropFirst() }
            }
            return outcome
        }
        while offset < data.count {
            if cancelled() { return ended(.cancelled) }
            if let group, tcgetpgrp(fd) != group {
                // What the agent left unread would reach what is in front.
                tcflush(fd, TCIFLUSH)
                return .agentLeft
            }
            if Date() > deadline { return ended(.timedOut) }
            guard let ready = writable(100) else { return .closed }
            if !ready { continue }
            // The paste's markers go whole: Claude gives up on an escape
            // that stalls halfway (the queue is empty at an idle prompt).
            let length = offset == 0 || offset == data.count - markerLength ? min(markerLength, data.count - offset) : 1
            let written = data.withUnsafeBytes { buffer in write(fd, buffer.baseAddress! + offset, length) }
            if written < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                return .closed
            }
            offset += written
        }
        return .pasted
    }

    /// Calls `action(true)` once, on the main thread's next prompt that
    /// goes in after `time` holding `header` (a Branch Review message's
    /// first line, as `AgentHookEvent.reviewHeader` reads it), from
    /// `process` when it is known: what was pasted reached Claude only
    /// once the user submitted it. `action(false)` on a prompt without it
    /// (cleared, or set aside: it is still listened for), and once it can't
    /// be taken any more:
    /// a new session or the session's end (the prompt it sat in is gone),
    /// another `claude`'s prompt, the process gone (`settlePromptWatchers`),
    /// the terminal exited, restarted or closed, or a day later.
    func onNextPrompt(
        after time: TimeInterval, from process: ProcessInstance?, header: String,
        _ action: @escaping @Sendable (_ taken: Bool) -> Void
    ) {
        // Another paste of the same message's header: a prompt can't tell
        // them apart, so the one before (cleared, or joined) is let go,
        // rather than marked sent for what this one holds.
        state.settlePromptWatchers { $0.header == header }
        state.promptWatchers.append(PtyState.PromptWatcher(after: time, process: process, header: header, action: action))
    }

    /// Past this, a paste waiting for its prompt is let go.
    nonisolated static let promptWatchLimit: TimeInterval = 24 * 3600

    /// Lets go of the pastes whose `claude` no longer runs (it quit, the
    /// shell stays), or that waited a day: no hook may come to say so. The
    /// shell's metadata refresh calls it, with its process table.
    func settlePromptWatchers(snapshot: ProcessSnapshot) {
        guard !state.promptWatchers.isEmpty, !snapshot.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        state.settlePromptWatchers { watcher in
            watcher.process.map { !snapshot.contains($0) } == true || now > watcher.after + Self.promptWatchLimit
        }
    }

    /// A descriptor of its own on the terminal, nothing noted (tests).
    func duplicateDescriptorForTests() -> Int32? {
        state.duplicateDescriptor()
    }

    /// Whether a Mission message may be typed now into the prompt of a
    /// `claude` already running at `runningSince` (see
    /// `AgentStatusMachine.isPromptFree`).
    func acceptsMissionMessage(runningSince: TimeInterval, snapshot: ProcessSnapshot, seenByUser: Bool = false) -> Bool {
        missionPromptRefusal(runningSince: runningSince, snapshot: snapshot, seenByUser: seenByUser) == nil
    }

    /// When the last hook event came, of any command (0: none).
    var lastAgentHookAt: TimeInterval { state.machine.lastEventAt }

    /// See `AgentStatusMachine.promptFacts`, and what the session record
    /// of the `claude` in front says.
    /// See `AgentStatusMachine.promptFacts`, and what the session record
    /// of the `claude` in front says (`record`: how to read it).
    func missionPromptFacts(
        now: TimeInterval, snapshot: ProcessSnapshot, record: (ProcessInstance) -> ClaudeSessionRecord.Reading = { sessionRecord(of: $0) }
    ) -> String {
        let facts = foregroundProcess(snapshot: snapshot).flatMap { $0.interactiveAgent == .claude ? $0.instance : nil }
            .map { " record=" + record($0).facts(of: $0, now: now) }
        readTranscriptPrompts()
        return state.machine.promptFacts(now: now) + (facts ?? "")
    }

    /// One wait check can examine the same terminal for several messages,
    /// including a tell's notice and the row's Type it now offer.
    final class MissionScreens {
        struct Reading {
            let prompt: ClaudePromptScreen?
            let emptyBox: Bool
        }
        private var bySession: [ObjectIdentifier: Reading] = [:]

        func read(_ pty: PtySession, agent: CodingAgent, checkingDraft: Bool) -> Reading {
            let key = ObjectIdentifier(pty)
            if let reading = bySession[key] { return reading }
            let reading = pty.readMissionScreen(agent: agent, checkingDraft: checkingDraft)
            bySession[key] = reading
            return reading
        }
    }

    private func readMissionScreen(agent: CodingAgent, checkingDraft: Bool) -> MissionScreens.Reading {
        guard checkingDraft else { return .init(prompt: claudePromptScreen, emptyBox: false) }
        guard !isPasting, readWritten() == true, terminalSession.pendingOutputByteCount == 0,
              let surface = TerminalScreenText.activeSurface(terminalSession),
              let screen = TerminalScreenText.strictActiveScreen(terminalSession, on: surface)
        else { return .init(prompt: nil, emptyBox: false) }
        return .init(prompt: agent == .claude ? ClaudePromptScreen(screen) : nil,
                     emptyBox: MissionPromptBox.isEmpty(screen, agent: agent) == true)
    }

    /// Why `acceptsMissionMessage` says no, nil when it says yes, at `now`.
    /// `seenByUser`: the user says its `claude` with no prompt yet sits at
    /// its prompt (see `ClaudeSessionRecord.Reading.allowsTypingOnSight`).
    /// `record`: how to read the session record of a `claude` with no
    /// prompt yet (a check's own reading, between checks).
    /// A box that is visibly empty can clear a key-based hold. It can't
    /// replace the hook or the session record.
    func missionPromptRefusal(
        runningSince: TimeInterval, snapshot: ProcessSnapshot, seenByUser: Bool = false,
        agent: CodingAgent = .claude, now: TimeInterval = Date().timeIntervalSince1970,
        screens: MissionScreens? = nil, record: (ProcessInstance) -> ClaudeSessionRecord.Reading = { sessionRecord(of: $0) }
    ) -> AgentPromptRefusal? {
        guard !hasExited else { return .noClaude }
        state.recordPendingTerminalInput()
        readTranscriptPrompts()
        let front = foregroundProcess(snapshot: snapshot)
        func refusal(emptyBox: Bool) -> AgentPromptRefusal? {
            state.machine.promptRefusal(
                foreground: front, runningSince: runningSince, seenByUser: seenByUser, agent: agent, emptyBox: emptyBox
            ) {
                seenByUser ? record($0).allowsTypingOnSight(of: $0, now: now) : record($0).showsIdlePrompt(of: $0, now: now)
            }
        }
        let held = refusal(emptyBox: false)
        guard held == nil || held == .draft || held == .noPromptYet else { return held }
        // The last key (including our own paste) can still be on its way
        // to the screen. Never clear a draft on the strength of an old frame.
        let quiet = now - max(lastInputAt, lastDraftInputAt) >= AgentStatusMachine.quietBeforeQuickAnswer
        if held != nil && !quiet { return held }
        // Even a shortcut that leaves no draft can trigger a redraw.
        if held == nil, !quiet, let front, state.machine.missionInputAt(in: front, includingControls: true) != nil { return .verdict }
        guard held != nil || (agent == .claude && !seenByUser) else { return nil }
        let reading = screens?.read(self, agent: agent, checkingDraft: held != nil)
            ?? readMissionScreen(agent: agent, checkingDraft: held != nil)
        if agent == .claude, !seenByUser, let prompt = reading.prompt {
            if prompt.showsOffer { return .offer }
            if offerMayDraw(for: now) > 0 { return .verdict }
        }
        // Suggestions and accepted drafts have identical plain text. A
        // screen can clear a key-based hold, never establish one.
        if held != nil, reading.emptyBox { return refusal(emptyBox: true) }
        return held
    }

    /// How much longer at `now` Claude Code may still draw the offer it
    /// makes at its turn's end (`ClaudePromptScreen`): 0 once settled.
    func offerMayDraw(for now: TimeInterval) -> TimeInterval {
        let sinceTurnEnd = now - state.machine.lastTurnEndedAt
        return (0..<offerSettleTime).contains(sinceTurnEnd) ? offerSettleTime - sinceTurnEnd : 0
    }

    /// Whether `foreground`, the column's `claude`, that took no prompt since
    /// it started, sits at its empty prompt at `now` (see
    /// `AgentStatusMachine.sitsAtFirstPrompt`; `record` as
    /// `missionPromptRefusal` takes it).
    func sitsAtFirstPrompt(
        _ foreground: ForegroundProcess, now: TimeInterval,
        record: (ProcessInstance) -> ClaudeSessionRecord.Reading = { sessionRecord(of: $0) }
    ) -> Bool {
        state.machine.sitsAtFirstPrompt(foreground.instance) { record($0).showsIdlePrompt(of: $0, now: now) }
    }

    /// Whether Enter may follow a paste whose keys went in at `typedAt`, into
    /// the prompt of `process`: no key since, no dialog its hooks listed or,
    /// sooner, its `claude` said it shows, no offer of that `claude` on its
    /// screen, still in front. (Its session record is read apart: it may lag.)
    func mayPressEnter(after typedAt: TimeInterval, for process: ProcessInstance?, snapshot: ProcessSnapshot) -> Bool {
        let front = foregroundProcess(snapshot: snapshot)
        return lastInputAt == typedAt && !dialogWaitsForKeys && front?.instance == process && !showsClaudeOffer(of: front)
            && !saysItShowsADialog(front)
    }

    /// Whether `front`, if a `claude`, last reported itself blocked: one that
    /// died before it took that back says nothing for the next.
    private func saysItShowsADialog(_ front: ForegroundProcess?) -> Bool {
        guard let front, front.agent == .claude else { return false }
        return lastSaid(by: front) == .blocked
    }

    private func lastSaid(by front: ForegroundProcess) -> AgentProgramStatus.State? {
        guard let agent = front.agent, let report = state.said.withLock({ $0.reports[agent] }), report.isFrom(front.instance) else { return nil }
        return report.status.state
    }

    func saysItWorks(_ front: ForegroundProcess) -> Bool { lastSaid(by: front) == .working }

    /// A dialog holds its turn, it doesn't end it.
    func saysItsTurnRuns(_ front: ForegroundProcess) -> Bool { saysItWorks(front) || lastSaid(by: front) == .blocked }

    /// How long a text typed to an agent at work waits for its Enter: a dialog
    /// that opened before the paste has said so by then. A test shortens it.
    var midTurnPause: TimeInterval = 0.15
    /// How long a phone's message, granted, may wait for the prompt to take it,
    /// its Enter for the prompt to show it, and Nirux for Claude to take that
    /// Enter (the others start a turn: `MissionWaitState.startWait`).
    var promptPatience: TimeInterval = 5
    /// The same for Codex, the server's check included: a dialog that opens
    /// behind its prompt shows 1 s after the last key, and Enter approves it.
    var codexPatience: TimeInterval = 0.8
    /// How long the prompt hook of a command may take: past it, its box empty
    /// again says that one without a hook went.
    var commandPatience: TimeInterval = 4

    /// Whether `front`, an agent in the middle of a turn, may be typed to: it
    /// says so through its terminal as by its hooks, and shows no dialog. Not
    /// Antigravity: its dialogs take an Enter before anything tells of them.
    func worksAtPrompt(_ front: ForegroundProcess, runningSince: TimeInterval, snapshot: ProcessSnapshot) -> Bool {
        guard saysItWorks(front) else { return false }
        switch front.interactiveAgent {
        case .claude:
            return missionPromptRefusal(runningSince: runningSince, snapshot: snapshot) == .working
                && Self.sessionRecord(of: front.instance).showsTurn(of: front.instance)
        case .codex: return codexQueueRefusal(runningSince: runningSince, snapshot: snapshot) == .working
        default: return false
        }
    }

    /// How often the state it says changed: a dialog may have come and gone.
    var saidChanges: Int { state.said.withLock { $0.changes } }

    /// Whether Codex rests where Nirux's Esc stopped it, no key since (one
    /// typed on the Mac may leave a draft): its queue waits for a turn's end
    /// there, and only what is typed starts one.
    func restsAfterEsc(_ front: ForegroundProcess) -> Bool {
        front.interactiveAgent == .codex && lastSaid(by: front) == .idle && !hasPromptDraft
            && lastInputAt <= agentTurnInterruptedAt && !startedTurn(since: agentTurnInterruptedAt, by: front.instance)
    }

    private var saidRests: Int { state.said.withLock { $0.rests } }
    /// What Nirux's last Esc found: the same in the turn it went into.
    private var escTurn: (rests: Int, endedAt: TimeInterval)?

    /// A turn, told from the one before and the next: none of it moves while
    /// it runs.
    struct TurnMark: Equatable {
        let process: ProcessInstance
        let rests: Int
        let endedAt, interruptedAt: TimeInterval
        let agyStartedAt: TimeInterval?
    }

    /// The turn of `front` the user may stop: it runs, as the agent says
    /// itself, even behind a dialog, and no Esc of Nirux's went into it yet.
    func stoppableTurn(of front: ForegroundProcess) -> TurnMark? {
        guard saysItsTurnRuns(front) else { return nil }
        var agyStartedAt: TimeInterval?
        switch front.interactiveAgent {
        case .claude:
            readTranscriptPrompts()
            guard [nil, .dialog].contains(state.machine.stopRefusal(foreground: front)) else { return nil }
        case .codex where escTurn?.rests != saidRests: break
        case .agy:
            // A sign-in or trust screen can say blocked before any turn.
            guard let turn = agyTurn, turn.process == front.instance, turn.ended == nil, escTurn?.rests != saidRests else { return nil }
            agyStartedAt = turn.startedAt
        default: return nil
        }
        return TurnMark(process: front.instance, rests: saidRests, endedAt: agentLastTurnEndedAt,
                        interruptedAt: agentTurnInterruptedAt, agyStartedAt: agyStartedAt)
    }

    /// A dialog Esc would answer is open in `front`, as any of its signs tells.
    func showsDialog(_ front: ForegroundProcess) -> Bool {
        dialogWaitsForKeys || lastSaid(by: front) == .blocked || agyDialogWaits(of: front.instance)
            || front.interactiveAgent == .claude && Self.sessionRecord(of: front.instance).showsWait(of: front.instance)
    }

    /// Its `claude` rests with text in its box and its turn never said it
    /// ended: the Esc of `time` came before its first word.
    func gavePromptBack(since time: TimeInterval) -> Bool {
        let report = state.said.withLock { $0.reports[.claude] }
        return report?.status.state == .idle && (report?.at ?? 0) >= time && agentLastTurnEndedAt == escTurn?.endedAt
            && claudePromptBox?.isEmpty == false
    }

    /// Whether the prompt of `front` shows `text` and nothing else, nil for an
    /// empty one. Only Claude's is read: what the others say of themselves
    /// tells their dialogs.
    func promptShows(_ text: String?, of front: ForegroundProcess) -> Bool {
        if [.codex, .agy].contains(front.interactiveAgent) { return true }
        guard front.interactiveAgent == .claude, terminalSession.pendingOutputByteCount == 0, let box = claudePromptBox else { return false }
        return text.map(box.holds) ?? box.isEmpty
    }

    /// Takes in what the agent already wrote, before a key goes to it, and
    /// says whether that was all: nil when the queue doesn't answer, stuck on
    /// a reply to an agent that reads nothing. The main thread waits 50 ms.
    func readWritten() -> Bool? {
        let isRead = OSAllocatedUnfairLock(initialState: false)
        let reading = DispatchWorkItem { [state, terminalSession, fd = state.ptyFd] in
            let tookAll = state.readWritten(fd, into: terminalSession)
            isRead.withLock { $0 = tookAll }
        }
        readQueue.async(execute: reading)
        return reading.wait(timeout: .now() + 0.05) == .success ? isRead.withLock { $0 } : nil
    }

    /// How many times in a row that queue may not answer: each stalls the interface.
    static let readWrittenTries = 3

    /// Its `claude` read the prompt sent with the Enter of `time`, as its
    /// transcript tells.
    func readPrompt(enteredAt time: TimeInterval) -> Bool {
        readTranscriptPrompts()
        return state.machine.readEnters.contains(time)
    }

    /// The Enter, that of `time` or a later one, with which `front` took
    /// `text`: it started a turn, or Claude's hook told of a prompt, at work
    /// too. That one may be another's: `text` left the box, where only that
    /// Enter could take it (`provesByBox`), or else a prompt typed there did.
    /// A command may start none (`commandPatience`).
    func enterThatSent(_ text: String, provesByBox: Bool, since time: TimeInterval, by front: ForegroundProcess) -> TimeInterval? {
        guard front.interactiveAgent == .claude else { return startedTurn(since: time, by: front.instance) ? time : nil }
        guard let toldAt = agentLastPromptAt, toldAt > time else {
            guard provesByBox, TypedPromptSanitizer.readsAsCommand(text),
                  state.now.timeIntervalSince1970 - lastInputAt >= commandPatience, promptShows(nil, of: front) else { return nil }
            state.machine.noteBoxEmptied(byEnterOf: lastInputAt)
            return lastInputAt
        }
        guard terminalSession.pendingOutputByteCount == 0, !promptShows(text, of: front) else { return nil }
        if provesByBox, claudePromptBox != nil { return lastInputAt <= toldAt ? lastInputAt : time }
        readTranscriptPrompts()
        return state.machine.boxEmptiedAt.flatMap { $0 >= time ? $0 : nil }
    }

    /// Whether `text`, pasted at `time`, is still at the prompt of `front`: no
    /// Enter since, or Claude's box shows it all the same.
    func keepsPaste(_ text: String, since time: TimeInterval, of front: ForegroundProcess) -> Bool {
        lastEnter(since: time) == nil || front.interactiveAgent == .claude && promptShows(text, of: front)
    }

    /// The last Enter after `time` a prompt may have left with.
    func lastEnter(since time: TimeInterval) -> TimeInterval? {
        let last = state.machine.lastSubmitAt
        return last > time ? last : nil
    }

    /// Codex read the prompt sent with the Enter of `time`.
    func noteCodexRead(enteredAt time: TimeInterval) { state.machine.noteBoxEmptied(byEnterOf: time) }

    /// The session record of `process`, a `claude`, in the config folder
    /// its own environment names, else Nirux's, which its terminal inherits
    /// (macOS hides a system binary's); a relative one is the process's,
    /// against its working directory.
    static func sessionRecord(
        of process: ProcessInstance, inherited: [String: String] = ProcessInfo.processInfo.environment
    ) -> ClaudeSessionRecord.Reading {
        let own = ProcessSnapshot.environment(of: process.pid)
        let url = ClaudeSessionRecord.url(pid: process.pid, environment: own.isEmpty ? inherited : own) {
            cwd(ofExecedProcess: process.pid)
        }
        return ClaudeSessionRecord.read(at: url)
    }

    /// See `AgentStatusMachine.codexQueueRefusal`.
    func codexQueueRefusal(runningSince: TimeInterval, snapshot: ProcessSnapshot) -> AgentPromptRefusal? {
        guard !hasExited else { return .noClaude }
        return state.machine.codexQueueRefusal(foreground: foregroundProcess(snapshot: snapshot), runningSince: runningSince)
    }

    /// Whether `process`, the column's `codex` or `agy`, started a turn
    /// after `time` (what it said through OSC 7501), or with the Enter of
    /// `time`, which dates `agy`'s.
    func startedTurn(since time: TimeInterval, by process: ProcessInstance) -> Bool {
        if let turn = state.machine.agyTurn, turn.process == process, turn.startedAt >= time { return true }
        guard let worked = state.machine.codexWorked, worked.at > time else { return false }
        return worked.process.map { $0 == process } ?? (process.startedAt <= worked.at)
    }

    /// The last turn this terminal's `agy` ran (`AgentStatusMachine.agyTurn`).
    var agyTurn: AgentStatusMachine.AgyTurn? { state.machine.agyTurn }

    /// Whether a dialog of `agy` waits for a key that answers it: an arrow
    /// moves in it and leaves it open.
    func agyDialogWaits(of agy: ProcessInstance) -> Bool { state.machine.agyAnswering && state.machine.agyReporter == agy }

    /// See `AgentStatusMachine.agyFacts`.
    func agyFacts(_ agy: ForegroundProcess?, now: TimeInterval) -> String {
        state.machine.agyFacts(agy, now: now)
    }

    /// See `AgentStatusMachine.codexFacts`.
    func codexFacts(now: TimeInterval) -> String {
        state.machine.codexFacts(now: now)
    }

    /// Whether `process`, the column's `agy`, ran a turn or sits at its
    /// first prompt (`AgentStatusMachine.agyFirstPromptRefusal`).
    func hasAgyPrompt(_ process: ForegroundProcess) -> Bool {
        state.machine.agyTurn?.process == process.instance || state.machine.agyFirstPromptRefusal(process) == nil
    }

    func finishedMissionTurn(in foreground: ForegroundProcess, after sentAt: TimeInterval) -> Bool {
        switch foreground.interactiveAgent {
        case .agy:
            guard let turn = state.machine.agyTurn, turn.process == foreground.instance else { return false }
            return turn.startedAt >= sentAt && turn.ended != nil
        case .codex:
            guard startedTurn(since: sentAt, by: foreground.instance),
                  let report = state.machine.codexReport(foreground: foreground) else { return false }
            return [.done, .idle, .error].contains(report.status.state)
        case .claude: return finishedTurn(afterTypingAt: sentAt)
        default: return false
        }
    }

    /// See `AgentStatusMachine.finishedTurn(afterTypingAt:)`.
    func finishedTurn(afterTypingAt typedAt: TimeInterval) -> Bool {
        readTranscriptPrompts()
        return state.machine.finishedTurn(afterTypingAt: typedAt)
    }

    /// Requests whose dialogs a prompt typed at the box closed, as its
    /// transcript told: their receivers wait for nothing (main queue).
    var onApprovalsAbandoned: (([AgentPermissionRequest]) -> Void)?
    /// The user typed a prompt to its agent, at the box or elsewhere, as its
    /// hook or its transcript line told, with its time
    /// (`AgentStatusMachine.lastPromptByUserAt`). Not one Nirux typed, nor
    /// one Claude took in by itself (main queue).
    var onUserPrompt: ((TimeInterval) -> Void)?

    /// Every key and paste up to now, those ghostty just wrote included.
    var typedInput: TypedInput {
        state.recordPendingTerminalInput()
        return state.typedInput
    }

    /// A message Nirux hands the agent without the terminal is no typed one.
    func noteDelivered(_ message: String) { state.noteDelivered(message) }

    /// The transcript of the `claude` in front, as its hooks name it.
    var transcriptPath: String? { state.transcriptPrompts?.path }

    /// What the transcript of the `claude` in front gained since the last
    /// read: who sent its prompts (see
    /// `AgentStatusMachine.noteTranscriptPrompt`). Read before Nirux
    /// decides what to type into its prompt, and at each heartbeat.
    func readTranscriptPrompts() {
        guard var reader = state.transcriptPrompts else { return }
        _ = reader.readAppended(budget: Self.transcriptPromptBudget)
        let prompts = reader.takePrompts()
        state.transcriptPrompts = reader
        let userPromptBefore = state.machine.lastPromptByUserAt
        let abandoned = prompts.flatMap { state.machine.noteTranscriptPrompt($0) }
        if !abandoned.isEmpty { onApprovalsAbandoned?(abandoned) }
        noteUserPrompt(since: userPromptBefore)
        for prompt in prompts where prompt.typed { tellMessageFromElsewhere(at: prompt.submittedAt ?? prompt.at) }
    }

    private func noteUserPrompt(since before: TimeInterval?) {
        guard let typedAt = state.machine.lastPromptByUserAt, typedAt != before else { return }
        onUserPrompt?(typedAt)
    }

    /// A person's message that no Enter here sent: from Remote Control. A
    /// conversation resumed holds older ones, one Nirux launches starts with
    /// its prompt.
    private func tellMessageFromElsewhere(at time: TimeInterval) {
        let startedAt = max(state.startedAt, state.machine.conversationChangedAt)
        guard time > startedAt else { return }
        let isFirst = conversationReadFrom != startedAt
        conversationReadFrom = startedAt
        guard !state.takeKnownMessage(at: time, since: startedAt) else { return }
        guard !isFirst || time - startedAt > Self.launchPromptDelay || state.userPressedEnterLast(before: startedAt) else { return }
        onUserMessage?(UserMessage(at: time, text: nil, question: nil))
    }

    private static let launchPromptDelay: TimeInterval = 30
    /// The start of the conversation whose first message was read.
    private var conversationReadFrom: TimeInterval?

    /// Something the user sends the agent in front.
    struct UserMessage {
        let at: TimeInterval
        /// Nil unless they typed all of it, or clicked it.
        let text: String?
        /// An agent proposes the words of a click.
        var isClicked = false
        /// What the agent asked, the message its answer.
        let question: AgentStatusMachine.AskedQuestion?
    }

    /// Called before the message reaches the agent (main queue): a merge can
    /// follow at once.
    var onUserMessage: ((UserMessage) -> Void)?

    /// `isClicked`: on the question Nirux shows, not the last one on screen.
    /// Whether a message to the agent was told, no dialog's key.
    @discardableResult
    private func tellUserMessage(_ text: String?, isClicked: Bool = false) -> Bool {
        guard let onUserMessage else { return false }
        let snapshot = ProcessSnapshot()
        let front = foregroundProcess(snapshot: snapshot)
        guard snapshot.isEmpty || front.map({ runsAgent($0, snapshot: snapshot) }) == true else { return false }
        // A dialog takes them, not the question. An empty Enter may take in a suggested prompt: nobody knows its words.
        let isAnswer = !dialogWaitsForKeys && text?.isEmpty != true
        let shown = isClicked ? agentQuestion(foreground: front) : nil
        let question = shown ?? state.machine.answeredQuestion(foreground: front)
        onUserMessage(UserMessage(
            at: state.now.timeIntervalSince1970, text: isAnswer ? text : nil, isClicked: isClicked, question: isAnswer ? question : nil
        ))
        return !dialogWaitsForKeys
    }

    /// `front` is an agent, or a launcher (`npx`, `caffeinate`) over one.
    private func runsAgent(_ front: ForegroundProcess, snapshot: ProcessSnapshot) -> Bool {
        front.interactiveAgent != nil || front.agent == nil && !Shell.isShell(front.name)
            && snapshot.firstDescendantName(of: front.instance.pid) { CodingAgent(rawValue: $0) != nil } != nil
    }

    /// Whether `keys` may answer the dialog of Codex or Antigravity, which
    /// don't say which do: any may.
    private func mayAnswerDialog(_ keys: Data) -> Bool {
        keys.count == 1
            && (state.machine.agyAnswering || state.said.withLock { $0.reports.values.contains { $0.status.state == .blocked } })
    }

    /// Once per dialog, before its first key, and again where a merge or an act could tell two keys apart.
    private func tellDialogAnswer() {
        let (dialog, now) = (state.said.withLock { $0.dialogs }, state.now.timeIntervalSince1970)
        if let toldDialog, toldDialog.dialog == dialog, now - toldDialog.at < Agreement.Log.clockSlack { return }
        if tellUserMessage(nil) { toldDialog = (dialog, now) }
    }

    private var toldDialog: (dialog: Int, at: TimeInterval)?

    /// A read on the main queue stays short; a long tool output takes a few.
    private static let transcriptPromptBudget = 4 * 1024 * 1024
    /// Where reading a transcript starts: the prompt of the hook that named
    /// it may be written already.
    private static let transcriptPromptTail = 256 * 1024

    /// Whether `foreground`, the column's `claude`, took a prompt since it
    /// started (see `AgentStatusMachine.prompt(since:)`); nil while no hook
    /// of it reached the column, as for a `claude` without Nirux's hooks:
    /// nothing tells.
    func agentTookPrompt(since foreground: ForegroundProcess) -> Bool? {
        guard state.machine.hookAgent == .claude else { return nil }
        return state.machine.prompt(since: foreground.instance.startedAt) != nil
    }

    /// The user's login shell ($SHELL) when it's a mainstream
    /// POSIX-compatible one, else zsh. Restricted to an allowlist because
    /// command-backed columns launch it with zsh-style `-i -l -c` flags
    /// that exotic shells (nu, xonsh, elvish) reject — for those users the
    /// hardcoded /bin/zsh was the working behavior. Computed once — checked
    /// in the parent process, never post-fork.
    static let defaultShell: String = {
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? ""
        if shell.hasPrefix("/"), Shell.launchable.contains((shell as NSString).lastPathComponent),
           FileManager.default.fileExists(atPath: shell) {
            return shell
        }
        return "/bin/zsh"
    }()

    /// Compute agent status. With Claude Code hooks installed, lifecycle
    /// events (prompt submitted, tool call, turn stop, permission request)
    /// are authoritative; agents without hooks fall back to output-activity
    /// detection. Called on the heartbeat with a shared process snapshot;
    /// `processTableRead` false when that snapshot came back empty;
    /// `claudeFiredHooks` per `ColumnState.claudeHooksFired(inFront:)` (see
    /// `AgentStatusMachine.tick`).
    func agentStatus(
        foregroundProcess: ForegroundProcess?,
        isUserFocused: Bool,
        processTableRead: Bool,
        claudeFiredHooks: Bool
    ) -> AgentStatus {
        let fgName = processTableRead ? foregroundProcess?.name ?? "" : nil
        if processTableRead { state.machine.keepProgramStatus(of: foregroundProcess?.instance) }
        readTranscriptPrompts()
        return state.machine.tick(
            fgName: fgName, claudeFiredHooks: claudeFiredHooks, isUserFocused: isUserFocused, now: state.now
        )
    }

    /// Apply a hook event routed by AgentHookCenter (main queue).
    /// `firedAttention` means the column flipped INTO needsAttention — the
    /// caller then fires the workspace-level notification path.
    @discardableResult
    func applyAgentHook(_ event: AgentHookEvent, isUserFocused: Bool) -> AgentHookOutcome {
        // The transcript its own `claude` writes: who sent each prompt.
        if event.kind == .claude, event.agentID == nil, let path = event.transcriptPath, state.transcriptPrompts?.path != path {
            state.transcriptPrompts = TranscriptPromptReader(path: path, tailBytes: Self.transcriptPromptTail)
            state.machine.readsTranscript = true
        }
        let dialogsBefore = state.machine.pendingDialogs.count
        let userPromptBefore = state.machine.lastPromptByUserAt
        let outcome = state.machine.apply(event, isUserFocused: isUserFocused)
        noteUserPrompt(since: userPromptBefore)
        state.lifeSigns.note(awake: awakeClock(), wall: event.timestamp)
        if event.agentID == nil, !state.promptWatchers.isEmpty { state.settlePromptWatchers(on: event) }
        let dialogs = state.machine.pendingDialogs
        if dialogs.count != dialogsBefore {
            // Stale-gate reports need the trail: which event opened or
            // closed what (NIRUX_TERM_DEBUG=1).
            NiruxDebugLog.log("agent dialogs \(dialogsBefore)→\(dialogs.count) on \(event.name.rawValue) "
                + "agent=\(event.agentID ?? "main"): "
                + dialogs.map { "\($0.toolName ?? "?")[\($0.key ?? "-")]" }.joined(separator: ","))
        }
        return outcome
    }

    /// Last computed agent state (no snapshot needed — read from persistent state)
    var cachedAgentState: AgentStatus { state.machine.state }

    /// Epoch seconds of the agent's last sign of life: output that wasn't
    /// input echo (since the foreground command started), a hook event (of
    /// any command), or an agent of Codex's read at work. 0 = none.
    var lastAgentActivityAt: TimeInterval { max(state.machine.lastReadAt, state.machine.lastEventAt, state.codexAgents?.seenAtWorkAt ?? 0) }

    /// The recognized agent the last status tick saw in the foreground.
    var lastSeenAgent: CodingAgent? { state.machine.lastForegroundName.flatMap(CodingAgent.init(rawValue:)) }

    var lastSeenRunningAgent: Bool { lastSeenAgent != nil }

    /// The agent whose hook events reached this session: closing only
    /// trusts an "idle" status that hooks drive.
    var hookAgent: CodingAgent? { state.machine.hookAgent }

    /// A recognized agent that closing this terminal would kill: the
    /// foreground process, or any descendant of the shell — a job suspended
    /// with ^Z, or an agent under a wrapper, dies with the PTY too. Fails
    /// closed: an empty snapshot, or a turn the status machine still sees
    /// in flight, falls back to the heartbeat's last view of the agent — so
    /// an agent that exited since the last tick (≤ 2 s) may still prompt.
    func terminalAgent(snapshot: ProcessSnapshot) -> CodingAgent? {
        guard !hasExited, state.childPid > 0 else { return nil }
        if let agent = runningAgent(snapshot: snapshot) { return agent }
        guard snapshot.isEmpty || cachedAgentState != .idle else { return nil }
        return state.machine.lastForegroundName.flatMap(CodingAgent.init(rawValue:)) ?? state.machine.hookAgent
    }

    /// Nirux types prompts (PR Feedback's Address, "Ask Agent Why CI
    /// Failed") only while an agent driven by hooks is in front. Claude's
    /// hooks report the dialogs such a prompt must not answer; an agent
    /// read from its output says nothing of them, so its permission prompt
    /// looks like any silence and a prompt could land on it. (Codex's
    /// notify reports turn ends only: the same blind spot, accepted.) A
    /// stable UUID alone is not enough: the same column can later fall
    /// back to an idle shell.
    func acceptsTypedPrompts(snapshot: ProcessSnapshot) -> Bool {
        guard !hasExited else { return false }
        return foregroundProcessName(snapshot: snapshot).flatMap(CodingAgent.init(rawValue:))?.statusSource == .hooks
    }

    /// Clear attention flag (user has seen it)
    func clearAgentAttention() {
        state.machine.clearAttention()
    }

    /// Name of the foreground process (e.g. "zsh", "node", "claude").
    /// Shows what's running right now — no caching, no filtering.
    func foregroundProcessName(snapshot: ProcessSnapshot) -> String? {
        // childPid is cleared on exit — pid 0 would resolve to kernel_task.
        guard state.childPid > 0 else { return nil }
        return state.foregroundProcess(snapshot: snapshot)?.name
    }

    func foregroundProcess(snapshot: ProcessSnapshot) -> ForegroundProcess? {
        state.foregroundProcess(snapshot: snapshot)
    }

    func foregroundInstance(snapshot: ProcessSnapshot) -> ProcessInstance? {
        guard let shellPID else { return nil }
        return snapshot.foregroundInstance(shellPID: shellPID)
    }

    func isProcessInForegroundJob(
        _ process: ProcessInstance,
        snapshot: ProcessSnapshot
    ) -> Bool {
        state.isProcessInForegroundJob(process, snapshot: snapshot)
    }

    /// Returns the cwd of the child process (follows cd), nil until the
    /// shell has exec'd.
    /// Uses `proc_pidinfo(PROC_PIDVNODEPATHINFO)` — `/proc` isn't available
    /// on macOS and `proc_pidpath` gives the executable path, not the cwd.
    var childCwd: String? {
        guard state.childPid > 0 else { return nil }
        return Self.cwd(ofExecedProcess: state.childPid)
    }

    /// Nil until `pid` has exec'd. Before that, the child `start` forked
    /// may not have reached its `chdir` yet and still sits in Nirux's own
    /// working directory (`/` for the app, the checkout under `swift test`):
    /// an editor, a save or a file picker reading it would root itself
    /// there. The flag is read first: a fork starts without it, it never
    /// clears, and the `chdir` comes before the exec, so the cwd read after
    /// it is the shell's.
    static func cwd(ofExecedProcess pid: pid_t) -> String? {
        var bsdInfo = proc_bsdshortinfo()
        let bsdSize = Int32(MemoryLayout<proc_bsdshortinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &bsdInfo, bsdSize) == bsdSize,
              bsdInfo.pbsi_flags & UInt32(PROC_FLAG_EXEC) != 0 else { return nil }
        // Use proc_pidinfo with PROC_PIDVNODEPATHINFO to get cwd
        var info = proc_vnodepathinfo()
        let size = MemoryLayout<proc_vnodepathinfo>.size
        let ret = proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, Int32(size))
        guard ret == size else { return nil }
        return withUnsafePointer(to: &info.pvi_cdir.vip_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { cpath in
                String(cString: cpath)
            }
        }
    }

    init() {
        let st = state
        terminalSession = InMemoryTerminalSession(
            write: { data in
                guard !st.dropsDuringPaste(data) else { return }
                st.noteTerminalWrite(data)
                st.writeToPty(data)
            },
            resize: { viewport in
                st.resize(cols: Int(viewport.columns), rows: Int(viewport.rows))
            }
        )
    }

    /// Keys reached the prompt since it last emptied (see
    /// `AgentStatusMachine.hasDraft`).
    var hasPromptDraft: Bool {
        state.recordPendingTerminalInput()
        readTranscriptPrompts()
        return state.machine.hasDraft
    }

    /// Words were at the prompt when its terminal exited, or typed since:
    /// they stay on screen until it restarts.
    var leftDraft: Bool { state.exitedWithDraft || hasPromptDraft }

    /// A command may be typed at its shell and not run.
    var mayHoldCommand: Bool { hasPromptDraft && state.machine.mayHoldCommand }

    /// What ending `front` loses from its prompt: as Claude's box shows it,
    /// else as the keys typed there may have left it.
    func unsentText(at front: ForegroundProcess?) -> UnsentText? {
        guard hasPromptDraft else { return nil }
        guard front?.interactiveAgent == .claude, terminalSession.pendingOutputByteCount == 0, let box = claudePromptBox
        else { return state.machine.mayHoldText ? .unread : nil }
        return box.isEmpty ? nil : box.text.map(UnsentText.read) ?? .unread
    }

    var taskResumeDraft: TimeInterval? {
        guard !hasExited, hasPromptDraft else { return nil }
        return state.machine.lastDraftInputAt
    }

    /// Send raw bytes directly to the PTY, bypassing ghostty.
    /// Used for keys that ghostty's inMemory backend doesn't route correctly
    /// (e.g. Enter when Claude Code enables kitty keyboard protocol).
    /// `typedByNirux`: a message Nirux types itself, not for the user.
    func sendRaw(_ data: Data, typedByNirux: Bool = false) {
        var isTold = false
        if !typedByNirux {
            if data == AgentStatusMachine.enterKey {
                isTold = tellUserMessage(typedInput.typedLine)
            } else if dialogWaitsForKeys {
                if AgentStatusMachine.answersApproval(data) { tellUserMessage(nil) }
            } else if mayAnswerDialog(data) {
                tellDialogAnswer()
            }
        }
        state.noteTypedInput(data, byNirux: typedByNirux, isTold: isTold)
        state.writeToPty(data)
    }

    /// Terminal replies start with ESC. So do bracketed pastes and
    /// extended control keys, which can put text in the prompt.
    static func isUserText(_ data: Data) -> Bool {
        guard let first = data.first else { return false }
        return first != 0x1B || data.starts(with: "\u{1B}[200~".utf8) || AgentStatusMachine.isControlKey(data)
    }

    func sendRaw(_ string: String, typedByNirux: Bool = false) {
        if let data = string.data(using: .utf8) {
            sendRaw(data, typedByNirux: typedByNirux)
        }
    }

    /// Resize the PTY (notify the shell of new terminal dimensions)
    func resize(cols: Int, rows: Int) {
        state.resize(cols: cols, rows: rows)
    }

    /// Whether keys reach the program in front as they are typed (vim, htop):
    /// in line mode, a key waits for Return, then for whoever reads next.
    var readsKeysAsTyped: Bool {
        var attributes = termios()
        guard state.ptyFd >= 0, tcgetattr(state.ptyFd, &attributes) == 0 else { return false }
        return attributes.c_lflag & tcflag_t(ICANON) == 0
    }

    /// Force a SIGWINCH to the foreground process group so TUI apps redraw.
    /// Uses tcgetpgrp() to target the entire group (zsh + codex/claude/vim etc.)
    func forceRedraw() {
        guard state.ptyFd >= 0, state.childPid > 0 else { return }
        state.markTerminalRedraw()
        state.lastCols = 0
        state.lastRows = 0
        // Send to the foreground process group of the terminal
        let pgrp = tcgetpgrp(state.ptyFd)
        if pgrp > 0 {
            killpg(pgrp, SIGWINCH)
        } else {
            kill(state.childPid, SIGWINCH)
        }
    }

    @MainActor var hasInitialViewport: Bool { state.hasInitialViewport }

    /// Called on the main queue when the terminal reports the grid its surface is laid out at
    /// while no shell runs.
    var onInitialViewport: (() -> Void)? {
        get { state.onInitialViewport }
        set { state.onInitialViewport = newValue }
    }

    /// The grid the terminal's surface is laid out at, as its view says: its report through
    /// `resize` comes after, and a new surface first reports Ghostty's default size.
    @MainActor func noteLaidOutGrid(cols: Int, rows: Int) {
        state.laidOutCols = cols
        state.laidOutRows = rows
    }

    func start(
        shell: String = "/bin/zsh",
        args: [String] = ["-l"],
        cwd: String,
        cols: Int = 80,
        rows: Int = 24,
        environment: [String: String] = [:]
    ) {
        guard !state.isClosed else { return }
        var variables: [String: String?] = [
            "PATH": Shell.effectivePath,
            "TERM": "xterm-256color",
            "LANG": "en_US.UTF-8",
            // libghostty-spm sets it in Nirux's process for its own exec
            // backend; a shell finding it would source Ghostty's
            // integration, which Nirux's terminals never had.
            "GHOSTTY_RESOURCES_DIR": nil
        ]
        variables.merge(environment) { $1 }
        if Persistence.load()?.settings?.claudeNoFlicker != false { variables["CLAUDE_CODE_NO_FLICKER"] = "1" }
        let program = ForkedProgram(path: shell, arguments: [shell] + args, changing: variables, in: cwd)
        defer { program.free() }

        // A sized surface may not send another resize before the user changes the window.
        let initialCols = state.pendingCols > 0 ? state.pendingCols : cols
        let initialRows = state.pendingRows > 0 ? state.pendingRows : rows
        NiruxDebugLog.log("pty start cols=\(initialCols) rows=\(initialRows) (pending \(state.pendingCols)x\(state.pendingRows))")

        var ws = winsize()
        ws.ws_col = UInt16(initialCols)
        ws.ws_row = UInt16(initialRows)

        var fd: Int32 = 0
        let pid = forkpty(&fd, nil, nil, &ws)

        if pid == 0 { program.run() }

        guard pid > 0 else {
            // Fork failed — keep the session in the exited state so the
            // restart overlay stays actionable instead of dead-ending.
            state.hasExited = true
            state.onProcessExit?()
            return
        }
        // Else every later shell holds this terminal too, and closing it hangs nothing up.
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        state.ptyFd = fd
        state.childPid = pid
        state.hasExited = false
        state.lastCols = initialCols
        state.lastRows = initialRows
        state.markPtyStarted()

        // Read PTY output → feed to terminal for rendering
        let session = terminalSession
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: readQueue)
        source.setEventHandler { [state, fd] in
            // Itself, never `state.readSource`: the main queue may be letting go of it.
            if !state.read(fd, into: session) { source.cancel() }
        }
        source.setCancelHandler { [state, readQueue, fd] in
            // Closed once neither queue uses it: its number can go to another file.
            DispatchQueue.main.async {
                if state.ptyFd == fd { state.ptyFd = -1 }
                readQueue.async { close(fd) }
            }
        }
        source.resume()
        state.readSource = source

        // Watch for shell exit — without this a dead shell leaves a mute
        // terminal with no way to know (or restart). Also reaps the zombie.
        state.exitSource?.cancel()
        let exitSource = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        exitSource.setEventHandler { [state] in
            var status: Int32 = 0
            _ = waitpid(pid, &status, 0)
            // Left armed, the read source would spin at EOF (or, when a
            // grandchild holds the pty open, never fire at all), leaking
            // the fd its cancel handler closes.
            state.readSource?.cancel()
            state.readSource = nil
            state.ptyFd = -1
            // Clear childPid so deinit can't SIGTERM whatever process later
            // recycles this pid, and process attribution stops resolving
            // the dead shell's identity.
            state.childPid = 0
            state.hasExited = true
            state.recordPendingTerminalInput()
            state.exitedWithDraft = state.machine.hasDraft
            state.machine.reset()
            state.expirePromptWatchers()
            state.onProcessExit?()
        }
        exitSource.resume()
        state.exitSource = exitSource
    }

    /// The shell hangs up, as when its window closes: it hangs its jobs up,
    /// then exits. (Its last release would SIGTERM it, whenever that comes.)
    func hangUp() {
        if state.childPid > 0 { kill(state.childPid, SIGHUP) }
    }

    /// Hangs its shell up, then once more if, until cancelled, that very shell
    /// comes to its prompt after it: a bash still starting can miss the first.
    /// Any other takes it, and a second would cut its exit trap short.
    @MainActor
    func hangUpAgainIfMissed() -> Task<Void, Never> {
        let front = foregroundInstance(snapshot: ProcessSnapshot())
        let starting = front?.pid == shellPID && !readsKeysAsTyped ? front : nil
        hangUp()
        return Task { [weak self] in
            while let starting, (try? await Task.sleep(for: .seconds(1))) != nil, let self {
                guard readsKeysAsTyped, foregroundInstance(snapshot: ProcessSnapshot()) == starting else { continue }
                // Reaped on the main queue only, it still has its pid here.
                kill(starting.pid, SIGHUP)
                return
            }
        }
    }

    /// A start scheduled before, or asked for later, then forks nothing.
    func markClosed() { state.isClosed = true }

    deinit {
        // The last release may come from a paste's thread, as the main queue
        // hears that the shell ended and clears its pid and sources.
        DispatchQueue.main.async { [state] in
            state.exitSource?.cancel()
            state.readSource?.cancel()
            state.expirePromptWatchers()
            guard state.childPid > 0 else { return }
            kill(state.childPid, SIGTERM)
            Self.reapOnceEnded(state.childPid)
        }
    }

    /// Holds no thread meanwhile: a shell that ignores its signals keeps only
    /// this source, until it ends or Nirux quits.
    private static func reapOnceEnded(_ pid: pid_t) {
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global(qos: .utility))
        source.setEventHandler {
            // Not WNOHANG: the exit is told a moment before it can be read.
            waitpid(pid, nil, 0)
            source.cancel()
        }
        source.resume()
    }
}

/// What the agents of a terminal said of themselves, and how often that
/// changed, a turn's end aside.
private struct Said {
    var reports: [CodingAgent: AgentStatusMachine.ReportedStatus] = [:]
    var changes = 0
    var rests = 0
    /// How many dialogs they showed.
    var dialogs = 0
}

/// Sendable state container for PTY file descriptors
private final class PtyState: @unchecked Sendable {
    var ptyFd: Int32 = -1
    var childPid: pid_t = 0
    let screenRevision = OSAllocatedUnfairLock(initialState: UInt64(0))
    var readSource: DispatchSourceRead?
    var exitSource: DispatchSourceProcess?
    var hasExited: Bool = false
    var isClosed = false
    var onCwdChanged: ((String) -> Void)?
    var onTitleChanged: ((String) -> Void)?
    var onOsc9Received: (() -> Void)?
    var onProgramStatus: ((AgentProgramStatus) -> Void)?
    private static let programStatusPrefix = Array(AgentProgramStatus.prefix.utf8)
    private static let oscStart: [UInt8] = [0x1b, 0x5d]
    /// Read-queue only.
    private var programStatusScanner = AgentProgramStatus.Scanner()
    /// What each agent last said of itself, read as soon as it is written.
    let said = OSAllocatedUnfairLock(initialState: Said())
    var onLocalServerURL: ((LocalServerURL) -> Void)?
    var onProcessExit: (() -> Void)?
    var machine = AgentStatusMachine()
    /// Read from the read queue too.
    private let clockLock = OSAllocatedUnfairLock<@Sendable () -> Date>(initialState: { Date() })
    var clock: @Sendable () -> Date {
        get { clockLock.withLock { $0 } }
        set { clockLock.withLock { $0 = newValue } }
    }
    var now: Date { clock() }
    /// Main thread only, as the hook events that feed it.
    var lifeSigns = AgentLifeSigns()
    /// The transcript the `claude` in front writes, as far as read (main
    /// thread only).
    var transcriptPrompts: TranscriptPromptReader?
    var codexAgents: CodexAgents?
    var codexAgentsReadInFlight = false

    /// Background pastes running (`PtySession.pasteInBackground`).
    let pasting = OSAllocatedUnfairLock(initialState: 0)

    /// A wheel scroll's arrows while a paste runs: they would be its text.
    func dropsDuringPaste(_ data: Data) -> Bool {
        AgentStatusMachine.isUpDownArrows(data) && pasting.withLock { $0 > 0 }
    }
    /// Main thread only: when the screen was last read for a trust
    /// question (see AgentTrustPrompt), and whether a read is on its way.
    var trustPromptReadAt: TimeInterval = 0
    var trustPromptReadInFlight = false
    /// Read-queue only. A (re)start sets `localServerStateIsStale` from
    /// main instead of resetting them, so a straggling read handler of the
    /// previous shell never sees them replaced mid-scan.
    private var localServerScanner = LocalServerURLScanner()
    private var localServerLastForwarded: [Int: TimeInterval] = [:]
    private var localServerStateIsStale = false
    private static let localServerForwardInterval: TimeInterval = 1
    /// Something reached the PTY through `sendRaw` — keystrokes (including
    /// the Enter after a ⌘V paste, which itself goes through ghostty),
    /// dropped files, prompts and commands Nirux types. Unlike
    /// `machine.hasUserInput` it ignores ghostty's own writes (replies to
    /// the terminal queries Claude Code sends at startup) and the lone
    /// Ctrl+L redraw nudge. Once open, a TUI repaint can still resurface
    /// an old URL — at most one proposal per port, and only if listening.
    private var hasTypedInput = false
    var exitedWithDraft = false

    /// What tells a message the user typed from any other (`KeepRequest`).
    private(set) var typedInput = TypedInput(since: Date().timeIntervalSince1970)
    /// The last Enters written here.
    private var enters: [(at: TimeInterval, byNirux: Bool)] = []
    /// The last messages sent from here, told or written by Nirux, not read
    /// in the conversation yet.
    private var knownMessages: [TimeInterval] = []
    private(set) var startedAt: TimeInterval = 0
    private static let entersKept = 50

    /// Whether a message known since `start` is the one of `time`: each is one.
    func takeKnownMessage(at time: TimeInterval, since start: TimeInterval) -> Bool {
        guard let index = knownMessages.lastIndex(where: {
            $0 > start && $0 <= time + AgentStatusMachine.transcriptTimeResolution && time - $0 < AgentStatusMachine.promptHookDelay
        }) else { return false }
        knownMessages.remove(at: index)
        return true
    }

    /// The user, not Nirux, launched what started at `time`.
    func userPressedEnterLast(before time: TimeInterval) -> Bool { enters.last { $0.at <= time }?.byNirux == false }

    /// `isTold`: see `onUserMessage`; `sendsPaste`: see `noteKeystroke`.
    func noteTypedInput(_ data: Data, byNirux: Bool = false, isTold: Bool = false, sendsPaste: Bool = false) {
        guard data != Self.redrawNudge else { return }
        let time = now
        let sends = AgentStatusMachine.sendsPrompt(data)
        if sends { enters = (enters + [(time.timeIntervalSince1970, byNirux)]).suffix(Self.entersKept) }
        // The user's keys come one by one: a message with its Enter is one Nirux types, for them or not.
        if sends, byNirux || isTold || data != AgentStatusMachine.enterKey {
            knownMessages = (knownMessages + [time.timeIntervalSince1970]).suffix(Self.entersKept)
        }
        if !byNirux, machine.openDialogs.contains(where: machine.waitsForKeys) {
            let isAnswer = AgentStatusMachine.answersApproval(data)
            typedInput.noteInDialog(data, sends: sends, isAnswer: isAnswer, at: time.timeIntervalSince1970)
        } else if !byNirux || data.count > 1 {
            noteInput(data, at: time)
        } else if sends {
            typedInput.noteEnterByNirux()
        }
        machine.noteKeystroke(now: time, keys: data, byNirux: byNirux, sendsPaste: sendsPaste)
        hasTypedInput = true
    }

    private func noteInput(_ data: Data, at time: Date) {
        typedInput.note(data, sends: AgentStatusMachine.sendsPrompt(data), at: time.timeIntervalSince1970)
    }

    func noteDelivered(_ message: String) { typedInput.noteDelivered(message, at: now.timeIntervalSince1970) }

    private static let redrawNudge = Data([0x0C])

    private let pendingTerminalInput = OSAllocatedUnfairLock(initialState: [(data: Data, at: Date)]())

    /// Ghostty writes to the PTY for text the user enters through it — a
    /// paste (any way: ⌘V, the Edit menu, a right-click), dictation, the
    /// emoji picker — and for its own replies to terminal queries, which
    /// may come on the read queue. The user's text counts as a keystroke,
    /// noted on the main queue like every other, at the time it was written;
    /// arrows from a wheel scroll count as what may be at the prompt.
    func noteTerminalWrite(_ data: Data) {
        guard PtySession.isUserText(data) || data == TypedInput.pasteEnd || AgentStatusMachine.isUpDownArrows(data) else { return }
        let time = now
        pendingTerminalInput.withLock { $0.append((data, time)) }
        if Thread.isMainThread {
            recordPendingTerminalInput()
        } else {
            DispatchQueue.main.async { [self] in recordPendingTerminalInput() }
        }
    }

    /// A handover can reach the main queue before the callback for bytes already written to the PTY.
    func recordPendingTerminalInput() {
        let writes = pendingTerminalInput.withLock {
            let writes = $0
            $0 = []
            return writes
        }
        for (data, time) in writes {
            noteInput(data, at: time)
            if data == TypedInput.pasteEnd { continue }
            if PtySession.isUserText(data) {
                machine.noteKeystroke(now: now, keys: data)
            } else {
                machine.notePromptRecall(now: now)
            }
        }
    }

    func foregroundProcess(snapshot: ProcessSnapshot) -> ForegroundProcess? {
        guard childPid > 0 else { return nil }
        return snapshot.foregroundProcess(shellPID: childPid)
    }

    func isProcessInForegroundJob(
        _ process: ProcessInstance,
        snapshot: ProcessSnapshot
    ) -> Bool {
        guard childPid > 0 else { return false }
        return snapshot.isProcess(process, inForegroundProcessGroupOf: childPid)
    }

    func markPtyStarted() {
        machine.reset()
        startedAt = now.timeIntervalSince1970
        enters = []
        knownMessages = []
        typedInput = TypedInput(since: startedAt)
        noteSaid(nil)
        lifeSigns = AgentLifeSigns()
        transcriptPrompts = nil
        codexAgents = nil
        expirePromptWatchers()
        localServerStateIsStale = true
        hasTypedInput = false
        exitedWithDraft = false
    }

    /// A Branch Review paste waiting for its prompt (see
    /// `PtySession.onNextPrompt`).
    struct PromptWatcher: Sendable {
        let after: TimeInterval
        let process: ProcessInstance?
        let header: String
        let action: @Sendable (_ taken: Bool) -> Void
    }

    var promptWatchers: [PromptWatcher] = []

    /// `event` (the main thread's) settles the watchers it concerns: a
    /// prompt holding one's header takes it; another `claude`'s prompt, or
    /// a new session, lets it go; so does the passing of a day.
    func settlePromptWatchers(on event: AgentHookEvent) {
        var taken: [PromptWatcher] = []
        var gone: [PromptWatcher] = []
        var released: [PromptWatcher] = []
        promptWatchers.removeAll { watcher in
            if event.timestamp > watcher.after + PtySession.promptWatchLimit {
                gone.append(watcher)
                return true
            }
            let other = watcher.process != nil && event.emitterProcess != nil && watcher.process != event.emitterProcess
            switch event.name {
            case .userPromptSubmit where other:
                gone.append(watcher)
                return true
            case .userPromptSubmit where event.timestamp >= watcher.after && event.reviewHeader == watcher.header:
                taken.append(watcher)
                return true
            // Claude takes the whole input: one without the message
            // means the paste was cleared, or set aside (a stash Claude
            // brings back, an automated prompt): its comments are let go,
            // and it is still listened for.
            case .userPromptSubmit where event.timestamp >= watcher.after:
                released.append(watcher)
                return false
            case .sessionStart where event.timestamp >= watcher.after && event.source != "compact",
                 .sessionEnd where event.timestamp >= watcher.after && !other:
                gone.append(watcher)
                return true
            default:
                return false
            }
        }
        taken.forEach { $0.action(true) }
        (gone + released).forEach { $0.action(false) }
    }

    /// Lets go of the watchers `isGone` says can't be taken any more.
    func settlePromptWatchers(_ isGone: (PromptWatcher) -> Bool) {
        var gone: [PromptWatcher] = []
        promptWatchers.removeAll { watcher in
            guard isGone(watcher) else { return false }
            gone.append(watcher)
            return true
        }
        gone.forEach { $0.action(false) }
    }

    /// The terminal exited or restarted: no paste waits any more.
    func expirePromptWatchers() {
        let gone = promptWatchers
        promptWatchers = []
        gone.forEach { $0.action(false) }
    }

    /// A descriptor of its own on the terminal, for `data` written off the
    /// main thread: noted as typed, as `sendRaw` notes it. Nil once the
    /// terminal closed. One of its own: the terminal's may close, and its
    /// number go to another file, while the write goes on.
    func descriptorForWrite(of data: Data, byNirux: Bool) -> Int32? {
        noteTypedInput(data, byNirux: byNirux)
        machine.noteUserInput(now: now)
        return duplicateDescriptor()
    }

    func duplicateDescriptor() -> Int32? {
        guard ptyFd >= 0 else { return nil }
        let fd = dup(ptyFd)
        guard fd >= 0 else { return nil }
        // Not inherited by what Nirux runs meanwhile.
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        return fd
    }

    func writeToPty(_ data: Data) {
        machine.noteUserInput(now: now)
        guard ptyFd >= 0 else { return }
        data.withUnsafeBytes { buf in
            guard let ptr = buf.baseAddress else { return }
            _ = write(ptyFd, ptr, buf.count)
        }
    }

    var lastCols: Int = 0
    var lastRows: Int = 0
    /// The grid to pass to forkpty when layout reaches the surface before the shell starts.
    var pendingCols: Int = 0
    var pendingRows: Int = 0
    var laidOutCols: Int = 0
    var laidOutRows: Int = 0
    var onInitialViewport: (() -> Void)?
    var hasInitialViewport: Bool { pendingCols > 0 && pendingRows > 0 && pendingCols == laidOutCols && pendingRows == laidOutRows }

    private var targetCols: Int = 0
    private var targetRows: Int = 0
    private var winsizeQuietTimer: Timer?

    /// Coalesce winsize updates: apply the first change immediately, then hold
    /// a quiet window so storms (fullscreen transitions, width-preset cycling,
    /// session restore) deliver only the final settled size. Rapid zig-zag
    /// SIGWINCH bursts can wedge TUI renderers (Claude Code ends up stuck on
    /// an intermediate width) — a single trailing resize never does.
    func resize(cols: Int, rows: Int) {
        if Thread.isMainThread {
            resizeOnMain(cols: cols, rows: rows)
        } else {
            DispatchQueue.main.async { self.resizeOnMain(cols: cols, rows: rows) }
        }
    }

    private func resizeOnMain(cols: Int, rows: Int) {
        guard ptyFd >= 0 else {
            NiruxDebugLog.log("pty fd=-1 resize deferred cols=\(cols) rows=\(rows)")
            pendingCols = cols
            pendingRows = rows
            if hasInitialViewport { onInitialViewport?() }
            return
        }
        targetCols = cols
        targetRows = rows
        guard winsizeQuietTimer == nil else { return }
        applyTargetWinsize()
        startWinsizeQuietWindow()
    }

    private func startWinsizeQuietWindow() {
        winsizeQuietTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.winsizeQuietTimer = nil
            if self.targetCols != self.lastCols || self.targetRows != self.lastRows {
                self.applyTargetWinsize()
                self.startWinsizeQuietWindow()
            }
        }
    }

    private func applyTargetWinsize() {
        let cols = targetCols
        let rows = targetRows
        guard ptyFd >= 0, cols > 0, rows > 0 else { return }
        guard cols != lastCols || rows != lastRows else {
            NiruxDebugLog.log("pty fd=\(ptyFd) pid=\(childPid) resize skipped cols=\(cols) rows=\(rows)")
            return
        }
        NiruxDebugLog.log("pty fd=\(ptyFd) pid=\(childPid) TIOCSWINSZ cols=\(cols) rows=\(rows) (was \(lastCols)x\(lastRows))")
        machine.noteInteraction(now: now)
        lastCols = cols
        lastRows = rows
        var ws = winsize()
        ws.ws_col = UInt16(cols)
        ws.ws_row = UInt16(rows)
        _ = ioctl(ptyFd, TIOCSWINSZ, &ws)
    }

    func markTerminalRedraw() {
        machine.noteInteraction(now: now)
    }

    private func noteSaid(_ report: AgentStatusMachine.ReportedStatus?) {
        said.withLock {
            guard let report else {
                if !$0.reports.isEmpty { $0 = Said(changes: $0.changes + 1, rests: $0.rests + 1, dialogs: $0.dialogs) }
                return
            }
            let last = $0.reports.updateValue(report, forKey: report.status.agent)
            if report.status.state == .blocked, last?.status != report.status { $0.dialogs += 1 }
            guard last?.status.state != report.status.state else { return }
            $0.changes += 1
            if ![.working, .blocked].contains(report.status.state) { $0.rests += 1 }
        }
    }

    /// Read-queue only, on the terminal's `fd`: `ptyFd` is the main queue's.
    func readWritten(_ fd: Int32, into session: InMemoryTerminalSession) -> Bool {
        for _ in 0..<32 {
            guard isReadable(fd), read(fd, into: session) else { return true }
        }
        return !isReadable(fd)
    }

    /// Output waits, or the end of it.
    private func isReadable(_ fd: Int32) -> Bool {
        var ready = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        return fd >= 0 && poll(&ready, 1, 0) > 0
    }

    /// Read-queue only. False at the end of the output: the child is gone.
    func read(_ fd: Int32, into session: InMemoryTerminalSession) -> Bool {
        // The read source's turn may come once `readWritten` took it all: `read` would block.
        guard isReadable(fd) else { return true }
        return withUnsafeTemporaryAllocation(byteCount: 8192, alignment: 1) { buffer in
            let bytesRead = Darwin.read(fd, buffer.baseAddress, buffer.count)
            if bytesRead < 0, errno == EAGAIN || errno == EINTR { return true }
            guard bytesRead > 0 else { return false }
            let bytes = UnsafeRawBufferPointer(rebasing: buffer[..<bytesRead])
            let data = Data(bytes)
            machine.noteRead(now: now)
            // Only a chunk with the sequence, or one that may end in its start;
            // its payload is ASCII: a chunk that cuts a character keeps it.
            if programStatusScanner.isWaiting || bytes.containsBytes(Self.programStatusPrefix)
                || bytes.suffix(Self.programStatusPrefix.count).contains(0x1b) {
                noteProgramStatuses(programStatusScanner.payloads(in: String(decoding: bytes, as: UTF8.self)))
            }
            session.receive(data)
            screenRevision.withLock { $0 &+= 1 }
            // Plain output holds no OSC: its first two bytes are looked for
            // before the chunk is decoded.
            if bytes.containsBytes(Self.oscStart), let str = String(bytes: data, encoding: .utf8) {
                parseOscSequences(str)
            }
            // Output before the first typed input is launch noise — notably
            // `claude --continue` replaying old transcripts.
            if hasTypedInput, onLocalServerURL != nil {
                detectLocalServerURLs(in: bytes)
            }
            return true
        }
    }

    /// Claude Code asks beside a query Ghostty answers, and hears only an
    /// answer that comes before that one: hence before `receive`.
    private func noteProgramStatuses(_ payloads: [String]) {
        var statuses: [AgentProgramStatus] = []
        lazy var claudeIsInFront = foregroundProcess(snapshot: ProcessSnapshot())?.interactiveAgent == .claude
        for payload in payloads {
            if payload == AgentProgramStatus.query {
                guard claudeIsInFront else { continue }
                noteSaid(nil)
                writeToPty(Data(AgentProgramStatus.support.utf8))
            } else if payload == AgentProgramStatus.clear {
                noteSaid(nil)
            } else if let status = AgentProgramStatus.parse(payload) {
                noteSaid(.init(status: status, at: now.timeIntervalSince1970, process: nil))
                if status.agent != .claude { statuses.append(status) }
            }
        }
        guard !statuses.isEmpty, let callback = onProgramStatus else { return }
        DispatchQueue.main.async { statuses.forEach(callback) }
    }

    private func detectLocalServerURLs(in bytes: UnsafeRawBufferPointer) {
        if localServerStateIsStale {
            localServerStateIsStale = false
            localServerScanner = LocalServerURLScanner()
            localServerLastForwarded = [:]
        }
        let urls = localServerScanner.scan(bytes)
        guard !urls.isEmpty, let callback = onLocalServerURL else { return }
        // TUIs repaint the same URL on every frame; the workspace dedupes
        // per port, this just keeps the main queue quiet. Short enough not
        // to swallow the reprint of a quick server restart.
        let now = ProcessInfo.processInfo.systemUptime
        let fresh = urls.filter { url in
            if let last = localServerLastForwarded[url.port],
               now - last < Self.localServerForwardInterval { return false }
            if localServerLastForwarded.count >= 64 { localServerLastForwarded.removeAll() }
            localServerLastForwarded[url.port] = now
            return true
        }
        guard !fresh.isEmpty else { return }
        DispatchQueue.main.async { fresh.forEach(callback) }
    }

    /// Parse OSC sequences from terminal output (cwd, title).
    private func parseOscSequences(_ str: String) {
        // OSC 7 (cwd reporting): \e]7;file://hostname/path\a
        if let callback = onCwdChanged, str.contains("\u{1b}]7;") {
            if let range = str.range(of: "file://"),
               let end = str[range.upperBound...].firstIndex(where: { $0 == "\u{07}" || $0 == "\u{1b}" }) {
                let urlPart = String(str[range.lowerBound..<end])
                if let urlComps = URLComponents(string: urlPart),
                   let path = urlComps.path.removingPercentEncoding {
                    DispatchQueue.main.async { callback(path) }
                }
            }
        }
        // OSC 0/2 (terminal title): \e]0;title\a or \e]2;title\a
        if let titleCallback = onTitleChanged {
            for prefix in ["\u{1b}]0;", "\u{1b}]2;"] {
                if let range = str.range(of: prefix) {
                    let after = str[range.upperBound...]
                    if let end = after.firstIndex(where: { $0 == "\u{07}" || $0 == "\u{1b}" }) {
                        let title = String(after[..<end])
                        DispatchQueue.main.async { titleCallback(title) }
                        break
                    }
                }
            }
        }
        // OSC 9 (notification): Claude Code emits this when a turn
        // completes. Only forwarded for sessions WITHOUT hook coverage —
        // hooked sessions get the same signal from the Stop hook, and the
        // hasUserInput gate keeps startup replay from fabricating attention.
        if str.contains("\u{1b}]9;"),
           machine.hookAgent == nil, machine.hasUserInput,
           let callback = onOsc9Received {
            DispatchQueue.main.async { callback() }
        }
    }
}
