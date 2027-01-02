import Foundation

/// Agent status state machine for one terminal column.
///
/// Two information sources, in decreasing order of reliability:
/// 1. **Hook events** (Claude Code hooks / Codex notify, routed via
///    `AgentHookCenter`) — exact lifecycle signals. Once a Claude session
///    proves it emits hooks, they are authoritative: `working` means a turn
///    is in flight; a dialog (PermissionRequest), `Stop` or a
///    `Notification` stops it, with the reason attached. No output
///    heuristic can misfire on redraws, spinners, or long silent tool
///    calls — except in the one stretch hooks leave silent, right after
///    the user answers a dialog (`isRunningAnsweredDialog`).
/// 2. **Output activity fallback** (agents without hooks — Codex between
///    turns, Claude sessions started before the hooks were installed):
///    recent PTY output means working; silence means the turn ended.
///
/// Pure value type with injected time — fully unit-testable. `PtySession`
/// owns one instance and feeds it reads, writes, resizes and hook events.
struct AgentStatusMachine {
    private(set) var state: AgentStatus = .idle {
        // Leaving attention ends the episode: the next one alerts again.
        didSet { if state != .needsAttention { attentionAlerted = false } }
    }
    /// The last Claude turn end, while it hasn't alerted: its verdict is on
    /// its way (`AgentHookOutcome.turnEnd`), or it came back done. The
    /// column says "done" without counting in the Dock badge (see
    /// `isQuietTurnEnd`). It lasts until the next main-thread prompt, turn
    /// end or conversation, whatever the column's status does meanwhile:
    /// the sidebar idles the focused column of a Nirux in the background,
    /// a subagent's tool call sets it working, activating Nirux idles every
    /// column, and none of these means the user read the message.
    private(set) var quietTurnEnd: QuietTurnEnd?

    enum TurnEndAttention {
        case notify, alreadySeen, dialogOpen
    }

    enum QuietTurnEnd: Equatable {
        case pending(turnEndedAt: TimeInterval, attention: TurnEndAttention)
        case done
        /// Claude went on by itself (a tool call) before the verdict: no
        /// verdict applies to an agent at work, and the next turn end, or a
        /// prompt, alerts for this unread one as before.
        case superseded
    }

    /// The last turn end's final message asks the user something (its
    /// verdict): the message's last line, and when the turn ended. Unlike
    /// the attention, which activating Nirux or looking at the column
    /// clears, it lasts like an open dialog, so the sidebar, the column's
    /// header and ⌘J keep saying who waits for an answer: until the next
    /// prompt (the answer), turn end or conversation, or until the user
    /// puts it aside (`dismissQuestion`).
    private(set) var askedQuestion: AskedQuestion?
    /// The question the last turn's message ends on, whether or not the
    /// turn-end classifier runs.
    private(set) var writtenQuestion: AskedQuestion?

    struct AskedQuestion: Equatable {
        let text: String?
        let since: TimeInterval
        /// A plain yes or no answers it, and its text is the message's
        /// own (`TurnEndQuestion`).
        var isYesNo = false
        /// What it chooses between, when the message lists it right next
        /// to the question (`TurnEndText.choices`).
        var choices: [TurnEndChoice] = []
        /// The user read it on screen, or it was asked under their eyes
        /// (`noteQuestionSeen`). Nothing else changes it: the column's
        /// state says other things (Nirux coming back idles every column,
        /// a subagent's call sets it working).
        var isSeen = false
    }
    /// Set by UserPromptSubmit/PreToolUse/PostToolUse, cleared by
    /// Stop/SessionEnd and by a dialog opening.
    private(set) var hookWorking = false
    /// Dialogs Claude may be showing (permission, AskUserQuestion,
    /// elicitation), oldest first. Independent of `state`: a focused
    /// column shows `.idle` while its dialog stays open. Entries leave only
    /// on hook evidence that the dialog closed — the matching tool call
    /// finishing, a new prompt, the turn or session ending — never on a
    /// guess: typed prompts are refused while any is pending, and a
    /// prompt typed into an open dialog would answer it. A manual denial
    /// fires no hook, so an entry can outlive its dialog until then.
    private(set) var pendingDialogs: [AgentPermissionRequest] = []
    /// Why the column last asked for attention (turn finished, message…);
    /// a pending dialog outranks it — see `attentionReason`.
    private var lastAttentionReason: AgentAttentionReason?
    /// The external alert went out for the current attention episode.
    private var attentionAlerted = false
    /// Epoch seconds a dialog last closed (and when it had opened), and of
    /// the event being applied.
    private var lastDialogClosedAt: TimeInterval = 0
    private var lastClosedDialogRequestedAt: TimeInterval = 0
    private(set) var lastEventAt: TimeInterval = 0
    /// Codex's last turnComplete: output before it is the finished turn's.
    private var turnEndedAt: TimeInterval = 0
    /// When Codex last reported each thread's turn complete (`thread-id`):
    /// it reports threads the user doesn't see too (a title's, a /side fork's).
    private(set) var codexTurnEnds: [String: TimeInterval] = [:]
    private(set) var turnEmitter: ProcessInstance?
    /// The last Stop of `turnEmitter` listed work Claude still runs in the
    /// background: its end starts a turn, whose Stop lists what is left. A
    /// turn that fails lists nothing, so after one it may be over.
    private(set) var hasBackgroundWork = false
    private(set) var agents = SessionAgents()
    /// Claude's last main-thread turn end (Stop, StopFailure).
    private(set) var mainTurnEndedAt: TimeInterval = 0
    /// A Stop hook kept a turn of this conversation going after its Stop
    /// (a review gate). Nothing tells a Stop that such a hook is about to
    /// block from one that ends the turn: Claude only moves again seconds
    /// later. So from then on, only a Stop that follows the hook
    /// (`stop_hook_active`) is taken for the end of its turn. The price:
    /// in such a conversation a turn the hook lets through at once shows
    /// no end, and a hook that blocks twice in a row shows one too early.
    /// Better a missing "done" than a false one.
    private var stopHooksKeepGoing = false
    /// That turn end is known to be the turn's last Stop.
    private var mainTurnEndIsLast = true
    /// The verdict on the last main-thread Stop requires user action.
    private var mainTurnEndAsks = false
    /// What the last turn end asked, if anything, is behind: Claude's main
    /// thread did something since (a tool call: a Stop hook's
    /// continuation, a wakeup), the user's click typed a prompt or
    /// archived the task, or `claude` left the front. Its parent may no longer
    /// take the question after that.
    private var turnEndQuestionIsBehind = false
    /// The last new conversation in this process, or its end: a quick
    /// answer never crosses one (`acceptsQuickAnswer`).
    private(set) var conversationChangedAt: TimeInterval = 0
    /// Start of the current turn (epoch seconds): UserPromptSubmit, else
    /// the first turn event seen (a turn already running at launch). Nil
    /// between turns. Drives the "working · 12m" display.
    private(set) var turnStartedAt: TimeInterval?
    /// A turn is in flight by hook evidence alone: unlike `turnStartedAt`,
    /// which the output fallback also drives, a suspend (Ctrl-Z) and `fg`
    /// leave it as it was.
    private(set) var hookTurnInFlight = false
    struct RunningCall {
        let id: String
        let session: String?
        let tool: String?
        let at: TimeInterval
        let expectedEdit: Data?

        init(_ event: AgentHookEvent) {
            id = event.toolUseID ?? ""
            session = event.sessionID
            tool = event.toolName
            at = event.timestamp
            expectedEdit = if case .expectedEdit(let digest) = event.noteChange { digest } else { nil }
        }
    }

    /// The main thread's tool calls in flight, by `tool_use_id` ("" for a
    /// call an older receiver sent without one): from PreToolUse to its
    /// PostToolUse, or to the PermissionDenied of a call auto mode refused.
    /// A call refused at a dialog, by a rule or a hook fires neither: the
    /// turn's end forgets it, or a prompt after an interrupt. (A prompt
    /// alone doesn't: Claude submits peer messages and poll results as
    /// prompts while a call runs.)
    private var mainCallsRunning: [RunningCall] = []

    func runningCall(_ id: String, sessionID: String) -> RunningCall? {
        mainCallsRunning.first { $0.id == id && $0.session == sessionID }
    }

    /// The main thread's last prompt or tool event in the turn in flight;
    /// nil between turns.
    private var mainTurnMovedAt: TimeInterval?
    /// When the prompt box last emptied: at the Enter that sent the last
    /// prompt typed there, a `/clear`, or the start of a process that took
    /// no key since. A message Claude takes in by itself (a peer's, a task
    /// notification, a wakeup) leaves it as it was: keys typed since are a
    /// draft.
    private(set) var boxEmptiedAt: TimeInterval?
    /// The Enters of the last prompts its transcript shows Claude read.
    private(set) var readEnters: [TimeInterval] = []
    /// When the last prompt typed at the box went in (its UserPromptSubmit).
    private(set) var lastUserPromptAt: TimeInterval?
    /// When the last prompt the user typed went in, at the box or elsewhere
    /// (Remote Control: its transcript line says a person typed it, with no
    /// Enter at the box), and the last one Nirux typed (its Enter one of
    /// `niruxSubmitKeys`).
    private(set) var lastPromptByUserAt: TimeInterval?
    /// When Claude read the prompts that opened its last turns, and those the
    /// user sent into them. One sent during a turn's last answer opens the next.
    private(set) var promptsRead: [(at: TimeInterval, sentByUserAt: TimeInterval?)] = []
    private(set) var lastPromptByNiruxAt: TimeInterval?
    /// The Enters Nirux pressed after a message it typed, newest last (a
    /// few).
    private var niruxSubmitKeys: [TimeInterval] = []
    /// The Enter that sent on a cut turn by itself: the turn stays whoever's
    /// it was.
    private var goingOnKey: TimeInterval?
    /// What had cut the turn Nirux sent on, until that turn ends.
    private(set) var wentOnAfter: TurnCut?

    enum PromptTyper: Equatable {
        /// None typed yet: a first prompt given at launch (a task's
        /// handover), and Claude's own (a peer's message, a task
        /// notification) count for nobody.
        case nobody
        /// A message Nirux typed itself: a Mission message, a notice.
        case nirux
        /// At the box, or elsewhere (Remote Control), as its transcript
        /// line says.
        case user
    }
    /// Enters that reached the prompt box, no dialog waiting for keys in
    /// front, newest last (a few): one of them sent each prompt typed there.
    private var submitKeys: [TimeInterval] = []

    var lastUserSubmit: TimeInterval? { submitKeys.last { !niruxSubmitKeys.contains($0) } }
    /// The last Enter at the prompt box, read or not.
    var lastSubmitAt: TimeInterval { max(boxEmptiedAt ?? 0, submitKeys.last ?? 0) }
    /// The message Codex's last turn answered.
    private(set) var codexInput: (digest: String, isByNirux: Bool)?

    /// The column reads the transcript of the `claude` in front
    /// (`PtySession`): the line of each prompt says who sent it
    /// (`noteTranscriptPrompt`). Without one, an Enter shortly before a
    /// prompt's hook stands for it, a line added after a backslash too.
    var readsTranscript = false
    /// The main thread's prompts whose transcript line hasn't said yet who
    /// sent them, oldest first (a few).
    private var unreadPrompts: [PromptHook] = []
    /// Who sent the prompts whose line came before their hook was applied,
    /// by `prompt_id` (a few).
    private var readPrompts: [(id: String, typed: Bool)] = []

    private struct PromptHook {
        let at: TimeInterval
        let promptID: String?
        let sessionID: String?
        /// The conversation's first prompt: one given at launch (a task's
        /// handover) counts as typed by a person, with no key.
        var opensConversation = false
    }

    private static let promptMemory = 8
    /// The last interrupt of a turn: an Esc or Ctrl-C (Claude fires no hook
    /// for it, and its idle reminder may never come), or a main-thread call
    /// that ended interrupted (a stop Nirux didn't type). Unlike
    /// `lastCancelKeyAt`, no dialog's reminder takes it back.
    private(set) var turnInterruptedAt: TimeInterval = 0
    /// `turnInterruptedAt`, less the keys a background agent's dialog took.
    private var mainInterruptedAt: TimeInterval = 0
    /// The last Esc or Ctrl-C that closed a dialog of the main thread's:
    /// its call ends with no hook. An Esc elsewhere (a menu, vim's mode)
    /// ends nothing.
    private var dialogCancelledAt: TimeInterval = 0
    /// The last interrupt that surely stopped the turn: a call's end
    /// marked interrupted, an Esc at a main-thread dialog, Nirux's own Esc.
    /// The ends of calls after it wake nothing.
    private var turnStoppedAt: TimeInterval = 0
    /// The agent whose hook events reached this session: proof that its
    /// hooks are installed and authoritative.
    private(set) var hookAgent: CodingAgent?
    /// Epoch seconds of the last PTY read that wasn't input echo (drives
    /// the fallback heuristic). 0 = never. Plain TimeInterval — a single
    /// aligned 8-byte store — because noteRead runs on the PTY read queue
    /// while tick reads it on the main queue; an Optional<Date> could tear.
    private(set) var lastReadAt: TimeInterval = 0
    /// Epoch seconds of the last write or resize — output within the echo
    /// window after one of these is the terminal answering the user, not
    /// agent work. 0 = never.
    private var lastInteractionAt: TimeInterval = 0
    /// Epoch seconds of the last keystroke Nirux sent (`PtySession.sendRaw`)
    /// — unlike `lastInteractionAt`, never terminal replies or resizes.
    private(set) var lastKeystrokeAt: TimeInterval = 0
    /// The last Esc or Ctrl-C Nirux sent: what closes a question dialog
    /// without a hook (`AgentPermissionRequest.waitsPastKeys`).
    private(set) var lastCancelKeyAt: TimeInterval = 0
    /// Every keystroke or paste, never reset by Claude's reminders: input
    /// that may have reached a shell an agent just left.
    private(set) var lastInputAt: TimeInterval = 0
    /// The same, for the user's keys only: none Nirux typed itself.
    private(set) var lastUserInputAt: TimeInterval = 0
    /// The same, typed while no dialog was believed open: text that may sit
    /// in the agent's prompt as a draft.
    private(set) var lastDraftInputAt: TimeInterval = 0
    /// The last key that could start a Mission draft. A redraw or deletion
    /// does not prove that earlier text is gone.
    private(set) var lastMissionDraftAt: TimeInterval = 0
    private(set) var usedCloudShortcutThisTurn = false
    /// The last of those that may have left text (`mayLeaveText`): an Enter
    /// or a move after it takes nothing away (one may accept an `@file`
    /// completion and send nothing).
    private(set) var lastTextInputAt: TimeInterval = 0
    /// What the last draft was, for the log (`keyKind`), and the last hook
    /// event's name.
    private(set) var lastDraftKind: String?
    private(set) var lastEventName: String?
    /// The main thread's last tool call (pre or post): its reply had
    /// begun, so an Esc can't give its prompt back (`interruptRefusal`).
    private(set) var lastMainToolAt: TimeInterval = 0
    /// The Esc Nirux pressed in a turn (`interruptRefusal`): one per turn.
    private(set) var interruptSentAt: TimeInterval = 0
    /// The agent process seen asking whether to trust its folder, and when
    /// (see AgentTrustPrompt): no hook reports that question.
    var trustPromptSighting: AgentTrustPrompt.Sighting?
    /// Reads of the agent's screen that showed no trust question, for the
    /// agent process they read: past `AgentTrustPrompt.maxMisses`, Nirux
    /// stops looking.
    var trustPromptMisses: (instance: ProcessInstance, count: Int)?

    /// The user has typed at least once since the shell started. Fallback
    /// attention is gated on this: output before the first keystroke is
    /// launch noise (banners, session replay, redraws), never a turn.
    private(set) var hasUserInput = false

    /// Foreground-process tracking (the isAgent gate and startup window in
    /// `tick`).
    private(set) var lastForegroundName: String?
    private(set) var foregroundSince: Date?

    /// The last turn ended on an API error (StopFailure). Unlike the
    /// attention it raised, it lasts until the agent moves again: a new
    /// prompt or tool call, another turn's end, the session's end.
    private(set) var turnFailure: AgentTurnFailure?
    /// The permission mode Claude last reported, and when.
    private(set) var permissionMode: (name: String, at: TimeInterval)?
    /// When a prompt followed a turn that failed signed out: the end of its
    /// turn says whether the user signed in.
    private var signInTriedAt: TimeInterval?
    /// Antigravity's last word on its state (OSC 7501) and when it came,
    /// until another process comes to the front.
    private(set) var programStatus: ReportedStatus?
    /// Codex's, while the shell runs (`keepProgramStatus`). Its hooks drive
    /// its status: this one only says when a Mission message may go into its
    /// queue (`codexQueueRefusal`).
    private(set) var codexStatus: ReportedStatus?
    /// When Codex last said it works, and which `codex`: a turn started.
    private(set) var codexWorked: (at: TimeInterval, process: ProcessInstance?)?
    /// Antigravity's current or last turn (`promptRefusal`).
    private(set) var agyTurn: AgyTurn?
    /// The process in front at the last read of the process table
    /// (`keepProgramStatus`).
    private var frontProcess: ProcessInstance?
    /// A dialog Antigravity said waits (`blocked`, its sign-in aside), in a
    /// turn or before its first: keys answer it until one that answers
    /// (Enter, a number, Esc, Ctrl-C), the heartbeat dropping a `blocked`
    /// status at the first.
    private(set) var agyAnswering = false
    /// The `agy` that last reported a state.
    private(set) var agyReporter: ProcessInstance?

    /// A turn of the `agy` `process`, from its first `working` (another
    /// after a dialog, or redrawn, is the same turn's) to `done`, `idle` or
    /// `error`.
    struct AgyTurn: Equatable {
        /// The Enter that sent its prompt, else its first `working`.
        let startedAt: TimeInterval
        let process: ProcessInstance?
        /// When it last said its state.
        var saidAt: TimeInterval
        /// How it ended, nil while it runs: `done`, or `idle` when stopped
        /// with Esc, or `error`. A later state (`idle` at a key) keeps it.
        var ended: AgentProgramStatus.State?

        var span: ClosedRange<TimeInterval> { startedAt...(ended == nil ? .infinity : max(startedAt, saidAt)) }
    }

    /// What Antigravity reported, when, from which process, and whether its
    /// wait alerted.
    struct ReportedStatus: Equatable {
        let status: AgentProgramStatus
        let at: TimeInterval
        let process: ProcessInstance?
        var alerted = false

        /// Whether `process` sent it. One read on an empty process table
        /// came from the agent in front then: one already running.
        func isFrom(_ process: ProcessInstance) -> Bool {
            self.process.map { $0 == process } ?? (process.startedAt <= at)
        }
    }
    /// The agent process died mid-turn (see `noteAgentExited`). Cleared by
    /// a new session, an agent back in the foreground, or the user.
    private(set) var midTurnExit: AgentMidTurnExit?
    /// `requestedAt` of the dialogs whose long wait already alerted: one
    /// alert per dialog.
    private var longWaitAlerted: Set<TimeInterval> = []
    /// Where the silence that alerted began (`AgentSilence.since`): one
    /// alert per silence.
    private var silenceAlertedSince: TimeInterval?
    /// The main thread's prompts: when the last one went in, and the
    /// `prompt_id`s of the current and recent ones. A StopFailure about an
    /// earlier prompt arrived late (Claude doesn't wait for it) and ends
    /// nothing; one about a prompt never seen (a turn Claude started by
    /// itself) counts.
    private(set) var lastPromptAt: TimeInterval?
    private var turnPromptID: String?
    private var recentPromptIDs: [String] = []
    /// The main agent's tool calls of the turn in flight, for the hint
    /// that it may be going in circles (`circlingHint`).
    private var circling = AgentCirclingWatch()

    private static let echoWindow: TimeInterval = 0.3
    private static let activityWindow: TimeInterval = 3.0
    /// Ignore fallback transitions right after a foreground-process change —
    /// startup output of the new command is not a completed turn either.
    private static let startupWindow: TimeInterval = 5.0
    /// An async `permission_prompt` landing this soon after a dialog closed
    /// is about that dialog — if it was open long enough for Claude's
    /// reminder (~6 s without typing) to be due.
    private static let reminderRaceWindow: TimeInterval = 3.0
    private static let reminderDelay: TimeInterval = 5.0
    /// A mid-turn exit counts once its SessionEnd, which Claude sends
    /// before exiting, has had time to arrive: the queue drains 0.15 s
    /// after a receiver writes, and a heartbeat may see the process gone
    /// first.
    static let exitConfirmationDelay: TimeInterval = 3.0
    /// Resume offers `continue` again after this long without a new turn.
    static let resumeRetryDelay: TimeInterval = 15.0

    /// The turn end an agent reported at `time` (Claude's Stop, Codex's
    /// turn-complete) is done, as far as hooks can tell, and still stands:
    /// the column may show it as finished (a sweep of light). Not while
    /// its verdict is on its way, not when its final message asks the user
    /// something or the turn failed, not while a dialog is open, and not
    /// once the agent moved again. Not either for a Stop that may not be
    /// the end (see `stopHooksKeepGoing`).
    func isTurnDone(endedAt time: TimeInterval) -> Bool {
        guard time > 0, state != .working, openDialogs.isEmpty else { return false }
        // Codex reports the end of a turn, and nothing after it.
        if turnEndedAt == time { return true }
        guard mainTurnEndedAt == time, mainTurnEndIsLast, !mainTurnEndAsks, turnFailure == nil else { return false }
        switch quietTurnEnd {
        case .pending?, .superseded?: return false
        case .done?, nil: return true
        }
    }

    /// Why the column wants the user, while it does: the oldest dialog
    /// still believed open, else the last attention event's reason.
    var attentionReason: AgentAttentionReason? {
        guard state == .needsAttention else { return nil }
        // Dialogs are Claude's: a suspended claude's stay pending behind an
        // agent read from its output, but don't explain that agent's silence.
        if lastForegroundName.flatMap(CodingAgent.init(rawValue:))?.statusSource == .output {
            return lastAttentionReason
        }
        // A failed turn outranks the idle reminder that may follow it.
        return openDialogs.first?.reason ?? turnFailure?.reason ?? lastAttentionReason
    }

    /// Pending dialogs no later tool event of their agent has superseded —
    /// what the column's own status believes is on screen.
    var openDialogs: [AgentPermissionRequest] {
        pendingDialogs.filter { !$0.mayBeAnswered }
    }

    /// Name-only entry point (a hook event without payload details).
    /// Returns true when the column should alert.
    mutating func applyHook(
        _ name: AgentHookEvent.Name,
        kind: CodingAgent,
        source: String? = nil,
        isUserFocused: Bool
    ) -> Bool {
        apply(AgentHookEvent(kind: kind, name: name, source: source), isUserFocused: isUserFocused).firedAttention
    }

    /// Apply one hook event. `firedAttention` asks for the external alert
    /// (dock bounce, notification) once per attention episode, and only
    /// for events Claude itself alerts on: a turn's end, its notifications.
    /// A PermissionRequest shows at once in the column but leaves the alert
    /// to Claude's `permission_prompt` notification, sent ~6 s later only
    /// if the dialog is really on screen and unanswered — another
    /// PermissionRequest hook may have answered it, and nobody was asked.
    mutating func apply(_ event: AgentHookEvent, isUserFocused: Bool) -> AgentHookOutcome {
        let now = event.timestamp
        lastEventAt = now
        lastEventName = event.name.rawValue + (event.agentID == nil ? "" : "(sub)")
        if event.agentID == nil, let mode = event.permissionMode { permissionMode = (mode, now) }
        agents.apply(event)
        let waitingBefore = heldApprovals
        var outcome = AgentHookOutcome()
        applyEvent(event, now: now, isUserFocused: isUserFocused, outcome: &outcome)
        // A receiver still waiting on a dialog that just closed otherwise
        // (answered at the terminal, turn over) will never get a decision.
        outcome.abandonedApprovals = waitingBefore.filter { waiting in
            waiting.approval?.requestID != event.approvalRequestID
                && !pendingDialogs.contains { $0.approval?.requestID == waiting.approval?.requestID }
        }
        return outcome
    }

    private mutating func applyEvent(
        _ event: AgentHookEvent,
        now: TimeInterval,
        isUserFocused: Bool,
        outcome: inout AgentHookOutcome
    ) {
        switch event.name {
        case .sessionStart:
            startConversation(event, isUserFocused: isUserFocused, outcome: &outcome)
        case .userPromptSubmit:
            startTurn(event, now: now, isUserFocused: isUserFocused, outcome: &outcome)
        case .preToolUse:
            hookAgent = event.kind
            if event.agentID == nil { lastMainToolAt = now }
            noteTurnActivity(at: now)
            noteMainThreadMoved(event)
            if event.agentID == nil {
                mainTurnMovedAt = now
                mainCallsRunning.append(RunningCall(event))
            }
            noteProgress(of: event)
            resumeUnlessBlocked()
        case .postToolUse:
            hookAgent = event.kind
            if event.agentID == nil { lastMainToolAt = now }
            noteTurnActivity(at: now)
            noteMainThreadMoved(event)
            // The call ran: its dialog, if it had one, was answered.
            if let key = event.toolKey,
               let index = pendingDialogs.firstIndex(where: { $0.isSameCall(key: key, as: event) }) {
                noteClosed(pendingDialogs.remove(at: index))
            }
            noteCallEnded(event, at: now)
            if event.agentID == nil, event.toolEnd == AgentToolEnd.interrupted.rawValue {
                turnInterruptedAt = now
                turnStoppedAt = now
                interruptMain(at: now)
            }
            noteCallOver(event)
            noteProgress(of: event)
            resumeUnlessBlocked()
        case .permissionDenied:
            // It ends a call of the turn in flight; outside one, it says
            // nothing.
            guard hookTurnInFlight else { break }
            hookAgent = event.kind
            noteMainThreadMoved(event)
            noteCallOver(event)
            noteProgress(of: event)
            resumeUnlessBlocked()
        case .permissionRequest:
            hookAgent = event.kind
            noteTurnActivity(at: now)
            noteMainThreadMoved(event)
            var request = AgentPermissionRequest(
                toolName: event.toolName,
                summary: event.toolSummary,
                key: event.toolKey,
                agentID: event.agentID,
                sessionID: event.sessionID,
                requestedAt: now
            )
            request.dialog = event.dialog
            // An Enter since it opened went to it, not to the box: its hook
            // reached Nirux after the key.
            submitKeys.removeAll { $0 >= now }
            if let requestID = event.approvalRequestID, let deadline = event.approvalDeadline,
               let text = event.approvalText {
                request.approval = PermissionApprovalTicket(
                    requestID: requestID, deadline: deadline, text: text, isSubagent: event.agentID != nil
                )
            }
            // The same call asked again (a plan re-proposed after "keep
            // planning"): the earlier dialog is gone.
            if let key = request.key { pendingDialogs.removeAll { $0.isSameCall(key: key, as: event) } }
            pendingDialogs.append(request)
            _ = block(for: request.reason, isUserFocused: isUserFocused, alert: false)
        case .notification:
            hookAgent = event.kind
            applyNotification(event, now: now, isUserFocused: isUserFocused, outcome: &outcome)
        case .subagentStart:
            break
        case .subagentStop:
            // Its dialogs closed with it (a denial fires no hook).
            if let agentID = event.agentID {
                closeDialogs { $0.agentID == agentID }
            }
        case .stop, .stopFailure:
            applyTurnEnd(event, now: now, isUserFocused: isUserFocused, outcome: &outcome)
        case .sessionEnd:
            endTurn()
            settleQuietTurnEnd(isUserFocused: isUserFocused, outcome: &outcome)
            forgetQuestion()
            conversationChangedAt = now
            closeDialogs { event.sessionID == nil || $0.sessionID == event.sessionID }
            lastAttentionReason = nil
            hookAgent = nil
            hasBackgroundWork = false
            turnFailure = nil
            // The exit was a clean one after all.
            midTurnExit = nil
            state = .idle
        case .turnComplete:
            // Codex: no working-state hooks — output fallback covers that.
            // The notify payload only marks the end of a turn.
            endTurn()
            turnEndedAt = now
            codexInput = event.lastInputDigest.map { ($0, event.lastInputByNirux == true) }
            if let thread = event.sessionID { codexTurnEnds[thread] = now }
            outcome.attention = .turnFinished
            outcome.firedAttention = block(for: .turnFinished, isUserFocused: isUserFocused)
        case .approvalResolved:
            applyApprovalResolution(event)
        }
    }

    private mutating func startTurn(
        _ event: AgentHookEvent,
        now: TimeInterval,
        isUserFocused: Bool,
        outcome: inout AgentHookOutcome
    ) {
        hookAgent = event.kind
        turnStartedAt = now
        hookTurnInFlight = true
        if turnFailure?.isSignedOut == true || signInTriedAt != nil { signInTriedAt = now }
        turnFailure = nil
        if event.agentID == nil {
            settleQuietTurnEnd(isUserFocused: isUserFocused, outcome: &outcome)
            forgetQuestion()
            circling.reset()
            let opensConversation = lastPromptAt.map { $0 < conversationChangedAt } ?? true
            turnEmitter = event.emitterProcess
            usedCloudShortcutThisTurn = false
            lastPromptAt = now
            notePromptHook(
                PromptHook(at: now, promptID: event.promptID, sessionID: event.sessionID, opensConversation: opensConversation),
                source: event.source
            )
            // An Esc at a dialog since the main thread last moved ended its
            // call with no hook. (A prompt alone doesn't: Claude submits peer
            // messages and poll results as prompts while a call runs.)
            if dialogCancelledAt >= mainTurnMovedAt ?? 0 { mainCallsRunning = [] }
            mainTurnMovedAt = now
            turnPromptID = event.promptID
            if let promptID = event.promptID { recentPromptIDs = Array((recentPromptIDs + [promptID]).suffix(8)) }
        }
        resumeUnlessBlocked()
    }

    /// A main-thread prompt went in, typed at the box or taken in by Claude
    /// by itself (a peer's message, a task notification, a wakeup), which
    /// follows no key: its transcript line says which (`readsTranscript`).
    /// Without one, an Enter at most `promptHookDelay` before its hook, and
    /// a `source` that doesn't say otherwise where Claude Code sends one.
    private mutating func notePromptHook(_ hook: PromptHook, source: String?) {
        guard readsTranscript else {
            noteRead(at: hook.at)
            guard source == nil || source == "user", let enter = submitKeys.last(where: { $0 <= hook.at }),
                  hook.at - enter < Self.promptHookDelay
            else { return }
            return noteTypedPrompt(hook)
        }
        if let id = hook.promptID, let index = readPrompts.firstIndex(where: { $0.id == id }) {
            if readPrompts.remove(at: index).typed { noteTypedPrompt(hook, saidByTranscript: true) }
        } else {
            unreadPrompts = Array((unreadPrompts + [hook]).suffix(Self.promptMemory))
        }
    }

    static let promptHookDelay: TimeInterval = 5

    /// The transcript of the `claude` in front recorded `prompt`: matched
    /// to its hook by `prompt_id`. One queued while Claude worked has a hook
    /// that carries the running turn's `prompt_id`: when it was submitted
    /// (`TranscriptPrompt.submittedAt`) stands for that hook, only with an
    /// Enter since the box last emptied just before it (else an older line,
    /// as a resumed conversation's tail holds, or one typed elsewhere:
    /// nothing tells which). The requests whose dialogs a typed
    /// one closed, for their receivers to be released.
    mutating func noteTranscriptPrompt(_ prompt: TranscriptPrompt) -> [AgentPermissionRequest] {
        if prompt.promptID != nil { noteRead(at: prompt.at) }
        if let submittedAt = prompt.submittedAt {
            let submitted = submittedAt + Self.transcriptTimeResolution
            // Its Enter came just before it was submitted: an older one sent something else.
            guard prompt.typed, let enter = submitKeys.last(where: { $0 <= submitted }),
                  submitted - enter < Self.submitStampDelay
            else { return [] }
            return noteTypedPromptLine(PromptHook(at: submitted, promptID: prompt.promptID, sessionID: prompt.sessionID), readAt: prompt.at)
        }
        guard let id = prompt.promptID else { return [] }
        guard let index = unreadPrompts.firstIndex(where: { $0.promptID == id }) else {
            readPrompts = Array((readPrompts + [(id, prompt.typed)]).suffix(Self.promptMemory))
            return []
        }
        let hook = unreadPrompts.remove(at: index)
        return prompt.typed ? noteTypedPromptLine(hook) : []
    }

    /// Transcript times are cut to the millisecond: a line stamped in the
    /// millisecond of the Enter that sent it can read as before that Enter.
    static let transcriptTimeResolution: TimeInterval = 0.001
    /// A queued prompt is stamped within milliseconds of its Enter (1 to 42
    /// ms measured on 2.1.331): an Enter older than this sent something else.
    static let submitStampDelay: TimeInterval = 1

    /// `noteTypedPrompt` for a prompt its transcript line says was typed:
    /// the requests whose dialogs it closed.
    private mutating func noteTypedPromptLine(_ hook: PromptHook, readAt: TimeInterval? = nil) -> [AgentPermissionRequest] {
        let held = heldApprovals
        noteTypedPrompt(hook, saidByTranscript: true, readAt: readAt)
        return held.filter { request in !pendingDialogs.contains { $0.approval?.requestID == request.approval?.requestID } }
    }

    /// The prompt of `hook` was typed at the box: the last Enter before its
    /// hook sent it. The box emptied then, and no dialog of its session
    /// covered the box: those listed then are closed, a subagent's an Esc
    /// left behind with no hook too. Typed elsewhere (Remote Control), or
    /// with an Enter Nirux didn't see, it leaves the box as it was.
    /// `saidByTranscript`: its transcript line says a person typed it, so
    /// with no Enter Nirux saw it was the user, elsewhere, unless it opened
    /// the conversation.
    private mutating func noteTypedPrompt(_ hook: PromptHook, saidByTranscript: Bool = false, readAt: TimeInterval? = nil) {
        guard let enter = submitKeys.last(where: { $0 <= hook.at }), enter > (boxEmptiedAt ?? 0) else {
            if saidByTranscript, !hook.opensConversation {
                lastPromptByUserAt = hook.at
                noteRead(at: readAt ?? hook.at, sentByUserAt: hook.at)
            }
            return
        }
        boxEmptiedAt = enter
        if saidByTranscript { readEnters = Array((readEnters + [enter]).suffix(Self.promptMemory)) }
        lastUserPromptAt = hook.at
        if niruxSubmitKeys.contains(enter) {
            let readAt = readAt ?? hook.at
            if enter != goingOnKey {
                lastPromptByNiruxAt = hook.at
            } else if let sent = promptsRead.last(where: { $0.at < enter - Self.transcriptTimeResolution })?.sentByUserAt {
                noteRead(at: readAt, sentByUserAt: sent)
            }
        } else {
            lastPromptByUserAt = hook.at
            noteRead(at: readAt ?? hook.at, sentByUserAt: hook.at)
        }
        if enter != goingOnKey { wentOnAfter = nil }
        submitKeys.removeAll { $0 <= enter }
        niruxSubmitKeys.removeAll { $0 <= enter }
        closeDialogs { $0.sessionID == hook.sessionID && $0.requestedAt <= enter }
    }

    private mutating func noteRead(at time: TimeInterval, sentByUserAt: TimeInterval? = nil) {
        promptsRead = Array((promptsRead + [(time, sentByUserAt)]).suffix(Self.promptMemory))
    }

    /// When Claude read the user's last prompt in its turn at `time`, and when
    /// the user sent it; nil if the turn holds none.
    func userPromptRead(by time: TimeInterval) -> (at: TimeInterval, sentAt: TimeInterval)? {
        promptsRead.last { $0.at <= time }.flatMap { prompt in prompt.sentByUserAt.map { (prompt.at, $0) } }
    }

    /// Requests whose receiver waits for the sidebar's decision.
    private var heldApprovals: [AgentPermissionRequest] {
        pendingDialogs.filter { $0.approval.map { $0.sent == nil } ?? false }
    }

    /// The process that started this conversation took no key since it
    /// started: what was typed went to the shell that launched it. Without
    /// its process (an older receiver), nothing says so.
    private func startedEmpty(_ event: AgentHookEvent) -> Bool {
        event.emitterProcess.map { lastInputAt < $0.startedAt } ?? false
    }

    private mutating func startConversation(
        _ event: AgentHookEvent,
        isUserFocused: Bool,
        outcome: inout AgentHookOutcome
    ) {
        hookAgent = event.kind
        // Auto (mid-turn) or /compact: same conversation, no turn ends.
        guard event.source != "compact" else { return }
        // A new conversation in this process (startup, /clear, /resume):
        // whatever dialogs the old one showed are gone. `/clear` took what
        // was typed at the prompt, but fires no UserPromptSubmit. A `/resume`
        // inside it leaves its keys a draft: it may show a screen no hook
        // reports (an offer to resume from a summary).
        endTurn()
        settleQuietTurnEnd(isUserFocused: isUserFocused, outcome: &outcome)
        forgetQuestion()
        // Another conversation may run under other hooks.
        stopHooksKeepGoing = false
        usedCloudShortcutThisTurn = false
        conversationChangedAt = event.timestamp
        if event.source == "clear" { (lastPromptAt, promptsRead) = (event.timestamp, []) }
        if event.source == "clear" || startedEmpty(event) { boxEmptiedAt = event.timestamp }
        closeDialogs { _ in true }
        lastAttentionReason = nil
        turnFailure = nil
        signInTriedAt = nil
        midTurnExit = nil
        state = .idle
    }

    /// The main thread's turn ended: Stop, or StopFailure in its place when
    /// an API error ended it. Either way none of its dialogs is open. A
    /// failed turn leaves the agent at its prompt, saying so until it
    /// moves again.
    private mutating func applyTurnEnd(
        _ event: AgentHookEvent,
        now: TimeInterval,
        isUserFocused: Bool,
        outcome: inout AgentHookOutcome
    ) {
        hookAgent = event.kind
        if event.name == .stopFailure {
            // Claude reports the main thread's failures only; a subagent's
            // would end nothing of the main thread's.
            guard event.agentID == nil else { return }
            // Claude doesn't wait for StopFailure: a new prompt may have
            // started the next turn before it arrived.
            if let failed = event.promptID, failed != turnPromptID, recentPromptIDs.contains(failed) { return }
        }
        closeDialogs { $0.agentID == nil && $0.sessionID == event.sessionID }
        let unverifiedCall = !mainCallsRunning.isEmpty
        let matchesPrompt = event.promptID == nil || turnPromptID == event.promptID
        let sentOnAt = wentOnAfter == .lostConnection ? goingOnKey : nil
        endTurn()
        if event.stopHookActive == true {
            // The last Stop wasn't the end: a Stop hook kept the turn going,
            // and this one ends it (read below).
            quietTurnEnd = nil
            stopHooksKeepGoing = true
        } else {
            // A turn Claude started by itself (no prompt) ended before the
            // last one's verdict.
            settleQuietTurnEnd(isUserFocused: isUserFocused, outcome: &outcome)
        }
        forgetQuestion()
        if event.emitterProcess != turnEmitter { hasBackgroundWork = false }
        turnEmitter = event.emitterProcess
        if event.agentID == nil, let listed = event.hasBackgroundWork { hasBackgroundWork = listed }
        mainTurnEndedAt = now
        writtenQuestion = event.lastQuestion.map { AskedQuestion(text: $0, since: now, isYesNo: TurnEndText.isYesNoQuestion($0)) }
        turnEndQuestionIsBehind = false
        mainTurnEndIsLast = event.stopHookActive == true || !stopHooksKeepGoing
        mainTurnEndAsks = false
        turnFailure = event.name == .stopFailure
            ? AgentTurnFailure(
                kind: event.errorKind, detail: event.detail, failedAt: now, emitter: event.emitterProcess,
                sessionID: event.sessionID, unverifiedCall: unverifiedCall,
                reachedUsageLimit: matchesPrompt && event.reachedUsageLimit == true, cutBySleep: event.cutBySleep == true,
                lostConnection: event.lostConnection == true, sentOnAt: sentOnAt
            )
            : nil
        let reason = turnFailure?.reason ?? .turnFinished
        outcome.attention = reason
        guard turnFailure == nil, event.kind == .claude, let message = event.finalMessage else {
            outcome.firedAttention = block(for: reason, isUserFocused: isUserFocused)
            return
        }
        let attention: TurnEndAttention
        if isUserFocused { attention = .alreadySeen }
        else if openDialogs.isEmpty { attention = .notify }
        else { attention = .dialogOpen }
        if block(for: reason, isUserFocused: isUserFocused, alert: attention == .dialogOpen) {
            outcome.firedAttention = true
        }
        if outcome.firedAttention { attentionAlerted = true }
        quietTurnEnd = .pending(turnEndedAt: now, attention: attention)
        outcome.turnEnd = TurnEndRequest(message: message, turnEndedAt: now)
    }

    /// The last turn end is behind: a prompt went in, the conversation
    /// changed or ended, another turn ended. One not read yet (its verdict
    /// on its way, or superseded) alerts as every turn end did, unless the
    /// user looks at the column: they may not have read it (Nirux types
    /// Mission messages, a `claude -p` ends its session with its turn).
    private mutating func settleQuietTurnEnd(isUserFocused: Bool, outcome: inout AgentHookOutcome) {
        if quietTurnEnd?.isUnread == true, !isUserFocused {
            outcome.attention = .turnFinished
            outcome.firedAttention = true
        }
        quietTurnEnd = nil
    }

    /// The turn end `request` asked about still waits for its verdict.
    func awaitsVerdict(_ request: TurnEndRequest) -> Bool {
        guard case .pending(request.turnEndedAt, _) = quietTurnEnd else { return false }
        return true
    }

    /// The column shows a turn end that hasn't alerted (`attentionReason`
    /// is nil out of attention), and nothing else waits: no dialog, no
    /// failed turn, no other attention since.
    var isQuietTurnEnd: Bool {
        quietTurnEnd != nil && attentionReason == .turnFinished
    }

    /// The verdict on the turn end `request` asked about: the reason to
    /// alert with, or nil. A turn that asks alerts, amber; one the
    /// classifier couldn't read alerts as every turn end did; one that's
    /// done stays quiet. `isUserFocused` is now's: a user looking at the
    /// column needs no alert. Dropped once that turn end is behind (a new
    /// prompt, a later turn end, another conversation) or another attention
    /// alerted since (see `block`). A dialog opened since doesn't drop it:
    /// it may close without alerting (another hook answers it), and while
    /// it waits the user is needed anyway.
    mutating func applyTurnEndVerdict(
        _ verdict: TurnEndVerdict,
        for request: TurnEndRequest,
        isUserFocused: Bool
    ) -> AgentAttentionReason? {
        guard case .pending(request.turnEndedAt, let attention) = quietTurnEnd else { return nil }
        // Settled, whichever way: nothing is left to alert for later.
        quietTurnEnd = nil
        let reason: AgentAttentionReason
        switch verdict {
        case .done:
            quietTurnEnd = .done
            return nil
        case .asks(let question):
            // The question the classifier quoted, else the one it ends on,
            // else its last line.
            let line = question?.text ?? TurnEndText.questionLine(of: request.message) ?? TurnEndText.lastLine(of: request.message)
            reason = .askedInReply(line)
            mainTurnEndAsks = true
            // It stands until it is answered, whoever looks at the column
            // meanwhile: only its alert is theirs to miss.
            ask(line, isYesNo: question?.isYesNo == true, endingTurnAt: request.turnEndedAt,
                in: request.message, seen: isUserFocused || attention == .alreadySeen)
            guard attention == .notify else { return nil }
            // A question always alerts, even after this episode's "finished
            // its turn": missing one is what this is all about.
            attentionAlerted = false
        case .unknown:
            guard attention == .notify else { return nil }
            reason = .turnFinished
        }
        return block(for: reason, isUserFocused: isUserFocused) ? reason : nil
    }

    /// Who typed the last prompt typed by a person or by Nirux.
    var lastPromptTyper: PromptTyper {
        switch (lastPromptByUserAt, lastPromptByNiruxAt) {
        case (nil, nil): .nobody
        case (let user?, let nirux?): user >= nirux ? .user : .nirux
        case (_?, nil): .user
        case (nil, _?): .nirux
        }
    }

    /// Whether the turn end of `turnEndedAt` may go to the agent's parent:
    /// still the last thing that happened, the turn's last Stop (a Stop hook
    /// may keep it going), and nothing at its prompt since (the user is
    /// there).
    func mayAskParent(endingTurnAt turnEndedAt: TimeInterval) -> Bool {
        isCurrentTurnEnd(turnEndedAt) && !turnEndQuestionIsBehind && turnFailure == nil && mainTurnEndIsLast && !hasDraft
    }

    /// The question asked at `turnEndedAt`, with the choices `message`
    /// lists next to it.
    private mutating func ask(
        _ line: String?, isYesNo: Bool, endingTurnAt turnEndedAt: TimeInterval, in message: String, seen: Bool
    ) {
        askedQuestion = AskedQuestion(
            text: line, since: turnEndedAt, isYesNo: isYesNo,
            choices: line.map { TurnEndText.choices(for: $0, in: message) } ?? [], isSeen: seen
        )
    }

    private mutating func forgetQuestion() {
        askedQuestion = nil
        writtenQuestion = nil
    }

    /// The user reads the question on screen: its column in front, they
    /// are there. Next Waiting Task then goes to it after what they
    /// haven't seen.
    mutating func noteQuestionSeen() {
        askedQuestion?.isSeen = true
    }

    /// The agents at work that the session in front started: none of one
    /// that ran here before it.
    func agentsAtWork(foreground: ForegroundProcess?) -> [SessionAgent] {
        guard let foreground, foreground.agent != nil else { return [] }
        return agents.atWork.filter { $0.startedAt >= foreground.instance.startedAt }
    }

    /// Whether Claude's main thread is in a turn: moving, or waiting for a
    /// subagent. Nil for an agent whose hooks don't say.
    var isMainAtWork: Bool? {
        guard hookAgent == .claude else { return nil }
        return mainTurnMovedAt.map { mainInterruptedAt < $0 || agents.atWork.contains { !$0.isInBackground } } ?? false
    }

    mutating func noteAgents(_ agents: SessionAgents) {
        self.agents = agents
    }

    /// The question the foreground `claude` asked at its last turn end, if
    /// any: as `visibleDialog`, this very `claude`'s.
    func visibleQuestion(foreground: ForegroundProcess?) -> AskedQuestion? {
        visible(askedQuestion, foreground: foreground)
    }

    /// The question on screen that the user's next message answers: the last
    /// one, when the classifier may have quoted another.
    func answeredQuestion(foreground: ForegroundProcess?) -> AskedQuestion? {
        visible(writtenQuestion ?? askedQuestion, foreground: foreground)
    }

    private func visible(_ question: AskedQuestion?, foreground: ForegroundProcess?) -> AskedQuestion? {
        guard let question, let foreground, foreground.agent == .claude, question.since >= foreground.instance.startedAt else { return nil }
        return question
    }

    var dialogWaitsForKeys: Bool { pendingDialogs.contains(where: waitsForKeys) }

    /// The user puts the question aside without answering it (Dismiss on
    /// its card, its row's menu, archiving its task): nothing says the
    /// agent waits any more, as once answered. With `since`, only the
    /// question asked then: false for one that is no longer the one asked.
    /// Its attention goes with it, under whatever name a later event left
    /// it (a subagent's work, then Claude's idle reminder, make it a
    /// finished turn); a dialog still open keeps its own. (A failed turn
    /// has no question: its end takes the place of the one that asked.)
    /// The turn end stays the current one: a reply still goes in.
    /// Without `since`, whatever the turn end would still ask is put
    /// aside too, or it would ask on the archived task's row: the verdict
    /// it waits for, a question read as it came and not noted yet.
    @discardableResult
    mutating func dismissQuestion(askedAt since: TimeInterval? = nil) -> Bool {
        if since == nil {
            if case .pending = quietTurnEnd { quietTurnEnd = .done }
            turnEndQuestionIsBehind = true
        }
        guard let asked = askedQuestion, since == nil || asked.since == since else { return false }
        askedQuestion = nil
        if state == .needsAttention, openDialogs.isEmpty { state = .idle }
        return true
    }

    /// A quick answer (Yes, No, a reply) to the turn end of `turnEndedAt`
    /// may be typed now: that turn end is still the last thing that
    /// happened (no prompt, turn end or conversation change since, the
    /// same `claude`), no keys at the prompt since the last prompt (a draft
    /// started during the turn stays there, a screen no hook tells of may
    /// be open: `hasDraft`), no dialog
    /// waits, Claude isn't working, and its terminal is quiet (a Stop
    /// hook's continuation runs its spinner before any hook says so).
    /// Anything else, and "yes" could land in a draft, a dialog or a later
    /// turn.
    func acceptsQuickAnswer(to turnEndedAt: TimeInterval, foreground: ForegroundProcess?, now: TimeInterval) -> Bool {
        canAnswerTurn(turnEndedAt, foreground: foreground) && !hasDraft && now - lastReadAt >= Self.quietBeforeQuickAnswer
    }

    func canAnswerTurn(_ end: TimeInterval, foreground: ForegroundProcess?) -> Bool {
        guard let foreground, foreground.interactiveAgent == .claude, foreground.instance.startedAt <= end else { return false }
        return isCurrentTurnEnd(end) && pendingDialogs.isEmpty && !hookWorking
    }

    /// When the agent's last turn ended (Claude's main thread, or Codex's
    /// report), epoch seconds; 0 before any.
    var lastTurnEndedAt: TimeInterval { max(mainTurnEndedAt, turnEndedAt) }

    /// The turn end of `turnEndedAt` is still the last thing that happened
    /// in this conversation: no prompt, turn end or conversation since.
    /// Put aside or not, its question still takes an answer.
    func isCurrentTurnEnd(_ turnEndedAt: TimeInterval) -> Bool {
        mainTurnEndedAt == turnEndedAt && conversationChangedAt < turnEndedAt && (lastPromptAt ?? 0) < turnEndedAt
    }

    /// Output this recent says Claude draws something: its spinner at work.
    static let quietBeforeQuickAnswer: TimeInterval = 1.5

    /// The user's click types a prompt into this agent (Address PR
    /// Feedback, Why Failed): they engage with it. The turn end before is
    /// read, so the prompt alerts for nothing and a verdict on its way
    /// drops; the question it asked is behind them.
    mutating func notePromptFromUser() {
        if quietTurnEnd != nil { quietTurnEnd = .done }
        forgetQuestion()
        turnEndQuestionIsBehind = true
    }

    /// A turn end waits for its verdict: Nirux types nothing of its own
    /// into the prompt meanwhile (see `isPromptFree`). A prompt would
    /// settle it as unread, alerting for a turn the verdict may find done.
    /// A prompt the user's click sends goes in (`notePromptFromUser`).
    var awaitsAnyVerdict: Bool {
        if case .pending = quietTurnEnd { return true }
        return false
    }

    /// A main-thread tool event: the failed turn is behind.
    private mutating func noteMainThreadMoved(_ event: AgentHookEvent) {
        guard event.agentID == nil else { return }
        turnEndQuestionIsBehind = true
        turnFailure = nil
        // Went on by itself (a Stop hook blocked its end, a background
        // task, a wakeup): a verdict would land on an agent at work, and
        // the question is behind it. A turn end not read yet stays owed.
        switch quietTurnEnd {
        case .pending(_, .notify)?: quietTurnEnd = .superseded
        case .pending?, .done?: quietTurnEnd = nil
        case .superseded?, nil: break
        }
        forgetQuestion()
    }

    /// The receiver's report on a sidebar approval. A decision that
    /// reached Claude closes its dialog: Claude applied it (the call runs,
    /// or the agent reads the denial and goes on), or ignored it because
    /// the dialog was answered first. Anything else only ends the
    /// sidebar's chance to answer; the dialog stays in the terminal.
    private mutating func applyApprovalResolution(_ event: AgentHookEvent) {
        guard let requestID = event.approvalRequestID,
              let index = pendingDialogs.firstIndex(where: { $0.approval?.requestID == requestID }) else { return }
        switch event.approvalOutcome {
        case .allow?, .deny?:
            noteClosed(pendingDialogs.remove(at: index))
            resumeUnlessBlocked()
        case .release?, .expired?, .invalid?, nil:
            if pendingDialogs[index].approval?.sent != nil {
                // Said on the card for a moment: answer in the terminal.
                pendingDialogs[index].approval?.undelivered = true
            } else {
                pendingDialogs[index].approval = nil
            }
        }
    }

    /// The oldest dialog the sidebar can still answer, or whose decision
    /// is on its way: an open dialog (see `openDialogs`) whose card has
    /// something to show.
    func sidebarApproval(now: TimeInterval) -> AgentPermissionRequest? {
        openDialogs.first { $0.approval?.display(now: now) != nil }
    }

    /// Record a sidebar decision on an open request. Nil when the request
    /// can no longer be answered (closed, expired, already decided).
    mutating func markApprovalSent(
        requestID: String,
        behavior: PermissionApproval.Behavior,
        now: TimeInterval
    ) -> AgentPermissionRequest? {
        guard let index = pendingDialogs.firstIndex(where: { $0.approval?.requestID == requestID }),
              !pendingDialogs[index].mayBeAnswered,
              pendingDialogs[index].approval?.isOpen(now: now) == true else { return nil }
        pendingDialogs[index].approval?.sent = behavior
        pendingDialogs[index].approval?.sentAt = now
        return pendingDialogs[index]
    }

    /// Stop holding one request (its decision could not be sent). Returns
    /// it, ticket included, so its receiver can be released.
    mutating func dropApproval(requestID: String) -> AgentPermissionRequest? {
        guard let index = pendingDialogs.firstIndex(where: { $0.approval?.requestID == requestID }) else {
            return nil
        }
        let request = pendingDialogs[index]
        pendingDialogs[index].approval = nil
        return request
    }

    /// Drop the sidebar's hold on the requests it has not decided (those
    /// `shouldTake` picks), returning them so their receivers can be
    /// released: the terminal dialog answers.
    mutating func takeUndecidedApprovals(
        where shouldTake: (AgentPermissionRequest) -> Bool = { _ in true }
    ) -> [AgentPermissionRequest] {
        var taken: [AgentPermissionRequest] = []
        for index in pendingDialogs.indices {
            guard let ticket = pendingDialogs[index].approval, ticket.sent == nil,
                  shouldTake(pendingDialogs[index]) else { continue }
            taken.append(pendingDialogs[index])
            pendingDialogs[index].approval = nil
        }
        return taken
    }

    /// Claude notifications by `notification_type`. Informational types
    /// change nothing; untyped ones (older Claude) keep asking for
    /// attention with their message, as before types existed.
    private mutating func applyNotification(
        _ event: AgentHookEvent,
        now: TimeInterval,
        isUserFocused: Bool,
        outcome: inout AgentHookOutcome
    ) {
        let reason: AgentAttentionReason
        switch event.notificationType {
        case "auth_success", "agent_completed":
            return
        case "quota_auto_resume_fired":
            // Claude resumes the turn by itself.
            if event.agentID == nil { turnFailure = nil }
            return
        case "elicitation_complete", "elicitation_response":
            // The form was answered: its dialog is gone.
            if let index = pendingDialogs.firstIndex(where: {
                $0.isQuestion && $0.key == nil && $0.agentID == event.agentID
            }) {
                noteClosed(pendingDialogs.remove(at: index))
            }
            return
        case "permission_prompt":
            // Sent ~6 s into a dialog nobody touched — after its
            // PermissionRequest, or alone (a sandboxed command's network
            // request fires no PermissionRequest). Either way a dialog is
            // on screen and no keystroke answered it.
            lastKeystrokeAt = 0
            // An Esc it crossed (the hook is async) still closed it.
            if now - lastCancelKeyAt >= Self.reminderRaceWindow { lastCancelKeyAt = 0 }
            if let open = openDialogs.first {
                reason = open.reason
            } else if !pendingDialogs.isEmpty {
                // Every entry looked answered, yet one waits: the newest
                // (older ones were likely denied, which fires no hook).
                // It may be a question dialog declined with Esc while a
                // dialog no hook told of waits: its line, not options
                // the terminal may no longer show.
                pendingDialogs[pendingDialogs.count - 1].mayBeAnswered = false
                pendingDialogs[pendingDialogs.count - 1].dialog = nil
                reason = pendingDialogs[pendingDialogs.count - 1].reason
            } else if now - lastDialogClosedAt < Self.reminderRaceWindow,
                      now - lastClosedDialogRequestedAt >= Self.reminderDelay {
                // The hook is async: this reminder raced the close of the
                // dialog it was about (old enough for its reminder).
                return
            } else {
                reason = .permission(tool: nil, summary: event.detail)
                pendingDialogs.append(AgentPermissionRequest(
                    toolName: nil, summary: event.detail, key: nil,
                    agentID: event.agentID, sessionID: event.sessionID, requestedAt: now
                ))
            }
        case "elicitation_dialog", "elicitation_url_dialog", "agent_needs_input":
            lastKeystrokeAt = 0
            lastCancelKeyAt = 0
            reason = .question(event.detail)
            pendingDialogs.append(AgentPermissionRequest(
                toolName: nil, summary: event.detail, key: nil,
                agentID: event.agentID, sessionID: event.sessionID, requestedAt: now, isQuestion: true,
                // A form's `elicitation_response` comes whatever its end.
                waitsPastKeys: event.notificationType != "agent_needs_input"
            ))
        case "idle_prompt":
            // Claude finished responding a minute ago: the main thread sits
            // at its prompt, not in a dialog. Its Stop said so already: the
            // reminder alerts nobody and leaves a finished turn the user
            // looked at seen. Only a turn
            // still believed running (Esc fires no Stop, a Stop can get
            // lost) ends here.
            closeDialogs { $0.agentID == nil && $0.sessionID == event.sessionID }
            guard hookTurnInFlight || hookWorking else { return }
            endTurn()
            // Esc is a key: the user stopped it. Background subagents may
            // have worked on after its Stop. Otherwise the turn's Stop got
            // lost, and this is its end.
            let promptAt = lastPromptAt ?? 0
            if lastInputAt > promptAt || mainTurnEndedAt >= promptAt || interruptSentAt >= promptAt {
                _ = block(for: .turnFinished, isUserFocused: isUserFocused, alert: false)
                return
            }
            reason = .turnFinished
        default:
            reason = .message(event.detail)
        }
        outcome.attention = reason
        outcome.firedAttention = block(for: reason, isUserFocused: isUserFocused)
    }

    /// The agent waits on the user: it no longer works (leave hookWorking
    /// set and the next tick would flip needsAttention straight back to
    /// `.working` while the agent sits idle). True when the external alert
    /// should go out: once per attention episode.
    private mutating func block(for reason: AgentAttentionReason, isUserFocused: Bool, alert: Bool = true) -> Bool {
        hookWorking = false
        lastAttentionReason = reason
        if isUserFocused {
            state = .idle
            return false
        }
        state = .needsAttention
        // An alerting attention (alerted now, or earlier in this episode)
        // speaks for a turn end not read yet: it needs no alert of its
        // own, nor to take this attention's reason.
        if alert, quietTurnEnd?.isUnread == true { quietTurnEnd = nil }
        guard alert, !attentionAlerted else { return false }
        attentionAlerted = true
        return true
    }

    /// A tool event from an agent: it got past its dialogs — answered, or
    /// denied, which fires no hook. The status believes it; the gate on
    /// prompts Nirux types keeps the entries until proof (a call can run
    /// beside an open dialog). Claude's `permission_prompt` reopens them if
    /// one still waits.
    private mutating func noteProgress(of event: AgentHookEvent) {
        for index in pendingDialogs.indices
        where pendingDialogs[index].agentID == event.agentID && pendingDialogs[index].sessionID == event.sessionID {
            // A request the sidebar holds is unanswered: its column was
            // never on screen, where the terminal could answer it. This
            // event is a sibling call's.
            if pendingDialogs[index].approval?.isHeld(at: event.timestamp) == true { continue }
            pendingDialogs[index].mayBeAnswered = true
        }
    }

    /// A tool event: the agent works — unless a dialog still waits. Other
    /// subagents keep calling tools while one waits on the user, and the
    /// column must keep saying it is blocked.
    private mutating func resumeUnlessBlocked() {
        guard openDialogs.isEmpty else { return }
        hookWorking = true
        state = .working
    }

    private mutating func closeDialogs(where shouldClose: (AgentPermissionRequest) -> Bool) {
        for dialog in pendingDialogs where shouldClose(dialog) { noteClosed(dialog) }
        pendingDialogs.removeAll(where: shouldClose)
    }

    private mutating func noteClosed(_ dialog: AgentPermissionRequest) {
        lastDialogClosedAt = lastEventAt
        lastClosedDialogRequestedAt = dialog.requestedAt
    }

    /// A turn already running when Nirux first heard of it starts here.
    private mutating func noteTurnActivity(at timestamp: TimeInterval) {
        if turnStartedAt == nil { turnStartedAt = timestamp }
        hookTurnInFlight = true
    }

    private mutating func endTurn() {
        hookWorking = false
        turnStartedAt = nil
        hookTurnInFlight = false
        mainCallsRunning = []
        mainTurnMovedAt = nil
        wentOnAfter = nil
        agents.endTurn()
        circling.reset()
    }

    /// A main-thread call ended: it ran, failed or was refused. Its result
    /// goes to the model, unless the turn was stopped: the ends of calls
    /// Claude stops then wake nothing.
    private mutating func noteCallOver(_ event: AgentHookEvent) {
        guard event.agentID == nil else { return }
        if let index = mainCallsRunning.firstIndex(where: { $0.id == (event.toolUseID ?? "") }) { mainCallsRunning.remove(at: index) }
        if mainTurnMovedAt.map({ turnStoppedAt < $0 }) ?? true { mainTurnMovedAt = event.timestamp }
    }

    /// The main thread's turn waits on the model: a prompt or a tool result
    /// went in, no call of its own runs (a build may run for an hour), no
    /// dialog is open (a wait on the user), and nothing interrupted it
    /// since. Background subagents at work after its turn ended don't make
    /// one.
    func awaitsModel(foreground: ForegroundProcess?) -> Bool {
        guard let foreground, foreground.agent == .claude, hookAgent == .claude, hookTurnInFlight,
              let moved = mainTurnMovedAt
        else { return false }
        return moved >= foreground.instance.startedAt && turnInterruptedAt < moved
            && mainCallsRunning.isEmpty && openDialogs.isEmpty
    }

    /// Nirux pressed Esc in the turn: no draft (`interruptRefusal` vouched
    /// the box stays empty), but it closes a question dialog as the key
    /// does.
    mutating func noteInterruptSent(now: TimeInterval) {
        interruptSentAt = now
        lastCancelKeyAt = now
        turnInterruptedAt = now
        turnStoppedAt = now
        interruptMain(at: now)
    }

    private mutating func interruptMain(at time: TimeInterval) {
        mainInterruptedAt = time
        wentOnAfter = nil
        agents.endTurn()
    }

    /// Nirux's Esc gave a prompt Claude hadn't answered back to its box: a
    /// draft until the next prompt goes in, which no message joins.
    mutating func notePromptGivenBack(now: TimeInterval) {
        noteDraft(at: now, kind: "given back", mayLeaveText: true)
    }

    /// Claude showed no interrupt for Nirux's Esc in the turn of `promptAt`:
    /// it may hang on, and its silence shows again (the Esc stays sent: a
    /// second would open the rewind).
    mutating func noteInterruptIgnored(promptAt: TimeInterval) {
        guard lastPromptAt == promptAt else { return }
        if turnInterruptedAt == interruptSentAt { turnInterruptedAt = 0 }
        if mainInterruptedAt == interruptSentAt { mainInterruptedAt = 0 }
        if turnStoppedAt == interruptSentAt { turnStoppedAt = 0 }
    }

    /// Claude stopped the turn of `promptAt` at Nirux's Esc (its transcript
    /// says so): the turn is over with no Stop to say it, its dialogs with
    /// it, and nobody is alerted. False when a newer prompt went in.
    mutating func noteInterrupted(promptAt: TimeInterval, now: TimeInterval) -> Bool {
        guard lastPromptAt == promptAt else { return false }
        // The Esc stops a subagent's call too: no hook ends its answered dialog.
        let stopped = Set(pendingDialogs.filter { $0.agentID == nil || !waitsForKeys($0) })
        closeDialogs { stopped.contains($0) }
        endTurn()
        mainTurnEndedAt = now
        state = .idle
        return true
    }

    /// Codex stopped at Nirux's Esc (its thread says so): no hook tells of
    /// that end, and it waits on no one.
    mutating func noteCodexStopped(now: TimeInterval) {
        endTurn()
        turnEndedAt = now
        state = .idle
    }

    /// The agent may be going in circles in the turn in flight: its
    /// commands keep hanging, or one keeps failing (see
    /// `AgentCirclingHint`). Shown while the column works.
    var circlingHint: AgentCirclingHint? { circling.hint }

    /// A tool call ended, for `circlingHint`. The main agent's only: a
    /// subagent's calls say nothing of it, nor does the bookkeeping of
    /// background commands. A shell command counts with those of its
    /// program, unless it counts by its exact text; any other tool with its
    /// exact repeats (the same URL, file, action: `toolKey`). An end a
    /// newer receiver wrote says nothing.
    private mutating func noteCallEnded(_ event: AgentHookEvent, at time: TimeInterval) {
        guard event.agentID == nil, let tool = event.toolName, !AgentToolOutcome.taskTools.contains(tool) else { return }
        let end = event.toolEnd.map(AgentToolEnd.init(rawValue:))
        if case .some(.none) = end { return }
        let isShell = AgentToolInput.shellTools.contains(tool)
        let exact = (isShell ? event.toolCommandKey : event.toolKey).map { "\(tool) \($0)" }
        circling.noteCallEnded(
            key: isShell ? exact ?? event.toolFamily : exact ?? tool, name: isShell ? event.toolFamily : tool, end: end ?? nil, at: time
        )
    }

    /// PTY output arrived. Echo right after a keystroke/resize is not work.
    mutating func noteRead(now: Date) {
        let timestamp = now.timeIntervalSince1970
        if lastInteractionAt > 0, timestamp - lastInteractionAt < Self.echoWindow { return }
        lastReadAt = timestamp
    }

    /// A keystroke went to the PTY — marks both the echo window and real
    /// user engagement (fallback attention only counts after this).
    mutating func noteUserInput(now: Date) {
        hasUserInput = true
        lastInteractionAt = now.timeIntervalSince1970
    }

    private static let modeSwitchKey = Data([0x1B, 0x5B, 0x5A])
    static let enterKey = Data([0x0D])

    /// Esc or Ctrl-C pressed, as Claude Code reads them: the plain byte,
    /// the kitty keyboard protocol's `ESC [ code ; mods u`, or xterm's
    /// modifyOtherKeys `ESC [ 27 ; mods ; code ~`. Caps Lock and Num Lock
    /// don't change the key; a release isn't a press.
    static func isCancelKey(_ keys: Data) -> Bool {
        guard keys.count <= 24 else { return false }
        if keys == Data([0x1B]) || keys == Data([0x03]) { return true }
        return extendedKey(keys).map { ($0.code == 27 && $0.modifiers == 0) || ($0.code == 99 && $0.modifiers == 4) } ?? false
    }

    private static func isPromptShortcut(_ keys: Data) -> Bool {
        if keys.count == 1 { return keys.first == 7 || keys.first == 26 }
        return extendedKey(keys).map { $0.modifiers == 4 && ($0.code == 103 || $0.code == 122) } ?? false
    }

    private static func extendedKey(_ keys: Data) -> (code: Int, modifiers: Int)? {
        guard keys.count <= 24, keys.first == 0x1B, let text = String(data: keys, encoding: .ascii), text.hasPrefix("\u{1B}["), let final = text.last,
              final == "u" || final == "~"
        else { return nil }
        // Each field, its sub-fields: "99;69:1" is [["99"], ["69", "1"]].
        let fields = text.dropFirst(2).dropLast().split(separator: ";", omittingEmptySubsequences: false)
            .map { $0.split(separator: ":", omittingEmptySubsequences: false).map { Int($0) } }
        let code: Int?, mods: Int?, event: Int?
        if final == "u" {
            code = fields.first?.first ?? nil
            mods = fields.count > 1 ? fields[1].first ?? nil : 1
            event = fields.count > 1 && fields[1].count > 1 ? fields[1][1] : 1
        } else {
            guard fields.count == 3, fields[0].first == 27 else { return nil }
            (code, mods, event) = (fields[2].first ?? nil, fields[1].first ?? nil, 1)
        }
        guard let code, let mods, mods >= 1, event != 3 else { return nil }
        let held = (mods - 1) & ~(64 | 128)
        return (code, held)
    }

    /// Whether `dialog` waits for a key yet: none that answers it reached it
    /// since it opened (`answersApproval`). A question dialog's keys move
    /// among its options and answer its questions one by one: it ends with
    /// its tool's PostToolUse, or at Esc or Ctrl-C, which fire no hook.
    func waitsForKeys(_ dialog: AgentPermissionRequest) -> Bool {
        dialog.requestedAt >= (dialog.waitsPastKeys ? lastCancelKeyAt : lastKeystrokeAt)
    }

    /// Arrows reached the agent without a key pressed (ghostty turns a
    /// wheel scroll into them on the alternate screen): an old prompt may be
    /// recalled at its prompt now, a draft as any other (`hasDraft`). Not a
    /// keystroke: the user scrolled, typed nothing.
    mutating func notePromptRecall(now: Date) {
        // Over a dialog that waits for keys, they move among its options.
        guard !openDialogs.contains(where: waitsForKeys) else { return }
        noteDraft(at: now.timeIntervalSince1970, kind: "wheel", mayLeaveText: true)
    }

    /// Up or Down arrows only: what ghostty turns a wheel scroll into on the
    /// alternate screen when the program there reports no mouse (Claude Code
    /// under `CLAUDE_CODE_DISABLE_MOUSE`), and the keys that move among a
    /// dialog's options. At an agent's prompt, Up recalls an old prompt.
    static func isUpDownArrows(_ data: Data) -> Bool {
        guard !data.isEmpty, data.count.isMultiple(of: 3) else { return false }
        return stride(from: data.startIndex, to: data.endIndex, by: 3).allSatisfy { index in
            let key = data[index..<index + 3]
            return key.first == 0x1B && [0x5B, 0x4F].contains(key[index + 1]) && [0x41, 0x42].contains(key[index + 2])
        }
    }

    /// Whether `keys` answer an approval or a plan: Enter, Esc, Ctrl-C, or an
    /// option's number. Claude Code's dialogs bind no other letter (j and k
    /// move) and drop a paste. Known limits: a number typed in an option's
    /// text (Tab's amendment) reads as its answer, and what follows as a
    /// draft; so does the number after an Esc that only left that text.
    static func answersApproval(_ keys: Data) -> Bool {
        keys == enterKey || isCancelKey(keys) || (keys.count == 1 && (0x31...0x39).contains(keys[keys.startIndex]))
    }

    /// Keys that leave the prompt as it was, with Claude Code's default
    /// bindings: Shift-Tab (the mode), Page Up and Down, Ctrl-Home and
    /// Ctrl-End (it scrolls its conversation), Home, a modified Left and
    /// Option-Left (the cursor). Not Up or Down, which recall an old prompt
    /// (Shift-Down opens a finished task's view), nor Left alone, which
    /// opens the agents view from an empty prompt, nor Right or End, which
    /// may take in a suggested prompt.
    static func leavesPromptAsItWas(_ keys: Data) -> Bool {
        if keys == modeSwitchKey || keys == Data([0x1B, 0x62]) { return true }
        guard (3...12).contains(keys.count), keys.first == 0x1B,
              let text = String(data: keys.dropFirst(), encoding: .ascii), let final = text.last
        else { return false }
        if text == "OH" { return true }
        guard text.hasPrefix("[") else { return false }
        let fields = text.dropFirst().dropLast().split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        let modifier = fields.count == 2 && fields[0] == "1" ? Int(fields[1]) : nil
        switch final {
        case "H": return fields == [""] || (modifier ?? 0) > 1
        case "D": return (modifier ?? 0) > 1
        case "F": return modifier == 5
        case "~": return ["1", "5", "6"].contains(fields.first ?? "")
        default: return false
        }
    }

    /// Whether `keys` end on Enter, which sends what the prompt holds, with
    /// text typed or pasted before it in the same write. Not Option-Enter
    /// (ESC CR), which adds a line.
    static func sendsPrompt(_ keys: Data) -> Bool {
        keys.last == 0x0D && keys.dropLast().last != 0x1B
    }

    /// Whether `keys`, reaching Claude's prompt with no dialog waiting for
    /// them, may leave text there or open a screen no hook tells of (Esc Esc's
    /// rewind picker, Ctrl-O's transcript, a slash command's). Not those that
    /// leave it as it was, nor Enter while a turn is in flight: an empty prompt
    /// queues nothing then, and what earlier keys left is a draft already. At
    /// an idle prompt Enter may run text Nirux never saw (a slash command
    /// picked with the mouse) into a picker no hook tells of.
    static func mayLeaveDraft(_ keys: Data?, turnInFlight: Bool) -> Bool {
        guard let keys else { return true }
        return !leavesPromptAsItWas(keys) && !(turnInFlight && keys == enterKey)
    }

    /// The turn the last prompt started still runs, by hook evidence: no
    /// main-thread turn end since (a background subagent at work after its
    /// Stop doesn't count), nor an idle reminder that ended it.
    var promptTurnInFlight: Bool {
        hookTurnInFlight && mainTurnEndedAt < (lastPromptAt ?? 0)
    }

    /// One key's bytes: a character, a short escape sequence, or one
    /// control sequence however long its parameters (a key the kitty
    /// keyboard protocol or modifyOtherKeys reports). A bracketed paste is
    /// more than one.
    static func isOneKey(_ keys: Data) -> Bool {
        if keys.first == 0x1B { return keys.count <= 8 || isOneControlSequence(keys) }
        return String(data: keys, encoding: .utf8).map { $0.count == 1 } ?? false
    }

    /// `ESC [`, parameters, one final byte at the end.
    private static func isOneControlSequence(_ keys: Data) -> Bool {
        let bytes = [UInt8](keys)
        guard bytes.count <= 32, bytes.count >= 3, bytes[1] == 0x5B, let final = bytes.last, (0x40...0x7E).contains(final)
        else { return false }
        return bytes.dropFirst(2).dropLast().allSatisfy { (0x20...0x3F).contains($0) }
    }

    /// Whether a key may leave text in the prompt: any but Enter, Esc or
    /// Ctrl-C, Down, Left, Backspace and the keys that only move the view or
    /// the cursor. Up recalls an old prompt, Right and Tab take in a
    /// suggested one; an unknown write counts.
    static func mayLeaveText(_ keys: Data?) -> Bool {
        guard let keys else { return true }
        if keys == enterKey || isCancelKey(keys) || keys == Data([0x7F]) || keys == Data([0x08]) || keyKind(keys) == "nav" {
            return false
        }
        guard keys.first == 0x1B, isOneKey(keys), let last = keys.last else { return true }
        // Down and Left, plain or in application mode.
        return !(keys.count == 3 && (last == 0x42 || last == 0x44))
    }

    /// Only known shortcuts can be ignored. Others may recall, restore,
    /// paste or edit a prompt, even when the log just says "control".
    private static func mayStartMissionDraft(_ keys: Data?) -> Bool {
        guard let keys else { return true }
        let byte: Int
        if keys.count == 1, let raw = keys.first {
            byte = Int(raw)
        } else if let key = extendedKey(keys), key.modifiers == 4, (0x61...0x7A).contains(key.code) {
            byte = key.code - 0x60
        } else {
            return true
        }
        // Ctrl-C (cancel), H (backspace), L (redraw), O (transcript), U (delete), and Backspace.
        return ![0x03, 0x08, 0x0C, 0x0F, 0x15, 0x7F].contains(byte)
    }

    static func isControlKey(_ keys: Data) -> Bool {
        if keys.count == 1, let byte = keys.first {
            // Tab can accept a suggestion without changing the visible text.
            return (byte < 0x20 && byte != 0x09 && byte != 0x1B && byte != 0x0D) || byte == 0x7F
        }
        guard let key = extendedKey(keys) else { return false }
        return key.modifiers & 4 != 0
    }

    /// What kind of key a write was, for the log: never its characters.
    static func keyKind(_ keys: Data?) -> String {
        guard let keys else { return "key" }
        if keys == enterKey { return "enter" }
        if isCancelKey(keys) { return "cancel" }
        if isControlKey(keys) { return "control" }
        if keys.first == 0x1B {
            guard isOneKey(keys) else { return "paste" }
            switch keys.count == 2 ? nil : keys.last {
            case nil: return "meta"
            case 0x41, 0x42: return "upDown"
            case 0x43, 0x44: return "arrow"
            case 0x48, 0x46, 0x7E: return "nav"
            default: return "sequence"
            }
        }
        return isOneKey(keys) ? "text" : "paste"
    }

    /// Nirux sent typed input (keys, a paste) — the only way a dialog gets
    /// answered, which terminal replies and focus reports never do.
    /// `byNirux`: Nirux typed it itself, not for the user. `sendsPaste`: the
    /// Enter of a paste, a draft since that paste or gone with an earlier Enter.
    mutating func noteKeystroke(now: Date, keys: Data? = nil, byNirux: Bool = false, sendsPaste: Bool = false) {
        let time = now.timeIntervalSince1970
        // A dialog takes the keys while it waits for one (`waitsForKeys`), and
        // none is a draft, nor becomes one when it closes: a question until its
        // submit, Esc or Ctrl-C; an approval or a plan until a key answers it
        // (`answersApproval`). Answered, it stays listed until its tool ends (no
        // hook between), and later keys reach the prompt. The dialog in front
        // takes them: a question dialog's don't answer an approval behind it.
        let inFront = openDialogs.first(where: waitsForKeys)
        switch inFront {
        case nil:
            lastKeystrokeAt = time
        case let question? where question.waitsPastKeys:
            break
        case .some:
            if keys.map(Self.answersApproval) ?? true { lastKeystrokeAt = time }
        }
        if keys.map(Self.isCancelKey) ?? true {
            lastCancelKeyAt = time
            turnInterruptedAt = time
            // A background agent's dialog takes the key for itself.
            if !agents.atWork.contains(where: { $0.isInBackground && $0.id == inFront?.agentID }) { interruptMain(at: time) }
            if let inFront, inFront.agentID == nil {
                dialogCancelledAt = time
                turnStoppedAt = time
            }
        }
        lastInputAt = time
        if !byNirux { lastUserInputAt = time }
        // So does Antigravity's, which it reports itself (OSC 7501 blocked),
        // while that agy is in front, until a key answers it.
        let answersAgy = lastForegroundName == CodingAgent.agy.rawValue && agyAnswering
        if answersAgy, keys.map(Self.answersApproval) ?? true { agyAnswering = false }
        if inFront == nil, !answersAgy, keys.map(Self.sendsPrompt) ?? true {
            submitKeys = Array((submitKeys + [time]).suffix(Self.promptMemory))
            if byNirux { niruxSubmitKeys = Array((niruxSubmitKeys + [time]).suffix(Self.promptMemory)) }
        }
        if let keys, Self.isPromptShortcut(keys), lastForegroundName == "claude" || hookAgent == .claude {
            usedCloudShortcutThisTurn = true
        }
        if inFront == nil, !answersAgy, !sendsPaste, Self.mayLeaveDraft(keys, turnInFlight: promptTurnInFlight) {
            noteDraft(at: time, kind: Self.keyKind(keys), mayLeaveText: Self.mayLeaveText(keys),
                      mayStartMissionDraft: Self.mayStartMissionDraft(keys))
        }
        // Typing at the shell an agent left: the user took over.
        midTurnExit = nil
    }

    private mutating func noteDraft(at time: TimeInterval, kind: String, mayLeaveText: Bool, mayStartMissionDraft: Bool = true) {
        lastDraftInputAt = time
        lastDraftKind = kind
        if mayStartMissionDraft { lastMissionDraftAt = time }
        if mayLeaveText { lastTextInputAt = time }
    }

    /// The terminal resized/redrew — following output is echo, not work.
    /// Does NOT count as user engagement.
    mutating func noteInteraction(now: Date) {
        lastInteractionAt = now.timeIntervalSince1970
    }

    /// Reconcile with the foreground process (heartbeat tick). `fgName` is
    /// the foreground process name, "" when there is none; nil when the
    /// process table could not be read: nothing is known then, and nothing
    /// changes. Read as "no agent", it would drop the hook authority of a
    /// `claude` idle at its prompt, and the output fallback would take its
    /// next redraw (an idle compaction's spinner) for a turn.
    /// `claudeFiredHooks`: the `claude` in front, or under the launcher in
    /// front (npx's `node`), is the very process whose own hooks reached
    /// this column.
    @discardableResult
    mutating func tick(fgName: String?, claudeFiredHooks: Bool = false, isUserFocused: Bool, now: Date) -> AgentStatus {
        guard let fgName else { return state }
        let agent = CodingAgent(rawValue: fgName) ?? (claudeFiredHooks ? .claude : nil)
        if fgName != lastForegroundName { foregroundChanged(to: fgName, agent: agent, claudeFiredHooks: claudeFiredHooks, now: now) }

        guard let agent else {
            hookWorking = false
            hookAgent = nil
            state = .idle
            return state
        }
        // Back in front after something else held the terminal (^Z and
        // `fg`, Ctrl-G's $EDITOR): its hooks still drive it, and the turn
        // it was in goes on.
        if claudeFiredHooks, agent == .claude, hookAgent != .claude {
            hookAgent = .claude
            hookWorking = hookTurnInFlight && openDialogs.isEmpty
        }

        // Hook-authoritative path (Claude with installed hooks): events own
        // every transition; output silence mid-turn means nothing.
        if hookAgent == .claude, agent == .claude {
            if hookWorking || isRunningAnsweredDialog(now: now) {
                state = .working
            } else if state == .needsAttention {
                // Hooks say why they stop an agent. A wait without a
                // reason is the output fallback's guess from before they
                // took over again: an amber "needs you" on an agent idle at
                // its prompt.
                if isUserFocused || attentionReason == nil { state = .idle }
            } else if state == .working {
                state = .idle
                // The fallback's turn, if it ran one: hooks show none.
                if !hookTurnInFlight { turnStartedAt = nil }
            }
            return state
        }

        // Antigravity says what it does, and why it waits.
        if let reported = reportedState(isUserFocused: isUserFocused, now: now.timeIntervalSince1970) {
            return reported
        }

        // Fallback: recent output = working; silence ends the turn.
        // Suppressed until the user has actually engaged (first keystroke)
        // and the new foreground command has settled — startup banners,
        // session replay and redraws otherwise fabricate a working →
        // needsAttention cycle for an agent that never ran a turn.
        let settled = foregroundSince.map { now.timeIntervalSince($0) >= Self.startupWindow } ?? false
        guard hasUserInput, settled else {
            state = .idle
            turnStartedAt = nil
            return state
        }
        // Output from before Codex reported its turn over is that turn's.
        let recentlyActive = lastReadAt > turnEndedAt
            && now.timeIntervalSince1970 - lastReadAt < Self.activityWindow
        // Without turn hooks, a turn is a stretch of output.
        switch state {
        case .idle:
            if recentlyActive { startFallbackTurn(now: now) }
        case .working:
            if !recentlyActive {
                // Silence can be a finished turn or the agent's own
                // approval prompt: no reason to claim. An agy heard in this
                // terminal says itself when it waits (its status went with
                // a ^Z or a failed read).
                state = isUserFocused || frontAgyReportsItsWaits ? .idle : .needsAttention
                lastAttentionReason = nil
                turnStartedAt = nil
            }
        case .needsAttention:
            if recentlyActive {
                startFallbackTurn(now: now)
            } else if isUserFocused {
                state = .idle
            }
        }
        return state
    }

    /// A different foreground command inherits nothing from the previous
    /// one — except hook capability, which stays (unless an agent read from
    /// its output takes over, see below): the hook event (SessionStart) can
    /// arrive BEFORE the next process-table snapshot notices the change,
    /// and clearing it here would knock the session back into the flaky
    /// fallback for no reason.
    private mutating func foregroundChanged(to fgName: String, agent: CodingAgent?, claudeFiredHooks: Bool, now: Date) {
        lastForegroundName = fgName
        foregroundSince = now
        // Kept when this `claude`'s own prompt came first.
        if !claudeFiredHooks || hookAgent != .claude { hookWorking = false }
        lastReadAt = 0 // the old command's dying output is not this one's work
        // Nor its reason to wait — unless the new `claude`'s own hooks gave
        // it, which can come first too: a Stop while the heartbeat waited
        // with Nirux in the background.
        if agent != .claude || hookAgent != .claude { lastAttentionReason = nil }
        // A turn end found done, and the question asked, are behind with
        // it. One still waiting for its verdict gets it, and alerts as its
        // Stop would have: a `claude -p` or a crash leaves before its
        // SessionEnd is applied.
        if agent != .claude {
            if quietTurnEnd?.isUnread == false { quietTurnEnd = nil }
            forgetQuestion()
            turnEndQuestionIsBehind = true
        }
        // Another hook-driven agent took over the terminal: a `claude` that
        // died without SessionEnd left its dialogs behind. (A shell in front
        // may just mean it's suspended; a new claude's SessionStart clears
        // them.) An output-driven agent keeps them: it may run in front of a
        // suspended claude whose dialog is back on `fg`, and they are what
        // keeps Nirux from typing a prompt into it.
        if let agent, agent != .claude, agent.statusSource == .hooks { pendingDialogs.removeAll() }
        // Another agent works here now: the calls of a `claude` that died
        // mid-turn (no Stop) aren't its own, nor its turn. A shell in front may
        // be a suspended claude's (^Z, Ctrl-G's editor), whose turn goes on.
        if let agent, agent != .claude {
            circling.reset()
            wentOnAfter = nil
        }
        // No hook ever drives an output-driven agent (a Claude or Codex hook
        // under it is a nested run's); a claude's leftover kind would mute
        // its OSC 9 notifications.
        if agent?.statusSource == .output { hookAgent = nil }
        // Antigravity's status goes with it; one can come before the
        // heartbeat sees it in front.
        if agent != .agy { programStatus = nil }
    }

    /// Takes in what Antigravity's process `process` reported: the reason to
    /// alert with when it starts waiting on the user, or its turn ends or
    /// fails, out of the user's sight. The same status again (a redraw)
    /// changes nothing.
    mutating func noteProgramStatus(
        _ status: AgentProgramStatus, from process: ProcessInstance? = nil, isUserFocused: Bool, now: Date
    ) -> AgentAttentionReason? {
        guard status != programStatus?.status || process != programStatus?.process else { return nil }
        notePromptProcess(process)
        programStatus = ReportedStatus(status: status, at: now.timeIntervalSince1970, process: process)
        let time = now.timeIntervalSince1970
        // A prompt sent since its turn last said something starts a new one,
        // its end missed or not; dated by its Enter, as the keys after it are
        // a draft agy keeps in its box.
        let turn = agyTurn?.process == process ? agyTurn : nil
        let enter = submitKeys.last { $0 > (turn?.saidAt ?? process?.startedAt ?? 0) && $0 <= time }
        if status.state == .working, turn?.ended != nil || turn == nil || enter != nil {
            if let enter { boxEmptiedAt = max(boxEmptiedAt ?? 0, enter) }
            agyTurn = AgyTurn(startedAt: enter ?? time, process: process, saidAt: time)
        } else if turn != nil, turn?.ended == nil {
            agyTurn?.saidAt = time
            if [.done, .idle, .error].contains(status.state) { agyTurn?.ended = status.state }
        }
        // Before its first turn too: its folder trust screen.
        agyAnswering = status.state == .blocked && status.kind != "auth" && turn?.ended == nil
        agyReporter = process
        _ = reportedState(isUserFocused: isUserFocused, now: now.timeIntervalSince1970)
        guard !isUserFocused, state == .needsAttention, status.state != .working, status.state != .idle,
              status.kind != "auth" else { return nil }
        programStatus?.alerted = true
        return lastAttentionReason
    }

    /// Takes in what Codex's process `process` reported: the same status
    /// again (a redraw) keeps the time it first came.
    mutating func noteCodexStatus(_ status: AgentProgramStatus, from process: ProcessInstance?, now: TimeInterval) {
        guard status != codexStatus?.status || process != codexStatus?.process else { return }
        notePromptProcess(process)
        let previous = codexStatus
        codexStatus = ReportedStatus(status: status, at: now, process: process)
        if status.state == .working {
            // A dialog closing or a redraw resumes the same turn. A queued
            // Mission can start a turn without submitting the user's draft.
            let sameProcess = process.map { previous?.isFrom($0) == true } ?? (previous != nil)
            let after = max(boxEmptiedAt ?? 0, codexWorked?.at ?? 0)
            if !sameProcess || previous?.status.state != .working && previous?.status.state != .blocked,
               let enter = submitKeys.last(where: { $0 > after && $0 <= now }) {
                boxEmptiedAt = enter
            }
            codexWorked = (now, process)
        }
    }

    /// Since when Codex's last turn is done, if it was another thread's than `thread`: after `/new`, or a `/side`.
    func codexTurnOver(awayFrom thread: String) -> TimeInterval? {
        // Why: stopped with Esc, a turn of `thread` ends idle and unreported, and the hidden title's end may follow its start.
        guard let began = codexWorked?.at, let said = codexStatus, said.status.state == .done, codexTurnEnds[thread] ?? 0 < began,
              codexTurnEnds.values.contains(where: { $0 > began }) else { return nil }
        return said.at
    }

    /// The agent took what was sent with the Enter of `time`: what was typed before went with it.
    mutating func noteBoxEmptied(byEnterOf time: TimeInterval) {
        boxEmptiedAt = max(boxEmptiedAt ?? 0, time)
    }

    /// A process starts with the keys its terminal holds for it: those since
    /// the last Enter before it began, which sent the line before them to the
    /// shell or an earlier program. Keys typed while its shell loads wait for it.
    private mutating func notePromptProcess(_ process: ProcessInstance?) {
        if let process, let enter = submitKeys.last(where: { $0 <= process.startedAt }), enter > (boxEmptiedAt ?? 0) {
            boxEmptiedAt = enter
        }
    }

    /// Antigravity's status belongs to the process that sent it: an agy
    /// started again begins with none. Codex's stays (it says each state
    /// once): a Ctrl-G editor or a ^Z shell in front doesn't end it, and
    /// its process is checked where it is read (`ReportedStatus.isFrom`).
    mutating func keepProgramStatus(of process: ProcessInstance?) {
        frontProcess = process
        if let reported = programStatus, reported.process != process { programStatus = nil }
    }

    /// The agy in front ran a turn it reported (OSC 7501): it says itself
    /// when it waits, even once a ^Z or a failed read dropped its status.
    private var frontAgyReportsItsWaits: Bool {
        guard let turn = agyTurn, lastForegroundName == CodingAgent.agy.rawValue else { return false }
        return turn.process == frontProcess
    }

    /// How long the agy at work has said nothing, once past
    /// `AgentProgramStatus.quietNotice`. Its status's time, not its output:
    /// it redraws while it waits on a background task.
    func agyQuietFor(now: TimeInterval) -> TimeInterval? {
        guard state == .working, let reported = programStatus, reported.status.state == .working,
              now - reported.at >= AgentProgramStatus.quietNotice
        else { return nil }
        return now - reported.at
    }

    /// A sign-in wait that outlasted every launch's moment of it, said once
    /// out of the user's sight: `noteProgramStatus` held its alert back.
    mutating func takeLateSignInAlert(isUserFocused: Bool, now: TimeInterval) -> AgentAttentionReason? {
        guard let reported = programStatus, !reported.alerted, reported.status.state == .blocked,
              reported.status.kind == "auth", now - reported.at >= AgentProgramStatus.signInGrace,
              lastInputAt <= reported.at
        else { return nil }
        programStatus?.alerted = true
        return isUserFocused ? nil : reported.status.attentionReason
    }

    /// What Antigravity in front reported it waits on, or failed on, past
    /// the moment every launch signs in, and until the user answers it.
    func reportedWait(foreground: ForegroundProcess?, now: TimeInterval) -> AgentWait? {
        guard foreground?.agent == .agy, let reported = programStatus,
              [.blocked, .error].contains(reported.status.state), lastInputAt <= reported.at,
              reported.status.kind != "auth" || now - reported.at >= AgentProgramStatus.signInGrace,
              let reason = reported.status.attentionReason
        else { return nil }
        return AgentWait(reason: reason, since: reported.at)
    }

    /// The state Antigravity reported since it came to the front: it says
    /// when it waits on the user, which its output can't. A `working` holds
    /// through silence: agy 1.5.15 waiting on its own background task (a
    /// build, `gh pr checks --watch`) stops its spinner and says nothing
    /// until the task ends and its turn goes on.
    private mutating func reportedState(isUserFocused: Bool, now: TimeInterval) -> AgentStatus? {
        guard let reported = programStatus else { return nil }
        let (status, at) = (reported.status, reported.at)
        switch status.state {
        case .working:
            if turnStartedAt == nil { turnStartedAt = at }
            state = .working
            lastAttentionReason = nil
        case .blocked where lastInputAt > at:
            // Answered in its terminal: what it does next comes as a new
            // status, or shows in its output.
            programStatus = nil
            return nil
        case .blocked where status.kind == "auth" && now - at < AgentProgramStatus.signInGrace:
            break
        case .blocked:
            state = .needsAttention
            lastAttentionReason = status.attentionReason
        case .done, .error:
            if turnEndedAt < at {
                turnEndedAt = at
                turnStartedAt = nil
                state = .needsAttention
                lastAttentionReason = status.attentionReason
            }
            if isUserFocused { state = .idle }
        case .idle:
            state = .idle
            lastAttentionReason = nil
            turnStartedAt = nil
        }
        return state
    }

    private mutating func startFallbackTurn(now: Date) {
        state = .working
        turnStartedAt = now.timeIntervalSince1970
    }

    /// Hooks go quiet once a dialog is answered: an approved tool fires
    /// nothing until it finishes, however long it runs. After the user
    /// typed into the column (the answer), sustained output — Claude's
    /// spinner while the tool runs — shows the column working; silence
    /// (a denial ends the turn) shows it idle. Never raises attention, and
    /// only with a single dialog open: with several, typing may have
    /// answered one while another still waits.
    private func isRunningAnsweredDialog(now: Date) -> Bool {
        let open = openDialogs
        guard open.count == 1, !waitsForKeys(open[0]) else { return false }
        return lastReadAt > lastKeystrokeAt
            && now.timeIntervalSince1970 - lastReadAt < Self.activityWindow
    }

    /// User saw the attention signal (focus, app activate).
    mutating func clearAttention() {
        if state == .needsAttention { state = .idle }
    }

    // MARK: - Stuck agents

    /// The column's foreground agent process is gone — exited, not
    /// suspended. A `claude` whose hooks run would have sent SessionEnd
    /// first; if its turn was still in flight, it crashed or was killed.
    /// (Codex and agents read from their output report no session end: their exit
    /// can't be told from a quit.)
    ///
    /// A keystroke since the agent was last seen alive may have reached the
    /// shell: the user is there and took over.
    mutating func noteAgentExited(_ exit: AgentMidTurnExit) {
        guard exit.agent == .claude, exit.firedHooks || hookAgent == .claude, hookTurnInFlight,
              lastInputAt <= exit.lastSeenAt else { return }
        midTurnExit = exit
    }

    /// An agent is back in the foreground, or the user dealt with the exit.
    mutating func clearMidTurnExit() {
        midTurnExit = nil
    }

    /// The alert a stuck state owes, once: a dialog crossing the wait
    /// threshold (each dialog alerts once; an answered one and the next
    /// start over), an exit once confirmed, a silence (a sign of life and
    /// the next silence start over). A failed turn alerted as its
    /// StopFailure arrived.
    mutating func takeStuckAlert(
        now: TimeInterval,
        waitThreshold: TimeInterval?,
        silence: AgentSilence? = nil,
        foreground: ForegroundProcess?
    ) -> AgentAttentionReason? {
        switch stuckState(now: now, waitThreshold: waitThreshold, silence: silence, foreground: foreground) {
        case .exitedMidTurn(let exit)?:
            guard !exit.alerted else { return nil }
            midTurnExit?.alerted = true
            return .exitedMidTurn
        case .waiting(let reason, let since)?:
            // Forget dialogs gone; each one still listed alerts once.
            longWaitAlerted.formIntersection(pendingDialogs.map(\.requestedAt))
            guard longWaitAlerted.insert(since).inserted else { return nil }
            return .stillWaiting(reason, waited: now - since)
        case .silent(let silence)?:
            guard silenceAlertedSince != silence.since else { return nil }
            silenceAlertedSince = silence.since
            return .silent(now - silence.startedAt)
        case .stoppedOnError?, nil:
            return nil
        }
    }

    /// `continue` is about to be typed: its own keystroke follows, and is
    /// not the user's (see `noteResumeTyped`).
    mutating func markResumeSent(now: TimeInterval) {
        turnFailure?.resumeSentAt = now
    }

    mutating func leaveCutTurnToUser() {
        turnFailure?.leftToUser = true
    }

    /// Whether that is news.
    mutating func noteCutTurn(heldBy hold: CutTurnHold) -> Bool {
        guard turnFailure != nil, turnFailure?.hold != hold else { return false }
        turnFailure?.hold = hold
        if [.noNetwork, .unresolved].contains(hold) { turnFailure?.sawNetworkDown = true }
        return true
    }

    /// Its turn just ended well: since when the login is known to work again.
    mutating func takeSignInProof() -> TimeInterval? {
        defer { signInTriedAt = nil }
        return signInTriedAt
    }

    mutating func noteSignedIn(at time: TimeInterval, heardAt: TimeInterval) {
        // A turn begun before kept the login it began with.
        guard let turnFailure, turnFailure.isSignedOut, (lastPromptAt ?? turnFailure.failedAt) < time else { return }
        self.turnFailure?.signInHeardAt = heardAt
    }

    /// A cut turn goes on without the user with no Esc since its prompt; one
    /// the sleep cut, once per sleep (`sleptAt`).
    func cutTurnHold(sleptAt: TimeInterval) -> CutTurnHold? {
        guard turnInterruptedAt <= lastPromptAt ?? 0 else { return .interrupted }
        guard turnFailure?.lostConnection != true else { return nil }
        return goingOnKey.map { sleptAt > $0 } ?? true ? nil : .sentOnAlready
    }

    mutating func noteResumeTyped(byItself: Bool = false) {
        if byItself {
            goingOnKey = submitKeys.last
            wentOnAfter = turnFailure?.cut
        }
        turnFailure?.resumeKeystrokeAt = lastDraftInputAt
    }

    /// New shell in the same terminal (start/restart) — everything resets.
    mutating func reset() {
        state = .idle
        programStatus = nil
        codexStatus = nil
        codexWorked = nil
        agyTurn = nil
        frontProcess = nil
        agyAnswering = false
        agyReporter = nil
        quietTurnEnd = nil
        forgetQuestion()
        hookWorking = false
        hookAgent = nil
        pendingDialogs.removeAll()
        lastAttentionReason = nil
        lastDialogClosedAt = 0
        lastClosedDialogRequestedAt = 0
        lastEventAt = 0
        lastMainToolAt = 0
        interruptSentAt = 0
        turnEndedAt = 0
        codexTurnEnds = [:]
        turnEmitter = nil
        hasBackgroundWork = false
        agents = SessionAgents()
        mainTurnEndedAt = 0
        stopHooksKeepGoing = false
        mainTurnEndIsLast = true
        mainTurnEndAsks = false
        turnEndQuestionIsBehind = false
        conversationChangedAt = 0
        turnStartedAt = nil
        lastReadAt = 0
        lastInteractionAt = 0
        lastKeystrokeAt = 0
        lastCancelKeyAt = 0
        hasUserInput = false
        lastForegroundName = nil
        foregroundSince = nil
        turnFailure = nil
        signInTriedAt = nil
        midTurnExit = nil
        longWaitAlerted = []
        silenceAlertedSince = nil
        mainCallsRunning = []
        mainTurnMovedAt = nil
        boxEmptiedAt = nil
        lastUserPromptAt = nil
        codexInput = nil
        lastPromptByUserAt = nil
        promptsRead = []
        lastPromptByNiruxAt = nil
        submitKeys = []
        niruxSubmitKeys = []
        goingOnKey = nil
        wentOnAfter = nil
        readEnters = []
        readsTranscript = false
        unreadPrompts = []
        readPrompts = []
        turnInterruptedAt = 0
        mainInterruptedAt = 0
        dialogCancelledAt = 0
        turnStoppedAt = 0
        lastPromptAt = nil
        turnPromptID = nil
        recentPromptIDs = []
        hookTurnInFlight = false
        lastInputAt = 0
        lastUserInputAt = 0
        usedCloudShortcutThisTurn = false
        lastDraftInputAt = 0
        lastMissionDraftAt = 0
        lastTextInputAt = 0
        lastDraftKind = nil
        lastEventName = nil
        circling.reset()
    }
}

extension AgentStatusMachine.QuietTurnEnd {
    /// Not read yet: a verdict on its way, or superseded by Claude going on.
    var isUnread: Bool {
        switch self {
        case .pending(_, .notify), .superseded: return true
        case .pending, .done: return false
        }
    }
}
