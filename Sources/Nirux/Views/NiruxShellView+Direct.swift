import Foundation
import NiruxCore
import os

@MainActor
final class DirectMailbox {
    /// A message given to the agent, until it goes on with it.
    struct Watch {
        let id: UUID
        let process: ProcessInstance
        let since: TimeInterval
        /// Typed into a running turn, sent by the Enter of `since`: the turn
        /// reads it once its current tool is done, however long that takes.
        /// When the turn before it ended.
        let turnBefore: TimeInterval?
        var isMidTurn: Bool { turnBefore != nil }
        /// Shows when Codex reads it.
        var rollout: CodexPromptReader?
        var until: TimeInterval
    }

    /// A message agy's hook may take, until its conversation shows it or its
    /// turn is over.
    struct Handed {
        let id: UUID
        let words: String
        let address: String
        let binding: CloudJournal.Conversation
        var transcript: AgyPromptReader
    }

    struct Resume {
        let message: NiruxCloud.DirectMessage
        let words: String
        var until: Date
        var process: ProcessInstance?
        /// What last kept it from the prompt.
        var reason: NiruxCloud.DirectReason? = .agentGone
    }

    init(receipt: NiruxCloud.DirectReceipt? = nil) {
        self.receipt = receipt
    }

    var next = Date.distantPast
    var busy = false
    var receipt: NiruxCloud.DirectReceipt?
    /// What became of the Stop the server granted.
    var stopped: NiruxCloud.DirectInterrupt?
    var watch: Watch?
    var handed: Handed?
    var resuming: Resume?
    private var turn: (id: UUID, mark: PtySession.TurnMark)?
    private(set) var currentTurn: (id: UUID, mark: PtySession.TurnMark)?

    /// The name a phone knows the turn of `mark` by: another turn, another
    /// name. One look may not find it: it keeps its name.
    func name(of mark: PtySession.TurnMark?) -> UUID? {
        guard let mark else { currentTurn = nil; return nil }
        if mark != turn?.mark { turn = (UUID(), mark) }
        currentTurn = turn
        return turn?.id
    }

    /// The server closed this delivery. Its turn may have ended during the poll.
    func discardHold(_ id: UUID) {
        if let handed, handed.id == id {
            _ = AgyMessageHook.takeBack(id.uuidString, from: handed.address)
            self.handed = nil
        }
        if receipt?.id == id { receipt = nil }
    }

    /// Tells the server what became of the message and the Stop it granted.
    /// `withReason`: it takes why, which an older one refuses.
    func tell(_ client: NiruxCloudClient, in task: String, line: UUID, withReason: Bool) async throws {
        if let stopped {
            do {
                try await client.finishInterrupt(stopped, in: task, line: line)
            } catch NiruxCloudClient.Failure.answered(409, _) where receipt != nil {
                // Losing the Stop's claim doesn't settle the message.
            }
            self.stopped = nil
        }
        if let receipt {
            try await client.finishDirect(withReason ? receipt : .init(receipt.id, receipt.state), in: task, line: line)
            self.receipt = nil
        }
    }
}

extension NiruxShellView {
    private func directBinding(
        in task: WorkspaceState, journal: CloudJournal, agent: CloudAgent, snapshot: ProcessSnapshot
    ) -> CloudJournal.Conversation? {
        let prior = journal.conversation
        guard !task.isLead, !task.isInactive, let column = taskWorker(task, snapshot: snapshot),
              let worker = column.agentUUID else { return prior }
        let proven: String?
        let process: ProcessInstance?
        switch agent {
        case .foreground(let active, _, let front) where active === column:
            proven = conversation(of: column, foreground: front)
            process = front.instance
        case .stopped where prior == nil && column.deferredAgent?.launch.agent.rawValue == journal.agent.rawValue:
            proven = column.deferredAgent?.launch.sessionID
            process = nil
        default: return prior
        }
        guard let session = proven, UUID(uuidString: session) != nil else { return prior }
        // A replacement can resume the same CLI session while Cloud misses the stop.
        if let prior, prior.worker != worker || prior.session != session || prior.process == process { return prior }
        let binding = CloudJournal.Conversation(worker: worker, session: session, target: UUID(), process: process)
        task.cloudJournal?.conversation = binding
        guard saveState(snapshot: snapshot) else {
            task.cloudJournal?.conversation = prior
            return nil
        }
        return binding
    }

    func syncDirect(in task: WorkspaceState, agent: CloudAgent, snapshot: ProcessSnapshot, client: NiruxCloudClient, now: Date) {
        guard let journal = task.cloudJournal, let id = journal.line.taskID, !journal.line.isLost else { return }
        let line = journal.line.key
        let center = cloudJournalCenter
        let box = center.mail[line] ?? DirectMailbox()
        guard !box.busy, now >= box.next else { return }
        let binding = box.resuming == nil
            ? directBinding(in: task, journal: journal, agent: agent, snapshot: snapshot)
            : journal.conversation
        guard let binding else { return }
        center.mail[line] = box
        box.busy = true
        box.next = now.addingTimeInterval(Self.heartbeatInterval)
        Task { [weak self] in
            defer {
                box.busy = false
                self?.followCloudJournalsAway()
            }
            guard let self else { return }
            do {
                try await box.tell(client, in: id, line: line, withReason: center.stopServers.contains(journal.server))
                if task.isInactive && !task.isLead {
                    _ = try await client.directMail(id, line: line, offering: nil)
                    box.next = Date().addingTimeInterval(30)
                    return
                }
                guard directAllowed(task, journal: journal), hooksReadBeforeTyping() else { return }
                if task.isLead, let answer = task.cloudJournal?.line.runner?.toGive.first {
                    try await deliverLeadAnswer(answer, in: task, journal: journal, binding: binding, client: client, id: id)
                } else if let resume = box.resuming {
                    await finishResume(resume, in: task, journal: journal, binding: binding, box: box, now: now)
                } else if let handed = box.handed {
                    try await followHanded(handed, in: task, journal: journal, binding: binding, box: box)
                    if let pending = box.handed, pending.binding == binding, center.holdingServers.contains(journal.server) {
                        try await readDirect(in: task, journal: journal, binding: binding, box: box, client: client, id: id, holding: pending.id)
                    }
                } else if let id = directActivity(in: box, task: task, binding: binding) {
                    box.receipt = .init(id, .active)
                    box.watch = nil
                } else {
                    box.watch = box.watch.flatMap { Self.stillWatched($0, agent: agent, now: now.timeIntervalSince1970) }
                    try await readDirect(in: task, journal: journal, binding: binding, box: box, client: client, id: id)
                }
                try await box.tell(client, in: id, line: line, withReason: center.stopServers.contains(journal.server))
            } catch NiruxCloudClient.Failure.answered(let status, _) where [403, 404, 409].contains(status) {
                if journal.leadGeneration != nil, task.cloudJournal?.line.key == line {
                    (box.receipt, box.stopped) = (nil, nil)
                    // An expired offer and withdrawn access can both refuse a delivery.
                    do {
                        _ = try await client.journal(id, after: journal.line.runner?.seen ?? 0)
                    } catch NiruxCloudClient.Failure.answered(let readStatus, _) where [403, 404, 409].contains(readStatus) {
                        if task.cloudJournal?.line.key == line { replaceLeadThread(in: task.profileID) }
                    } catch {
                        box.next = Date().addingTimeInterval(min(10, center.retryDelay))
                    }
                } else if status == 409 {
                    (box.receipt, box.stopped) = (nil, nil)
                } else {
                    box.next = Date().addingTimeInterval(min(10, center.retryDelay))
                }
            } catch {
                box.next = Date().addingTimeInterval(min(10, center.retryDelay))
            }
        }
    }

    private func finishResume(
        _ resume: DirectMailbox.Resume, in task: WorkspaceState, journal: CloudJournal,
        binding: CloudJournal.Conversation, box: DirectMailbox, now: Date
    ) async {
        if now < resume.until, binding.target == resume.message.target {
            let snapshot = readsProcesses()
            guard case .foreground(let column, _, let front)? = cloudAgent(in: task, snapshot: snapshot),
                  column.agentUUID == binding.worker, conversation(of: column, foreground: front) == binding.session,
                  front.instance != binding.process else {
                box.resuming?.reason = .agentGone
                return
            }
            if resume.process == nil || resume.process == front.instance {
                box.resuming?.process = front.instance
                let ready: DirectPrompt
                do { ready = try directPrompt(task, binding: binding, process: front.instance, snapshot: snapshot) } catch {
                    box.resuming?.reason = error.reason
                    return
                }
                box.resuming = nil
                await deliverDirect(resume.message.id, words: resume.words, to: ready, in: task, journal: journal, box: box)
                return
            }
            box.resuming?.reason = .agentGone
        }
        box.receipt = .init(resume.message.id, .refused, box.resuming?.reason)
        box.resuming = nil
    }

    func directAllowed(_ task: WorkspaceState, journal: CloudJournal) -> Bool {
        if task.isLead || journal.leadGeneration != nil { return leadShare(task, journal: journal) != nil }
        return !task.isInactive && showsInCloud(task) == true && task.cloudJournal?.line.key == journal.line.key
            && task.cloudJournal?.line.isLost == false && Self.currentCloudServer() == journal.server
            && cloudJournalCenter.directServers.contains(journal.server) && cloudJournalCenter.turnedDown[journal.server] == nil
            && workspaces.contains { $0 === task }
    }

    private func readDirect(
        in task: WorkspaceState, journal: CloudJournal, binding: CloudJournal.Conversation,
        box: DirectMailbox, client: NiruxCloudClient, id: String, holding: UUID? = nil
    ) async throws {
        let line = journal.line.key
        let snapshot = readsProcesses()
        guard let agent = cloudAgent(in: task, snapshot: snapshot) else { return }
        let mode: NiruxCloud.DirectTarget.Mode?
        var turn: PtySession.TurnMark?
        switch agent {
        case .foreground(let column, let pty, let front):
            guard let session = conversation(of: column, foreground: front) else { return }
            mode = column.agentUUID == binding.worker && session == binding.session && binding.process == front.instance ? .send : nil
            if mode == .send, cloudJournalCenter.stopServers.contains(journal.server), !sideEffects.sharesTerminalInput(snapshot, front.instance) {
                turn = pty.stoppableTurn(of: front)
            }
        case .stopped:
            guard holding == nil else { return }
            mode = await canResumeDirect(task, binding: binding, journal: journal) ? .resume : nil
        case .away, .returned: return
        }
        guard directAllowed(task, journal: journal), task.cloudJournal?.conversation == binding else { return }
        guard mode == .send || !task.isLead && holding == nil else { return }
        let capability = mode.map { NiruxCloud.DirectTarget(target: binding.target, mode: $0) }
        let mail: NiruxCloud.DirectMail
        // The Mac may sleep before the answer is read.
        let askedAt = Date().timeIntervalSince1970
        do {
            mail = try await client.directMail(id, line: line, offering: capability, turn: box.name(of: turn), holding: holding)
        } catch {
            if let holding, case NiruxCloudClient.Failure.answered(let status, _) = error, [403, 404, 409].contains(status) {
                box.discardHold(holding)
            }
            throw error
        }
        if let holding, mail.holdEnded { box.discardHold(holding) }
        if let copy = mail.copy, copy.hasLeft(after: task.cloudJournal?.copy.number ?? 0) { return hearDeparture(of: line) }
        cloudJournalCenter.copies.heardHere[line] = askedAt
        if let stop = mail.stop, let turn {
            guard try await client.takeInterrupt(stop, in: id, line: line) else { return }
            // Granted once, as a message is.
            box.stopped = .init(stop.id, .uncertain)
            let (state, reason) = await stopTurn(turn, in: task, journal: journal, binding: binding)
            box.stopped = .init(stop.id, state, reason)
            return
        }
        if task.isLead {
            guard let share = leadShare(task, journal: journal) else { return }
            if let late = mail.head, share.outdated.contains(late.id) {
                if try await client.takeDirect(late, in: id, line: line) { box.receipt = .init(late.id, .refused) }
                return
            }
            leadFollowsItsConversation(share)
        }
        guard holding == nil, let message = mail.head else {
            if mode != .send { box.next = Date().addingTimeInterval(10) }
            return
        }
        func isOpen() -> Bool {
            box.watch == nil && directAllowed(task, journal: journal) && task.cloudJournal?.conversation == binding
        }
        func readHooks() throws(DirectObstacle) {
            guard hooksReadBeforeTyping() else { throw .hooks }
        }
        func freePrompt() throws(DirectObstacle) -> DirectPrompt {
            guard isOpen() else { throw .stands(nil) }
            try readHooks()
            return try directPrompt(task, binding: binding, process: binding.process, snapshot: readsProcesses())
        }
        func readyToTake() -> Bool {
            guard message.mode == .resume else { return (try? freePrompt()) != nil }
            return isOpen() && hooksReadBeforeTyping() && stoppedWorker(task, binding: binding, journal: journal, snapshot: readsProcesses()) != nil
        }
        guard readyToTake() else { return }
        let paths = message.images.isEmpty ? [] : try await CloudReplyPictures.fetch(
            message.images, task: id, client: client, under: FileManager.default.temporaryDirectory
        )
        var keepFiles = false
        defer {
            if !keepFiles, let first = paths.first { try? FileManager.default.removeItem(at: first.deletingLastPathComponent()) }
        }
        let reply = NiruxCloud.Runner.Reply.text(message.text, images: message.images)
        guard let words = CloudReplyPictures.prompt(reply, seq: 0, pictures: .ready(0, paths)) else { return }
        let prompt = try? freePrompt()
        guard message.mode == .send ? prompt != nil : readyToTake(),
              try await client.takeDirect(message, in: id, line: line) else { return }
        // The server grants one attempt. A crash or a lost grant can never cause another paste.
        box.receipt = .init(message.id, .refused)
        guard directAllowed(task, journal: journal) else { return }
        if message.mode == .resume {
            let patience = stoppedWorker(task, binding: binding, journal: journal, snapshot: readsProcesses())?.pty?.promptPatience ?? 0
            if case .failure(let obstacle) = try await waitOut(within: patience, while: isOpen, readHooks) {
                box.receipt = .init(message.id, .refused, obstacle.reason)
                return
            }
            guard await canResumeDirect(task, binding: binding, journal: journal), directAllowed(task, journal: journal),
                  resumeDirect(task, binding: binding, journal: journal) else { return }
            box.resuming = .init(message: message, words: words, until: Date().addingTimeInterval(60))
            box.receipt = nil
        } else {
            let proof: LeadProof? = task.isLead ? .direct(client, id, message) : nil
            if let proof {
                guard let share = leadShare(task, journal: journal) else { return }
                guard try share.recordAttempt(message.id) else {
                    box.receipt = .init(message.id, .uncertain)
                    return
                }
                guard try await proof.current(line: line, target: binding.target) else { return }
            }
            // An agent at work may be redrawing its prompt, or have just ended its turn.
            let found = try await waitOut(
                within: prompt?.pty.promptPatience ?? 0, all: prompt?.isMidTurn == true, while: isOpen,
                isAllowed: { try await proof?.current(line: line, target: binding.target) ?? true }, freePrompt
            )
            switch found {
            case .success(let ready): await deliverDirect(message.id, words: words, to: ready, in: task, journal: journal, box: box, proof: proof)
            case .failure(let obstacle):
                box.receipt = .init(message.id, .refused, obstacle.reason)
                return
            }
        }
        keepFiles = true
    }

    /// What keeps a message from an agent's prompt, `reason` as the phone hears it.
    private struct DirectObstacle: Error {
        let reason: NiruxCloud.DirectReason?
        /// It goes by itself in a moment.
        let passes: Bool
        var nextLook = Duration.milliseconds(20)

        static let busy = Self(reason: .turnRunning, passes: true)
        /// Too many looks in a row take the queue from its writer (`QueueFile.busyDrainsBeforeTaking`).
        static let hooks = Self(reason: .turnRunning, passes: true, nextLook: .milliseconds(200))

        static func stands(_ reason: NiruxCloud.DirectReason?) -> Self { .init(reason: reason, passes: false) }

        /// Keys still coming may end in an Enter; once they stop, their text
        /// stays, unless Claude's prompt shows that they left none.
        static func draft(in pty: PtySession, at front: ForegroundProcess) -> Self {
            let quiet = pty.clock().timeIntervalSince1970 - pty.lastDraftInputAt
            let leftNone = front.interactiveAgent == .claude && pty.promptShows(nil, of: front)
            return .init(reason: leftNone ? nil : .draft, passes: quiet < AgentStatusMachine.quietBeforeQuickAnswer)
        }

        static func refusal(_ refusal: AgentPromptRefusal, of pty: PtySession, _ front: ForegroundProcess) -> Self {
            switch refusal {
            case _ where pty.showsDialog(front): .stands(.question)
            case .working where pty.hasPromptDraft: .draft(in: pty, at: front)
            case .working, .verdict, .noPromptYet, .noConversation: .busy
            case .dialog, .offer: .stands(.question)
            // Its box may hold the stopped prompt again.
            case .draft where front.interactiveAgent == .agy && pty.agyTurn?.process == front.instance && pty.agyTurn?.ended == .idle: .stands(.turnOver)
            case .draft: .draft(in: pty, at: front)
            case .failedTurn: .stands(nil)
            case .noClaude, .restarted: .stands(.agentGone)
            }
        }
    }

    /// What `look` finds once nothing is in its way: only what passes by
    /// itself is waited for, or `all`. After a wait, `isAllowed` has its say
    /// before the last look.
    private func waitOut<Found>(
        within patience: TimeInterval, all: Bool = false, while isOpen: () -> Bool, isAllowed: () async throws -> Bool = { true },
        _ look: () throws(DirectObstacle) -> Found
    ) async throws -> Result<Found, DirectObstacle> {
        let until = Date().addingTimeInterval(patience)
        var found = Result(catching: look)
        while case .failure(let obstacle) = found, all || obstacle.passes, isOpen(), Date() < until {
            try await Task.sleep(for: obstacle.nextLook)
            found = Result(catching: look)
            guard case .success = found else { continue }
            guard try await isAllowed() else { return .failure(.stands(nil)) }
            found = Result(catching: look)
        }
        return found
    }

    private enum LeadProof {
        case direct(NiruxCloudClient, String, NiruxCloud.DirectMessage)
        case answer(NiruxCloudClient, String, NiruxCloud.Runner.Answer)

        func current(line: UUID, target: UUID) async throws -> Bool {
            switch self {
            case .direct(let client, let task, let message): try await client.checkDirect(message, in: task, line: line)
            case .answer(let client, let task, let answer): try await client.checkAnswer(answer.seq, in: task, line: line, target: target)
            }
        }
    }

    private func deliverLeadAnswer(
        _ answer: NiruxCloud.Runner.Answer, in task: WorkspaceState, journal: CloudJournal, binding: CloudJournal.Conversation,
        client: NiruxCloudClient, id: String
    ) async throws {
        guard let share = leadShare(task, journal: journal), share.question == answer.stop,
              case .text(_, let images) = answer.reply, CloudReplyPictures.words(answer.reply) != nil,
              (share.withdrawal.lastAnswer ?? 0) < answer.seq else { return }
        func ready() -> DirectPrompt? {
            guard hooksReadBeforeTyping(), leadShare(task, journal: journal) === share else { return nil }
            return try? directPrompt(task, binding: binding, process: binding.process, snapshot: readsProcesses(), answer: answer)
        }
        guard ready() != nil else { return }
        let paths = images.isEmpty ? [] : try await CloudReplyPictures.fetch(
            images, task: id, client: client, under: FileManager.default.temporaryDirectory
        )
        var keepFiles = false
        defer {
            if !keepFiles, let first = paths.first { try? FileManager.default.removeItem(at: first.deletingLastPathComponent()) }
        }
        guard let words = CloudReplyPictures.prompt(answer, pictures: .ready(answer.seq, paths)), ready() != nil else { return }
        var intent = share.withdrawal
        intent.lastAnswer = answer.seq
        try intent.save()
        share.withdrawal = intent
        let proof = LeadProof.answer(client, id, answer)
        var delivered = false
        defer {
            if task.cloudJournal?.line.key == share.line, task.cloudJournal?.line.runner?.toGive.first == answer,
               let line = task.cloudJournal?.line {
                if share.question == answer.stop { share.question = nil }
                let event: NiruxCloud.Runner.Event = delivered ? .gives(seq: answer.seq) : .waits(at: [])
                task.cloudJournal?.line = line.after(.agent(event))
            }
        }
        guard try await proof.current(line: share.line, target: binding.target), let prompt = ready() else { return }
        let result = await handMessage(words, to: prompt, in: task, journal: journal, proof: proof)
        keepFiles = result.state != .refused
        delivered = result.state == .delivered
    }

    private struct DirectPrompt {
        let column: ColumnState
        let pty: PtySession
        let foreground: ForegroundProcess
        let snapshot: ProcessSnapshot
        /// Its turn runs: the message goes into it.
        let isMidTurn: Bool
        /// Codex rests where Nirux's Esc stopped it: its queue starts nothing.
        let isStopped: Bool
        /// Where Codex then writes that it read the message.
        let rollout: String?
    }

    func codexRollout(of binding: CloudJournal.Conversation, heldBy codex: ProcessInstance, in snapshot: ProcessSnapshot) -> String? {
        Self.rollouts(heldBy: codex, in: snapshot).first { $0.hasSuffix("-\(binding.session).jsonl") }
    }

    /// The agent of `binding`, in front in its terminal, nothing on its way to it.
    func directAgent(
        _ task: WorkspaceState, binding: CloudJournal.Conversation, process: ProcessInstance?, snapshot: ProcessSnapshot
    ) -> (ColumnState, PtySession, ForegroundProcess)? {
        guard let journal = task.cloudJournal, journal.conversation == binding, journal.pendingPaste == nil,
              !cloudJournalCenter.pasting.contains(journal.line.key), !resumingTasks.contains(task.id), !task.isClosing,
              case .foreground(let column, let pty, let front)? = cloudAgent(in: task, snapshot: snapshot),
              front.instance == process, (task.isLead ? task.leadTerminal : taskWorker(task, snapshot: snapshot)) === column, column.agentUUID == binding.worker,
              conversation(of: column, foreground: front) == binding.session, !column.isRestartingShell,
              !pty.hasExited, !pty.isPasting else { return nil }
        return (column, pty, front)
    }

    private func directPrompt(
        _ task: WorkspaceState, binding: CloudJournal.Conversation, process: ProcessInstance?, snapshot: ProcessSnapshot,
        answer: NiruxCloud.Runner.Answer? = nil
    ) throws(DirectObstacle) -> DirectPrompt {
        guard let journal = task.cloudJournal, journal.line.runner?.toGive == (answer.map { [$0] } ?? []), !snapshot.isEmpty else { throw .busy }
        guard let (column, pty, front) = directAgent(task, binding: binding, process: process, snapshot: snapshot) else {
            throw process.flatMap { away($0, from: task, snapshot: snapshot) }.map(DirectObstacle.stands) ?? .busy
        }
        guard !pty.dialogWaitsForKeys, pty.agentVisibleDialog(foreground: front) == nil else { throw .stands(.question) }
        let sharesInput = sideEffects.sharesTerminalInput(snapshot, front.instance)
        if task.isLead {
            guard let share = leadShare(task, journal: journal) else { throw .stands(nil) }
            guard !sharesInput else { throw .busy }
            if let answer {
                guard share.question == answer.stop,
                      let turn = leadTurnEnd(of: column, pty: pty, foreground: front, snapshot: snapshot),
                      Self.cloudTurnStop(turn) == answer.stop else { throw .stands(nil) }
            }
        }
        let now = Date().timeIntervalSince1970
        // A wake's turn ends as the wake's only with no message typed into it.
        let takesMidTurn = answer == nil && column.wakeTurn == nil && !pty.hasPromptDraft && !sharesInput
            && pty.worksAtPrompt(front, runningSince: now, snapshot: snapshot) && pty.promptShows(nil, of: front)
        let rollout = takesMidTurn && front.interactiveAgent == .codex
            ? codexRollout(of: binding, heldBy: front.instance, in: snapshot) : nil
        let isMidTurn = takesMidTurn && (front.interactiveAgent != .codex || rollout != nil)
        let isStopped = answer == nil && column.wakeTurn == nil && pty.restsAfterEsc(front) && !sharesInput
        switch front.interactiveAgent {
        case .codex?:
            guard !missionWaits.codexQueuing.contains(column.id) else { throw .busy }
            if !isMidTurn, let refusal = column.codexMissionRefusal(runningSince: now, snapshot: snapshot) { throw .refusal(refusal, of: pty, front) }
        case .claude?:
            guard !pty.showsClaudeOffer(of: front) else { throw .stands(.question) }
            guard !pty.hasPromptDraft else { throw .draft(in: pty, at: front) }
            guard !pty.cloudAnswerNeedsClick(at: front) else { throw .stands(nil) }
            guard !sharesInput else { throw .busy }
            if !isMidTurn, let refusal = pty.missionPromptRefusal(runningSince: now, snapshot: snapshot) { throw .refusal(refusal, of: pty, front) }
            guard !PtySession.sessionRecord(of: front.instance).showsWait(of: front.instance) else { throw .stands(.question) }
            if !isMidTurn, pty.agentLastTurnEndedAt > 0 {
                guard pty.acceptsCloudAnswer(to: pty.agentLastTurnEndedAt, foreground: front, clicked: false) else { throw .busy }
            }
        case .agy?:
            let refusal = pty.missionPromptRefusal(runningSince: now, snapshot: snapshot, agent: .agy)
            // The hook can claim a letter later without rechecking the Lead grant. Keep it on the server until idle.
            let takesHook = refusal == .working && journal.leadGeneration == nil && !task.isLead
            if !takesHook, let refusal { throw .refusal(refusal, of: pty, front) }
            guard takesHook || !sharesInput else { throw .busy }
            return DirectPrompt(
                column: column, pty: pty, foreground: front, snapshot: snapshot, isMidTurn: refusal != nil, isStopped: false, rollout: nil
            )
        default: throw .stands(.agentGone)
        }
        return DirectPrompt(
            column: column, pty: pty, foreground: front, snapshot: snapshot, isMidTurn: isMidTurn,
            isStopped: isStopped, rollout: rollout
        )
    }

    private func deliverDirect(
        _ id: UUID, words: String, to prompt: DirectPrompt, in task: WorkspaceState, journal: CloudJournal,
        box: DirectMailbox, proof: LeadProof? = nil
    ) async {
        if prompt.isMidTurn, prompt.foreground.interactiveAgent == .agy {
            box.handed = handOver(id, words: words, to: prompt, in: task)
            box.receipt = box.handed == nil ? .init(id, .refused) : nil
            return
        }
        let since = Date().timeIntervalSince1970
        let turnBefore = prompt.isMidTurn ? prompt.pty.agentLastTurnEndedAt : nil
        let rollout = prompt.rollout.flatMap { Self.codexPromptReader(of: words, in: $0) }
        let result = await handMessage(words, to: prompt, in: task, journal: journal, proof: proof)
        box.receipt = .init(id, result.state, result.reason)
        if result.state == .delivered {
            box.watch = .init(
                id: id, process: prompt.foreground.instance, since: result.enteredAt ?? since,
                turnBefore: turnBefore, rollout: rollout, until: since + CodexQueue.timeout
            )
        }
    }

    /// Leaves `words` for the hook of the agy at `prompt`.
    private func handOver(_ id: UUID, words: String, to prompt: DirectPrompt, in task: WorkspaceState) -> DirectMailbox.Handed? {
        guard let binding = task.cloudJournal?.conversation, let text = TypedPromptSanitizer.sanitize(words) else { return nil }
        let path = agyTranscript(of: binding.session)
        var transcript = AgyPromptReader(
            path: path, parser: AgyPromptParser(text: text), tailBytes: FileManager.default.fileExists(atPath: path) ? 1 : nil
        )
        _ = transcript.readAppended()
        let address = AgyMessageHook.address(binding.session, in: prompt.foreground.instance)
        noteUserWords(toAgent: prompt.column.agentUUID, in: task)
        let letter = MissionMailbox.Letter(id: id.uuidString, text: text, postedAt: Date().timeIntervalSince1970)
        guard (try? AgyMessageHook.mailbox().post(letter, to: address)) == true else { return nil }
        return .init(id: id, words: words, address: address, binding: binding, transcript: transcript)
    }

    /// Once its conversation shows the message, agy read it. Its turn over
    /// first, the message comes back and is typed, or goes into the next turn.
    private func followHanded(
        _ handed: DirectMailbox.Handed, in task: WorkspaceState, journal: CloudJournal, binding: CloudJournal.Conversation, box: DirectMailbox
    ) async throws {
        _ = box.handed?.transcript.readAppended(budget: Self.cloudStepBudget)
        func runsItsTurn() -> Bool {
            let snapshot = readsProcesses()
            guard binding == handed.binding, let process = binding.process, snapshot.isEmpty || snapshot.contains(process) else { return false }
            // Unread, or behind its shell, its turn isn't over.
            guard case .foreground(_, let pty, let front)? = cloudAgent(in: task, snapshot: snapshot), front.instance == process else { return true }
            let refusal = pty.missionPromptRefusal(runningSince: Date().timeIntervalSince1970, snapshot: snapshot, agent: .agy)
            return refusal == .working || refusal == .dialog
        }
        guard box.handed?.transcript.parser.isRead == true || !runsItsTurn(), takeBack(in: box), binding == handed.binding,
              let pty = taskWorker(task, snapshot: readsProcesses())?.pty else { return }
        func isOpen() -> Bool { directAllowed(task, journal: journal) && task.cloudJournal?.conversation == binding }
        let found = try await waitOut(within: pty.promptPatience, all: true, while: isOpen) { () throws(DirectObstacle) in
            guard isOpen() else { throw .stands(nil) }
            guard hooksReadBeforeTyping() else { throw .hooks }
            return try directPrompt(task, binding: binding, process: binding.process, snapshot: readsProcesses())
        }
        switch found {
        case .success(let ready): await deliverDirect(handed.id, words: handed.words, to: ready, in: task, journal: journal, box: box)
        case .failure(let obstacle): box.receipt = .init(handed.id, .refused, obstacle.reason)
        }
    }

    /// Ends the wait on agy's hook: true when it hadn't taken the message,
    /// which no longer can be read.
    @discardableResult
    func takeBack(in box: DirectMailbox, because reason: NiruxCloud.DirectReason? = nil) -> Bool {
        guard var handed = box.handed else { return false }
        box.handed = nil
        let isBack = AgyMessageHook.takeBack(handed.id.uuidString, from: handed.address)
        if !isBack { while !handed.transcript.readAppended(budget: Self.cloudStepBudget) {} }
        box.receipt = isBack ? .init(handed.id, .refused, reason) : .init(handed.id, handed.transcript.parser.isRead ? .active : .uncertain)
        return isBack
    }

    /// Its conversation closed, agy's hook gets nothing more.
    func withdrawHanded(in task: WorkspaceState, journal: CloudJournal) {
        guard let box = cloudJournalCenter.mail[journal.line.key], box.handed != nil, !directAllowed(task, journal: journal) else { return }
        takeBack(in: box)
    }

    /// Stopped, agy takes nothing more: what the user said for that turn
    /// doesn't wait for the next.
    func settleHanded(in task: WorkspaceState) {
        guard let journal = task.cloudJournal, let box = cloudJournalCenter.mail[journal.line.key], box.handed != nil,
              taskWorker(task, snapshot: readsProcesses())?.pty?.agyTurn?.ended == .idle else { return }
        takeBack(in: box, because: .turnOver)
    }

    /// Reads `rollout` from its end now.
    private static func codexPromptReader(of words: String, in rollout: String) -> CodexPromptReader? {
        guard let text = TypedPromptSanitizer.sanitize(words) else { return nil }
        var reader = CodexPromptReader(path: rollout, parser: CodexPromptParser(text: text), tailBytes: 1)
        _ = reader.readAppended()
        return reader
    }

    private struct DirectOutcome {
        let state: NiruxCloud.DirectReceipt.State
        var reason: NiruxCloud.DirectReason?
        /// When the Enter the agent took went in, if Nirux typed it.
        var enteredAt: TimeInterval?
    }

    private func handMessage(
        _ words: String, to prompt: DirectPrompt, in task: WorkspaceState, journal: CloudJournal, proof: LeadProof?
    ) async -> DirectOutcome {
        let now = Date().timeIntervalSince1970
        let process = prompt.foreground.instance
        let agent = prompt.foreground.interactiveAgent
        let line = journal.line.key
        let share = task.isLead ? leadShare(task, journal: journal) : nil
        guard (!task.isLead && journal.leadGeneration == nil) || (proof != nil && share != nil) else { return .init(state: .refused) }
        cloudJournalCenter.pasting.insert(line)
        defer { cloudJournalCenter.pasting.remove(line) }
        let recheck: @MainActor @Sendable () async -> Bool = { [self] in
            guard let proof else { return !task.isLead }
            guard let share, (try? await proof.current(line: line, target: share.scope.access.target)) == true,
                  hooksReadBeforeTyping(), leadShare(task, journal: journal) === share else { return false }
            let snapshot = readsProcesses()
            guard case .foreground(let column, let pty, let front)? = cloudAgent(in: task, snapshot: snapshot),
                  front == prompt.foreground, column === prompt.column, pty === prompt.pty,
                  !pty.dialogWaitsForKeys, pty.agentVisibleDialog(foreground: front) == nil,
                  !sideEffects.sharesTerminalInput(snapshot, process) else { return false }
            if front.interactiveAgent == .codex, !prompt.isMidTurn,
               column.codexMissionRefusal(runningSince: now, snapshot: snapshot) != nil { return false }
            switch proof {
            case .direct(_, _, let message):
                guard share.withdrawal.directAttempts?.contains(message.id) == true else { return false }
            case .answer(_, _, let answer):
                guard share.withdrawal.lastAnswer == answer.seq, share.question == answer.stop,
                      task.cloudJournal?.line.runner?.toGive.first == answer,
                      let end = leadTurnEnd(of: column, pty: pty, foreground: front, snapshot: snapshot),
                      Self.cloudTurnStop(end) == answer.stop else { return false }
            }
            return true
        }
        func noteCodexInput() {
            if let share, let text = TypedPromptSanitizer.sanitize(words) { share.codexInputs.append(CodexLaunch.promptDigest(text)) }
        }
        switch agent {
        case .codex? where !prompt.isMidTurn && !prompt.isStopped:
            noteUserWords(toAgent: prompt.column.agentUUID, in: task)
            return await withCheckedContinuation { done in
                let sent = enqueueForCodex(
                    words, in: prompt.column, runningSince: now, snapshot: prompt.snapshot, now: now,
                    authorize: proof == nil ? nil : recheck, stalled: { _ in }
                ) {
                    switch $0 {
                    case .queued:
                        noteCodexInput()
                        done.resume(returning: .init(state: .delivered))
                    case .refused: done.resume(returning: .init(state: .refused))
                    case .unconfirmed: done.resume(returning: .init(state: .uncertain))
                    }
                }
                if !sent { done.resume(returning: .init(state: .refused)) }
            }
        case .claude?, .codex?, .agy?:
            let result = await typeMessage(words, to: prompt, in: task, journal: journal, cancelled: share?.cancelled, recheck: recheck)
            if result.state == .delivered, agent == .codex { noteCodexInput() }
            return result
        default: return .init(state: .refused)
        }
    }

    /// Pastes `words` at the prompt, then sends them if nothing changed there.
    private func typeMessage(
        _ words: String, to prompt: DirectPrompt, in task: WorkspaceState, journal: CloudJournal,
        cancelled: OSAllocatedUnfairLock<Bool>?, recheck: @escaping @MainActor @Sendable () async -> Bool
    ) async -> DirectOutcome {
        let agent = prompt.foreground.interactiveAgent
        guard let text = TypedPromptSanitizer.sanitize(words),
              let paste = TypedPromptSanitizer.bracketedPaste(for: text, to: agent) else { return .init(state: .refused) }
        let now = Date().timeIntervalSince1970
        let pty = prompt.pty
        let process = prompt.foreground.instance
        let turn = pty.agentLastTurnEndedAt
        let saidChanges = pty.saidChanges
        // A dialog of agy's, one of its background work too, takes an Enter
        // before it shows, and Codex's takes any: at rest too, what they wrote
        // is read first.
        let readsFirst = prompt.isMidTurn || agent != .claude
        let (result, typedAt): (PtySession.PasteResult, TimeInterval) = await withCheckedContinuation { done in
            if let cancelled {
                pty.pasteInBackground(paste, keepingInFront: process, cancelled: { cancelled.withLock { $0 } }) {
                    done.resume(returning: ($0, $1))
                }
            } else {
                sideEffects.pasteCloudAnswer(pty, paste, process) { done.resume(returning: ($0, $1)) }
            }
        }
        guard result.written > 0 else { return .init(state: .refused, reason: result.outcome == .agentLeft ? .agentGone : nil) }
        let isWhole = result.outcome == .pasted && result.written == paste.utf8.count
        func leftUnsent(_ end: PasteEnd = .left) -> DirectOutcome {
            guard result.outcome != .agentLeft, !task.isClosing, readsProcesses().contains(process) else { return .init(state: .uncertain) }
            guard pty.keepsPaste(text, since: typedAt, of: prompt.foreground) else {
                if end == .unconfirmed { showToast("The message from your iPhone may be unsent: check the prompt of “\(task.title)”") }
                return .init(state: .uncertain)
            }
            showToast("\(isWhole ? "The message" : "Part of the message") from your iPhone stayed in the prompt of “\(task.title)”, unsent")
            // Only Claude's prompt can be read.
            return .init(state: .uncertain, reason: isWhole && agent == .claude && pty.promptShows(text, of: prompt.foreground) ? .returned : nil)
        }
        guard isWhole else { return leftUnsent() }
        async let access = recheck()
        if readsFirst { try? await Task.sleep(for: .seconds(pty.midTurnPause)) }
        guard await access else { return leftUnsent() }
        let end = await submitPaste(
            of: text, typedAt: typedAt, to: prompt.foreground, in: pty, isMidTurn: prompt.isMidTurn,
            while: { snapshot in
                guard directAllowed(task, journal: journal),
                      (task.isLead ? task.leadTerminal : taskWorker(task, snapshot: snapshot)) === prompt.column,
                      case .foreground(_, let current, let front)? = cloudAgent(in: task, snapshot: snapshot),
                      current === pty, front == prompt.foreground, let binding = task.cloudJournal?.conversation,
                      binding.worker == prompt.column.agentUUID, conversation(of: prompt.column, foreground: front) == binding.session,
                      !task.isClosing, pty.agentVisibleDialog(foreground: front) == nil,
                      !sideEffects.sharesTerminalInput(snapshot, process) else { return false }
                if prompt.isMidTurn {
                    return pty.agentLastTurnEndedAt == turn && pty.saidChanges == saidChanges
                        && pty.worksAtPrompt(front, runningSince: now, snapshot: snapshot)
                }
                if agent != .claude { return pty.saidChanges == saidChanges && !pty.saysItsTurnRuns(front) }
                return turn == 0 ? pty.agentLastTurnEndedAt == 0 : pty.acceptsCloudAnswer(to: turn, foreground: front, clicked: true)
            },
            press: { pty.submitPastedPrompt(keepingInFront: process, isAgain: $0) }
        )
        guard case .taken(let enteredAt) = end else { return leftUnsent(end) }
        missionWaits.noteTyped(into: prompt.column, at: now)
        return .init(state: .delivered, enteredAt: enteredAt)
    }

    enum PasteEnd: Equatable {
        /// The agent took it, sent with the Enter of `at`.
        case taken(at: TimeInterval)
        /// Nothing confirms Nirux's Enter.
        case unconfirmed
        /// Left to the user: Nirux pressed no Enter, or they did since.
        case left
    }

    /// Sends `text`, pasted at `typedAt`, while `isOpen` and nothing changed at
    /// the prompt.
    /// Claude drops an Enter that comes while it reads a picture of the paste:
    /// it goes once the box shows `text`, and at rest again while it still does.
    /// A box Nirux can't read gets one at rest, after `enterPatience`.
    /// `press`: that Enter, whether it goes again; false when it couldn't.
    func submitPaste(
        of text: String, typedAt: TimeInterval, to front: ForegroundProcess, in pty: PtySession, isMidTurn: Bool,
        while isOpen: (ProcessSnapshot) -> Bool, press: (_ isAgain: Bool) -> Bool
    ) async -> PasteEnd {
        // App Nap would hold a look past its limit.
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "A line for an agent")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        let process = front.instance
        let isClaudeAtRest = front.interactiveAgent == .claude && !isMidTurn
        let pastedAt = Date().timeIntervalSince1970
        var limit = front.interactiveAgent == .codex ? typedAt + pty.codexPatience : pastedAt + pty.promptPatience
        var unanswered = 0
        var wasShown = false
        var pressedAt: TimeInterval?
        var lastPressAt = pastedAt
        var firstEnter: TimeInterval?
        while !pty.isClosed {
            // What the agent wrote and its hooks are read first, and nothing runs between a look and its Enter.
            let isWhole = pty.readWritten()
            unanswered = isWhole == nil ? unanswered + 1 : 0
            let hasHooks = hooksReadBeforeTyping()
            let enteredAt = pty.lastEnter(since: typedAt)
            let end: PasteEnd = enteredAt != nil && enteredAt == pressedAt ? .unconfirmed : .left
            // The agent may have taken an earlier Enter than the last.
            firstEnter = firstEnter ?? enteredAt
            if let enteredAt, let firstEnter {
                // Words typed since went with it.
                guard pty.lastTextInputAt <= typedAt || pty.lastTextInputAt > enteredAt else { return .left }
                let provesByBox = wasShown && pty.lastInputAt == enteredAt
                if isWhole == true, let enter = pty.enterThatSent(text, provesByBox: provesByBox, since: firstEnter, by: front) { return .taken(at: enter) }
            }
            let now = Date().timeIntervalSince1970
            let isStuck = unanswered >= PtySession.readWrittenTries
            guard now < limit, enteredAt != nil || isClaudeAtRest || !isStuck, !pty.hasExited else { return end }
            let isShown = pty.promptShows(text, of: front)
            wasShown = wasShown || isShown
            let isLate = isClaudeAtRest && now - max(lastPressAt, enteredAt ?? 0) >= missionWaits.enterPatience
            if enteredAt == nil || isShown && isLate && now + missionWaits.enterPatience < limit {
                let snapshot = readsProcesses()
                // Claude writes its record after the change: it may still show a dialog that closed.
                let isKnown = !snapshot.isEmpty && !PtySession.sessionRecord(of: process).showsWait(of: process)
                let mayPress = isKnown && isOpen(snapshot) && pty.lastDraftInputAt <= enteredAt ?? typedAt && pty.mayPressEnter(after: enteredAt ?? typedAt, for: process, snapshot: snapshot)
                // The Enter that went in may be what changed it.
                guard mayPress || !isKnown || enteredAt != nil else { return end }
                if mayPress, hasHooks, isWhole == true, isShown || isLate {
                    guard press(enteredAt != nil) else { return end }
                    lastPressAt = now
                    // At work, Codex says nothing of a message until it reads it (`directActivity`).
                    if isMidTurn, front.interactiveAgent == .codex { return .taken(at: pty.lastInputAt) }
                    pressedAt = pty.lastInputAt
                    firstEnter = firstEnter ?? pressedAt
                    if enteredAt == nil { limit = now + (front.interactiveAgent == .claude ? pty.promptPatience : missionWaits.startWait) }
                }
            }
            try? await Task.sleep(for: isStuck ? .seconds(1) : hasHooks ? .milliseconds(20) : DirectObstacle.hooks.nextLook)
        }
        return .left
    }

    /// `watch` while its message may still be read: its time runs once the
    /// turn it went into is over.
    private static func stillWatched(_ watch: DirectMailbox.Watch, agent: CloudAgent, now: TimeInterval) -> DirectMailbox.Watch? {
        guard case .foreground(_, let pty, let front) = agent, front.instance == watch.process,
              pty.agentLastTurnEndedAt == watch.turnBefore, pty.agentTurnInterruptedAt < watch.since, pty.saysItsTurnRuns(front)
        else { return now <= watch.until ? watch : nil }
        var watch = watch
        watch.until = now + CodexQueue.timeout
        return watch
    }

    /// The watched message its agent went on with.
    private func directActivity(in box: DirectMailbox, task: WorkspaceState, binding: CloudJournal.Conversation) -> UUID? {
        guard let watch = box.watch, case .foreground(let column, let pty, let front)? = cloudAgent(in: task, snapshot: readsProcesses()),
              front.instance == watch.process, column.agentUUID == binding.worker,
              conversation(of: column, foreground: front) == binding.session else { return nil }
        let isActive: Bool
        switch front.interactiveAgent {
        case .codex? where watch.isMidTurn:
            _ = box.watch?.rollout?.readAppended(budget: Self.cloudStepBudget)
            isActive = box.watch?.rollout?.parser.isRead == true
            if isActive { pty.noteCodexRead(enteredAt: watch.since) }
        case .codex?, .agy?: isActive = pty.startedTurn(since: watch.since, by: watch.process)
        default:
            isActive = watch.isMidTurn ? pty.readPrompt(enteredAt: watch.since)
                : pty.agentTurnEmitter == watch.process && (pty.agentTurnStartedAt?.timeIntervalSince1970 ?? 0) > watch.since
        }
        return isActive ? watch.id : nil
    }

    func revokeDirect(_ journal: CloudJournal, client: NiruxCloudClient, now: Date) {
        let key = journal.line.key
        let center = cloudJournalCenter
        let box = center.mail[key] ?? DirectMailbox()
        center.mail[key] = box
        guard !box.busy, box.next <= now, let id = journal.line.taskID else { return }
        box.busy = true
        Task {
            defer { box.busy = false }
            do {
                try await box.tell(client, in: id, line: key, withReason: center.stopServers.contains(journal.server))
                _ = try await client.directMail(id, line: key, offering: nil)
            } catch NiruxCloudClient.Failure.answered(409, _) {
                (box.receipt, box.stopped) = (nil, nil)
                return
            } catch {
                box.next = Date().addingTimeInterval(center.retryDelay)
                return
            }
            if let index = center.retiring.firstIndex(where: { $0.line.key == key }) {
                center.retiring[index].conversation = nil
            }
        }
    }
}

extension NiruxShellView {
    func stoppedWorker(_ task: WorkspaceState, binding: CloudJournal.Conversation, journal: CloudJournal, snapshot: ProcessSnapshot) -> ColumnState? {
        guard !task.isLead, directAllowed(task, journal: journal), case .stopped? = cloudAgent(in: task, snapshot: snapshot),
              let column = taskWorker(task, snapshot: snapshot), column.agentUUID == binding.worker, let pty = column.pty,
              !column.isRestartingShell, !needsCodexModeConfirmation(column, in: task), pty.taskResumeDraft == nil,
              !resumingTasks.contains(task.id), !AgentSessionHolder.mentions(binding.session, in: Self.liveSessionIDs(in: workspaces))
        else { return nil }
        if let launch = column.deferredAgent?.launch {
            guard launch.sessionID == binding.session, launch.agent.rawValue == journal.agent.rawValue else { return nil }
        } else if !pty.hasExited && !Self.shellIsAlone(pty, snapshot: snapshot) { return nil }
        return column
    }

    private func canResumeDirect(_ task: WorkspaceState, binding: CloudJournal.Conversation, journal: CloudJournal) async -> Bool {
        guard stoppedWorker(task, binding: binding, journal: journal, snapshot: readsProcesses()) != nil,
              let agent = CodingAgent(rawValue: journal.agent.rawValue),
              let record = sessionLedger.session(agent: agent, sessionID: binding.session),
              record.workspaceID == task.id, record.agentUUID == binding.worker else { return false }
        let env = ProcessInfo.processInfo.environment.merging(task.terminalEnvironment(agentUUID: binding.worker)) { _, launch in launch }
        guard let file = AgentConversationFile(agent: agent, session: binding.session, recordedPath: record.transcriptPath,
                                               home: env["HOME"] ?? sideEffects.homeDirectory(), environment: env) else { return false }
        return await Task.detached { file.exists == true }.value
    }

    private func resumeDirect(_ task: WorkspaceState, binding: CloudJournal.Conversation, journal: CloudJournal) -> Bool {
        guard let column = stoppedWorker(task, binding: binding, journal: journal, snapshot: readsProcesses()),
              let agent = CodingAgent(rawValue: journal.agent.rawValue) else { return false }
        if let launch = column.deferredAgent?.launch {
            let live = Self.liveSessionIDs(in: workspaces)
            guard launch.openingElsewhere(live) == launch else { return false }
            return resumeDeferredAgent(column, in: task, liveSessions: live)
        }
        resumeTask(task, with: TaskAgentChoice(agent: agent, model: nil), wakeWorker: column, session: binding.session, stillAllowed: { [self] in
            directAllowed(task, journal: journal) && task.cloudJournal?.conversation == binding && column.agentUUID == binding.worker
        }) { [weak self] _, failed in
            guard failed, let box = self?.cloudJournalCenter.mail[journal.line.key], let resume = box.resuming else { return }
            box.receipt = .init(resume.message.id, .refused, resume.reason)
            box.resuming = nil
        }
        return resumingTasks.contains(task.id)
    }
}
