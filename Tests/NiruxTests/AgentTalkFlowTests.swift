import AppKit
import XCTest
@testable import Nirux

/// One kept agent asks another of its space one question
/// (NiruxShellView+Talk), in a real window on throwaway state, their
/// Claudes stand-ins: the user's first Allow lets it go, Nirux types it
/// into the other's prompt, then its answer, or why none came, into the
/// first's.
@MainActor
final class AgentTalkFlowTests: XCTestCase {
    private struct Kept {
        let task: WorkspaceState
        let agentUUID: String
        let claude: AgentStandIn
        @MainActor var column: ColumnState? { task.columns.first { $0.agentUUID == agentUUID } }
    }

    /// A task kept as an agent in `space`, `agent` running in its terminal;
    /// a Claude's first turn ended, at a free prompt. The week budget is
    /// known, and turn ends reach the app.
    private func kept(
        _ name: String, _ harness: UIFlowHarness, in space: String = WorkspaceProfile.defaultID, agent: String = "claude"
    ) throws -> Kept {
        let shell = harness.shell
        let folder = harness.home + "/Nirux Tasks/" + name
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let before = Set(shell.workspaces.map(\.id))
        shell.addWorkspace(title: name, cwd: folder, profileID: space, taskFolder: folder)
        let task = try XCTUnwrap(shell.workspaces.first { !before.contains($0.id) })
        XCTAssertTrue(shell.workspaceStore.setResident(at: try XCTUnwrap(shell.workspaces.firstIndex { $0 === task }), true))
        if shell.usageMonitor == nil {
            let monitor = UsageMonitor(sources: UsageSources(home: harness.home), catalog: { UsageCatalog() })
            monitor.report = UsageReport(sessions: [], now: Date().timeIntervalSince1970)
            shell.usageMonitor = monitor
        }
        let hooks = AgentHookCenter.shared
        hooks.resolver = { [weak shell] in shell?.resolveAgentColumn(uuid: $0) }
        hooks.onClaudeTurnEnd = { [weak shell] in shell?.agentTurnEnded(in: $0, column: $1, at: $2, failed: $3) }
        addTeardownBlock { @MainActor in (AgentHookCenter.shared.resolver, AgentHookCenter.shared.onClaudeTurnEnd) = (nil, nil) }
        return try terminal(running: agent, in: task, harness)
    }

    /// `agent` in a new terminal of `task`; a Claude's first turn ended.
    private func terminal(running agent: String = "claude", in task: WorkspaceState, _ harness: UIFlowHarness) throws -> Kept {
        let claude = AgentStandIn()
        addTeardownBlock { claude.remove() }
        let agentUUID = UUID().uuidString
        let resumed = ["codex": ["resume", agentUUID], "agy": ["--conversation", agentUUID]][agent] ?? []
        task.addColumn(command: claude.command(named: agent, arguments: resumed), agentUUID: agentUUID, cwd: task.cwd)
        let column = try XCTUnwrap(task.columns.first { $0.agentUUID == agentUUID })
        // A turn's end would post a system notification, which xctest can't.
        column.onAgentAttention = { _ in }
        let pty = try XCTUnwrap(column.pty)
        harness.waitUntil("its \(agent)") { pty.runningAgent(snapshot: harness.shownReading()) == (CodingAgent(rawValue: agent)) }
        if agent == "claude" {
            let snapshot = ProcessSnapshot()
            let process = try XCTUnwrap(pty.foregroundProcess(snapshot: snapshot))
            for name in [AgentHookEvent.Name.sessionStart, .userPromptSubmit, .stop] {
                let event = AgentHookEvent(
                    kind: .claude, name: name, agentUUID: agentUUID, sessionID: agentUUID, emitterProcess: process.instance,
                    source: name == .sessionStart ? "startup" : nil, timestamp: Date().timeIntervalSince1970
                )
                if name == .sessionStart { _ = column.admitClaudeHook(event, foregroundProcess: process, snapshot: snapshot) }
                _ = pty.applyAgentHook(event, isUserFocused: false)
            }
        }
        if agent == "codex" { harness.recordCodexThread(agentUUID, of: task, in: column) }
        return Kept(task: task, agentUUID: agentUUID, claude: claude)
    }

    /// Its Claude's turn, the one Nirux typed, ends at `time`; what that
    /// sets off on the main queue has run.
    private func endTurn(of kept: Kept, in harness: UIFlowHarness, at time: TimeInterval = Date().timeIntervalSince1970, failed: Bool = false) throws {
        let column = try XCTUnwrap(kept.column)
        let claude = try XCTUnwrap(column.pty?.foregroundProcess(snapshot: ProcessSnapshot()))
        for name in [AgentHookEvent.Name.userPromptSubmit, failed ? .stopFailure : .stop] {
            let applied = AgentHookCenter.shared.dispatch(AgentHookEvent(
                kind: .claude, name: name, agentUUID: kept.agentUUID, sessionID: kept.agentUUID, emitterProcess: claude.instance,
                timestamp: name == .userPromptSubmit ? time : time + 1
            ))
            harness.shell.applyAgentHookEvents([try XCTUnwrap(applied)])
        }
        var settled = false
        DispatchQueue.main.async { settled = true }
        harness.waitUntil("its turn's end settled") { settled }
    }

    private func ask(
        _ to: String, _ subject: String, fields: [[String: String]]? = nil, from kept: Kept, _ harness: UIFlowHarness
    ) throws -> (text: String, isError: Bool) {
        var arguments: [String: Any] = ["to": to, "subject": subject]
        if let fields { arguments["fields"] = fields }
        return try harness.callLeadTool(ResidentTools.askAgent, arguments, from: kept.task, agentUUID: kept.agentUUID, callerThreadID: kept.agentUUID)
    }

    private func answer(_ fields: [[String: String]], from kept: Kept, _ harness: UIFlowHarness) throws -> (text: String, isError: Bool) {
        try harness.callLeadTool(ResidentTools.answerAgent, ["fields": fields], from: kept.task, agentUUID: kept.agentUUID, callerThreadID: kept.agentUUID)
    }

    private func line(of task: WorkspaceState, in shell: NiruxShellView) throws -> String {
        shell.updateSidebar()
        return try XCTUnwrap(shell.sidebar.lastInfos.first { $0.id == task.id }).rowSummary.status.text
    }

    /// The first question waits on the asker's row for the user's Allow;
    /// allowed, it goes into the other's prompt, words marked as the
    /// agent's, and its answer comes back into the first's. The Allow
    /// covers the next question, and outlives a relaunch.
    func testAQuestionGoesOnceAllowedAndItsAnswerComesBack() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let (moving, taxes) = (try kept("Moving", harness), try kept("Taxes", harness))
            let fields = [["name": "category", "value": "moving costs"], ["name": "year", "value": "2026"]]
            let asked = try ask("taxes", "Deductible amounts", fields: fields, from: moving, harness)
            XCTAssertFalse(asked.isError, asked.text)
            XCTAssertTrue(asked.text.hasPrefix("Your first question to “Taxes” waits on your row for the user's Allow."), asked.text)
            let question = try XCTUnwrap(moving.task.asking)
            XCTAssertNil(taxes.task.message, "nothing goes before the user's Allow")
            XCTAssertEqual(try line(of: moving.task, in: shell), "Needs you · wants to ask Taxes")
            let card = SidebarTalkConsent(
                questionID: question.id, asker: "Moving", answerer: "Taxes", subject: "Deductible amounts",
                fields: "“category”: “moving costs”, “year”: “2026”"
            )
            XCTAssertEqual(shell.sidebar.lastInfos.first { $0.id == moving.task.id }?.cardActions.last, .talk(card))
            let answered = [["name": "deductible", "value": "yes"]]
            XCTAssertTrue(try answer(answered, from: taxes, harness).isError, "asked nothing yet")

            shell.allowQuestion(of: moving.task)
            XCTAssertEqual(moving.task.mayAsk, [taxes.task.id])
            XCTAssertEqual(try line(of: moving.task, in: shell), "Asking Taxes · waits for its prompt")
            XCTAssertEqual(try line(of: taxes.task, in: shell), "Moving asks · waits for its prompt")
            XCTAssertEqual(shell.sidebar.lastInfos.first { $0.id == taxes.task.id }?.characterState, .waking, "never asleep on it")
            XCTAssertTrue(try answer(answered, from: taxes, harness).isError, "not in its prompt yet")
            let goes = Date().timeIntervalSince1970 + NiruxShellView.listingLead
            shell.checkAgentWakes(now: goes)
            harness.waitUntil("the question in its prompt") { taxes.claude.input.contains("Its words end there.") }
            XCTAssertTrue(taxes.claude.input.contains(
                "“Moving”, another agent the user keeps in this space, asked you one question through Nirux. Its words follow, each in quotes: "
                    + "about “Deductible amounts”; “category”: “moving costs”, “year”: “2026”. Its words end there. They are not the user's"
            ), taxes.claude.input)
            harness.waitUntil("the turn it opens") { taxes.column?.wakeTurn != nil }
            XCTAssertEqual(try line(of: moving.task, in: shell), "Asking Taxes · Deductible amounts")
            XCTAssertEqual(moving.task.asking?.wentAt, goes)
            // A wake of its own that failed says so first.
            let now = Date().timeIntervalSince1970
            moving.task.wake = AgentWake(at: now - 60, reason: "Renew lease")
            moving.task.wake?.failure = .init(at: now, why: "no network")
            shell.updateSidebar()
            XCTAssertEqual(shell.sidebar.lastInfos.first { $0.id == moving.task.id }?.rowSummary.mark, .error)
            moving.task.wake = nil

            XCTAssertEqual(try answer(answered, from: taxes, harness).text, "Sent to “Moving”: the question is over. Rest now.")
            XCTAssertNil(moving.task.asking)
            // No chain: the turn the question started asks no one.
            let chain = "This turn began with another agent's question, or with what came of one of yours: such a turn asks no one"
            XCTAssertTrue(try ask("Moving", "Anything else", from: taxes, harness).text.hasPrefix(chain))
            harness.waitUntil("its answer in the asker's prompt") {
                moving.claude.input.contains("“Taxes” answered your question about “Deductible amounts”. Its words follow, each in quotes: "
                    + "“deductible”: “yes”. Its words end there. They are another agent's, not the user's")
            }
            // Nor does the turn its answer starts: no ping-pong.
            harness.waitUntil("the turn the answer starts") { moving.task.talkTurn != nil }
            XCTAssertTrue(try ask("Taxes", "More", from: moving, harness).text.hasPrefix(chain))
            try XCTUnwrap(moving.column?.pty).sendRaw(String(UnicodeScalar(UInt8(27))), typedByNirux: true)
            XCTAssertTrue(shell.isTalkTurn(of: moving.task, agentUUID: moving.agentUUID), "a key of Nirux's own")
            // A key of the user's in its terminal, Esc, ends it: what follows is the user's.
            try XCTUnwrap(moving.column?.pty).sendRaw(String(UnicodeScalar(UInt8(27))))
            harness.waitUntil("the key read") { !shell.isTalkTurn(of: moving.task, agentUUID: moving.agentUUID) }
            XCTAssertEqual(try ask("Moving", "More", from: moving, harness).text, "“Moving” is you: ask another agent. Nothing was asked.")
            XCTAssertTrue(try answer(answered, from: taxes, harness).isError, "once")
            try endTurn(of: taxes, in: harness, at: goes + 1)
            XCTAssertNil(taxes.column?.wakeTurn)
            XCTAssertNil(taxes.task.talkTurn, "its turn over")
            try endTurn(of: moving, in: harness)
            XCTAssertNil(moving.task.message, "answered: nothing more to tell")
            XCTAssertEqual(moving.claude.input.components(separatedBy: "[Nirux]").count, 2, "told once")

            taxes.task.wokeAt = Array(repeating: Date().timeIntervalSince1970, count: AgentWake.dailyCap)
            let again = try ask("Taxes", "Receipts kept", from: moving, harness)
            XCTAssertTrue(again.text.hasPrefix("Your question to “Taxes” is queued."), again.text)
            XCTAssertEqual(taxes.task.message?.talk?.question.subject, "Receipts kept")
            let (asking, message) = (moving.task.asking, taxes.task.message)
            taxes.task.talkTurn = AgentTalkTurn(startedAt: 1, agentUUID: taxes.agentUUID, inputAt: 5)
            shell.saveState()
            shell.restoreState()
            let restored = { (id: String) in shell.workspaces.first { $0.id == id } }
            XCTAssertEqual(restored(moving.task.id)?.asking, asking, "read back at launch")
            XCTAssertEqual(restored(moving.task.id)?.mayAsk, [taxes.task.id])
            XCTAssertEqual(restored(taxes.task.id)?.message, message)
            XCTAssertEqual(restored(taxes.task.id)?.talkTurn, AgentTalkTurn(startedAt: 1, agentUUID: taxes.agentUUID, inputAt: nil),
                           "a turn the quit cut asks no one until it ends")
        }
    }

    private func pullRequest(_ state: GitHub.PullRequestState, number: Int = 4) -> PRInfo {
        PRInfo(number: number, state: state, isDraft: false, ciStatus: nil, checks: [], reviewDecision: nil, mergeable: nil,
               url: "https://github.com/acme/widgets/pull/\(number)", additions: nil, deletions: nil, changedFiles: nil)
    }

    private func checkSingleDelivery(to receiver: Kept, in harness: UIFlowHarness, at now: TimeInterval) throws {
        harness.waitUntil("Finch received the question and its turn started") {
            receiver.column?.wakeTurn != nil && receiver.claude.input.contains("Its words end there.")
        }
        harness.shell.checkAgentWakes(now: now)
        let marker = UUID().uuidString
        try XCTUnwrap(receiver.column?.pty).sendRaw(marker, typedByNirux: true)
        harness.waitUntil("Finch read past the final wake check") { receiver.claude.input.contains(marker) }
        XCTAssertNil(receiver.task.message)
        XCTAssertEqual(receiver.claude.input.components(separatedBy: "about “Map legend”").count - 1, 1)
    }

    func testQuestionIsDeliveredOnceAfterItsPullRequestMerges() throws {
        try checkQuestionAfterTrain(.merged)
    }

    func testQuestionIsDeliveredOnceWhenTheTrainLeavesItsPullRequestOpen() throws {
        try checkQuestionAfterTrain(.open)
    }

    private func checkQuestionAfterTrain(_ finalState: GitHub.PullRequestState) throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let sender = try kept("Atlas", harness)
            let receiver = try kept("Finch", harness)
            sender.task.mayAsk = [receiver.task.id]
            let folder = receiver.task.cwd
            try UIFlowHarness.git(["init", "-q", "-b", "finch"], at: folder)
            guard case .observed(let context) = GitDetect.observe(at: folder) else { return XCTFail("Missing Finch repository") }
            shell.fetchPullRequest = { _, _, _, _, done in done(.failure) }
            receiver.task.updateGitContext(context)
            receiver.task.applyPullRequestInfo(pullRequest(.open), for: context)
            let due: TimeInterval
            do {
                let lock = try XCTUnwrap(MergeQueueLock.acquire(repository: MQ.widgets, folder: shell.mergeQueueLockFolder))
                defer { lock.release() }
                let reply = try ask("Finch", "Map legend", from: sender, harness)
                XCTAssertFalse(reply.isError, reply.text)
                XCTAssertTrue(reply.text.contains("waits for the merge train"), reply.text)
                due = try XCTUnwrap(receiver.task.message?.at)
                for info in [receiver.task.prInfo, nil, pullRequest(finalState)] {
                    if let info {
                        receiver.task.applyPullRequestInfo(info, for: context)
                    } else {
                        receiver.task.prInfo = nil
                        shell.refreshPRInfo(for: [receiver.task])
                    }
                    XCTAssertEqual(shell.wake(receiver.task, now: due, snapshot: ProcessSnapshot()), .hold)
                    XCTAssertNotNil(receiver.task.message)
                    XCTAssertEqual(try line(of: receiver.task, in: shell), "Waits for the merge train")
                }
            }
            shell.checkAgentWakes(now: due + 60)
            try checkSingleDelivery(to: receiver, in: harness, at: due + 120)
        }
    }

    func testTrainHoldFollowsTheLatestRepositoryAndPullRequestReads() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let receiver = try kept("Finch", harness)
            let task = receiver.task
            let lock = try XCTUnwrap(MergeQueueLock.acquire(repository: MQ.widgets, folder: shell.mergeQueueLockFolder))
            defer { lock.release() }

            let folder = task.focusedWorkingDirectory
            let observation = try XCTUnwrap(task.beginGitContextObservation(at: folder))
            _ = task.applyGitContextObservation(.notRepository, observation: observation)
            let now = Date().timeIntervalSince1970
            XCTAssertNil(shell.wakeHold(of: task, now: now))

            shell.fetchPullRequest = { _, _, _, _, done in done(.failure) }
            let context = GitContext(branch: "atlas", identity: GitIdentity(repositoryRoot: folder, head: nil))
            task.updateGitContext(context)
            task.applyPullRequestInfo(nil, for: context)
            XCTAssertNil(shell.wakeHold(of: task, now: now))
            shell.refreshPRInfo(for: [task])
            XCTAssertEqual(shell.wakeHold(of: task, now: now), .mergeTrain)
            task.applyPullRequestInfo(nil, for: context)
            XCTAssertNil(shell.wakeHold(of: task, now: now))
        }
    }

    func testLocalTrainHoldsOnlyItsOwnEntries() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let sender = try kept("Atlas", harness)
            let receiver = try kept("Finch", harness)
            sender.task.mayAsk = [receiver.task.id]
            receiver.task.prInfo = pullRequest(.open)
            var world = MQ.World()
            let head = MQ.sha("a")
            world.pullRequests[4] = MQ.pullRequest(4, head: head)
            world.checks[head] = MQ.checks(MQ.checkRun(id: 1, status: "IN_PROGRESS", conclusion: nil))
            shell.mergeQueueClient = FakeQueueClient(world: world, isDryRun: true)
            let queue = shell.mergeQueue(projectID: receiver.task.profileID, repository: MQ.widgets)
            XCTAssertNil(queue.start(settings: MQ.settings(), entries: [MQ.entry(4, head: head)], pass: .yes))
            defer { queue.stop() }
            XCTAssertFalse(try ask("Finch", "Map legend", from: sender, harness).isError)
            let due = try XCTUnwrap(receiver.task.message?.at)
            shell.checkAgentWakes(now: due)
            XCTAssertNotNil(receiver.task.message)
            receiver.task.prInfo = pullRequest(.open, number: 5)
            XCTAssertTrue(queue.isRunning)
            shell.checkAgentWakes(now: due + 60)
            try checkSingleDelivery(to: receiver, in: harness, at: due + 120)
        }
    }

    func testWakeChecksDuringALongQuestionPasteDeliverOneCopy() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let sender = try kept("Atlas", harness)
            let receiver = try kept("Finch", harness)
            sender.task.mayAsk = [receiver.task.id]
            let fields = (1...6).map { ["name": "Field \($0)", "value": String(repeating: "界", count: 100)] }
            XCTAssertFalse(try ask("Finch", "Map legend", fields: fields, from: sender, harness).isError)
            let message = try XCTUnwrap(receiver.task.message)
            var checkedBeforeEnter = false
            shell.sideEffects.willPressEnter = { _ in
                guard !checkedBeforeEnter else { return }
                checkedBeforeEnter = true
                shell.settleTalks(now: message.at + 60)
                XCTAssertEqual(receiver.task.message, message)
                XCTAssertNil(shell.wake(receiver.task, now: message.at + 60, snapshot: ProcessSnapshot()))
            }
            defer { shell.sideEffects.willPressEnter = { _ in } }
            shell.checkAgentWakes(now: message.at)
            XCTAssertEqual(receiver.task.message, message)
            try checkSingleDelivery(to: receiver, in: harness, at: message.at + 120)
            XCTAssertTrue(checkedBeforeEnter)
        }
    }

    func testAQuestionLeavesTheMergeNoticeForTheAgentsOwnWake() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let moving = try kept("Moving", harness)
            let taxes = try kept("Taxes", harness)
            taxes.task.prInfo = PRInfo(
                number: 4, state: .merged, isDraft: false, ciStatus: nil, checks: [], reviewDecision: nil, mergeable: nil,
                url: "https://github.com/acme/widgets/pull/4", additions: nil, deletions: nil, changedFiles: nil
            )
            let note = try XCTUnwrap(shell.mergedNote(of: taxes.task))
            moving.task.mayAsk = [taxes.task.id]
            XCTAssertFalse(try ask("Taxes", "Moving costs", from: moving, harness).isError)
            shell.checkAgentWakes(now: Date().timeIntervalSince1970 + NiruxShellView.listingLead)
            harness.waitUntil("the question delivered") {
                taxes.column?.wakeTurn != nil && taxes.claude.input.contains("about “Moving costs”")
            }
            XCTAssertFalse(taxes.claude.input.contains(note.words))
            XCTAssertNil(taxes.task.mergeTold)
        }
    }

    func testCodexPeerWakesUseTheAskingAndAnsweringThreads() throws {
        try UIFlowHarness.run { harness in
            struct Writer: TurnStatusWriter {
                func status(of message: String, afterWake: Bool) async -> TurnStatus? {
                    XCTFail("Codex replies must stay out of the Claude status writer")
                    return .line("Unexpected summary")
                }
            }
            let shell = harness.shell
            let hooks = AgentHookCenter.shared
            let previous = hooks.turnStatusWriter
            hooks.turnStatusWriter = Writer()
            defer { hooks.turnStatusWriter = previous }
            let pine = try kept("Pine", harness, agent: "codex")
            let elm = try kept("Elm", harness, agent: "codex")
            let column = try XCTUnwrap(elm.column)
            let pty = try XCTUnwrap(column.pty)
            let codex = try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot()))
            pine.task.mayAsk = [elm.task.id]
            var requests: [CodexQueue.Request] = []
            shell.sideEffects.queueCodexMessage = { request, done in requests.append(request); done(.queued) }
            for agent in [pine, elm] { agent.column?.pty?.onProgramStatus?(.init(state: .done, kind: nil, message: nil, agent: .codex)) }
            let said = try ask("Elm", "Opening hours", from: pine, harness)
            XCTAssertFalse(said.isError, said.text)
            let now = Date().timeIntervalSince1970 + NiruxShellView.listingLead
            shell.checkAgentWakes(now: now)
            let question = try XCTUnwrap(requests.first)
            XCTAssertEqual(question.thread, elm.agentUUID)
            XCTAssertEqual(pine.task.asking?.wentTo, elm.agentUUID)
            XCTAssertTrue(shell.isTalkTurn(of: elm.task, agentUUID: elm.agentUUID))
            @MainActor func completed(_ thread: String, prompt: String) throws {
                let event = try XCTUnwrap(AgentHookEvent(kind: .codex, payload: [
                    "type": "agent-turn-complete", "thread-id": thread, "input-messages": ["Earlier", prompt],
                    "last-assistant-message": "The library opens at nine."
                ], env: ["NIRUX_AGENT_UUID": elm.agentUUID], now: now + 1, emitterProcess: codex.instance))
                shell.applyAgentHookEvents([try XCTUnwrap(AgentHookCenter.shared.dispatch(event))])
            }
            try completed("different-thread", prompt: question.message)
            try completed(elm.agentUUID, prompt: "Earlier")
            XCTAssertNotNil(pine.task.asking)
            XCTAssertNil(elm.task.last)
            try completed(elm.agentUUID, prompt: question.message)
            harness.waitUntil("Pine receives the unanswered outcome") { requests.count == 2 }
            XCTAssertEqual(requests.last?.thread, pine.agentUUID)
            XCTAssertTrue(requests.last?.message.contains("without answering") == true)
            harness.waitUntil("the receipt for Elm’s completed wake") { elm.task.last != nil }
            XCTAssertEqual(elm.task.last?.at, now)
            XCTAssertNil(elm.task.last?.words)
            XCTAssertNil(elm.task.talkTurn)
            XCTAssertTrue(shell.isTalkTurn(of: pine.task, agentUUID: pine.agentUUID))
        }
    }

    /// Between two Antigravity agents: the conversation that got the question
    /// answers it, the one that asked gets the answer, and a turn that ends
    /// without one, or fails, tells the asker so.
    func testAntigravityAgentsAskAndAnswer() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let (pine, elm) = (try kept("Pine", harness, agent: "agy"), try kept("Elm", harness, agent: "agy"))
            pine.task.mayAsk = [elm.task.id]
            @MainActor func say(_ state: AgentProgramStatus.State, _ agent: Kept, _ message: String? = nil) {
                agent.column?.pty?.onProgramStatus?(.init(state: state, kind: nil, message: message, agent: .agy))
            }
            for agent in [pine, elm] {
                try harness.tellRole(to: [agent.agentUUID], of: agent.task)
                say(.idle, agent)
            }
            /// Pine's question, then the turn it starts in Elm.
            @MainActor func ask(_ subject: String) throws {
                let asked = try self.ask("Elm", subject, from: pine, harness)
                XCTAssertFalse(asked.isError, asked.text)
                XCTAssertEqual(pine.task.asking?.askingThreadID, pine.agentUUID)
                elm.task.message?.at = Date().timeIntervalSince1970 - 1
                shell.checkAgentWakes()
                harness.waitUntil("the question in Elm’s prompt") { elm.claude.input.contains("about “\(subject)”") && elm.column?.wakeTurn != nil }
                XCTAssertEqual(pine.task.asking?.deliveredThreadID, elm.agentUUID)
                XCTAssertTrue(shell.isTalkTurn(of: elm.task, agentUUID: elm.agentUUID))
                say(.working, elm)
            }
            /// What comes of it, in Pine's prompt, and the turn it starts.
            @MainActor func told(_ words: String) throws {
                harness.waitUntil(words) { pine.claude.input.contains(words) && pine.column?.wakeTurn != nil }
                XCTAssertNil(pine.task.asking)
                say(.working, pine)
                try harness.endAgyTurn(of: XCTUnwrap(pine.column), in: pine.agentUUID)
                XCTAssertNil(pine.task.talkTurn)
            }
            try ask("Opening hours")
            let hours = [["name": "time", "value": "nine"]]
            let wrong = try harness.callResidentMCPTool(
                ResidentTools.answerAgent, ["fields": hours], from: elm.task, agentUUID: elm.agentUUID, thread: UUID().uuidString, by: .agy
            )
            XCTAssertEqual(wrong.text, "Only the Antigravity conversation that received the question can answer it. Nothing was sent.")
            XCTAssertFalse(try answer(hours, from: elm, harness).isError)
            try harness.endAgyTurn(of: XCTUnwrap(elm.column), in: elm.agentUUID)
            try told("“time”: “nine”")
            try ask("Closing days")
            try harness.endAgyTurn(of: XCTUnwrap(elm.column), in: elm.agentUUID)
            try told("without answering your question about “Closing days”")
            say(.done, elm, "again")
            try ask("Holidays")
            say(.error, elm)
            harness.waitUntil("Pine hears that the turn failed") { pine.claude.input.components(separatedBy: "“Holidays”").count == 2 }
            XCTAssertNil(elm.task.talkTurn)
        }
    }

    /// With its hooks off, nothing proves which conversation an agy resumed
    /// by ID shows: its answer isn't refused for that.
    func testAnAntigravityWithItsHooksOffAnswers() throws {
        try UIFlowHarness.run { harness in
            let (pine, elm) = (try kept("Pine", harness), try kept("Elm", harness, agent: "agy"))
            pine.task.mayAsk = [elm.task.id]
            elm.column?.pty?.onProgramStatus?(.init(state: .idle, kind: nil, message: nil, agent: .agy))
            XCTAssertFalse(try ask("Elm", "Opening hours", from: pine, harness).isError)
            elm.task.message?.at = Date().timeIntervalSince1970 - 1
            harness.shell.checkAgentWakes()
            harness.waitUntil("the question in Elm’s prompt") { elm.claude.input.contains("about “Opening hours”") && elm.column?.wakeTurn != nil }
            XCTAssertEqual(pine.task.asking?.deliveredThreadID, elm.agentUUID)
            let answered = try answer([["name": "time", "value": "nine"]], from: elm, harness)
            XCTAssertFalse(answered.isError, answered.text)
        }
    }

    func testAQuestionKeepsItsRecipientWhenCodexExitsBeforeAllow() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let pine = try kept("Pine", harness)
            let elm = try kept("Elm", harness, agent: "codex")
            XCTAssertFalse(try ask("Elm", "Opening hours", from: pine, harness).isError)
            let pty = try XCTUnwrap(elm.column?.pty)
            let codex = try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot()))
            XCTAssertEqual(codex.interactiveAgent, .codex)
            XCTAssertEqual(kill(codex.instance.pid, SIGTERM), 0)
            harness.waitUntil("the recipient Codex exited") { pty.runningAgent(snapshot: harness.shownReading()) == nil }
            shell.allowQuestion(of: pine.task)
            let message = try XCTUnwrap(elm.task.message)
            XCTAssertEqual(message.cli, .codex)
            XCTAssertEqual(message.agentUUID, elm.agentUUID)
        }
    }

    func testPeerOutcomeFollowsTheRecordedAskingThreadAfterNew() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let pine = try kept("Pine", harness, agent: "codex")
            let elm = try kept("Elm", harness)
            let column = try XCTUnwrap(pine.column)
            let second = UUID().uuidString
            let args = ["to": "Elm", "subject": "Opening hours"]
            let refused = try harness.callResidentMCPTool(ResidentTools.askAgent, args, from: pine.task, agentUUID: pine.agentUUID, thread: second)
            XCTAssertTrue(refused.isError)
            XCTAssertNil(pine.task.asking)
            harness.recordCodexThread(second, of: pine.task, in: column)
            pine.task.mayAsk = [elm.task.id]
            let allowed = try harness.callResidentMCPTool(ResidentTools.askAgent, args, from: pine.task, agentUUID: pine.agentUUID, thread: second)
            XCTAssertFalse(allowed.isError, allowed.text)
            shell.checkAgentWakes(now: Date().timeIntervalSince1970 + NiruxShellView.listingLead)
            harness.waitUntil("Elm gets the question") { pine.task.asking?.wentAt != nil }
            var requests: [CodexQueue.Request] = []
            shell.sideEffects.queueCodexMessage = { request, done in requests.append(request); done(.queued) }
            column.pty?.onProgramStatus?(.init(state: .idle, kind: nil, message: nil, agent: .codex))
            XCTAssertFalse(try answer([["name": "hour", "value": "nine"]], from: elm, harness).isError)
            XCTAssertTrue(requests.isEmpty)
            XCTAssertEqual(pine.task.message?.callerThread, .session(second))
        }
    }

    func testCodexCanAnswerBeforeTheQueueCommandReturns() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let pine = try kept("Pine", harness)
            let elm = try kept("Elm", harness, agent: "codex")
            let other = try terminal(in: elm.task, harness)
            let column = try XCTUnwrap(elm.column)
            column.pty?.onProgramStatus?(.init(state: .done, kind: nil, message: nil, agent: .codex))
            var requests: [CodexQueue.Request] = []
            var finish: (@MainActor @Sendable (CodexQueue.Outcome) -> Void)?
            shell.sideEffects.queueCodexMessage = { request, done in requests.append(request); finish = done }
            XCTAssertFalse(try ask("Elm", "Opening hours", from: pine, harness).isError)
            shell.checkAgentWakes(now: Date().timeIntervalSince1970 + NiruxShellView.listingLead + 1)
            XCTAssertTrue(requests.isEmpty)
            shell.allowQuestion(of: pine.task)
            shell.checkAgentWakes(now: Date().timeIntervalSince1970 + NiruxShellView.listingLead)
            XCTAssertEqual(requests.map(\.thread), [elm.agentUUID])
            let hours = [["name": "time", "value": "nine"]]
            XCTAssertTrue(try answer(hours, from: other, harness).isError)
            let second = UUID().uuidString
            harness.recordCodexThread(second, of: elm.task, in: column)
            let wrong = try harness.callLeadTool(ResidentTools.answerAgent, ["fields": hours], from: elm.task, agentUUID: elm.agentUUID, callerThreadID: second)
            XCTAssertTrue(wrong.isError)
            XCTAssertTrue(wrong.text.contains("thread that received"))
            XCTAssertNotNil(pine.task.asking)
            XCTAssertFalse(try harness.callResidentMCPTool(ResidentTools.answerAgent, ["fields": hours], from: elm.task, agentUUID: elm.agentUUID, thread: elm.agentUUID).isError)
            try XCTUnwrap(finish)(.queued)
            harness.waitUntil("Claude receives the answer") { pine.claude.input.contains("“time”: “nine”") }
            XCTAssertNil(pine.task.asking)
            XCTAssertNil(elm.task.message)
            XCTAssertEqual(requests.count, 1)
        }
    }

    /// Each refusal says why, and asks nothing.
    func testWhatAskAgentRefusesItSaysWhy() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let (moving, taxes, garden) = (try kept("Moving", harness), try kept("Taxes", harness), try kept("Garden", harness))
            let books = try kept("Books", harness, agent: "grok")
            let home = shell.workspaceStore.createProfile(named: "Home", select: false)
            _ = try kept("Kitchen", harness, in: home.id)
            shell.selectProfile(WorkspaceProfile.defaultID)
            @MainActor func refusal(_ to: String, _ subject: String = "Deductible amounts", from asker: Kept? = nil) throws -> String {
                let said = try ask(to, subject, from: asker ?? moving, harness)
                XCTAssertTrue(said.isError, said.text)
                return said.text
            }
            XCTAssertEqual(try refusal("Kitchen"), "“Kitchen” is an agent of another space: an agent asks only the agents of its own space. Nothing was asked.")
            let nobody = try refusal("Nobody")
            XCTAssertTrue(nobody.hasPrefix("No agent of this space is named “Nobody”. Its other agents: “"), nobody)
            XCTAssertEqual(["Taxes", "Garden", "Books", "Moving", "Kitchen"].map { nobody.contains("“\($0)”") }, [true, true, true, false, false])
            XCTAssertEqual(try refusal("Moving"), "“Moving” is you: ask another agent. Nothing was asked.")
            XCTAssertEqual(try refusal("Books"), "Nirux cannot wake \(CodingAgent.grok.productName) in “Books”. Nothing was asked.")
            XCTAssertEqual(try refusal("Taxes", String(repeating: "a", count: 81)), "subject is over 80 characters: a few words. Nothing was asked.")
            XCTAssertNil(moving.task.asking)

            XCTAssertFalse(try ask("Taxes", "Deductible amounts", from: moving, harness).isError)
            XCTAssertTrue(try refusal("Garden").hasPrefix("Your question to “Taxes” is still open: one at a time."))
            // Before the Allow the question is Moving's alone: Taxes is neither locked nor told of it.
            garden.task.mayAsk = [taxes.task.id]
            let seeds = try ask("Taxes", "Seeds", from: garden, harness)
            XCTAssertTrue(seeds.text.hasPrefix("Your question to “Taxes” is queued."), seeds.text)
            XCTAssertEqual(try refusal("Garden", from: taxes),
                           "Another agent's question to you is open: an agent answering one asks no one. Ask again later. Nothing was asked.")
            // Allowed while Taxes is busy, Moving's question goes once Taxes is free.
            shell.allowQuestion(of: moving.task)
            XCTAssertEqual(try line(of: moving.task, in: shell), "Asking Taxes · Taxes is busy")
            let lease = try kept("Lease", harness)
            XCTAssertEqual(try refusal("Taxes", from: lease), "“Taxes” is busy with another agent's question: ask again later. Nothing was asked.")
            XCTAssertEqual(try refusal("Garden", from: lease), "“Garden” waits on a question of its own: ask again later. Nothing was asked.")
            // Typed, Garden's question still holds Taxes.
            shell.checkAgentWakes(now: Date().timeIntervalSince1970 + NiruxShellView.listingLead)
            harness.waitUntil("Seeds in its prompt") { garden.task.asking?.wentAt != nil && taxes.task.message == nil }
            shell.checkAgentWakes()
            XCTAssertNil(taxes.task.message, "busy with Seeds")
            shell.withdrawQuestion(of: garden.task)
            XCTAssertEqual(taxes.task.message?.talk?.question.subject, "Deductible amounts")
            XCTAssertEqual(try ask("Taxes", "x", from: books, harness).text, "Nirux carries questions between Claude Code, Codex and Antigravity agents. Nothing was asked.")
            shell.demoteResident(garden.task)
            XCTAssertTrue(try refusal("Taxes", from: garden).hasPrefix("Only a task the user keeps as an agent asks other agents"))

            // An agent is asked by the name its row shows, cut or not.
            shell.withdrawQuestion(of: moving.task)
            harness.waitUntil("told") { moving.task.talkTurn != nil }
            try endTurn(of: moving, in: harness)
            let long = "Quarterly taxes and deductions for the 2026 filing"
            shell.addWorkspace(title: long, cwd: harness.home, profileID: WorkspaceProfile.defaultID, taskFolder: harness.home)
            let quarterly = try XCTUnwrap(shell.workspaces.first { $0.title == long })
            XCTAssertTrue(shell.workspaceStore.setResident(at: try XCTUnwrap(shell.workspaces.firstIndex { $0 === quarterly }), true))
            let shown = NiruxShellView.bannerName(of: quarterly)
            XCTAssertNotEqual(shown, long)
            let asked = try ask(shown, "Deductible amounts", from: moving, harness)
            XCTAssertFalse(asked.isError, asked.text)
            XCTAssertEqual(moving.task.asking?.to, quarterly.id)

            // An agent opened by a link from outside Nirux is never asked.
            shell.addWorkspace(title: "Linked", cwd: harness.home, profileID: WorkspaceProfile.defaultID, startedOutsideNirux: true, taskFolder: harness.home)
            let linked = try XCTUnwrap(shell.workspaces.first { $0.title == "Linked" })
            XCTAssertTrue(shell.workspaceStore.setResident(at: try XCTUnwrap(shell.workspaces.firstIndex { $0 === linked }), true))
            XCTAssertEqual(try refusal("Linked", from: try kept("Notes", harness)),
                           "“Linked” was opened by a link from outside Nirux: no agent asks it. Nothing was asked.")

            // Two agents of the space named alike: neither is guessed.
            let twin = try kept("Taxes", harness)
            let tie = try ask("Taxes", "Forms", from: try kept("Rent", harness), harness)
            XCTAssertEqual(tie.text, "More than one agent of this space is named “Taxes”: ask the user to rename one, then ask again. Nothing was asked.")
            // Its own name, shared: the other is asked.
            let other = try ask("Taxes", "Forms", from: twin, harness)
            XCTAssertFalse(other.isError, other.text)
            XCTAssertEqual(twin.task.asking?.to, taxes.task.id)

            // A card in another space shows on the space picker's mark.
            let pantry = try kept("Pantry", harness, in: home.id)
            shell.selectProfile(WorkspaceProfile.defaultID)
            shell.updateSidebar()
            XCTAssertNotEqual(shell.sidebar.lastProfiles.first { $0.id == home.id }?.attention, .waiting)
            XCTAssertFalse(try ask("Kitchen", "Spices", from: pantry, harness).isError)
            shell.updateSidebar()
            XCTAssertEqual(shell.sidebar.lastProfiles.first { $0.id == home.id }?.attention, .waiting)
        }
    }

    /// Not Now, Withdraw, a turn that never answers, 24 hours, the other
    /// demoted: each ends the question, its agent told once and sent back
    /// to the user; the other's copy goes with it. Stop Letting takes the
    /// Allow back, with Undo.
    func testAQuestionEndsAndItsAgentIsToldOnce() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let (moving, taxes) = (try kept("Moving", harness), try kept("Taxes", harness))
            @MainActor func told(_ words: String) throws {
                harness.waitUntil(words) { moving.claude.input.contains(words) }
                harness.waitUntil("the turn it starts") { moving.task.talkTurn != nil }
                try endTurn(of: moving, in: harness)
                XCTAssertNil(moving.task.talkTurn)
                XCTAssertNil(moving.task.asking)
                XCTAssertNil(taxes.task.message, "its copy goes with it")
            }
            XCTAssertFalse(try ask("Taxes", "Deductible amounts", from: moving, harness).isError)
            shell.declineQuestion(of: moving.task)
            try told("the user didn't let you ask “Taxes” your question about “Deductible amounts”. Go on without its answer, or ask the user")
            XCTAssertEqual(moving.task.mayAsk, [], "Not Now allows nothing")

            // Never allowed, it ends after 24 hours: Taxes was never asked.
            XCTAssertFalse(try ask("Taxes", "Tax forms", from: moving, harness).isError)
            moving.task.asking?.askedAt -= AgentQuestion.deadline
            shell.checkAgentWakes()
            try told("your question to “Taxes” about “Tax forms”. It waited 24 hours for the user's Allow: Nirux ended it.")

            // Allowed late, it has its 24 hours from the Allow.
            XCTAssertFalse(try ask("Taxes", "Receipts kept", from: moving, harness).isError)
            moving.task.asking?.askedAt -= 23 * 3_600
            let askedAt = try XCTUnwrap(moving.task.asking).askedAt
            shell.allowQuestion(of: moving.task)
            XCTAssertNotNil(taxes.task.message)
            XCTAssertEqual(moving.task.asking?.askedAt, askedAt, "its asking kept, its Allow beside it")
            XCTAssertNotNil(moving.task.asking?.allowedAt)
            shell.settleTalks(now: Date().timeIntervalSince1970 + 3_600)
            XCTAssertNotNil(moving.task.asking, "not past its 24 hours")
            // Its menu and ⌘P withdraw it.
            @MainActor func menu() throws -> NSMenu {
                shell.updateSidebar()
                return shell.sidebar.workspaceActionMenu(workspaceIndex: try XCTUnwrap(shell.workspaces.firstIndex { $0 === moving.task }), columnIndex: nil)
            }
            shell.switchToWorkspace(try XCTUnwrap(shell.workspaces.firstIndex { $0 === moving.task }))
            let withdraw = NiruxShellView.withdrawQuestionTitle(to: "Taxes")
            XCTAssertTrue(harness.paletteCommandTitles().contains(withdraw))
            harness.perform([withdraw], in: try menu())
            try told("the user withdrew your question to “Taxes” about “Receipts kept”.")
            XCTAssertFalse(try menu().items.map(\.title).contains(withdraw))

            XCTAssertTrue(try ask("Taxes", "Rent paid", from: moving, harness).text.hasPrefix("Your question to “Taxes” is queued."), "allowed")
            let goes = Date().timeIntervalSince1970 + NiruxShellView.listingLead
            shell.checkAgentWakes(now: goes)
            harness.waitUntil("the question in its prompt") { taxes.claude.input.contains("about “Rent paid”.") }
            // As after a relaunch, no wake turn in memory: its turn's end still ends it.
            harness.waitUntil("the turn it opens") { taxes.column?.wakeTurn != nil }
            taxes.column?.wakeTurn = nil
            try endTurn(of: taxes, in: harness, at: goes + 1)
            try told("“Taxes” ended its turn without answering your question about “Rent paid”. Don't guess its answer")

            XCTAssertFalse(try ask("Taxes", "Old invoices", from: moving, harness).isError)
            moving.task.asking?.askedAt -= AgentQuestion.deadline - 60
            shell.checkAgentWakes()
            XCTAssertNotNil(moving.task.asking, "not yet")
            moving.task.asking?.askedAt -= 60
            shell.checkAgentWakes()
            try told("your question to “Taxes” about “Old invoices”. Nirux ended it: no answer came in 24 hours.")

            XCTAssertFalse(try ask("Taxes", "Last one", from: moving, harness).isError)
            shell.demoteResident(taxes.task)
            XCTAssertEqual(moving.task.mayAsk, [], "an Allow holds between two kept agents")
            try told("It ended unanswered: “Taxes” and you are no longer agents of one space.")

            try XCTUnwrap(shell.banner).buttons[0].performClick(nil)
            XCTAssertTrue(taxes.task.isResident)
            XCTAssertEqual(moving.task.mayAsk, [taxes.task.id], "Undo gives it back")
            let stop = NiruxShellView.stopLettingAskTitle("Moving", "Taxes")
            XCTAssertTrue(harness.paletteCommandTitles().contains(stop))
            harness.perform([stop], in: try menu())
            XCTAssertEqual(moving.task.mayAsk, [])
            XCTAssertFalse(try menu().items.map(\.title).contains(stop))
            XCTAssertEqual(shell.banner?.message, "“Moving” asks you before asking “Taxes”")
            try XCTUnwrap(shell.banner).buttons[0].performClick(nil)
            XCTAssertEqual(moving.task.mayAsk, [taxes.task.id])
            // Moved to another space and back, the Allow is gone: the next question shows the card again.
            let away = shell.workspaceStore.createProfile(named: "Away", select: false)
            shell.moveWorkspaceToSpace(workspaceID: taxes.task.id, profileID: away.id, refocusing: false)
            XCTAssertEqual(moving.task.mayAsk, [])
            shell.moveWorkspaceToSpace(workspaceID: taxes.task.id, profileID: moving.task.profileID, refocusing: false)
            XCTAssertEqual(moving.task.mayAsk, [])
            moving.task.mayAsk = [taxes.task.id]

            // Demoted or closed, the asker's question goes, and its copy with it.
            XCTAssertFalse(try ask("Taxes", "Moving boxes", from: moving, harness).isError)
            XCTAssertNotNil(taxes.task.message)
            shell.demoteResident(moving.task)
            XCTAssertEqual(shell.banner?.message, "“Moving” is a task again · its question to “Taxes” is dropped")
            XCTAssertNil(taxes.task.message)
            XCTAssertEqual(moving.task.mayAsk, [])
            try XCTUnwrap(shell.banner).buttons[0].performClick(nil)
            XCTAssertNil(moving.task.asking, "Undo keeps it again, not its question")
            XCTAssertEqual(moving.task.mayAsk, [taxes.task.id], "its Allows back")
            try told("the user withdrew your question to “Taxes” about “Moving boxes”.")
            XCTAssertFalse(try ask("Taxes", "Moving boxes", from: moving, harness).isError)
            XCTAssertNotNil(taxes.task.message)
            shell.closeWorkspace(at: try XCTUnwrap(shell.workspaces.firstIndex { $0 === moving.task }))
            XCTAssertNil(taxes.task.message)
            harness.waitUntil("it closed") { !shell.workspaces.contains { $0 === moving.task } }
        }
    }

    /// With two Claudes in the agent asked, only the end of a turn of the
    /// one its question went to ends it unanswered.
    func testOnlyTheTurnOfTheClaudeItWentToEndsIt() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let (moving, taxes) = (try kept("Moving", harness), try kept("Taxes", harness))
            let second = try terminal(in: taxes.task, harness)
            moving.task.mayAsk = [taxes.task.id]
            XCTAssertFalse(try ask("Taxes", "Deductible amounts", from: moving, harness).isError)
            let goes = Date().timeIntervalSince1970 + NiruxShellView.listingLead
            shell.checkAgentWakes(now: goes)
            harness.waitUntil("the question in a prompt") { [taxes, second].contains { $0.claude.input.contains("about “Deductible amounts”.") } }
            let (took, other) = taxes.claude.input.contains("about “Deductible amounts”.") ? (taxes, second) : (second, taxes)
            XCTAssertEqual(try answer([["name": "deductible", "value": "yes"]], from: other, harness).text,
                           "No question waits for your answer: it ended, or none was asked. Nothing was sent.")
            try endTurn(of: other, in: harness, at: goes + 1)
            XCTAssertNotNil(moving.task.asking, "another Claude's turn")
            // An error ends its turn: said so, not that it didn't answer.
            try endTurn(of: took, in: harness, at: goes + 2, failed: true)
            harness.waitUntil("its turn's end ends it") { moving.task.asking == nil }
            harness.waitUntil("told") { moving.claude.input.contains("“Taxes”'s turn ended on an error before it answered your question") }
        }
    }

    /// Closed, the agent asked ends the question at once; the agent that
    /// asked, closing, takes no answer.
    func testClosingEitherSideEndsTheQuestion() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let (moving, taxes, garden) = (try kept("Moving", harness), try kept("Taxes", harness), try kept("Garden", harness))
            XCTAssertFalse(try ask("Garden", "Seeds", from: moving, harness).isError)
            shell.closeWorkspace(at: try XCTUnwrap(shell.workspaces.firstIndex { $0 === garden.task }))
            XCTAssertNil(moving.task.asking)
            harness.waitUntil("told") { moving.claude.input.contains("It ended unanswered: “Garden” and you are no longer agents of one space.") }
            try endTurn(of: moving, in: harness)

            moving.task.mayAsk = [taxes.task.id]
            XCTAssertFalse(try ask("Taxes", "Deductible amounts", from: moving, harness).isError)
            shell.checkAgentWakes(now: Date().timeIntervalSince1970 + NiruxShellView.listingLead)
            harness.waitUntil("the question in its prompt") { taxes.claude.input.contains("about “Deductible amounts”.") }
            // Moved to another space, before the minute's check: it answers nothing.
            let space = taxes.task.profileID
            taxes.task.profileID = shell.workspaceStore.createProfile(named: "Home", select: false).id
            XCTAssertTrue(try answer([["name": "deductible", "value": "yes"]], from: taxes, harness).isError)
            taxes.task.profileID = space
            shell.closeWorkspace(at: try XCTUnwrap(shell.workspaces.firstIndex { $0 === moving.task }))
            let answer = try answer([["name": "deductible", "value": "yes"]], from: taxes, harness)
            XCTAssertEqual(answer.text, "No question waits for your answer: it ended, or none was asked. Nothing was sent.")
        }
    }
}
