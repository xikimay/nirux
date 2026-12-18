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
        let sessionID = UUID().uuidString

        @MainActor func hook(_ name: AgentHookEvent.Name, errorKind: String? = nil, inBackground: Bool? = nil) {
            var event = AgentHookEvent(
                kind: .claude, name: name, agentUUID: column.agentUUID, sessionID: sessionID, emitterProcess: process,
                errorKind: errorKind, timestamp: Date().timeIntervalSince1970
            )
            event.hasBackgroundWork = inBackground
            _ = pty.applyAgentHook(event, isUserFocused: false)
        }

        @MainActor func codex(_ state: AgentProgramStatus.State) {
            pty.onProgramStatus?(AgentProgramStatus(state: state, kind: nil, message: nil, agent: .codex))
        }

        @MainActor var step: SidebarHandoffOffer.Step? {
            harness.shell.handoffOffer(of: task, snapshot: ProcessSnapshot())?.step
        }

        @MainActor func press() { harness.shell.takeQuotaHandoff(of: task) }

        @MainActor func waitForAgent(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
            harness.waitUntil("\(name) in the task's terminal", file: file, line: line) {
                !harness.shell.resumingTasks.contains(task.id) && pty.foregroundProcess(snapshot: harness.shownReading())?.name == name
            }
        }
    }

    private func plans(_ plans: PlanFixture..., in harness: UIFlowHarness) {
        let standings = PlanFixture.standings(plans, now: Date().timeIntervalSince1970)
        harness.shell.usageWindowQuota = { (standings, "") }
    }

    private func withWorker(_ agent: CodingAgent, _ body: @MainActor (Worker) throws -> Void) throws {
        try UIFlowHarness.run { harness in
            let lead = try harness.makeLead()
            let old = AgentStandIn(), replacement = AgentStandIn()
            defer {
                old.remove()
                replacement.remove()
            }
            let title = "Review invoices"
            let started = try harness.callLeadTool(LeadTools.startTask, ["description": title, "repo": LeadTools.noRepository], lead: lead)
            XCTAssertFalse(started.isError, started.text)
            let task = try XCTUnwrap(harness.shell.workspaces.first { $0.title == title })
            let column = try XCTUnwrap(task.columns.first)
            let pty = try XCTUnwrap(column.pty)
            old.launch(in: column, as: agent)
            harness.waitUntil("the original worker") { pty.foregroundProcess(snapshot: harness.shownReading())?.name == agent.rawValue }
            let process = try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot())).instance
            harness.restartedAgent = replacement.command(named: agent == .claude ? "codex" : "claude")
            try body(Worker(harness: harness, lead: lead, task: task, column: column, pty: pty, process: process))
        }
    }

    /// At rest, the press switches at once: same task, Mission, folder and
    /// files; the space's next tasks follow while the limit is full.
    func testClaudeAtRestContinuesWithCodexAndSoDoTheNextTasks() throws {
        try withWorker(.claude) { worker in
            let (harness, shell, task) = (worker.harness, worker.harness.shell, worker.task)
            let mission = try XCTUnwrap(MissionStore.shared.missions.first { $0.id == task.missionID })
            let file = URL(fileURLWithPath: task.cwd).appendingPathComponent("pending.txt")
            try Data("unfinished".utf8).write(to: file)
            task.nextStep = "Keep the invoice format"
            task.blocker = "Key ghp_\(String(repeating: "a1B2", count: 9)) expired"
            worker.hook(.userPromptSubmit)
            worker.hook(.stop)
            plans(.init(.claude, used: 40), .init(.codex, used: 10), in: harness)
            XCTAssertNil(worker.step, "nothing to fear")

            plans(.init(.claude, used: 100), .init(.codex, used: 10), in: harness)
            XCTAssertEqual(worker.step, .now)
            XCTAssertEqual(shell.defaultTaskAgent(forSpace: worker.lead.space), .claude, "the user chose nothing yet")
            worker.press()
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

            XCTAssertEqual(shell.defaultTaskAgent(forSpace: worker.lead.space), .codex)
            XCTAssertNil(SpaceDefaultsStore.defaults(forSpace: worker.lead.space).agent, "the space's default is untouched")
            plans(.init(.claude, used: 2), .init(.codex, used: 20), in: harness)
            shell.updateSidebar()
            XCTAssertEqual(shell.defaultTaskAgent(forSpace: worker.lead.space), .claude, "Claude is back")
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
            worker.press()
            XCTAssertEqual(worker.step, .queued)
            worker.press()
            XCTAssertEqual(worker.step, .atTurnEnd, "cancelled")
            worker.hook(.stop)
            shell.updateSidebar()
            XCTAssertTrue(harness.terminalRestarts.isEmpty)

            worker.hook(.userPromptSubmit)
            worker.press()
            worker.hook(.stop, inBackground: true)
            shell.updateSidebar()
            XCTAssertEqual(worker.step, .queued, "a command still runs in the background")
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

    func testADraftIsNeverLost() throws {
        try withWorker(.claude) { worker in
            let (harness, shell) = (worker.harness, worker.harness.shell)
            plans(.init(.claude, used: 100), .init(.codex, used: 10), in: harness)
            worker.hook(.userPromptSubmit)
            worker.press()
            worker.pty.sendRaw("Keep this")
            worker.hook(.stop)
            shell.updateSidebar()
            XCTAssertTrue(shell.quotaHandoffs.isEmpty)
            XCTAssertEqual(shell.toast?.message, "“Review invoices” didn’t switch to Codex: its prompt holds a draft.")
            worker.press()
            XCTAssertEqual(shell.toast?.message, "“Review invoices” has an unsent draft. Send or clear it, then continue with Codex.")
            XCTAssertTrue(harness.terminalRestarts.isEmpty)
            XCTAssertTrue(harness.alerts.isEmpty, "no offer to discard it")
            XCTAssertEqual(worker.pty.foregroundProcess(snapshot: ProcessSnapshot())?.instance, worker.process)
        }
    }

    /// Codex cut short by its full limit goes on with Claude where the space
    /// says so. A launch that fails leaves a retry to the user, never a loop.
    func testAFullLimitHandsCodexsTaskToClaudeOnceWhereTheSpaceAllowsIt() throws {
        try withWorker(.codex) { worker in
            let (harness, shell) = (worker.harness, worker.harness.shell)
            let claude = harness.restartedAgent
            worker.codex(.working)
            worker.codex(.error)
            plans(.init(.codex, used: 100), .init(.claude, used: 10), in: harness)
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
            harness.waitUntil("the failed launch") { !shell.resumingTasks.contains(worker.task.id) && shell.quotaHandoffs[worker.task.id] != nil }
            XCTAssertTrue(harness.terminalRestarts.last?.contains("Codex stopped mid-turn") == true, harness.terminalRestarts.last ?? "")
            shell.updateSidebar()
            shell.updateSidebar()
            XCTAssertEqual(harness.terminalRestarts.count, 1, "no loop")
            XCTAssertEqual(worker.step, .retry)

            harness.restartedAgent = claude
            worker.press()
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
            XCTAssertEqual(pane.planLimitSwitch.state, .off)
            @MainActor func set(_ state: NSControl.StateValue) {
                pane.planLimitSwitch.state = state
                pane.planLimitSwitch.sendAction(pane.planLimitSwitch.action, to: pane.planLimitSwitch.target)
            }
            set(.on)
            XCTAssertEqual(SpaceDefaultsStore.defaults(forSpace: lead.space).continueAtPlanLimit, true)
            XCTAssertEqual(shell.handoffSpaces, [lead.space])
            @MainActor func launch(_ arguments: [String: Any]) throws -> String {
                let title = "Task \(harness.agentLaunches.count)"
                let before = harness.agentLaunches.count
                let started = try harness.callLeadTool(
                    LeadTools.startTask, ["description": title, "repo": LeadTools.noRepository].merging(arguments) { $1 }, lead: lead
                )
                XCTAssertFalse(started.isError, started.text)
                harness.waitUntil("its launch") { harness.agentLaunches.count > before }
                return try XCTUnwrap(harness.agentLaunches.last)
            }
            XCTAssertTrue(try launch([:]).hasPrefix("command codex"))
            XCTAssertTrue(try launch(["agent": "claude"]).hasPrefix("command claude"))
            XCTAssertTrue(try launch(["model": "opus"]).hasPrefix("command claude"))
            set(.off)
            XCTAssertNil(SpaceDefaultsStore.defaults(forSpace: lead.space).continueAtPlanLimit, "its default writes nothing")
            XCTAssertTrue(shell.handoffSpaces.isEmpty)
            XCTAssertTrue(try launch([:]).hasPrefix("command claude"))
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
            worker.hook(.userPromptSubmit)
            worker.hook(.stopFailure, errorKind: "overloaded")
            plans(.init(.claude, used: 100), .init(.codex, used: 10), in: harness)
            shell.updateSidebar()
            XCTAssertTrue(harness.terminalRestarts.isEmpty)
            worker.hook(.userPromptSubmit)
            worker.hook(.stopFailure, errorKind: "rate_limit")
            shell.updateSidebar()
            worker.waitForAgent("codex")
            XCTAssertEqual(harness.terminalRestarts.count, 1)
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
            let worker = Worker(harness: harness, lead: lead, task: lead.workspace, column: column, pty: pty, process: process)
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
            worker.press()
            harness.waitUntil("the question") { !harness.alerts.isEmpty }
            XCTAssertTrue(harness.alerts.last?.hasPrefix("Restart the Lead of") == true, harness.alerts.last ?? "")
            XCTAssertTrue(chosen?.hasPrefix("Codex") == true, chosen ?? "")
            XCTAssertTrue(harness.terminalRestarts.isEmpty, "Cancel keeps it")
        }
    }
}
