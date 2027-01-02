import AppKit
import XCTest
@testable import Nirux

/// A task going on with the other agent at a plan limit, in real terminals
/// whose agents are stand-ins and whose limits are made up.
@MainActor
final class QuotaHandoffFlowTests: XCTestCase {
    private struct Worker {
        let harness: UIFlowHarness
        let lead: UIFlowHarness.Lead
        let task: WorkspaceState
        let column: ColumnState
        let pty: PtySession
        let process: ProcessInstance
        let standIn: AgentStandIn
        /// What Codex holds open.
        let rollout: URL
        let sessionID = UUID().uuidString

        @MainActor func hook(_ name: AgentHookEvent.Name, errorKind: String? = nil, atPlanLimit: Bool = true, inBackground: Bool? = nil, source: String? = nil, permissionMode: String? = nil) {
            var event = AgentHookEvent(
                kind: .claude, name: name, agentUUID: column.agentUUID, sessionID: sessionID, emitterProcess: process,
                source: source, errorKind: errorKind, timestamp: Date().timeIntervalSince1970
            )
            event.hasBackgroundWork = inBackground
            event.permissionMode = permissionMode
            event.reachedUsageLimit = errorKind == "rate_limit" && atPlanLimit
            _ = pty.applyAgentHook(event, isUserFocused: false)
        }

        @MainActor func codex(_ state: AgentProgramStatus.State) {
            pty.onProgramStatus?(AgentProgramStatus(state: state, kind: nil, message: nil, agent: .codex))
        }

        /// Its turn fails, `cause` as its rollout names it.
        @MainActor func codexFails(_ cause: String, at time: Date? = nil) throws {
            codex(.working)
            try record(["type": "task_complete", "turn_id": "t", "error": ["message": "It stopped", "codex_error_info": cause]], at: time ?? Date())
            codex(.error)
        }

        func record(_ event: [String: Any], at time: Date = Date()) throws {
            let stamp = time.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
            let line = try JSONSerialization.data(withJSONObject: ["timestamp": stamp, "type": "event_msg", "payload": event])
            let file = try FileHandle(forWritingTo: rollout)
            defer { try? file.close() }
            try file.seekToEnd()
            try file.write(contentsOf: line + Data("\n".utf8))
        }

        @MainActor var offer: SidebarHandoffOffer? { harness.shell.handoffOffer(of: task, snapshot: ProcessSnapshot()) }
        @MainActor var step: SidebarHandoffOffer.Step? { offer?.step }

        @MainActor func press(file: StaticString = #filePath, line: UInt = #line) throws {
            harness.shell.takeQuotaHandoff(try XCTUnwrap(offer, file: file, line: line), of: task)
        }

        @MainActor func waitForAgent(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
            let shell = harness.shell
            guard harness.waitUntil("\(name) in the task's terminal", file: file, line: line, {
                pty.foregroundProcess(snapshot: harness.shownReading())?.name == name
            }) else { return }
            if let record = shell.transfers.records[task.id], record.phase == .launching {
                submit(record.prompt)
            }
            harness.waitUntil("the launch verdict", file: file, line: line) { !shell.resumingTasks.contains(task.id) }
        }

        @MainActor func submit(_ prompt: String) {
            let snapshot = ProcessSnapshot()
            guard let front = pty.foregroundProcess(snapshot: snapshot), let agent = front.interactiveAgent,
                  let worker = column.agentUUID else { return XCTFail("No agent to accept the handoff") }
            let session = UUID().uuidString
            let payload: [String: Any] = agent == .codex
                ? ["type": "agent-turn-complete", "thread-id": session, "input-messages": [prompt]]
                : ["hook_event_name": "UserPromptSubmit", "session_id": session, "prompt": prompt]
            let hooks = AgentHookCenter()
            hooks.resolver = { harness.shell.resolveAgentColumn(uuid: $0) }
            guard let event = AgentHookEvent(kind: agent, payload: payload, env: ["NIRUX_AGENT_UUID": worker, "NIRUX_WORKSPACE_ID": task.id],
                                             now: Date().timeIntervalSince1970, emitterProcess: front.instance),
                  let applied = hooks.dispatch(event) else { return XCTFail("Missing hook") }
            harness.shell.applyAgentHookEvents([applied])
        }
    }

    private func plans(_ plans: PlanFixture..., in harness: UIFlowHarness) {
        let standings = PlanFixture.standings(plans, now: Date().timeIntervalSince1970)
        harness.shell.usageWindowQuota = { (standings, "") }
    }

    private func worker(_ title: String, _ agent: CodingAgent, _ standIn: AgentStandIn, lead: UIFlowHarness.Lead, in harness: UIFlowHarness) throws -> Worker {
        let started = try harness.callLeadTool(LeadTools.startTask, ["description": title, "repo": LeadTools.noRepository], lead: lead)
        XCTAssertFalse(started.isError, started.text)
        let task = try XCTUnwrap(harness.shell.workspaces.first { $0.title == title })
        let column = try XCTUnwrap(task.columns.first)
        let pty = try XCTUnwrap(column.pty)
        let rollout = URL(fileURLWithPath: task.cwd).appendingPathComponent("rollout-\(UUID().uuidString).jsonl")
        try Data().write(to: rollout)
        standIn.launch(in: column, as: agent, holding: agent == .codex ? [rollout] : [])
        harness.waitUntil("the original worker") { pty.foregroundProcess(snapshot: harness.shownReading())?.name == agent.rawValue }
        let process = try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot())).instance
        return Worker(harness: harness, lead: lead, task: task, column: column, pty: pty, process: process, standIn: standIn, rollout: rollout)
    }

    private func continueByItself(_ allows: Bool = true, in worker: Worker) {
        worker.harness.shell.changeSpaceDefaults(spaceID: worker.lead.space) { $0.continueAtPlanLimit = allows }
        worker.harness.shell.refreshTaskBudgets()
    }

    /// What the Lead's `start_task` launches.
    private func newTaskCommand(_ arguments: [String: Any] = [:], lead: UIFlowHarness.Lead, in harness: UIFlowHarness) throws -> String {
        let before = harness.agentLaunches.count
        let started = try harness.callLeadTool(
            LeadTools.startTask, ["description": "Task \(before)", "repo": LeadTools.noRepository].merging(arguments) { $1 }, lead: lead
        )
        XCTAssertFalse(started.isError, started.text)
        harness.waitUntil("its launch") { harness.agentLaunches.count > before }
        return try XCTUnwrap(harness.agentLaunches.last)
    }

    private func withWorker(_ agent: CodingAgent, _ body: @MainActor (Worker) throws -> Void) throws {
        try UIFlowHarness.run { harness in
            let lead = try harness.makeLead()
            let old = AgentStandIn(), replacement = AgentStandIn()
            defer {
                old.remove()
                replacement.remove()
            }
            harness.shell.sideEffects.quotaUsesPlan = { _, _, _, _, _ in true }
            let target = agent == .claude ? "codex" : "claude"
            let standIn = replacement.command(named: target, arguments: ["--"])
            harness.restartedAgent = standIn
            let restart = harness.shell.sideEffects.restartTaskTerminal
            harness.shell.sideEffects.restartTaskTerminal = { [weak harness] column, command, canStop, starts in
                if harness?.restartedAgent.hasPrefix(standIn) == true, let prompt = command.range(of: "'[Nirux] Continue this task") {
                    harness?.restartedAgent = standIn + " " + command[prompt.lowerBound...]
                }
                restart(column, command, canStop, starts)
            }
            try body(try worker("Review invoices", agent, old, lead: lead, in: harness))
        }
    }

    /// At rest, the press switches at once: same task, Mission, folder and
    /// files. Once Claude is back, the task stays with Codex.
    func testClaudeAtRestContinuesWithCodex() throws {
        try withWorker(.claude) { worker in
            let (harness, shell, task) = (worker.harness, worker.harness.shell, worker.task)
            let mission = try XCTUnwrap(MissionStore.shared.missions.first { $0.id == task.missionID })
            let file = URL(fileURLWithPath: task.cwd).appendingPathComponent("pending.txt")
            try Data("unfinished".utf8).write(to: file)
            task.nextStep = "Keep the invoice format"
            task.purpose = String(repeating: "a", count: 590) + " ghp_\(String(repeating: "a1B2", count: 9))"
            task.blocker = "Key ghp_\(String(repeating: "a1B2", count: 9)) expired"
            worker.hook(.userPromptSubmit)
            worker.hook(.stop)
            plans(.init(.claude, used: 40), .init(.codex, used: 10), in: harness)
            XCTAssertNil(worker.step, "nothing to fear")

            plans(.init(.claude, used: 100), .init(.codex, used: 10), in: harness)
            XCTAssertEqual(worker.step, .now)
            try worker.press()
            worker.waitForAgent("codex")

            XCTAssertEqual(harness.terminalRestarts.count, 1)
            let command = try XCTUnwrap(harness.terminalRestarts.last)
            XCTAssertTrue(command.contains("Keep the invoice format"), command)
            XCTAssertFalse(command.contains("ghp_"), "a secret never leaves for the other provider")
            XCTAssertFalse(command.contains("--model"), command)
            XCTAssertFalse(command.contains("stopped mid-turn"), "its turn had ended")
            let moved = MissionStore.shared.missions.first { $0.id == mission.id }
            XCTAssertEqual(moved?.childAgentUUID, mission.childAgentUUID)
            XCTAssertEqual(moved?.childAgentKind, "codex")
            XCTAssertEqual(try Data(contentsOf: file), Data("unfinished".utf8))

            XCTAssertNil(SpaceDefaultsStore.defaults(forSpace: worker.lead.space).agent, "the space's default is untouched")
            plans(.init(.claude, used: 2), .init(.codex, used: 20), in: harness)
            shell.updateSidebar()
            XCTAssertEqual(harness.terminalRestarts.count, 1, "the open task stays with Codex")
        }
    }

    /// Mid-turn, the press queues; Cancel takes it back; the turn's end
    /// starts it once. Background work and a draft hold it.
    func testAWorkingAgentSwitchesOnceItsTurnEnds() throws {
        try withWorker(.claude) { worker in
            let (harness, shell) = (worker.harness, worker.harness.shell)
            XCTAssertEqual(NiruxShellView.handoffMoment(of: worker.column, snapshot: ProcessSnapshot()), .busy, "no hook yet: Nirux can't tell")
            plans(.init(.claude, used: 80, step: 5), .init(.codex, used: 10), in: harness)
            worker.hook(.userPromptSubmit)
            XCTAssertEqual(worker.step, .atTurnEnd)
            try worker.press()
            XCTAssertEqual(worker.step, .queued)
            try worker.press()
            XCTAssertEqual(worker.step, .atTurnEnd, "cancelled")
            worker.hook(.stop)
            shell.updateSidebar()
            XCTAssertTrue(harness.terminalRestarts.isEmpty)

            worker.hook(.userPromptSubmit)
            try worker.press()
            worker.hook(.stop, inBackground: true)
            shell.updateSidebar()
            XCTAssertEqual(worker.step, .queued, "a command still runs in the background")
            try worker.press()
            XCTAssertEqual(worker.step, .background, "the user may, told that it stops")
            worker.hook(.userPromptSubmit)
            try worker.press()
            // Its pace slowed meanwhile: the user's choice stands.
            plans(.init(.claude, used: 60), .init(.codex, used: 10), in: harness)
            worker.hook(.userPromptSubmit)
            worker.hook(.stop, inBackground: false)
            shell.updateSidebar()
            shell.updateSidebar()
            worker.waitForAgent("codex")
            shell.updateSidebar()
            XCTAssertEqual(harness.terminalRestarts.count, 1)
            XCTAssertTrue(shell.quotaHandoffs.isEmpty)
        }
    }

    /// Codex, idle with a draft, refuses the Lead's switch. The row's waits
    /// for that draft, which no one else reads or touches, then for the turn
    /// it starts.
    func testADraftHoldsTheSwitchUntilItsTurnEnds() throws {
        try withWorker(.codex) { worker in
            let (harness, shell) = (worker.harness, worker.harness.shell)
            let draft = "Keep the original invoice dates."
            plans(.init(.codex, used: 100), .init(.claude, used: 10), in: harness)
            worker.codex(.idle)
            worker.pty.sendRaw(draft)
            harness.waitUntil("the draft at Codex's prompt") { worker.standIn.input == draft }
            @MainActor func isUntouched(line: UInt = #line) {
                XCTAssertTrue(harness.terminalRestarts.isEmpty, line: line)
                XCTAssertEqual(worker.standIn.input, draft, line: line)
                XCTAssertEqual(worker.pty.foregroundProcess(snapshot: ProcessSnapshot())?.instance, worker.process, line: line)
            }
            let refused = try harness.callLeadTool(LeadTools.resumeTask, ["task": worker.task.title, "agent": "claude"], lead: worker.lead)
            XCTAssertTrue(refused.isError && refused.text.contains("unsent draft"), refused.text)

            XCTAssertEqual(worker.step, .afterDraft)
            try worker.press()
            shell.updateSidebar()
            XCTAssertEqual(worker.step, .queuedOnDraft)
            isUntouched()
            try worker.press()
            XCTAssertEqual(worker.step, .afterDraft, "cancelled")
            try worker.press()
            isUntouched()
            XCTAssertTrue(harness.alerts.isEmpty, "no offer to discard it")

            worker.pty.sendRaw("\r")
            shell.updateSidebar()
            XCTAssertTrue(harness.terminalRestarts.isEmpty, "Codex hasn't taken it yet")
            worker.codex(.working)
            shell.updateSidebar()
            XCTAssertEqual(worker.step, .queued)
            worker.codex(.done)
            shell.updateSidebar()
            worker.waitForAgent("claude")
            shell.updateSidebar()
            XCTAssertEqual(harness.terminalRestarts.count, 1)
            XCTAssertFalse(harness.terminalRestarts[0].contains(draft), "Claude doesn't get it")
        }
    }

    /// One typed while the switch is being prepared stops it before Claude
    /// is. The user's waits for it, the space's comes back by itself.
    func testADraftTypedDuringThePreparationHoldsTheSwitch() throws {
        for byUser in [true, false] {
            try withWorker(.claude) { worker in
                let (harness, shell) = (worker.harness, worker.harness.shell)
                let draft = "Keep the original invoice dates."
                plans(.init(.claude, used: 100), .init(.codex, used: 10), in: harness)
                worker.hook(.userPromptSubmit)
                worker.hook(.stopFailure, errorKind: "rate_limit")
                if byUser {
                    try worker.press()
                } else {
                    shell.changeSpaceDefaults(spaceID: worker.lead.space) { $0.continueAtPlanLimit = true }
                    shell.refreshTaskBudgets()
                }
                XCTAssertTrue(shell.resumingTasks.contains(worker.task.id), "being prepared")
                worker.pty.sendRaw(draft)
                harness.waitUntil("the draft held the switch") { !shell.resumingTasks.contains(worker.task.id) && worker.standIn.input == draft }
                shell.updateSidebar()
                XCTAssertEqual(worker.step, byUser ? .queuedOnDraft : .afterDraft)
                XCTAssertTrue(harness.terminalRestarts.isEmpty)
                XCTAssertEqual(worker.pty.foregroundProcess(snapshot: ProcessSnapshot())?.instance, worker.process)
                XCTAssertNil(shell.toast, "the row says it")

                worker.pty.sendRaw("\r")
                worker.hook(.userPromptSubmit)
                shell.updateSidebar()
                XCTAssertTrue(harness.terminalRestarts.isEmpty, "its turn goes on")
                worker.hook(.stopFailure, errorKind: "rate_limit")
                shell.updateSidebar()
                worker.waitForAgent("codex")
                XCTAssertEqual(harness.terminalRestarts.count, 1)
            }
        }
    }

    /// One sent by then holds it as well, while another conversation calls
    /// it off.
    func testAMessageOrAnotherConversationDuringThePreparationIsNeverCut() throws {
        for clears in [false, true] {
            try withWorker(.claude) { worker in
                let (harness, shell) = (worker.harness, worker.harness.shell)
                plans(.init(.claude, used: 100), .init(.codex, used: 10), in: harness)
                worker.hook(.userPromptSubmit)
                worker.hook(.stop)
                try worker.press()
                XCTAssertTrue(shell.resumingTasks.contains(worker.task.id), "being prepared")
                worker.hook(clears ? .sessionStart : .userPromptSubmit, source: clears ? "clear" : nil)
                harness.waitUntil("the switch stood back") { !shell.resumingTasks.contains(worker.task.id) }
                shell.updateSidebar()
                XCTAssertTrue(harness.terminalRestarts.isEmpty)
                XCTAssertEqual(worker.step, clears ? .now : .queued)
                XCTAssertEqual(shell.toast?.message, clears ? "The task changed before the switch. Try again." : nil)
            }
        }
    }

    /// Once the draft is gone, the switch checks the limits and the
    /// conversation again.
    func testALiftedDraftChecksTheLimitsAndTheConversationAgain() throws {
        try withWorker(.claude) { worker in
            let (harness, shell) = (worker.harness, worker.harness.shell)
            let open = PlanFixture(.codex, used: 10)
            let full = PlanFixture(.claude, used: 100)
            let cases: [(source: PlanFixture, target: PlanFixture, clears: Bool, reason: String)] = [
                (full, .init(.codex, used: 100), false, "Codex is at its limit too"),
                (full, .init(.codex, used: 10, age: 3600), false, "Nirux hasn’t read Codex’s limit lately"),
                (.init(.claude, used: 5), open, false, "Claude has room again"),
                (full, open, true, "its conversation changed")
            ]
            worker.hook(.userPromptSubmit)
            worker.hook(.stop)
            for (source, target, clears, reason) in cases {
                plans(full, open, in: harness)
                worker.pty.sendRaw("Keep this")
                try worker.press()
                XCTAssertEqual(worker.step, .queuedOnDraft)
                plans(source, target, in: harness)
                shell.updateSidebar()
                XCTAssertEqual(worker.step, .queuedOnDraft, "the draft still holds it")
                if clears {
                    worker.hook(.sessionStart, source: "clear")
                } else {
                    worker.pty.sendRaw("\r")
                    worker.hook(.userPromptSubmit)
                    worker.hook(.stop)
                }
                shell.updateSidebar()
                XCTAssertEqual(shell.toast?.message, "“Review invoices” didn’t switch to Codex: \(reason).")
                XCTAssertTrue(shell.quotaHandoffs.isEmpty)
            }
            XCTAssertTrue(harness.terminalRestarts.isEmpty)
        }
    }

    /// Codex cut short by its full limit goes on with Claude where the space
    /// says so. A launch that fails leaves a retry to the user, never a loop.
    func testAFullLimitHandsCodexsTaskToClaudeOnceWhereTheSpaceAllowsIt() throws {
        try withWorker(.codex) { worker in
            let (harness, shell) = (worker.harness, worker.harness.shell)
            let claude = harness.restartedAgent
            plans(.init(.codex, used: 100), .init(.claude, used: 10), in: harness)
            try worker.codexFails("usage_limit_exceeded")
            shell.updateSidebar()
            XCTAssertTrue(harness.terminalRestarts.isEmpty, "off until the space turns it on")

            shell.changeSpaceDefaults(spaceID: worker.lead.space) { $0.continueAtPlanLimit = true }
            shell.refreshTaskBudgets()
            for target in [PlanFixture(.claude, used: 10, age: 3600), .init(.claude, used: 100)] {
                plans(.init(.codex, used: 100), target, in: harness)
                shell.updateSidebar()
                XCTAssertTrue(harness.terminalRestarts.isEmpty, "Claude not known to have room")
            }

            harness.restartedAgent = "exit 19"
            plans(.init(.codex, used: 100), .init(.claude, used: 10), in: harness)
            shell.updateSidebar()
            harness.waitUntil("the uncertain launch") { !shell.resumingTasks.contains(worker.task.id) && shell.transfers.holds(worker.task.id) }
            XCTAssertTrue(harness.terminalRestarts.last?.contains("Codex stopped mid-turn") == true, harness.terminalRestarts.last ?? "")
            shell.updateSidebar()
            shell.updateSidebar()
            XCTAssertEqual(harness.terminalRestarts.count, 1, "no loop")
            XCTAssertEqual(worker.step, .details)
            try worker.press()
            XCTAssertTrue(shell.transfers.holds(worker.task.id), "closing Details never retries")
            harness.alertResponses = [.alertSecondButtonReturn]
            try worker.press()
            XCTAssertFalse(shell.transfers.holds(worker.task.id))
            XCTAssertEqual(worker.step, .retry)

            harness.restartedAgent = claude
            try worker.press()
            worker.waitForAgent("claude")
            XCTAssertEqual(harness.terminalRestarts.count, 2)
            XCTAssertNil(worker.step)
        }
    }

    /// Space Settings › Defaults turns it on and off at once. While Claude is
    /// out, the space's tasks start on Codex, unless the call names an agent
    /// or a model, which is Claude's.
    func testTheSpaceSwitchSendsNewTasksToCodexUnlessTheCallChooses() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let lead = try harness.makeLead()
            shell.sideEffects.validateTaskAgent = { selection, _ in selection }
            plans(.init(.claude, used: 100), .init(.codex, used: 10), in: harness)
            shell.showSpaceSettings(profileID: lead.space, tab: .defaults)
            let pane = try XCTUnwrap(shell.spaceSettings).defaults
            XCTAssertEqual(pane.quotaModePopup.selectedItem?.representedObject as? String, QuotaContinuityMode.off.rawValue)
            @MainActor func set(_ mode: QuotaContinuityMode) {
                SettingsForm.select(mode.rawValue, in: pane.quotaModePopup)
                pane.quotaModePopup.sendAction(pane.quotaModePopup.action, to: pane.quotaModePopup.target)
            }
            set(.automatic)
            XCTAssertEqual(SpaceDefaultsStore.defaults(forSpace: lead.space).continueAtPlanLimit, true)
            XCTAssertEqual(shell.handoffSpaces, [lead.space])
            XCTAssertTrue(try newTaskCommand(lead: lead, in: harness).hasPrefix("command codex"))
            XCTAssertTrue(try newTaskCommand(["agent": "claude"], lead: lead, in: harness).hasPrefix("command claude"))
            XCTAssertTrue(try newTaskCommand(["model": "opus"], lead: lead, in: harness).hasPrefix("command claude"))
            set(.ask)
            XCTAssertEqual(SpaceDefaultsStore.defaults(forSpace: lead.space).effectiveQuotaContinuityMode, .ask)
            XCTAssertTrue(shell.handoffSpaces.isEmpty)
            XCTAssertTrue(try newTaskCommand(lead: lead, in: harness).hasPrefix("command claude"))
            set(.off)
            XCTAssertNil(SpaceDefaultsStore.defaults(forSpace: lead.space).continueAtPlanLimit, "its default writes nothing")
            XCTAssertNil(SpaceDefaultsStore.defaults(forSpace: lead.space).quotaContinuityMode, "its default writes nothing")
            XCTAssertTrue(shell.handoffSpaces.isEmpty)
            XCTAssertTrue(try newTaskCommand(lead: lead, in: harness).hasPrefix("command claude"))
        }
    }

    /// The user's switch is its task's alone: before the reset, only the
    /// space's option sends the Lead's new tasks to Codex, and turning it
    /// off ends that. The task already switched stays with Codex.
    func testAManualSwitchMovesNoNewTask() throws {
        try withWorker(.claude) { worker in
            let (harness, shell) = (worker.harness, worker.harness.shell)
            shell.sideEffects.validateTaskAgent = { selection, _ in selection }
            plans(.init(.claude, used: 100), .init(.codex, used: 10), in: harness)
            worker.hook(.userPromptSubmit)
            worker.hook(.stop)
            try worker.press()
            worker.waitForAgent("codex")
            let codex = try XCTUnwrap(worker.pty.foregroundProcess(snapshot: ProcessSnapshot())).instance

            XCTAssertTrue(try newTaskCommand(lead: worker.lead, in: harness).hasPrefix("command claude"), "off")
            continueByItself(in: worker)
            XCTAssertTrue(try newTaskCommand(lead: worker.lead, in: harness).hasPrefix("command codex"), "on")
            continueByItself(false, in: worker)
            XCTAssertTrue(try newTaskCommand(lead: worker.lead, in: harness).hasPrefix("command claude"), "off again")

            shell.updateSidebar()
            XCTAssertEqual(worker.pty.foregroundProcess(snapshot: ProcessSnapshot())?.instance, codex)
            XCTAssertEqual(harness.terminalRestarts.count, 1)
        }
    }

    /// A queued switch gives way when its limit resets first or the task
    /// becomes a kept agent, and a button shown before that does nothing.
    func testAQueuedSwitchGivesWayOnceItsReasonIsGone() throws {
        try withWorker(.claude) { worker in
            let (harness, shell) = (worker.harness, worker.harness.shell)
            plans(.init(.claude, used: 100), .init(.codex, used: 10), in: harness)
            worker.hook(.userPromptSubmit)
            try worker.press()
            let cancel = try XCTUnwrap(worker.offer)
            shell.runQuotaHandoffs(snapshot: ProcessSnapshot(), now: Date().timeIntervalSince1970 + 7200)
            XCTAssertTrue(shell.quotaHandoffs.isEmpty)
            XCTAssertEqual(shell.toast?.message, "“Review invoices” didn’t switch to Codex: Claude’s limit has reset.")

            let atTurnEnd = try XCTUnwrap(worker.offer)
            worker.hook(.stop)
            shell.takeQuotaHandoff(cancel, of: worker.task)
            shell.takeQuotaHandoff(atTurnEnd, of: worker.task)
            XCTAssertTrue(harness.terminalRestarts.isEmpty, "neither button offered to switch now")
            XCTAssertTrue(shell.quotaHandoffs.isEmpty)

            worker.hook(.userPromptSubmit)
            try worker.press()
            worker.task.isResident = true
            worker.hook(.stop)
            shell.updateSidebar()
            XCTAssertTrue(shell.quotaHandoffs.isEmpty)
            XCTAssertTrue(harness.terminalRestarts.isEmpty)
        }
    }

    /// Resume with… answered first: the queued switch was for the agent it replaced.
    func testAnotherSwitchTakesAQueuedOnesPlace() throws {
        try withWorker(.claude) { worker in
            let (harness, shell) = (worker.harness, worker.harness.shell)
            plans(.init(.claude, used: 100), .init(.codex, used: 10), in: harness)
            worker.hook(.userPromptSubmit)
            try worker.press()
            shell.resumeTask(worker.task, with: TaskAgentChoice(agent: .codex, model: nil)) { _, _ in }
            worker.waitForAgent("codex")
            worker.codex(.done)
            shell.updateSidebar()
            XCTAssertTrue(shell.quotaHandoffs.isEmpty)
            XCTAssertEqual(harness.terminalRestarts.count, 1)
        }
    }

    /// A failed turn lists no background work: what an earlier one left may
    /// still run, so only the user switches, told what it stops.
    func testAFailedTurnAfterBackgroundWorkLeavesTheChoiceToTheUser() throws {
        try withWorker(.claude) { worker in
            let (harness, shell) = (worker.harness, worker.harness.shell)
            shell.changeSpaceDefaults(spaceID: worker.lead.space) { $0.continueAtPlanLimit = true }
            shell.refreshTaskBudgets()
            worker.hook(.stop, inBackground: true)
            worker.hook(.stopFailure, errorKind: "rate_limit")
            plans(.init(.claude, used: 100), .init(.codex, used: 10), in: harness)
            shell.updateSidebar()
            XCTAssertTrue(harness.terminalRestarts.isEmpty)
            XCTAssertEqual(worker.step, .background)
            XCTAssertTrue(worker.offer?.toolTip.contains("background commands stop") == true)
            try worker.press()
            worker.waitForAgent("codex")
            XCTAssertEqual(harness.terminalRestarts.count, 1)
        }
    }

    /// Codex lost its connection after the limit's last known room, then
    /// another task filled it: only the limit Codex itself names for that
    /// turn moves the task.
    func testOnlyAUsageLimitCodexNamesMovesItsTask() throws {
        try withWorker(.codex) { worker in
            let (harness, shell) = (worker.harness, worker.harness.shell)
            continueByItself(in: worker)
            @MainActor func staysPut(_ why: String, line: UInt = #line) {
                shell.updateSidebar()
                XCTAssertTrue(harness.terminalRestarts.isEmpty, why, line: line)
                XCTAssertFalse(shell.resumingTasks.contains(worker.task.id), why, line: line)
                XCTAssertEqual(worker.step, .now, "the user may", line: line)
            }
            plans(.init(.codex, used: 100, step: 10), .init(.claude, used: 10), in: harness)
            try worker.codexFails("other")
            staysPut("a network error")
            worker.codex(.working)
            worker.codex(.error)
            staysPut("no cause on record for this one")
            try worker.codexFails("usage_limit_exceeded", at: Date().addingTimeInterval(-600))
            staysPut("the window before")
            try worker.codexFails("usage_limit_exceeded")
            try worker.record(["type": "task_started", "turn_id": "t2"])
            staysPut("another turn's")
            // A Claude that crashed there before says nothing of Codex.
            worker.hook(.stopFailure, errorKind: "overloaded")
            try worker.codexFails("usage_limit_exceeded")
            shell.updateSidebar()
            worker.waitForAgent("claude")
            XCTAssertEqual(harness.terminalRestarts.count, 1)
        }
    }

    /// Passes run several times a second: what Codex's file and the record
    /// say is read once per failed turn, and again only for the next one.
    func testEachFailedTurnIsReadAboutOnce() throws {
        let record = FileManager.default.temporaryDirectory.appendingPathComponent("quota-handoffs-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: record) }
        try withWorker(.codex) { worker in
            let (harness, shell) = (worker.harness, worker.harness.shell)
            shell.quotaHandoffLog = QuotaHandoffLog(store: QuotaAlertStore(url: record))
            plans(.init(.codex, used: 100), .init(.claude, used: 10), in: harness)
            continueByItself(in: worker)
            @MainActor func staysPut(_ why: String, line: UInt = #line) {
                for _ in 0..<3 { shell.updateSidebar() }
                XCTAssertFalse(shell.resumingTasks.contains(worker.task.id), why, line: line)
                XCTAssertTrue(harness.terminalRestarts.isEmpty, why, line: line)
            }
            let limit: [String: Any] = ["type": "task_complete", "error": ["codex_error_info": "usage_limit_exceeded"]]
            try worker.codexFails("other")
            staysPut("a network error")
            try worker.record(limit)
            staysPut("its file read again")

            let handoff = try XCTUnwrap(worker.offer).handoff
            XCTAssertTrue(shell.quotaHandoffLog.take(handoff, taskID: worker.task.id, now: Date().timeIntervalSince1970))
            try worker.codexFails("usage_limit_exceeded")
            staysPut("this window had its switch")
            try FileManager.default.removeItem(at: record)
            staysPut("the record read again")

            try worker.codexFails("usage_limit_exceeded")
            shell.updateSidebar()
            worker.waitForAgent("claude")
            XCTAssertEqual(harness.terminalRestarts.count, 1, "another failure is read about")
        }
    }

    /// Codex says its turn failed before it writes why: the passes wait for
    /// that line a moment, and no more.
    func testACauseWrittenLateStillCounts() throws {
        try withWorker(.codex) { worker in
            let (harness, shell) = (worker.harness, worker.harness.shell)
            let limit: [String: Any] = ["type": "task_complete", "error": ["codex_error_info": "usage_limit_exceeded"]]
            plans(.init(.codex, used: 100), .init(.claude, used: 10), in: harness)
            continueByItself(in: worker)
            @MainActor func failsUnexplained() throws {
                worker.codex(.working)
                try worker.record(["type": "task_started"])
                worker.codex(.error)
                shell.updateSidebar()
                XCTAssertFalse(shell.resumingTasks.contains(worker.task.id), "no cause yet")
            }
            try failsUnexplained()
            shell.runQuotaHandoffs(snapshot: ProcessSnapshot(), now: Date().timeIntervalSince1970 + 60)
            try worker.record(limit)
            shell.updateSidebar()
            XCTAssertFalse(shell.resumingTasks.contains(worker.task.id), "long after the first look")

            // Full only known minutes after the failure: the wait starts then.
            plans(.init(.codex, used: 60), .init(.claude, used: 10), in: harness)
            worker.pty.clock = { Date().addingTimeInterval(-120) }
            try failsUnexplained()
            worker.pty.clock = { Date() }
            plans(.init(.codex, used: 100), .init(.claude, used: 10), in: harness)
            shell.updateSidebar()
            try worker.record(limit)
            shell.updateSidebar()
            worker.waitForAgent("claude")
            XCTAssertEqual(harness.terminalRestarts.count, 1)
        }
    }

    /// Full an hour ago, Claude may have room since: nothing moves by itself,
    /// a new task included.
    func testAnOldFullReadingMovesNothingByItself() throws {
        try withWorker(.claude) { worker in
            let (harness, shell) = (worker.harness, worker.harness.shell)
            continueByItself(in: worker)
            worker.hook(.userPromptSubmit)
            worker.hook(.stopFailure, errorKind: "rate_limit")
            plans(.init(.claude, used: 100, age: 3600), .init(.codex, used: 10), in: harness)
            shell.updateSidebar()
            XCTAssertTrue(harness.terminalRestarts.isEmpty)
            XCTAssertFalse(shell.resumingTasks.contains(worker.task.id))
            XCTAssertEqual(shell.defaultTaskAgent(forSpace: worker.lead.space), .claude)
            XCTAssertEqual(worker.step, .now, "the user may")

            plans(.init(.claude, used: 100), .init(.codex, used: 10), in: harness)
            XCTAssertEqual(shell.defaultTaskAgent(forSpace: worker.lead.space), .codex)
            shell.updateSidebar()
            worker.waitForAgent("codex")
            XCTAssertEqual(harness.terminalRestarts.count, 1)
        }
    }

    /// What allowed it is checked again before Claude stops, and it comes
    /// back once that is true again.
    func testALostReasonDuringThePreparationStopsNothing() throws {
        try withWorker(.claude) { worker in
            let (harness, shell) = (worker.harness, worker.harness.shell)
            let (full, open) = (PlanFixture(.claude, used: 100), PlanFixture(.codex, used: 10))
            shell.createSpace(NewSpacePanel.Draft(name: "Other", colorHex: WorkspaceProfile.palette[1].hex, anchors: []))
            let other = try XCTUnwrap(shell.profiles.last).id
            worker.hook(.userPromptSubmit)
            worker.hook(.stopFailure, errorKind: "rate_limit")
            let losses: [(String, @MainActor () -> Void)] = [
                ("consent", { self.continueByItself(false, in: worker) }),
                // Before Codex's: the wait that leaves keeps what Claude's proved.
                ("Claude's reading", { self.plans(.init(.claude, used: 100, age: 3600), open, in: harness) }),
                ("Codex's reading", { self.plans(full, .init(.codex, used: 10, age: 3600), in: harness) }),
                ("Codex's only reading", { self.plans(full, in: harness) }),
                ("the space", { shell.moveWorkspaceToSpace(workspaceID: worker.task.id, profileID: other, refocusing: false) })
            ]
            for (what, lose) in losses {
                plans(full, open, in: harness)
                continueByItself(in: worker)
                shell.updateSidebar()
                XCTAssertTrue(shell.resumingTasks.contains(worker.task.id), "before \(what): being prepared")
                lose()
                harness.waitUntil("the switch stood back without \(what)") { !shell.resumingTasks.contains(worker.task.id) }
                XCTAssertTrue(harness.terminalRestarts.isEmpty, what)
                XCTAssertNil(shell.quotaHandoffs[worker.task.id], what)
                XCTAssertEqual(worker.pty.foregroundProcess(snapshot: ProcessSnapshot())?.instance, worker.process, what)
            }
        }
    }

    /// Once Claude has stopped, Codex starts only if all still holds;
    /// otherwise the row keeps the way on, whatever the limits say next.
    func testALostReasonAfterTheStopLeavesTheRestartToTheUser() throws {
        let open = PlanFixture(.codex, used: 10)
        let losses: [(byUser: Bool, asItStops: Bool, lose: @MainActor (Worker) -> Void)] = [
            (true, false, { self.plans(.init(.claude, used: 100), .init(.codex, used: 10, age: 3600), in: $0.harness) }),
            (true, true, { $0.pty.sendRaw("Wait") }),
            (false, false, { self.plans(.init(.claude, used: 100, resetsIn: 4 * 3600), open, in: $0.harness) }),
            (false, false, { self.continueByItself(false, in: $0) })
        ]
        for (byUser, asItStops, lose) in losses {
            try withWorker(.claude) { worker in
                let (harness, shell) = (worker.harness, worker.harness.shell)
                plans(.init(.claude, used: 100), open, in: harness)
                worker.hook(.userPromptSubmit, permissionMode: "auto")
                worker.hook(.stopFailure, errorKind: "rate_limit")
                let restart = shell.sideEffects.restartTaskTerminal
                shell.sideEffects.restartTaskTerminal = { [weak shell] column, command, canStop, starts in
                    restart(column, command, {
                        guard canStop() else { return false }
                        if asItStops { lose(worker) }
                        return true
                    }) { remaining in
                        if !asItStops { lose(worker) }
                        shell?.sideEffects.restartTaskTerminal = restart
                        return starts(remaining)
                    }
                }
                if byUser { try worker.press() } else { continueByItself(in: worker) }
                shell.updateSidebar()
                harness.waitUntil("the stop") { shell.quotaHandoffs[worker.task.id] != nil }
                XCTAssertEqual(worker.column.pty?.hasExited, true, "Codex never started")

                plans(.init(.claude, used: 5), open, in: harness)
                shell.updateSidebar()
                XCTAssertEqual(worker.step, .retry)
                XCTAssertEqual(harness.terminalRestarts.count, 1, "never by itself")
                try worker.press()
                worker.waitForAgent("codex")
                shell.updateSidebar()
                XCTAssertNil(shell.quotaHandoffs[worker.task.id])
                let retried = try XCTUnwrap(harness.terminalRestarts.last)
                XCTAssertTrue(retried.contains("--sandbox workspace-write"), "what Claude could change before it stopped: \(retried)")
            }
        }
    }

    func testCodexMayChangeWhatClaudeCould() throws {
        for (mode, sandbox) in [("auto", "workspace-write"), ("plan", "read-only"), (nil, "read-only")] {
            try withWorker(.claude) { worker in
                let (harness, shell) = (worker.harness, worker.harness.shell)
                worker.hook(.userPromptSubmit, permissionMode: mode)
                worker.hook(.stopFailure, errorKind: "rate_limit")
                plans(.init(.claude, used: 100), .init(.codex, used: 10), in: harness)
                try worker.press()
                worker.waitForAgent("codex")
                let command = try XCTUnwrap(harness.terminalRestarts.last)
                XCTAssertTrue(command.contains("--sandbox \(sandbox)"), command)
                harness.waitUntil("the switch is told") { shell.toast != nil }
                XCTAssertEqual(shell.toast?.message.contains("starts read-only"), mode == nil, "said where nothing tells")
            }
        }
    }

    /// The same CLI in the same terminal isn't the same process, and another
    /// space has its own rules.
    func testAQueuedSwitchIsForItsProcessAndItsSpace() throws {
        try withWorker(.claude) { worker in
            let (harness, shell) = (worker.harness, worker.harness.shell)
            plans(.init(.claude, used: 100), .init(.codex, used: 10), in: harness)
            worker.hook(.userPromptSubmit)
            try worker.press()
            guard case .queued(let handoff, let source)? = shell.quotaHandoffs[worker.task.id] else { return XCTFail("not queued") }
            XCTAssertEqual(source.process, worker.process)
            shell.quotaHandoffs[worker.task.id] = .queued(handoff, QuotaHandoffSource(
                column: source.column, process: ProcessInstance(pid: worker.process.pid, startedAt: worker.process.startedAt - 60),
                space: source.space, since: source.since
            ))
            shell.updateSidebar()
            XCTAssertEqual(shell.toast?.message, "“Review invoices” didn’t switch to Codex: its conversation changed.")
            XCTAssertNil(shell.quotaHandoffs[worker.task.id])

            shell.createSpace(NewSpacePanel.Draft(name: "Other", colorHex: WorkspaceProfile.palette[1].hex, anchors: []))
            let other = try XCTUnwrap(shell.profiles.last).id
            try worker.press()
            shell.moveWorkspaceToSpace(workspaceID: worker.task.id, profileID: other, refocusing: false)
            worker.hook(.stop)
            shell.updateSidebar()
            XCTAssertEqual(shell.toast?.message, "“Review invoices” didn’t switch to Codex: it moved to another space.")
            XCTAssertNil(shell.quotaHandoffs[worker.task.id])

            try worker.press()
            XCTAssertTrue(shell.resumingTasks.contains(worker.task.id), "being prepared")
            worker.pty.sendRaw("Keep this")
            shell.moveWorkspaceToSpace(workspaceID: worker.task.id, profileID: worker.lead.space, refocusing: false)
            harness.waitUntil("the late answer") { !shell.resumingTasks.contains(worker.task.id) }
            XCTAssertNil(shell.quotaHandoffs[worker.task.id], "the draft holds nothing for the space it left")
            XCTAssertTrue(harness.terminalRestarts.isEmpty)
            XCTAssertEqual(worker.pty.foregroundProcess(snapshot: ProcessSnapshot())?.instance, worker.process)
        }
    }

    /// A switch Nirux can't record could start again at each launch: only
    /// the user makes it.
    func testNothingMovesByItselfOffTheRecord() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("quota-handoffs-\(UUID().uuidString)")
        let (unwritable, corrupt) = (folder.appendingPathComponent("missing/log.json"), folder.appendingPathComponent("log.json"))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("{".utf8).write(to: corrupt)
        try withWorker(.claude) { worker in
            let (harness, shell) = (worker.harness, worker.harness.shell)
            plans(.init(.claude, used: 100), .init(.codex, used: 10), in: harness)
            for (file, launch) in [(unwritable, 1), (unwritable, 2), (corrupt, 1), (corrupt, 2)] {
                worker.hook(.userPromptSubmit)
                worker.hook(.stopFailure, errorKind: "rate_limit")
                shell.quotaHandoffLog = QuotaHandoffLog(store: QuotaAlertStore(url: file))
                continueByItself(in: worker)
                for _ in 0..<3 { shell.updateSidebar() }
                XCTAssertFalse(shell.resumingTasks.contains(worker.task.id), "\(file.lastPathComponent), launch \(launch)")
            }
            XCTAssertTrue(harness.terminalRestarts.isEmpty)
            XCTAssertEqual(try Data(contentsOf: corrupt), Data("{".utf8))
            XCTAssertEqual(worker.step, .now)
            try worker.press()
            worker.waitForAgent("codex")
            XCTAssertEqual(harness.terminalRestarts.count, 1)
        }
    }

    /// Beside another terminal and with no Mission to tell them apart, a
    /// failed switch still finds its own.
    func testAFailedSwitchFindsItsTerminalAgain() throws {
        try withWorker(.claude) { worker in
            let (harness, shell) = (worker.harness, worker.harness.shell)
            worker.task.beginTask(at: worker.task.cwd, mission: nil)
            worker.task.addColumn()
            let codex = harness.restartedAgent
            harness.restartedAgent = "exit 19"
            worker.hook(.userPromptSubmit)
            worker.hook(.stop)
            plans(.init(.claude, used: 100), .init(.codex, used: 10), in: harness)
            try worker.press()
            harness.waitUntil("the uncertain launch") { !shell.resumingTasks.contains(worker.task.id) && shell.transfers.holds(worker.task.id) }
            shell.updateSidebar()
            XCTAssertEqual(worker.step, .details)
            harness.alertResponses = [.alertSecondButtonReturn]
            try worker.press()
            XCTAssertEqual(worker.step, .retry)
            harness.restartedAgent = codex
            try worker.press()
            worker.waitForAgent("codex")
            XCTAssertEqual(harness.terminalRestarts.count, 2)
        }
    }

    /// One that fails at once runs a pass of its own: the next one still
    /// starts once.
    func testTwoQueuedSwitchesEachStartOnce() throws {
        try withWorker(.claude) { first in
            let (harness, shell) = (first.harness, first.harness.shell)
            let standIn = AgentStandIn()
            defer { standIn.remove() }
            let second = try worker("Check receipts", .claude, standIn, lead: first.lead, in: harness)
            plans(.init(.claude, used: 100), .init(.codex, used: 10), in: harness)
            for worker in [first, second] {
                worker.hook(.userPromptSubmit)
                try worker.press()
            }
            for worker in [first, second] { worker.hook(.stop) }
            var tries = 0
            shell.sideEffects.taskExecutable = { _, _ in
                tries += 1
                return nil
            }
            shell.updateSidebar()
            XCTAssertEqual(tries, 2)
            XCTAssertTrue(shell.quotaHandoffs.isEmpty)
        }
    }

    /// Claude's rate limit error alone may pass in a moment: only a full
    /// limit moves the task.
    func testAPassingRateLimitMovesNothing() throws {
        try withWorker(.claude) { worker in
            let (harness, shell) = (worker.harness, worker.harness.shell)
            shell.changeSpaceDefaults(spaceID: worker.lead.space) { $0.continueAtPlanLimit = true }
            shell.refreshTaskBudgets()
            worker.hook(.userPromptSubmit)
            worker.hook(.stopFailure, errorKind: "rate_limit")
            plans(.init(.claude, used: 40), .init(.codex, used: 10), in: harness)
            shell.updateSidebar()
            XCTAssertTrue(harness.terminalRestarts.isEmpty)
            for (kind, atPlanLimit) in [("overloaded", true), ("rate_limit", false)] {
                worker.hook(.userPromptSubmit)
                worker.hook(.stopFailure, errorKind: kind, atPlanLimit: atPlanLimit)
                plans(.init(.claude, used: 100), .init(.codex, used: 10), in: harness)
                shell.updateSidebar()
                XCTAssertTrue(harness.terminalRestarts.isEmpty, kind)
                XCTAssertFalse(shell.resumingTasks.contains(worker.task.id), kind)
            }
            worker.hook(.userPromptSubmit)
            worker.hook(.stopFailure, errorKind: "rate_limit")
            shell.updateSidebar()
            worker.waitForAgent("codex")
            XCTAssertEqual(harness.terminalRestarts.count, 1)
        }
    }

    func testUnconfirmedLaunchRestoresWithoutStartingOrDeliveringAgain() throws {
        try withWorker(.claude) { worker in
            let (shell, harness, task) = (worker.harness.shell, worker.harness, worker.task)
            worker.hook(.userPromptSubmit)
            worker.hook(.stopFailure, errorKind: "rate_limit")
            plans(.init(.claude, used: 100), .init(.codex, used: 10), in: harness)
            harness.restartedAgent = "exit 19"
            continueByItself(in: worker)
            shell.updateSidebar()
            harness.waitUntil("an unconfirmed send") { shell.transfers.records[task.id]?.phase == .uncertain }
            let saved = try XCTUnwrap(shell.transfers.records[task.id])
            shell.saveState()
            shell.transfers = QuotaTransferJournal(url: shell.transfers.url)
            shell.restoreState()
            let restored = try XCTUnwrap(shell.workspaces.first { $0.id == task.id })
            let column = try XCTUnwrap(restored.columns.first { $0.agentUUID == saved.worker })
            XCTAssertNil(column.deferredAgent)
            XCTAssertTrue(shell.workerIsReserved(task.id))
            XCTAssertEqual(shell.transfers.records[task.id], saved)
            shell.updateSidebar()
            XCTAssertEqual(harness.terminalRestarts.count, 1)
        }
    }

    func testNoAccessProofKeepsSourceAlive() throws {
        try withWorker(.claude) { worker in
            let (shell, harness) = (worker.harness.shell, worker.harness)
            shell.sideEffects.quotaUsesPlan = { _, _, _, _, _ in false }
            worker.hook(.userPromptSubmit)
            worker.hook(.stopFailure, errorKind: "rate_limit")
            plans(.init(.claude, used: 100), .init(.codex, used: 10), in: harness)
            continueByItself(in: worker)
            shell.updateSidebar()
            harness.waitUntil("login checked") { !shell.resumingTasks.contains(worker.task.id) }
            XCTAssertEqual(worker.pty.foregroundProcess(snapshot: ProcessSnapshot())?.instance, worker.process)
            XCTAssertEqual(shell.toast?.message, QuotaHold.access.description)
            XCTAssertTrue(harness.terminalRestarts.isEmpty)
        }
    }

    func testPreviewIsTheFilteredPromptAndCannotAuthorizeChangedWords() throws {
        try withWorker(.claude) { worker in
            let (shell, harness, task) = (worker.harness.shell, worker.harness, worker.task)
            worker.hook(.userPromptSubmit)
            worker.hook(.stop)
            task.nextStep = "Review the invoice dates"
            task.blocker = "SOME_VARIABLE=do-not-export"
            plans(.init(.claude, used: 100), .init(.codex, used: 10), in: harness)
            harness.alertResponses = [.alertSecondButtonReturn, .alertSecondButtonReturn]
            harness.whileAlertIsUp = { _ in task.nextStep = "Check the invoice totals" }
            shell.showQuotaDetails(task)
            harness.waitUntil("the approval expired") { shell.toast?.message.contains("summary changed") == true }
            XCTAssertTrue(harness.terminalRestarts.isEmpty)
            var seen: String?
            harness.whileAlertIsUp = { alert in
                seen = ((alert.accessoryView as? NSScrollView)?.documentView as? NSTextView)?.string
            }
            shell.showQuotaDetails(task)
            worker.waitForAgent("codex")
            let preview = try XCTUnwrap(seen)
            XCTAssertTrue(preview.contains("Check the invoice totals"))
            XCTAssertFalse(preview.contains("do-not-export"))
            XCTAssertEqual(preview, shell.transfers.records[task.id]?.prompt)
            XCTAssertTrue(try XCTUnwrap(harness.terminalRestarts.first).contains(preview.shellQuoted))
        }
    }

    func testProcessAloneAndAnotherPromptCannotPublishTheRoute() throws {
        try withWorker(.claude) { worker in
            let (shell, harness, task) = (worker.harness.shell, worker.harness, worker.task)
            let mission = try XCTUnwrap(MissionStore.shared.missions.first { $0.id == task.missionID })
            worker.hook(.userPromptSubmit)
            worker.hook(.stopFailure, errorKind: "rate_limit")
            plans(.init(.claude, used: 100), .init(.codex, used: 10), in: harness)
            continueByItself(in: worker)
            shell.updateSidebar()
            harness.waitUntil("the live replacement") { shell.transfers.records[task.id]?.process != nil }
            let saved = try XCTUnwrap(shell.transfers.records[task.id])
            XCTAssertEqual(saved.phase, .launching)
            XCTAssertTrue(shell.workerIsReserved(task.id))
            worker.submit("Another prompt")
            XCTAssertEqual(shell.transfers.records[task.id], saved)
            XCTAssertEqual(MissionStore.shared.missions.first { $0.id == mission.id }?.childAgentKind, mission.childAgentKind)
            XCTAssertTrue(shell.leadTaskList(in: try XCTUnwrap(shell.profiles.first { $0.id == task.profileID }),
                                             lead: worker.lead.workspace.id).contains(saved.detail))
            worker.submit(saved.prompt)
            harness.waitUntil("a receipt for this handover") { !shell.workerIsReserved(task.id) }
            XCTAssertEqual(shell.transfers.records[task.id]?.phase, .committed)
            XCTAssertEqual(MissionStore.shared.missions.first { $0.id == mission.id }?.childAgentKind, "codex")
            XCTAssertEqual(harness.terminalRestarts.count, 1)
        }
    }

    func testRevocationAfterLaunchHoldsEvenALateReceipt() throws {
        try withWorker(.claude) { worker in
            let (shell, harness, task) = (worker.harness.shell, worker.harness, worker.task)
            worker.hook(.userPromptSubmit)
            worker.hook(.stopFailure, errorKind: "rate_limit")
            plans(.init(.claude, used: 100), .init(.codex, used: 10), in: harness)
            continueByItself(in: worker)
            shell.updateSidebar()
            harness.waitUntil("a live Codex") { shell.transfers.records[task.id]?.process != nil }
            continueByItself(false, in: worker)
            harness.waitUntil("revocation recorded") { shell.transfers.records[task.id]?.revoked == true }
            continueByItself(in: worker)
            let saved = try XCTUnwrap(shell.transfers.records[task.id])
            worker.submit(saved.prompt)
            XCTAssertTrue(shell.workerIsReserved(task.id))
            XCTAssertEqual(shell.transfers.records[task.id]?.phase, .uncertain)
            let result = try harness.callLeadTool(LeadTools.resumeTask, ["task": task.title, "agent": "claude"], lead: worker.lead)
            XCTAssertTrue(result.isError && result.text.contains("Permission was withdrawn"), result.text)
            XCTAssertEqual(harness.terminalRestarts.count, 1)
        }
    }

    func testUnverifiedToolBlocksAutomaticContinuationAndTheLeadCanSeeWhy() throws {
        try withWorker(.claude) { worker in
            let (shell, harness) = (worker.harness.shell, worker.harness)
            worker.hook(.userPromptSubmit)
            worker.hook(.preToolUse)
            worker.hook(.stopFailure, errorKind: "rate_limit")
            plans(.init(.claude, used: 100), .init(.codex, used: 10), in: harness)
            continueByItself(in: worker)
            shell.updateSidebar()
            XCTAssertFalse(shell.workerIsReserved(worker.task.id))
            let result = try harness.callLeadTool(LeadTools.listTasks, [:], lead: worker.lead)
            XCTAssertTrue(result.text.contains(QuotaHold.effect.description), result.text)
            XCTAssertTrue(harness.terminalRestarts.isEmpty)
        }
    }

    /// The Lead asks first, with the other agent chosen; nothing restarts it
    /// by itself.
    func testTheLeadAsksBeforeItContinuesWithCodex() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let lead = try harness.makeLead()
            shell.changeSpaceDefaults(spaceID: lead.space) { $0.continueAtPlanLimit = true }
            shell.refreshTaskBudgets()
            let column = try XCTUnwrap(lead.workspace.leadTerminal)
            let pty = try XCTUnwrap(column.pty)
            let old = AgentStandIn()
            defer { old.remove() }
            old.launch(in: column)
            harness.waitUntil("the Lead's Claude") { pty.foregroundProcess(snapshot: harness.shownReading())?.name == "claude" }
            let process = try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot())).instance
            let worker = Worker(harness: harness, lead: lead, task: lead.workspace, column: column, pty: pty, process: process, standIn: old, rollout: URL(fileURLWithPath: "/dev/null"))
            plans(.init(.claude, used: 100), .init(.codex, used: 10), in: harness)
            worker.hook(.userPromptSubmit)
            XCTAssertNil(worker.step, "never mid-turn")
            worker.hook(.stopFailure, errorKind: "rate_limit")
            shell.updateSidebar()
            XCTAssertTrue(harness.terminalRestarts.isEmpty)
            XCTAssertEqual(worker.step, .lead)
            var chosen: String?
            harness.whileAlertIsUp = { chosen = ($0.accessoryView as? NSPopUpButton)?.titleOfSelectedItem }
            harness.alertResponses = [.alertFirstButtonReturn]
            try worker.press()
            harness.waitUntil("the question") { !harness.alerts.isEmpty }
            XCTAssertTrue(harness.alerts.last?.hasPrefix("Restart the Lead of") == true, harness.alerts.last ?? "")
            XCTAssertTrue(chosen?.hasPrefix("Codex") == true, chosen ?? "")
            XCTAssertTrue(harness.terminalRestarts.isEmpty, "Cancel keeps it")
        }
    }
}
