import AppKit
import NiruxCore

/// One kept agent asks another of its space one question (`AgentQuestion`):
/// ask_agent notes it with the agent that asks; the user's first Allow
/// between the two lets it go; Nirux types it into the other's prompt as it
/// types a wake (`WorkspaceState.message`), then answer_agent's fields, or
/// why none came, into the first's. Same space, one question
/// at a time for each, and no chain: a turn a question or an answer started
/// asks no one (`isTalkTurn`).
extension NiruxShellView {
    // MARK: ask_agent, answer_agent

    func askAgent(_ arguments: [String: Any], from caller: WorkspaceState, agentUUID: String, cli: AgentWake.CLI?, thread: String?,
                  snapshot: ProcessSnapshot, answer: LeadAnswer) {
        func refuse(_ why: String) { answer(why + " Nothing was asked.", true) }
        guard caller.isResident else {
            return refuse("Only a task the user keeps as an agent asks other agents: they keep it with Promote to Agent… on its row.")
        }
        guard !caller.startedOutsideNirux else { return refuse("This workspace was opened by a link from outside Nirux: its agents ask no one.") }
        guard let askingCLI = cli
        else { return refuse("Nirux carries questions between Claude Code, Codex and Antigravity agents.") }
        if isTalkTurn(of: caller, agentUUID: agentUUID) {
            return refuse("This turn began with another agent's question, or with what came of one of yours: such a turn asks no one, "
                + "so questions never chain. A later turn, one the user, a wake or a look starts, may ask.")
        }
        if asked(caller) != nil { return refuse("Another agent's question to you is open: an agent answering one asks no one. Ask again later.") }
        if let open = caller.asking {
            return refuse("Your question to “\(open.toName)” is still open: one at a time. What comes of it comes into your prompt.")
        }
        if caller.message != nil { return refuse("Nirux has a message for you that waits for your prompt: end your turn to read it, then ask.") }
        let to = AgentText.clean(arguments["to"] as? String ?? "", maxLength: 200) ?? ""
        // Its title, or the name its row shows.
        let named = workspaces.filter { agent in
            agent.isResident && !agent.isClosing && !agent.isInactive
                && [agent.title, Self.bannerName(of: agent)].contains { $0.caseInsensitiveCompare(to) == .orderedSame }
        }
        let mine = named.filter { $0.profileID == caller.profileID && $0 !== caller }
        if mine.count > 1 {
            return refuse("More than one agent of this space is named “\(to)”: ask the user to rename one, then ask again.")
        }
        guard let answerer = mine.first else {
            if named.contains(where: { $0 === caller }) { return refuse("“\(Self.bannerName(of: caller))” is you: ask another agent.") }
            if !named.isEmpty { return refuse("“\(to)” is an agent of another space: an agent asks only the agents of its own space.") }
            let others = agents(of: caller.profileID).filter { $0 !== caller }.map { "“\(Self.bannerName(of: $0))”" }
            return refuse(others.isEmpty ? "No other agent is kept in this space."
                : "No agent of this space is named “\(to)”. Its other agents: \(others.joined(separator: ", ")).")
        }
        let name = Self.bannerName(of: answerer)
        // What it reads and answers would come from words outside Nirux.
        if answerer.startedOutsideNirux { return refuse("“\(name)” was opened by a link from outside Nirux: no agent asks it.") }
        if let other = otherAgentCLI(of: answerer, snapshot: snapshot) {
            return refuse("Nirux cannot wake \(other.productName) in “\(name)”.")
        }
        if asked(answerer) != nil { return refuse("“\(name)” is busy with another agent's question: ask again later.") }
        if answerer.message != nil { return refuse("“\(name)” has yet to read what came of its own question: ask again later.") }
        if answerer.asking != nil { return refuse("“\(name)” waits on a question of its own: ask again later.") }
        let subject: String, fields: [AgentQuestion.Field]
        do {
            subject = try AgentQuestion.subject(arguments["subject"] as? String).get()
            fields = try AgentQuestion.fields(arguments["fields"], required: false).get()
        } catch {
            return refuse((error as? AgentQuestion.Refusal)?.message ?? "Nirux couldn't read the question.")
        }
        let now = Date().timeIntervalSince1970
        let allowed = caller.mayAsk.contains(answerer.id)
        var question = AgentQuestion(
            id: UUID().uuidString, to: answerer.id, toName: name, agentUUID: agentUUID, subject: subject, fields: fields, askedAt: now,
            waitsForUser: !allowed
        )
        recordRecipient(of: &question, in: answerer, snapshot: snapshot)
        question.askingCLI = askingCLI
        question.askingThreadID = thread
        caller.asking = question
        if allowed { give(question, from: caller, to: answerer, at: now) }
        saveState()
        updateSidebar()
        let hours = Int(AgentQuestion.deadline / 3_600)
        let receipt = if !allowed {
            "Your first question to “\(name)” waits on your row for the user's Allow."
        } else if wakeHold(of: answerer, now: now) == .mergeTrain {
            "Your question to “\(name)” waits for the merge train."
        } else {
            "Your question to “\(name)” is queued."
        }
        answer(receipt
            + " What comes of it, its answer or why none came, Nirux types into your prompt; a question ends after \(hours) hours. "
            + "Note in your notes what you wait for and why: it may come into a new conversation. End your turn now: don't wait or poll.", false)
    }

    /// The going at `now` noted for `wake`, a message to `task`, didn't happen.
    func takeBackWent(_ wake: AgentWake, of task: WorkspaceState, at now: TimeInterval) {
        guard wake.talk != nil else { return }
        if task.talkTurn?.startedAt == now { task.talkTurn = nil }
        guard case .question(let question, let from)? = wake.talk, let asker = workspaces.first(where: { $0.id == from }),
              asker.asking.map({ $0.id == question.id && $0.wentAt == now }) == true
        else { return }
        asker.asking?.wentAt = nil
        asker.asking?.wentTo = nil
        asker.asking?.deliveredThreadID = nil
        saveState()
    }

    /// The unsupported CLI to name when none of the task’s agents can wake.
    func otherAgentCLI(of task: WorkspaceState, snapshot: ProcessSnapshot) -> CodingAgent? {
        let agents = task.columns.filter { $0.pty != nil && !$0.isClosing }.compactMap { $0.runningOrDeferredAgent(snapshot: snapshot) }
        return agents.contains { $0.wakeCLI != nil } ? nil : agents.first
    }

    /// Its question waits this long before it goes: the other's Claude
    /// lists answer_agent first, as Claude Code lists the tools again on
    /// the Nirux MCP server's word (`NiruxMCPServer.watchListing`).
    static let listingLead: TimeInterval = 5

    func answerAgent(_ arguments: [String: Any], from caller: WorkspaceState, agentUUID: String, cli: AgentWake.CLI?, thread: String?, answer: LeadAnswer) {
        // Only the terminal that received the question may answer.
        guard let asker = asker(answeredBy: caller), Self.isAgent(caller, of: asker.profileID),
              asker.asking?.wentTo.map({ $0 == agentUUID }) ?? true else {
            return answer("No question waits for your answer: it ended, or none was asked. Nothing was sent.", true)
        }
        if asker.asking?.recipientCLI == .codex || cli == .codex {
            guard let thread, AgentWake.CallerThread.session(thread).matches(asker.asking?.deliveredThreadID) else {
                return answer("Only the Codex thread that received the question can answer it. Nothing was sent.", true)
            }
        }
        if cli == .agy, let received = asker.asking?.deliveredThreadID, let thread, !AgentWake.CallerThread.session(thread).matches(received) {
            return answer("Only the Antigravity conversation that received the question can answer it. Nothing was sent.", true)
        }
        switch AgentQuestion.fields(arguments["fields"], required: true) {
        case .failure(let refusal):
            answer(refusal.message + " Nothing was sent.", true)
        case .success(let fields):
            endQuestion(of: asker, .answered(fields))
            answer("Sent to “\(Self.bannerName(of: asker))”: the question is over. Rest now.", false)
        }
    }

    // MARK: Where a question stands

    /// The agents `spaceID` keeps, open.
    func agents(of spaceID: String) -> [WorkspaceState] {
        workspaces.filter { Self.isAgent($0, of: spaceID) }
    }

    static func isAgent(_ task: WorkspaceState, of spaceID: String) -> Bool {
        task.isResident && !task.isClosing && !task.isInactive && task.profileID == spaceID
    }

    /// The Claude launched on `wake` at `now` runs in `column` (not found:
    /// any of its task's): what was noted then is its own, unless its turn
    /// is already over.
    func noteLaunched(_ wake: AgentWake, of task: WorkspaceState, in column: ColumnState?, at now: TimeInterval) {
        if task.talkTurn?.startedAt == now { noteTalkTurn(wake, of: task, in: column, at: now, inputAt: column?.pty?.lastUserInputAt) }
        guard case .question(let question, let from)? = wake.talk, let asker = workspaces.first(where: { $0.id == from }),
              asker.asking.map({ $0.id == question.id && $0.wentAt == now }) == true
        else { return }
        asker.asking?.wentTo = column?.agentUUID
        saveState()
    }

    /// Whether `agentUUID`'s turn in `task` is one another agent's message
    /// started: none of its turns ended since, and the user typed nothing
    /// in its terminal (Esc, a prompt).
    func isTalkTurn(of task: WorkspaceState, agentUUID: String) -> Bool {
        guard let turn = task.talkTurn, turn.agentUUID.map({ $0 == agentUUID }) ?? true else { return false }
        return turn.inputAt.map { at in task.columns.first { $0.agentUUID == agentUUID }?.pty?.lastUserInputAt == at } ?? true
    }

    /// Another agent's question to `task` the user let go, given or not
    /// yet: one waiting for the Allow is its asker's alone.
    func asked(_ task: WorkspaceState) -> AgentQuestion? {
        workspaces.lazy.compactMap(\.asking).first { $0.to == task.id && !$0.waitsForUser }
    }

    /// Nothing of another question in `answerer`: it may take `question`.
    private func isFree(_ answerer: WorkspaceState, for question: AgentQuestion) -> Bool {
        answerer.message == nil && answerer.asking == nil
            && !workspaces.contains { $0.asking.map { $0.id != question.id && $0.to == answerer.id && $0.wentAt != nil } == true }
    }

    /// The agent whose question `task` answers: typed into its prompt, and
    /// not closing.
    func asker(answeredBy task: WorkspaceState) -> WorkspaceState? {
        workspaces.first { asker in !asker.isClosing && asker.asking.map { $0.to == task.id && $0.wentAt != nil } == true }
    }

    /// `wake`, a message, starts a turn of `column`'s Claude (any of its
    /// task's when nil) at `now`, the user's last key in its terminal then
    /// `inputAt` (`AgentTalkTurn`): that turn asks no one.
    func noteTalkTurn(_ wake: AgentWake, of task: WorkspaceState, in column: ColumnState?, at now: TimeInterval, inputAt: TimeInterval?) {
        guard wake.talk != nil else { return }
        // A key counts only in the terminal of the Claude it went to.
        task.talkTurn = AgentTalkTurn(startedAt: now, agentUUID: column?.agentUUID, inputAt: column?.agentUUID == nil ? nil : inputAt)
    }

    /// `wake`, a question, went into `column`'s prompt at `now`; any
    /// column when nil. Once: a later going of it changes nothing.
    func noteWent(_ wake: AgentWake, into column: ColumnState?, at now: TimeInterval, thread: String? = nil) {
        guard case .question(let question, let from)? = wake.talk, let asker = workspaces.first(where: { $0.id == from }),
              asker.asking.map({ $0.id == question.id && ($0.wentAt.map { $0 == now } ?? true) }) == true
        else { return }
        asker.asking?.wentAt = now
        asker.asking?.deliveredThreadID = thread
        asker.asking?.wentTo = column?.agentUUID
        saveState()
    }

    /// The other agent of a message, by its name now; the name it had once it is gone.
    func otherAgent(of talk: AgentWake.Talk) -> String {
        switch talk {
        case .question(_, let from): workspaces.first { $0.id == from }.map(Self.bannerName) ?? "another agent"
        case .outcome(let question, _): answererName(of: question)
        }
    }

    /// The agent `question` asks, by its name now.
    func answererName(of question: AgentQuestion) -> String {
        workspaces.first { $0.id == question.to }.map(Self.bannerName) ?? question.toName
    }

    /// `asker`'s question over: told once, as a wake goes; the other's
    /// copy, not typed yet, goes at the check (`settleTalks`), which the
    /// check itself doesn't run again.
    func endQuestion(
        of asker: WorkspaceState, _ outcome: AgentQuestion.Outcome, now: TimeInterval = Date().timeIntervalSince1970, check: Bool = true
    ) {
        guard let question = asker.asking else { return }
        asker.asking = nil
        if asker.isResident, !asker.isClosing {
            asker.message = .talk(.outcome(question, outcome), at: now, agentUUID: question.agentUUID, cli: question.askingCLI ?? .claude)
            let thread = question.askingThreadID.map(AgentWake.CallerThread.session)
            if question.askingCLI == .codex || thread != nil { asker.message?.callerThread = thread ?? .unknown }
        }
        saveState()
        updateSidebar()
        if check { checkAgentWakes(now: now) }
    }

    /// Questions past their deadline, or whose other side is no agent of
    /// the space anymore, end; an allowed one its agent was busy for goes
    /// once it is free; a copy whose asker let it go is dropped; an Allow
    /// holds between two agents of one space only. First in the check
    /// (`checkAgentWakes`), and once an agent is demoted, closed or moved.
    /// Whether a question ended.
    @discardableResult
    func settleTalks(now: TimeInterval) -> Bool {
        var ended = false
        for asker in workspaces where !asker.isClosing {
            guard let question = asker.asking else { continue }
            let answerer = workspaces.first { $0.id == question.to }
            let outcome: AgentQuestion.Outcome? = if !(answerer.map { Self.isAgent($0, of: asker.profileID) } ?? false) {
                .gone
            } else if question.isPast(now: now) {
                .expired
            } else {
                nil
            }
            guard let outcome else { continue }
            endQuestion(of: asker, outcome, now: now, check: false)
            ended = true
        }
        for task in workspaces {
            guard case .question(let question, let from)? = task.message?.talk else { continue }
            let asker = workspaces.first { $0.id == from }
            if asker.map({ $0.isClosing || $0.asking?.id != question.id }) ?? true {
                task.message = nil
                saveState()
                updateSidebar()
            }
        }
        for asker in workspaces where !asker.isClosing {
            guard let question = asker.asking, !question.waitsForUser, question.wentAt == nil,
                  let answerer = workspaces.first(where: { $0.id == question.to }), isFree(answerer, for: question) else { continue }
            give(question, from: asker, to: answerer, at: now)
            updateSidebar()
        }
        for asker in workspaces where !asker.mayAsk.isEmpty {
            let kept: Set<String> = asker.isResident
                ? asker.mayAsk.filter { id in workspaces.contains { $0.id == id && $0.isResident && $0.profileID == asker.profileID } } : []
            guard kept != asker.mayAsk else { continue }
            asker.mayAsk = kept
            saveState()
        }
        return ended
    }

    /// A turn of `column` in `task` ended at `endedAt`: the turn a
    /// message started is over; one after the question it took, still
    /// unanswered, tells its asker so.
    func agentTurnEnded(in task: WorkspaceState, column: ColumnState, at endedAt: TimeInterval, failed: Bool = false) {
        if let turn = task.talkTurn, turn.agentUUID.map({ $0 == column.agentUUID }) ?? true, turn.startedAt < endedAt {
            // Sent on, it could ask other agents, which a turn an agent's message started may not.
            if failed, column.agentUUID.map({ isTalkTurn(of: task, agentUUID: $0) }) == true {
                note(.agentMessage, of: column, in: task)
                column.pty?.leaveCutTurnToUser()
            }
            task.talkTurn = nil
        }
        guard let asker = asker(answeredBy: task), let question = asker.asking, let went = question.wentAt, went < endedAt,
              question.wentTo.map({ $0 == column.agentUUID }) ?? true else { return }
        endQuestion(of: asker, failed ? .turnFailed : .noAnswer)
    }

    // MARK: The user's say

    static func withdrawQuestionTitle(to name: String) -> String { "Withdraw Question to “\(name)”" }
    static func stopLettingAskTitle(_ asker: String, _ answerer: String) -> String { "Stop Letting “\(asker)” Ask “\(answerer)”" }

    /// The card's Allow: this question goes, and the next ones from it to that agent.
    func allowQuestion(of asker: WorkspaceState) {
        guard var question = asker.asking, question.waitsForUser else { return }
        guard let answerer = workspaces.first(where: { $0.id == question.to }), Self.isAgent(answerer, of: asker.profileID) else {
            return endQuestion(of: asker, .gone)
        }
        if let other = otherAgentCLI(of: answerer, snapshot: ProcessSnapshot()) {
            return showToast("Nothing went: “\(Self.bannerName(of: answerer))” runs \(other.productName) now, and Nirux carries questions "
                + "between Claude Code, Codex and Antigravity agents.", tone: .error)
        }
        let now = Date().timeIntervalSince1970
        asker.mayAsk.insert(answerer.id)
        // Its 24 hours start again: the other's to answer.
        (question.waitsForUser, question.allowedAt) = (false, now)
        asker.asking = question
        // Busy, it goes once free (`settleTalks`).
        if isFree(answerer, for: question) { give(question, from: asker, to: answerer, at: now) }
        saveState()
        updateSidebar()
    }

    private func recordRecipient(of question: inout AgentQuestion, in task: WorkspaceState, snapshot: ProcessSnapshot) {
        let column = wakeTerminals(of: task, snapshot: snapshot).first ?? taskWorker(task, snapshot: snapshot)
        question.recipientUUID = column?.agentUUID
        question.recipientCLI = column?.runningOrDeferredAgent(snapshot: snapshot)?.wakeCLI
            ?? column.flatMap { lastCLI(of: $0, in: task) } ?? .claude
    }

    /// The ledger holds no Antigravity conversation: its terminal's last turn tells.
    func lastCLI(of column: ColumnState, in task: WorkspaceState) -> AgentWake.CLI? {
        let record = column.agentUUID.flatMap { previousSession(of: task, agentUUID: $0) }
        if let agyAt = column.lastAgyAt, agyAt > record?.lastActivityAt ?? 0 { return .agy }
        return record?.agent.wakeCLI
    }

    /// Consent can arrive after the recipient exits or changes CLI.
    private func give(
        _ question: AgentQuestion, from asker: WorkspaceState, to answerer: WorkspaceState, at now: TimeInterval
    ) {
        var question = question
        if question.recipientCLI == nil { recordRecipient(of: &question, in: answerer, snapshot: ProcessSnapshot()) }
        answerer.message = .talk(
            .question(question, from: asker.id), at: now + Self.listingLead,
            agentUUID: question.recipientUUID, cli: question.recipientCLI ?? .claude
        )
        // The minute's check may be far off.
        guard dailyPassTimer != nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.listingLead) { [weak self] in self?.checkAgentWakes() }
    }

    /// The card's Not Now: this question ends; the next one asks again.
    func declineQuestion(of asker: WorkspaceState) {
        guard asker.asking?.waitsForUser == true else { return }
        endQuestion(of: asker, .notAllowed)
    }

    func withdrawQuestion(of asker: WorkspaceState) {
        endQuestion(of: asker, .withdrawn)
    }

    /// `asker`'s next question to `answererID` waits for the user's Allow again.
    func stopLettingAsk(_ asker: WorkspaceState, answererID: String) {
        guard asker.mayAsk.remove(answererID) != nil else { return }
        saveState()
        updateSidebar()
        let names = (Self.bannerName(of: asker), workspaces.first { $0.id == answererID }.map(Self.bannerName) ?? "another agent")
        presentUndo("“\(names.0)” asks you before asking “\(names.1)”") { [weak self, weak asker] in
            guard let self else { return }
            guard let asker, asker.isResident, !asker.isClosing, self.workspaces.contains(where: { $0 === asker }),
                  self.workspaces.contains(where: { $0.id == answererID && $0.isResident }) else {
                return self.showToast(Self.nothingUndone(names.0))
            }
            asker.mayAsk.insert(answererID)
            self.saveState()
            self.updateSidebar()
        }
    }

    /// ⌘P's, for the kept agent in front.
    func talkPaletteActions(_ task: WorkspaceState) -> [PaletteAction] {
        let withdraw = task.asking.map { question in
            Self.agentPaletteAction(
                icon: .symbol("arrow.uturn.backward"), title: Self.withdrawQuestionTitle(to: self.answererName(of: question)),
                subtitle: "“\(Self.bannerName(of: task))” stops asking: \(question.subject)"
            ) { [weak self, weak task] in
                guard let self, let task else { return }
                self.withdrawQuestion(of: task)
            }
        }
        let stops = allowed(by: task).map { answerer in
            Self.agentPaletteAction(
                icon: .symbol("hand.raised"), title: Self.stopLettingAskTitle(Self.bannerName(of: task), Self.bannerName(of: answerer)),
                subtitle: "Its next question to “\(Self.bannerName(of: answerer))” waits for your Allow"
            ) { [weak self, weak task] in
                guard let self, let task else { return }
                self.stopLettingAsk(task, answererID: answerer.id)
            }
        }
        return [withdraw].compactMap { $0 } + stops
    }

    /// The asking agent's row: where its question stands, and the card
    /// while it waits for the user's first Allow.
    func talkRow(_ question: AgentQuestion, of asker: WorkspaceState, now: TimeInterval, snapshot: ProcessSnapshot) -> SidebarTalk {
        let answerer = workspaces.first { $0.id == question.to }
        let name = answerer.map(Self.bannerName) ?? question.toName
        let delivery = answerer.flatMap { answerer in
            answerer.message.flatMap { $0.talk?.question.id == question.id ? wakeState($0, of: answerer, now: now, snapshot: snapshot) : nil }
        }
        let consent = question.waitsForUser ? SidebarTalkConsent(
            questionID: question.id, asker: Self.bannerName(of: asker), answerer: name, subject: question.subject,
            fields: question.fields.isEmpty ? nil : AgentQuestion.words(question.fields)
        ) : nil
        return SidebarTalk(questionID: question.id, answerer: name, line: question.line(answerer: name, delivery: delivery), consent: consent)
    }

    /// The agents `asker` asks without the user's say.
    func allowed(by asker: WorkspaceState) -> [WorkspaceState] {
        agents(of: asker.profileID).filter { asker.mayAsk.contains($0.id) }
    }
}
