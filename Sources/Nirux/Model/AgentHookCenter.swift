import Foundation

/// Routes agent hook events to the column that emitted them.
///
/// Claude Code hooks and Codex `notify` invoke `Nirux --hook`, which appends
/// one JSON line per event to `hook-events.jsonl` in the state directory.
/// This center watches the file AND its directory (appends only fire on the
/// file's own vnode), drains it debounced, and dispatches each event to the
/// matching column's PtySession via `resolver`.
///
/// The file doubles as a queue: events emitted while Nirux isn't running are
/// replayed on launch so agent statuses catch up immediately.
@MainActor
final class AgentHookCenter {
    static let shared = AgentHookCenter()

    /// Pure path computation — the hook-receiver process (nonisolated CLI
    /// entry point) writes here too.
    nonisolated static var eventsURL: URL {
        Persistence.stateDirectory.appendingPathComponent("hook-events.jsonl")
    }

    struct Resolution {
        let workspace: WorkspaceState
        let column: ColumnState
        let columnIndex: Int
        /// App active AND focused column of the active workspace — see
        /// resolveAgentColumn.
        let isUserFocused: Bool
        /// Whether the sidebar may hold the column's permission requests.
        let approvalHold: PermissionApprovalHold
    }

    struct AppliedEvent {
        let event: AgentHookEvent
        let resolution: Resolution
        /// What the column's agent would restore to changed (Claude's
        /// session or first prompt, the Codex thread a turn end proved):
        /// the state file must learn it.
        var restoreChanged = false
        /// The column's `claude`, when it confirmed it runs the event's
        /// session: the session history may record it.
        var claudeSessionAgent: ForegroundProcess?
    }

    /// Given NIRUX_AGENT_UUID, locate the owning column. Set by the shell.
    var resolver: ((String) -> Resolution?)?
    var onEventsApplied: (([AppliedEvent]) -> Void)?
    /// Sidebar approvals (Settings → Agents). Off, every request a
    /// receiver still holds for a decision is released.
    var approvalsEnabled = false
    /// Where sidebar decisions go; tests point it at a temporary directory.
    var approvalChannel: () -> PermissionApprovalChannel = { .standard }
    /// Reads Claude turn ends' final messages (Settings → Notifications):
    /// only a turn that asks something alerts. Nil: every turn end alerts,
    /// and the messages are dropped as they arrive.
    var turnEndClassifier: (any TurnEndClassifier)?
    /// Writes each Claude turn's status line on its task's row (Settings →
    /// Notifications). Nil: no line is written.
    var turnStatusWriter: (any TurnStatusWriter)?
    /// Something reads Claude turns' final messages. Not: they're dropped
    /// as they arrive.
    var readsFinalMessages: Bool { turnEndClassifier != nil || turnStatusWriter != nil || journalsFinalMessages }
    /// A space shows its tasks in Nirux Cloud (NiruxShellView+CloudJournal):
    /// every Claude's and Codex's final messages go to `onTurnSaid`, which
    /// keeps those of the tasks shown.
    var journalsFinalMessages = false
    /// A main-thread turn end the column took, with its final message and
    /// its conversation (Claude's session, Codex's thread), while
    /// `journalsFinalMessages`.
    var onTurnSaid: ((Resolution, String, String?) -> Void)?
    /// A turn end's status line settled on its task
    /// (`WorkspaceState.settleTurnStatus`): its row and the state file
    /// should learn it.
    var onTurnStatus: ((WorkspaceState) -> Void)?
    /// A Claude's main turn ended in this column, at this time; failed: on an error.
    var onClaudeTurnEnd: ((WorkspaceState, ColumnState, TimeInterval, Bool) -> Void)?
    /// A turn end got its verdict: its prompt, which Nirux leaves alone
    /// meanwhile (`AgentStatusMachine.awaitsAnyVerdict`), may take the
    /// messages waiting for it.
    var onTurnEndSettled: (() -> Void)?
    /// An agent's turn just ended and is done, as far as hooks can tell
    /// (`AgentStatusMachine.isTurnDone`): its column shows it. Said once
    /// per turn end, when it is known: at Codex's report, at Claude's Stop
    /// when nothing reads its final message, else at its verdict. With
    /// the time the turn ended, for whoever shows it to check that it
    /// still stands by then.
    var onTurnDone: ((Resolution, TimeInterval) -> Void)?
    /// A turn end that asks, in a Mission child whose parent sent its last
    /// prompt: true when the question went to the parent, which answers it
    /// (`NiruxShellView.askParent`). Its row then says so, not the user.
    var asksParent: ((Resolution, TurnEndRequest, TurnEndQuestion?) -> Bool)?
    /// A turn end older than this is no news: a backlog replayed at
    /// launch, a verdict that took too long.
    static let turnDoneFreshness: TimeInterval = 30
    private var lastApprovalSweep: TimeInterval = 0

    private var dirSource: DispatchSourceFileSystemObject?
    private var fileSource: DispatchSourceFileSystemObject?
    private var dirFd: Int32 = -1
    private var pendingDrain: DispatchWorkItem?
    private var started = false
    private let noteWrites = DispatchQueue(label: "Nirux.AgentNoteSource.writes", qos: .utility)
    private let queue = QueueFile.Reader(name: "AgentHooks")

    /// Upper bound for one file a drain reads. If the app stays closed for
    /// days while hooked agents keep working the file grows unboundedly;
    /// only the tail matters (the latest status per session).
    private static let maxDrainBytes = 1_000_000

    func start() {
        guard !started else { return }
        started = true

        // Two watchers, because vnode events don't cover both cases:
        // - the DIRECTORY fires when hook-events.jsonl is created/renamed/
        //   deleted (first event ever, or the next event after a drain),
        // - the FILE itself fires when a receiver appends to it — appends
        //   don't touch directory metadata, so a dir-only watcher would
        //   miss them entirely.
        let state = Persistence.stateDirectory
        noteWrites.async { AgentNoteSource.prune(in: state) }
        let dirPath = state.path
        dirFd = open(dirPath, O_RDONLY | O_DIRECTORY)
        if dirFd >= 0 {
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: dirFd,
                eventMask: [.write, .extend, .rename, .delete],
                queue: .main
            )
            source.setEventHandler { [weak self] in
                self?.watchEventsFileIfPresent()
                self?.scheduleDrain()
            }
            source.setCancelHandler { [dirFd] in close(dirFd) }
            source.resume()
            dirSource = source
        } else {
            NSLog("[AgentHooks] cannot watch state dir %@ — hook status disabled", dirPath)
        }
        watchEventsFileIfPresent()

        // Replay anything queued while the app was closed.
        drain()
    }

    private func watchEventsFileIfPresent() {
        guard fileSource == nil else { return }
        let fd = open(Self.eventsURL.path, O_RDONLY)
        guard fd >= 0 else { return } // not created yet — the dir watcher will call back
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .delete, .rename, .revoke],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            guard let self else { return }
            // The drain renames the file aside — the vnode we were watching
            // is now the processing file, so re-attach to the fresh log on
            // the next directory event instead of draining a deleted node.
            if !source.data.isDisjoint(with: [.delete, .rename, .revoke]) {
                self.fileSource?.cancel()
                self.fileSource = nil
                return
            }
            self.scheduleDrain()
        }
        source.setCancelHandler { [fd] in close(fd) }
        source.resume()
        fileSource = source
    }

    /// Coalesce rapid hook bursts (PreToolUse storms) into one read.
    private func scheduleDrain() {
        guard pendingDrain == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            self?.pendingDrain = nil
            self?.drain()
        }
        pendingDrain = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: item)
    }

    /// Reads and deletes each file set aside (`QueueFile.Reader.drain`),
    /// then applies its lines. Receivers appending DURING the drain create
    /// a fresh log (O_CREAT) — nothing is lost between read and truncate,
    /// unlike read-then-truncate-in-place. Public so tests and the launch
    /// path can force a cycle. False while hooks still wait, and what to
    /// type mustn't be decided on them: a receiver holds the queue, or a
    /// file set aside couldn't be read or deleted. The hooks read before
    /// that apply all the same.
    @discardableResult
    func drain() -> Bool {
        var lines: [Data] = []
        let drained = queue.drain(Self.eventsURL) { aside in
            do {
                var slice = try Data(contentsOf: aside)
                // Deleted before its lines apply: one that crashes Nirux
                // isn't read again at the next launch.
                do { try FileManager.default.removeItem(at: aside) } catch CocoaError.fileNoSuchFile {}
                if slice.count > Self.maxDrainBytes {
                    slice = slice.suffix(Self.maxDrainBytes / 4)
                    // Drop the partial first line of the tail slice.
                    if let nl = slice.firstIndex(of: 0x0A) { slice = slice.suffix(from: slice.index(after: nl)) }
                }
                lines += slice.split(separator: 0x0A)
                return true
            } catch {
                // Kept unapplied, read first at the next drain: its hooks
                // are neither lost nor applied twice.
                NSLog("[AgentHooks] kept for the next drain: %@", error.localizedDescription)
                return false
            }
        }

        let decoder = JSONDecoder()
        var appliedEvents: [AppliedEvent] = []
        var snapshot: ProcessSnapshot?
        for line in lines {
            // Only an agent with hooks writes events: another's line is a newer build's.
            guard let event = try? decoder.decode(AgentHookEvent.self, from: Data(line)), event.kind.sendsHooks else { continue }
            if let appliedEvent = dispatch(event, snapshot: &snapshot) { appliedEvents.append(appliedEvent) }
        }
        // One sidebar refresh per drain, not per event: updateSidebar does a
        // full process-table scan, and a PreToolUse storm (or launch replay
        // of a long backlog) would otherwise run dozens back-to-back on the
        // main thread.
        if !appliedEvents.isEmpty { onEventsApplied?(appliedEvents) }
        switch drained {
        case .done:
            return true
        case .kept:
            // The next hook, or caller, drains it again.
            return false
        case .busy:
            scheduleDrain()
            return false
        }
    }

    @discardableResult
    func dispatch(_ event: AgentHookEvent) -> AppliedEvent? {
        var snapshot: ProcessSnapshot?
        return dispatch(event, snapshot: &snapshot)
    }

    /// `snapshot` is taken on the first routed event and shared by the rest
    /// of the drain — one process-table scan per burst, not per event.
    private func dispatch(_ event: AgentHookEvent, snapshot: inout ProcessSnapshot?) -> AppliedEvent? {
        var event = event
        if !Self.keepsFinalMessage(readsFinalMessages: readsFinalMessages, foreground: nil) { event.finalMessage = nil }
        let resolution = event.agentUUID.flatMap { resolver?($0) }
        var restoreChanged = false
        var claudeSessionAgent: ForegroundProcess?
        var isApprovalEligible = false
        if let resolution, let pty = resolution.column.pty {
            let processes = snapshot ?? ProcessSnapshot()
            snapshot = processes
            let foregroundProcess = pty.foregroundProcess(snapshot: processes)
            switch event.kind {
            case .claude:
                // `claude -p` runs PermissionRequest hooks with no dialog to
                // show, then denies the call itself: nobody is asked.
                if event.name == .permissionRequest, foregroundProcess?.headlessAgent == .claude {
                    releaseHeldRequest(event)
                    return nil
                }
                switch resolution.column.admitClaudeHook(event, foregroundProcess: foregroundProcess, snapshot: processes) {
                case .rejected:
                    // Not the column's agent (a nested `claude -p` inheriting
                    // its UUID, a `claude` under Codex) or a session it left.
                    releaseHeldRequest(event)
                    return nil
                case .accepted:
                    break
                case .restoreChanged:
                    restoreChanged = true
                }
                let isFromOwnClaude = resolution.column.isFromOwnClaude(
                    event, foregroundProcess: foregroundProcess, snapshot: processes
                )
                // `claude -p` has no conversation to come back to.
                if isFromOwnClaude, let foregroundProcess, foregroundProcess.headlessAgent != .claude {
                    claudeSessionAgent = foregroundProcess
                    resolution.column.noteTurn = resolution.column.noteTurn?.after(event, process: foregroundProcess.instance, inputAt: pty.lastInputAt)
                    recordNote(event, in: resolution, process: foregroundProcess.instance)
                }
                if isFromOwnClaude, event.reportsAccount, let onNiruxAccount = event.onNiruxAccount, let foregroundProcess {
                    resolution.column.noteClaudeAccount(
                        onNiruxAccount: onNiruxAccount, of: foregroundProcess.instance, cwd: event.cwd
                    )
                }
                if event.name == .stop, !Self.keepsFinalMessage(readsFinalMessages: true, foreground: foregroundProcess) {
                    event.finalMessage = nil
                }
                isApprovalEligible = event.name == .permissionRequest && event.approvalRequestID != nil
                    && PermissionApproval.isDisplayable(toolName: event.toolName, text: event.approvalText)
                    && isFromOwnClaude
            case .codex:
                if Self.isNestedCodexHook(foregroundName: foregroundProcess?.name) { return nil }
                // Before `apply`: a prompt's first turn end proves the thread its words belong to.
                restoreChanged = resolution.column.captureCodexSession(
                    sessionID: event.sessionID, soleInputDigest: event.soleInputDigest,
                    emitterProcess: event.emitterProcess, snapshot: processes
                )
            case .agy, .grok, .gemini, .opencode:
                break
            }
        }
        if event.name == .permissionRequest, event.approvalRequestID != nil,
           !Self.keepsApproval(
               eligible: approvalsEnabled && isApprovalEligible,
               hold: resolution?.approvalHold ?? .never,
               isSubagent: event.agentID != nil,
               deadline: event.approvalDeadline,
               now: Date().timeIntervalSince1970
           ) {
            releaseHeldRequest(event)
            event.approvalRequestID = nil
            event.approvalDeadline = nil
            event.approvalText = nil
        }
        // Antigravity's hooks only bind its conversation: OSC 7501 drives its status.
        if let resolution, event.kind.statusSource == .hooks { _ = apply(event, to: resolution) }
        return resolution.map {
            AppliedEvent(
                event: event, resolution: $0, restoreChanged: restoreChanged,
                claudeSessionAgent: claudeSessionAgent
            )
        }
    }

    private func recordNote(_ event: AgentHookEvent, in resolution: Resolution, process: ProcessInstance) {
        guard case .written(let revision, let path) = event.noteChange, let sessionID = event.sessionID,
              event.workspaceID == resolution.workspace.id,
              event.agentID == nil, event.emitterProcess != nil,
              let pty = resolution.column.pty, let id = event.toolUseID, let call = pty.runningCall(id, sessionID: sessionID),
              call.tool == event.toolName, event.toolName == "Write" || revision.digest == call.expectedEdit,
              max(call.at, process.startedAt) <= revision.modifiedAt, revision.modifiedAt <= event.timestamp else { return }
        let context = resolution.column.noteTurn?.context(for: sessionID, at: call.at)
        let source = AgentNoteSource(revision: revision, sessionID: sessionID, agentName: resolution.workspace.title, context: context, filePath: path)
        let state = Persistence.stateDirectory
        noteWrites.async {
            do { try source.save(in: state) }
            catch { NiruxDebugLog.log("Could not save a note’s source: \(error)") }
        }
    }

    /// `event`, admitted, applied to its column: the requests it closed
    /// released, the alert it fires, then what follows a turn end (its
    /// verdict, its status line).
    @discardableResult
    func apply(_ event: AgentHookEvent, to resolution: Resolution) -> AgentHookOutcome {
        guard let pty = resolution.column.pty else { return AgentHookOutcome() }
        var event = event
        // The status line reads the message whether or not the classifier
        // does; the column reads it for the verdict only.
        let statusMessage = turnStatusWriter == nil ? nil : event.finalMessage
        let said = journalsFinalMessages ? event.finalMessage : nil
        if turnEndClassifier == nil { event.finalMessage = nil }
        // Codex's turn ends are read again each heartbeat, and its answers wait in its queue.
        if event.kind == .claude, let owner = resolution.workspace.cloudJournal?.questionOwner, owner.shellPID == pty.shellPID,
           event.emitterProcess == nil || owner.process == event.emitterProcess {
            resolution.workspace.cloudJournal?.questionOwner?.turnEndedAt = nil
        }
        let outcome = pty.applyAgentHook(event, isUserFocused: resolution.isUserFocused)
        let endsTurn = switch event.kind {
        case .claude: event.name == .stop && event.agentID == nil && pty.isCurrentTurnEnd(event.timestamp)
        case .codex: event.name == .turnComplete
        case .agy, .grok, .gemini, .opencode: false
        }
        if let said, endsTurn { onTurnSaid?(resolution, said, event.sessionID) }
        for request in outcome.abandonedApprovals {
            release(request, agentUUID: event.agentUUID)
        }
        if outcome.firedAttention {
            resolution.column.notifyAgentAttention(reason: outcome.attention)
        }
        // (Read only for an event that ends a turn.)
        settleTurnEnd(
            of: event, outcome: outcome, in: resolution,
            waitsOnParent: resolution.workspace.waitsOnParent(resolution.column)
        )
        // Every turn end of the main thread the column took: watched or
        // not, ending on a question or not. One without a run leaves the
        // line from before it behind.
        if event.kind == .claude, event.name == .stop, event.agentID == nil, pty.isCurrentTurnEnd(event.timestamp),
           !(statusMessage.map { writeTurnStatus(of: $0, endedAt: event.timestamp, in: resolution.workspace) } ?? false) {
            resolution.workspace.forgetTurnStatus(turnEndedAt: event.timestamp)
        }
        // Failed or not, it ends the wake that went before it.
        if event.kind == .claude, [.stop, .stopFailure].contains(event.name), event.agentID == nil, pty.isCurrentTurnEnd(event.timestamp) {
            if let wake = resolution.column.takeWakeTurn(endedAt: event.timestamp, by: event.emitterProcess) {
                let itsWords = wake.isItsOwn ? statusMessage : nil
                // A message its waiter hook took in meanwhile came with no key: its last words may answer that one.
                let tookAMessage = itsWords != nil && MissionWaitHook.mailbox.claims().contains {
                    $0.conversation == event.sessionID && $0.claimedAt >= wake.wokeAt && $0.claimedAt <= event.timestamp
                }
                writeLast(of: resolution.workspace, wokeAt: wake.wokeAt, saying: tookAMessage ? nil : itsWords)
            }
            // Not inside the drain that applies it: what it ends may type a prompt.
            let (workspace, column, endedAt, failed) = (resolution.workspace, resolution.column, event.timestamp, event.name == .stopFailure)
            DispatchQueue.main.async { [weak self] in self?.onClaudeTurnEnd?(workspace, column, endedAt, failed) }
        }
        return outcome
    }

    /// What follows `event` once its column took it, if it ended a turn:
    /// the final message is read for its verdict, or, with nothing to
    /// wait for (Codex's report, a Stop whose message nobody reads), the
    /// turn is done now (`onTurnDone`). `waitsOnParent`: a Mission child
    /// that asked its parent ended its turn to wait for the answer.
    func settleTurnEnd(
        of event: AgentHookEvent, outcome: AgentHookOutcome, in resolution: Resolution,
        waitsOnParent: @autoclosure () -> Bool
    ) {
        if let request = outcome.turnEnd, let agentUUID = event.agentUUID {
            classifyTurnEnd(request, agentUUID: agentUUID, waitsOnParent: waitsOnParent())
        } else if event.name == .turnComplete || event.name == .stop, !waitsOnParent() {
            reportTurnDone(endedAt: event.timestamp, in: resolution)
        }
    }

    /// Asks the classifier about a turn end, then applies its verdict. A
    /// Mission child that asked its parent before ending its turn waits on
    /// it, not on the user: nothing to alert the user for, and the turn
    /// isn't done either.
    func classifyTurnEnd(_ request: TurnEndRequest, agentUUID: String, waitsOnParent: Bool) {
        if waitsOnParent {
            applyTurnEndVerdict(.done, for: request, agentUUID: agentUUID, reportsDone: false)
            return
        }
        Task { @MainActor [weak self] in
            guard let self, self.awaitsVerdict(request, agentUUID: agentUUID) else { return }
            guard let classifier = self.turnEndClassifier else {
                return self.applyTurnEndVerdict(.unknown, for: request, agentUUID: agentUUID)
            }
            // A Stop hook can send Claude back to work just after a closing question.
            let earliestAlert = ContinuousClock.now.advanced(by: .seconds(self.questionVerdictDelay))
            var verdict = await classifier.classify(request.message)
            if verdict != .done, let line = TurnEndText.questionLine(of: request.message) {
                if verdict == .unknown {
                    verdict = .asks(TurnEndQuestion(text: line, isYesNo: TurnEndText.isYesNoQuestion(line)))
                }
                try? await Task.sleep(until: earliestAlert, clock: .continuous)
            }
            switch self.turnEndClassifier == nil ? .unknown : verdict {
            case .asks(let question): self.settleAsking(question, for: request, agentUUID: agentUUID)
            case let settled: self.applyTurnEndVerdict(settled, for: request, agentUUID: agentUUID)
            }
        }
    }

    /// A turn end that asks: its parent's question when the parent sent
    /// its last prompt (`asksParent`), which then waits on the parent as a
    /// child that asked; else the user's.
    private func settleAsking(_ question: TurnEndQuestion?, for request: TurnEndRequest, agentUUID: String) {
        if awaitsVerdict(request, agentUUID: agentUUID), let resolution = resolver?(agentUUID),
           asksParent?(resolution, request, question) == true {
            return applyTurnEndVerdict(.done, for: request, agentUUID: agentUUID, reportsDone: false)
        }
        applyTurnEndVerdict(.asks(question), for: request, agentUUID: agentUUID)
    }

    /// Asks for the status line of the turn that ended at `time` in
    /// `workspace`, then settles it there (`WorkspaceState.settleTurnStatus`):
    /// meanwhile the row shows no line from an older turn. None for the
    /// Lead, whose row has no status line, nor for a turn end replayed at
    /// launch, which is no news. True when its run is on its way.
    @discardableResult
    func writeTurnStatus(of message: String, endedAt time: TimeInterval, in workspace: WorkspaceState) -> Bool {
        guard let writer = turnStatusWriter, !workspace.isLead, now() - time < Self.turnDoneFreshness,
              workspace.awaitTurnStatus(turnEndedAt: time)
        else { return false }
        Task { @MainActor [weak self, weak workspace] in
            // Put behind already (a later turn end in the same drain): no
            // run for it.
            guard let workspace, workspace.awaitedTurnStatus == time else { return }
            let status = await writer.status(of: message, afterWake: false)
            guard let self else { return }
            // Turned off meanwhile: no line.
            if workspace.settleTurnStatus(self.turnStatusWriter == nil ? nil : status, turnEndedAt: time) {
                self.onTurnStatus?(workspace)
            }
        }
        return true
    }

    /// A kept agent's wake that went at `wokeAt` is over
    /// (`ColumnState.takeWakeTurn`): its row's "Last" tells what `message`,
    /// its own turn's last, says it found, asked beside its status line;
    /// with no message, or no answer, that it woke.
    private func writeLast(of workspace: WorkspaceState, wokeAt: TimeInterval, saying message: String?) {
        guard let message, let writer = turnStatusWriter else {
            if workspace.wakeTurnEnded(wokeAt: wokeAt, nil) { onTurnStatus?(workspace) }
            return
        }
        Task { @MainActor [weak self, weak workspace] in
            let found = await writer.status(of: message, afterWake: true)
            // Turned off meanwhile: no words.
            guard let self, let workspace, workspace.wakeTurnEnded(wokeAt: wokeAt, self.turnStatusWriter == nil ? nil : found) else { return }
            self.onTurnStatus?(workspace)
        }
    }

    /// How long a turn end that ends on a question waits before it asks
    /// (see `classifyTurnEnd`); tests shorten it.
    var questionVerdictDelay: TimeInterval = 1.5

    private func awaitsVerdict(_ request: TurnEndRequest, agentUUID: String) -> Bool {
        resolver?(agentUUID)?.column.pty?.awaitsTurnEndVerdict(request) == true
    }

    /// The verdict on a turn end, applied to its column found again (the
    /// user may look at it now): an alert when the turn asks something, or
    /// when the classifier couldn't tell. The alert refreshes the sidebar
    /// and the Dock badge; nothing else a verdict does shows.
    func applyTurnEndVerdict(
        _ verdict: TurnEndVerdict, for request: TurnEndRequest, agentUUID: String, reportsDone: Bool = true
    ) {
        guard let resolution = resolver?(agentUUID), let pty = resolution.column.pty else { return }
        // A verdict that comes too late (a prompt, a later turn end) says
        // nothing of the column any more.
        let isAwaited = pty.awaitsTurnEndVerdict(request)
        if let reason = pty.applyTurnEndVerdict(verdict, for: request, isUserFocused: resolution.isUserFocused) {
            resolution.column.notifyAgentAttention(reason: reason)
        }
        if isAwaited, reportsDone { reportTurnDone(endedAt: request.turnEndedAt, in: resolution) }
        onTurnEndSettled?()
    }

    /// Tells `onTurnDone` about the turn end reported at `time`, if it is
    /// done and news.
    private func reportTurnDone(endedAt time: TimeInterval, in resolution: Resolution) {
        guard now() - time < Self.turnDoneFreshness, resolution.column.pty?.isAgentTurnDone(endedAt: time) == true
        else { return }
        onTurnDone?(resolution, time)
    }

    /// Epoch seconds; tests set the clock their events are stamped from.
    var now: () -> TimeInterval = { Date().timeIntervalSince1970 }

    /// Whether the sidebar holds a request its receiver waits on:
    /// `eligible` (the option is on, and the column's own `claude` asked
    /// for the column's session), the column's card can show the buttons
    /// (see `PermissionApprovalHold`), and the wait is not about to end.
    nonisolated static func keepsApproval(
        eligible: Bool,
        hold: PermissionApprovalHold,
        isSubagent: Bool,
        deadline: TimeInterval?,
        now: TimeInterval
    ) -> Bool {
        guard eligible, hold.holds(isSubagent: isSubagent), let deadline else { return false }
        return now < deadline - PermissionApproval.sendMargin
    }

    /// Clear decisions no receiver claimed, at most once a minute.
    func sweepApprovalsIfDue(now: TimeInterval = Date().timeIntervalSince1970) {
        guard approvalsEnabled, now - lastApprovalSweep >= 60 else { return }
        lastApprovalSweep = now
        approvalChannel().sweep()
    }

    /// Tell the receiver of a held PermissionRequest to stop waiting: the
    /// sidebar won't answer it.
    private func releaseHeldRequest(_ event: AgentHookEvent) {
        guard event.name == .permissionRequest, let requestID = event.approvalRequestID else { return }
        sendRelease(
            requestID: requestID, sessionID: event.sessionID, agentUUID: event.agentUUID,
            deadline: event.approvalDeadline
        )
    }

    func release(_ request: AgentPermissionRequest, agentUUID: String?) {
        guard let ticket = request.approval else { return }
        sendRelease(
            requestID: ticket.requestID, sessionID: request.sessionID, agentUUID: agentUUID,
            deadline: ticket.deadline
        )
    }

    private func sendRelease(requestID: String, sessionID: String?, agentUUID: String?, deadline: TimeInterval?) {
        let now = Date().timeIntervalSince1970
        // A receiver past its deadline is gone: nothing to release.
        guard let deadline, now < deadline else { return }
        approvalChannel().send(PermissionApprovalDecision(
            requestID: requestID,
            sessionID: sessionID ?? "",
            agentUUID: agentUUID ?? "",
            behavior: .release,
            issuedAt: now
        ))
    }

    /// Whether a Stop's final message goes on to the classifier and the
    /// status line: none reads it with both options off, and a `claude -p`
    /// run in the terminal asks nobody, and is no task, at its turn end.
    nonisolated static func keepsFinalMessage(readsFinalMessages: Bool, foreground: ForegroundProcess?) -> Bool {
        readsFinalMessages && foreground?.headlessAgent != .claude
    }

    /// A Codex hook while another agent owns the terminal came from a
    /// `codex exec` that agent launched.
    nonisolated static func isNestedCodexHook(foregroundName: String?) -> Bool {
        guard let agent = foregroundName.flatMap(CodingAgent.init(rawValue:)) else { return false }
        return agent != .codex
    }

    func stop() {
        pendingDrain?.cancel()
        pendingDrain = nil
        dirSource?.cancel()
        dirSource = nil
        dirFd = -1
        fileSource?.cancel()
        fileSource = nil
        started = false
    }
}
