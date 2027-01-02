import AppKit
import XCTest
@testable import Nirux
@testable import NiruxCore

/// Increment B end-to-end flow tests: per-space policy & ordering, task pin,
/// Antigravity verification (group, account, permissions, hooks, receipts, manual leave),
/// ten concurrent tasks across two spaces without stampedes or loops, durable waiting & recheck.
@MainActor
final class QuotaContinuityFlowTests: XCTestCase {
    private struct TaskFixture {
        let harness: UIFlowHarness
        let lead: UIFlowHarness.Lead
        let task: WorkspaceState
        let column: ColumnState
        let pty: PtySession
        let process: ProcessInstance
        let standIn: AgentStandIn
        let sessionID = UUID().uuidString

        @MainActor func claudeHook(
            _ name: AgentHookEvent.Name, errorKind: String? = nil, atPlanLimit: Bool = true, onNiruxAccount: Bool? = true
        ) {
            var event = AgentHookEvent(
                kind: .claude, name: name, agentUUID: column.agentUUID, sessionID: sessionID,
                emitterProcess: process, errorKind: errorKind, timestamp: Date().timeIntervalSince1970
            )
            event.reachedUsageLimit = errorKind == "rate_limit" && atPlanLimit
            event.onNiruxAccount = onNiruxAccount
            if let onNiruxAccount, name == .sessionStart || name == .stop {
                column.noteClaudeAccount(onNiruxAccount: onNiruxAccount, of: process, emitter: process, cwd: task.cwd)
            }
            _ = pty.applyAgentHook(event, isUserFocused: false)
        }

        @MainActor func submitReceipt(_ prompt: String, agent: CodingAgent? = nil, subagent: Bool = false) {
            let snapshot = ProcessSnapshot()
            guard let front = pty.foregroundProcess(snapshot: snapshot),
                  let running = agent ?? front.interactiveAgent,
                  let worker = column.agentUUID else { return XCTFail("No agent to confirm") }
            let session = UUID().uuidString
            let payload: [String: Any]
            switch running {
            case .codex:
                payload = ["type": "agent-turn-complete", "thread-id": session, "input-messages": [prompt]]
            case .claude:
                payload = ["hook_event_name": "UserPromptSubmit", "session_id": session, "prompt": prompt]
            case .agy:
                payload = [
                    "hookEventName": "SessionStart",
                    "conversationId": session,
                    "rootConversationId": subagent ? UUID().uuidString : session
                ]
            default:
                return XCTFail("Unsupported agent")
            }
            let hooks = AgentHookCenter()
            hooks.resolver = { harness.shell.resolveAgentColumn(uuid: $0) }
            guard let event = AgentHookEvent(
                kind: running, payload: payload, env: ["NIRUX_AGENT_UUID": worker, "NIRUX_WORKSPACE_ID": task.id],
                now: Date().timeIntervalSince1970, emitterProcess: front.instance
            ), let applied = hooks.dispatch(event) else { return XCTFail("Missing hook") }
            harness.shell.applyAgentHookEvents([applied])
        }
    }

    private func setStandings(_ plans: [PlanFixture], agy: AgyQuota? = nil, in harness: UIFlowHarness, now: TimeInterval? = nil) {
        let now = now ?? Date().timeIntervalSince1970
        let base = PlanFixture.standings(plans, now: now)
        let agyStandings = agy.map { PlanStanding.all(limits: [], agy: $0, running: [], now: now, calendar: .current) } ?? []
        let all = base + agyStandings
        harness.shell.usageWindowQuota = { (all, "") }
    }

    private func makeTask(
        _ title: String, agent: CodingAgent = .claude, standIn: AgentStandIn, lead: UIFlowHarness.Lead, in harness: UIFlowHarness,
        extraArguments: [String: Any] = [:]
    ) throws -> TaskFixture {
        var args: [String: Any] = ["description": title, "repo": LeadTools.noRepository]
        for (k, v) in extraArguments { args[k] = v }
        let started = try harness.callLeadTool(LeadTools.startTask, args, lead: lead)
        XCTAssertFalse(started.isError, started.text)
        let task = try XCTUnwrap(harness.shell.workspaces.first { $0.title == title && $0.profileID == lead.space })
        let column = try XCTUnwrap(task.columns.first)
        let pty = try XCTUnwrap(column.pty)
        standIn.launch(in: column, as: agent)
        harness.waitUntil("original worker \(title)") { pty.foregroundProcess(snapshot: harness.shownReading())?.name == agent.rawValue }
        let process = try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot())).instance
        return TaskFixture(harness: harness, lead: lead, task: task, column: column, pty: pty, process: process, standIn: standIn)
    }

    private func wireStandInRestart(for target: CodingAgent, replacement: AgentStandIn, in harness: UIFlowHarness) {
        let args = target == .agy ? ["-i"] : ["--"]
        let standIn = replacement.command(named: target.rawValue, arguments: args)
        harness.restartedAgent = standIn
        let restart = harness.shell.sideEffects.restartTaskTerminal
        harness.shell.sideEffects.restartTaskTerminal = { [weak harness] column, command, canStop, starts in
            if harness?.restartedAgent.hasPrefix(standIn) == true, let prompt = command.range(of: "'[Nirux] Continue this task") {
                harness?.restartedAgent = standIn + " " + command[prompt.lowerBound...]
            }
            restart(column, command, canStop, starts)
        }
    }

    /// Wrong Antigravity group, wrong Claude account, discordant Opus refusal, and pinned task all hold safely.
    func testWrongAgyGroupWrongAccountDiscordantOpusAndPinnedTask() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let lead = try harness.makeLead()
            shell.sideEffects.quotaUsesPlan = { _, _, _, _, _ in true }
            shell.sideEffects.validateTaskAgent = { selection, _ in selection }
            let now = Date().timeIntervalSince1970
            let standIn1 = AgentStandIn(), standIn2 = AgentStandIn(), standIn3 = AgentStandIn(), standIn4 = AgentStandIn()
            defer { [standIn1, standIn2, standIn3, standIn4].forEach { $0.remove() } }

            // Configure space: Automatic, Claude -> Codex -> Agy(gemini-pro in Gemini Models)
            shell.changeSpaceDefaults(spaceID: lead.space) {
                $0.quotaContinuityMode = .automatic
                $0.continueAtPlanLimit = true
                $0.quotaContinuityDestinations = [
                    .init(provider: .claude),
                    .init(provider: .codex),
                    .init(provider: .agy, model: "gemini-pro", modelGroup: "Gemini Models")
                ]
            }
            shell.refreshTaskBudgets()

            let tWrongGroup = try makeTask("Wrong agy group", standIn: standIn1, lead: lead, in: harness)
            let tOtherAccount = try makeTask("Other Claude account", standIn: standIn2, lead: lead, in: harness)
            let tPinned = try makeTask("Pinned Opus", standIn: standIn3, lead: lead, in: harness, extraArguments: ["model": "opus"])
            XCTAssertEqual(tPinned.task.quotaPreference, .pinned, "Explicit model creation pins the task")

            // 1. Discordant Opus refusal while aggregate Claude meter still shows room (40% used) -> ask, never auto-switch
            tWrongGroup.claudeHook(.sessionStart, onNiruxAccount: true)
            tWrongGroup.claudeHook(.userPromptSubmit)
            tWrongGroup.claudeHook(.stopFailure, errorKind: "rate_limit", atPlanLimit: true)
            setStandings([.init(.claude, used: 40), .init(.codex, used: 10)], in: harness, now: now)
            shell.updateSidebar()
            XCTAssertTrue(harness.terminalRestarts.isEmpty, "Discordant Opus refusal never auto-switches")
            let discordantDiag = shell.quotaDiagnostic(tWrongGroup.task, snapshot: ProcessSnapshot(), now: now) ?? ""
            XCTAssertTrue(discordantDiag.contains("disagree"), discordantDiag)

            // 2. Claude full, Codex full, Agy has DIFFERENT group open (95%) while Gemini Models is 0% -> hold:capacity
            let wrongGroupAgy = AgyQuota(
                buckets: [
                    .init(group: "Gemini Models", window: "5h", fraction: 0, resetsAt: now + 3600),
                    .init(group: "Claude and GPT models", window: "5h", fraction: 0.95, resetsAt: now + 3600)
                ],
                reportedAt: now,
                modelsByGroup: ["Gemini Models": ["gemini-pro"], "Claude and GPT models": ["other-model"]]
            )
            setStandings([.init(.claude, used: 100), .init(.codex, used: 100)], agy: wrongGroupAgy, in: harness, now: now)
            shell.updateSidebar()
            XCTAssertTrue(harness.terminalRestarts.isEmpty, "Other open agy group must not satisfy exhausted target group")
            XCTAssertEqual(shell.transfers.waits[tWrongGroup.task.id]?.code, "hold:capacity")

            // 3. Claude worker on another account refuses auto-switch even when Codex has room
            tOtherAccount.claudeHook(.sessionStart, onNiruxAccount: false)
            tOtherAccount.claudeHook(.userPromptSubmit)
            tOtherAccount.claudeHook(.stopFailure, errorKind: "rate_limit", atPlanLimit: true)
            tPinned.claudeHook(.sessionStart, onNiruxAccount: true)
            tPinned.claudeHook(.userPromptSubmit)
            tPinned.claudeHook(.stopFailure, errorKind: "rate_limit", atPlanLimit: true)

            // Keep tWrongGroup pinned now so we isolate tOtherAccount & tPinned with Codex open
            shell.setTaskQuotaPreference(.pinned, for: tWrongGroup.task)
            setStandings([.init(.claude, used: 100), .init(.codex, used: 10)], in: harness, now: now)
            shell.updateSidebar()
            XCTAssertTrue(harness.terminalRestarts.isEmpty, "Pinned tasks and other-account Claude workers never auto-switch")
            let pinnedDiag = shell.quotaDiagnostic(tPinned.task, snapshot: ProcessSnapshot(), now: now) ?? ""
            XCTAssertTrue(pinnedDiag.contains("pinned"), pinnedDiag)

            // 4. Environment override blocks Agy even when its exact group is ready
            let tEnvBlocked = try makeTask("Env blocked", standIn: standIn4, lead: lead, in: harness)
            shell.changeSpaceDefaults(spaceID: lead.space) {
                $0.environment = [.init(name: "GEMINI_API_KEY", value: "pay-per-token")]
            }
            shell.refreshTaskBudgets()
            let readyAgy = AgyQuota(
                buckets: [.init(group: "Gemini Models", window: "5h", fraction: 0.85, resetsAt: now + 3600)],
                reportedAt: now,
                modelsByGroup: ["Gemini Models": ["gemini-pro"]]
            )
            tEnvBlocked.claudeHook(.sessionStart, onNiruxAccount: true)
            tEnvBlocked.claudeHook(.userPromptSubmit)
            tEnvBlocked.claudeHook(.stopFailure, errorKind: "rate_limit", atPlanLimit: true)
            setStandings([.init(.claude, used: 100), .init(.codex, used: 100)], agy: readyAgy, in: harness, now: now)
            shell.updateSidebar()
            XCTAssertTrue(harness.terminalRestarts.isEmpty, "API key override must block Antigravity fallback")
            XCTAssertEqual(shell.transfers.waits[tEnvBlocked.task.id]?.code, "hold:access")
        }
    }

    /// Verified Claude -> Agy handoff (when Codex is out), requiring hook-bound main conversation receipt;
    /// leaving Agy automatically stays manual because agy lacks structured turn-end quota proof.
    func testVerifiedAgyHandoffRequiresConversationReceiptAndLeavingAgyStaysManual() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let lead = try harness.makeLead()
            shell.sideEffects.quotaUsesPlan = { _, _, _, _, _ in true }
            shell.sideEffects.taskExecutable = { _, _ in "/usr/bin/true" }
            let now = Date().timeIntervalSince1970
            let old = AgentStandIn(), replacement = AgentStandIn()
            defer { old.remove(); replacement.remove() }
            wireStandInRestart(for: .agy, replacement: replacement, in: harness)

            shell.changeSpaceDefaults(spaceID: lead.space) {
                $0.quotaContinuityMode = .automatic
                $0.continueAtPlanLimit = true
                $0.agyLaunchMode = .acceptEdits
                $0.quotaContinuityDestinations = [
                    .init(provider: .claude),
                    .init(provider: .codex),
                    .init(provider: .agy, model: "gemini-pro", modelGroup: "Gemini Models")
                ]
            }
            shell.refreshTaskBudgets()

            let worker = try makeTask("Agy verified relay", standIn: old, lead: lead, in: harness)
            let mission = try XCTUnwrap(MissionStore.shared.missions.first { $0.id == worker.task.missionID })
            worker.claudeHook(.sessionStart, onNiruxAccount: true)
            worker.claudeHook(.userPromptSubmit)
            worker.claudeHook(.stopFailure, errorKind: "rate_limit", atPlanLimit: true)

            let readyAgy = AgyQuota(
                buckets: [.init(group: "Gemini Models", window: "5h", fraction: 0.85, resetsAt: now + 3600)],
                reportedAt: now,
                modelsByGroup: ["Gemini Models": ["gemini-pro"]]
            )
            setStandings([.init(.claude, used: 100), .init(.codex, used: 100)], agy: readyAgy, in: harness, now: now)
            shell.updateSidebar()

            harness.waitUntil("live agy process") { shell.transfers.records[worker.task.id]?.process != nil }
            let launched = try XCTUnwrap(shell.transfers.records[worker.task.id])
            XCTAssertEqual(launched.phase, .launching)
            XCTAssertEqual(launched.handoff.to, .agy)
            XCTAssertEqual(launched.handoff.targetModel, "gemini-pro")
            XCTAssertTrue(shell.workerIsReserved(worker.task.id), "Live agy PID alone cannot publish Mission route")
            XCTAssertEqual(MissionStore.shared.missions.first { $0.id == mission.id }?.childAgentKind, "claude")

            // Subagent SessionStart must not confirm
            worker.submitReceipt(launched.prompt, agent: .agy, subagent: true)
            XCTAssertEqual(shell.transfers.records[worker.task.id]?.phase, .launching)

            // Matching main SessionStart confirms and publishes route
            worker.submitReceipt(launched.prompt, agent: .agy, subagent: false)
            harness.waitUntil("agy transfer committed") { shell.transfers.records[worker.task.id]?.phase == .committed }
            XCTAssertFalse(shell.workerIsReserved(worker.task.id))
            XCTAssertEqual(MissionStore.shared.missions.first { $0.id == mission.id }?.childAgentKind, "agy")

            // Now Agy itself becomes exhausted: leaving Agy automatically must ask manually, never auto-switch
            let outAgy = AgyQuota(
                buckets: [.init(group: "Gemini Models", window: "5h", fraction: 0, resetsAt: now + 3600)],
                reportedAt: now + 10,
                modelsByGroup: ["Gemini Models": ["gemini-pro"]]
            )
            setStandings([.init(.claude, used: 10), .init(.codex, used: 10)], agy: outAgy, in: harness, now: now + 10)
            worker.pty.onProgramStatus?(.init(state: .error, kind: nil, message: nil, agent: .agy))
            shell.updateSidebar()
            XCTAssertEqual(harness.terminalRestarts.count, 1, "Leaving agy never auto-switches without structured turn-end proof")
            let leaveDiag = shell.quotaDiagnostic(worker.task, snapshot: ProcessSnapshot(), now: now + 10) ?? ""
            XCTAssertTrue(leaveDiag.contains("structured turn-end"), leaveDiag)
        }
    }

    private func makeSpaceLead(named name: String, in harness: UIFlowHarness) throws -> UIFlowHarness.Lead {
        let shell = harness.shell
        shell.projectBoardClient = ProjectBoardFlowTests.FakeGitHub(openPullRequests: "[]", runs: "[]")
        XCTAssertTrue(Persistence.updateSettings(liveLayout: shell.persistedState()) { $0.missionHandoffsEnabled = false })
        let folder = URL(fileURLWithPath: harness.home).appendingPathComponent("space-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let anchor = SpaceAnchor(kind: .folder(path: folder.path), name: name, isDefault: true)
        let space = shell.workspaceStore.createProfile(named: name, anchors: [anchor], select: true).id
        shell.changeSpaceDefaults(spaceID: space) { $0.leadGroupsResults = false }
        shell.startLead(spaceID: space)
        let workspace = try XCTUnwrap(shell.leadWorkspace(inSpace: space))
        return UIFlowHarness.Lead(space: space, workspace: workspace, agentUUID: try XCTUnwrap(workspace.columns.first?.agentUUID))
    }

    /// Ten concurrent tasks across two spaces: one launch per destination at a time, foreground priority,
    /// cross-space fairness, progressive release on confirmation, zero stampede, zero loops.
    func testTenConcurrentTasksAcrossTwoSpacesArbitrateFairlyWithoutStampede() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let leadA = try makeSpaceLead(named: "Space Alpha", in: harness)
            let leadB = try makeSpaceLead(named: "Space Beta", in: harness)
            shell.sideEffects.quotaUsesPlan = { _, _, _, _, _ in true }
            shell.sideEffects.taskExecutable = { _, _ in "/usr/bin/true" }

            for space in [leadA.space, leadB.space] {
                shell.changeSpaceDefaults(spaceID: space) {
                    $0.quotaContinuityMode = .automatic
                    $0.continueAtPlanLimit = true
                }
            }
            shell.refreshTaskBudgets()

            let replacement = AgentStandIn()
            defer { replacement.remove() }
            wireStandInRestart(for: .codex, replacement: replacement, in: harness)

            var standIns: [AgentStandIn] = []
            defer { standIns.forEach { $0.remove() } }
            var tasksA: [TaskFixture] = []
            var tasksB: [TaskFixture] = []
            for i in 1...5 {
                let sA = AgentStandIn(); standIns.append(sA)
                tasksA.append(try makeTask("Alpha \(i)", standIn: sA, lead: leadA, in: harness))
                let sB = AgentStandIn(); standIns.append(sB)
                tasksB.append(try makeTask("Beta \(i)", standIn: sB, lead: leadB, in: harness))
            }
            let allTasks = tasksA + tasksB
            XCTAssertEqual(allTasks.count, 10)

            // Focus Beta 3 so foreground priority is tested
            shell.focusWorkspace(id: tasksB[2].task.id)
            for item in allTasks {
                item.claudeHook(.sessionStart, onNiruxAccount: true)
                item.claudeHook(.userPromptSubmit)
                item.claudeHook(.stopFailure, errorKind: "rate_limit", atPlanLimit: true)
            }

            setStandings([.init(.claude, used: 100), .init(.codex, used: 10)], in: harness)
            shell.updateSidebar()

            // Anti-stampede: ONLY 1 task reserves/launches on Codex, and it must be the foreground task (Beta 3)!
            harness.waitUntil("first arbitrated launch") { shell.transfers.records[tasksB[2].task.id]?.process != nil }
            XCTAssertEqual(shell.transfers.records.values.filter { $0.phase.holdsMail }.count, 1)
            XCTAssertEqual(shell.transfers.waits.count, 9, "Other 9 tasks wait durably in queue")
            XCTAssertEqual(harness.terminalRestarts.count, 1)

            // Confirm Beta 3 -> Space Beta was just served, so unfocus and check that Space Alpha gets next!
            let firstRecord = try XCTUnwrap(shell.transfers.records[tasksB[2].task.id])
            tasksB[2].submitReceipt(firstRecord.prompt, agent: .codex)
            harness.waitUntil("first committed") { shell.transfers.records[tasksB[2].task.id]?.phase == .committed }

            // Move focus to Lead A (not a waiting task) so cross-space fairness drives selection
            shell.focusLead(leadA.workspace)
            var servedSpaces: [String] = [leadB.space]

            // Drain the remaining 9 tasks one by one, checking fairness and single-active-launch invariant
            for step in 2...10 {
                shell.updateSidebar()
                harness.waitUntil("launch #\(step)") {
                    shell.transfers.records.values.contains { $0.phase == .launching && $0.process != nil }
                }
                let active = shell.transfers.records.values.filter { $0.phase.holdsMail }
                XCTAssertEqual(active.count, 1, "At most one active launch per destination at step \(step)")
                let current = try XCTUnwrap(active.first)
                servedSpaces.append(current.source.space)
                let fixture = try XCTUnwrap(allTasks.first { $0.task.id == current.task })
                fixture.submitReceipt(current.prompt, agent: .codex)
                harness.waitUntil("commit #\(step)") { shell.transfers.records[current.task]?.phase == .committed }
            }

            XCTAssertEqual(harness.terminalRestarts.count, 10, "Each of the 10 tasks switched exactly once")
            XCTAssertTrue(shell.transfers.waits.isEmpty)
            // After Beta 3, fairness must pick Alpha next (not all 5 Betas first)
            XCTAssertEqual(servedSpaces[0], leadB.space)
            XCTAssertEqual(servedSpaces[1], leadA.space)
            XCTAssertEqual(servedSpaces[2], leadB.space)
            XCTAssertEqual(servedSpaces[3], leadA.space)
        }
    }

    /// Claude's limit isn't read again while its task waits: the reading that
    /// proved it full holds until its reset.
    func testALongWaitStartsOnceCodexHasRoom() throws {
        try withWaitingTask(codexResetsIn: 1800) { harness, waiting, now in
            let shell = harness.shell
            let wait = try XCTUnwrap(shell.transfers.waits[waiting.task.id])
            shell.runQuotaHandoffs(snapshot: ProcessSnapshot(), now: now + 5)
            XCTAssertEqual(shell.transfers.waits[waiting.task.id], wait, "nothing new to save")
            let row = try XCTUnwrap(shell.sidebar.lastInfos.first { $0.id == waiting.task.id })
            XCTAssertEqual(row.rowSummary.status.text, "Stopped · API error", "the wait is beside it: nothing to fix")

            var rechecks = 0
            shell.triggerQuotaRecheck = { rechecks += 1 }
            let claude = PlanFixture(.claude, used: 100, age: 2400, resetsIn: 4 * 3600)
            setStandings([claude], in: harness, now: now)
            shell.runQuotaHandoffs(snapshot: ProcessSnapshot(), now: now + 2000)
            shell.runQuotaHandoffs(snapshot: ProcessSnapshot(), now: now + 2005)
            XCTAssertEqual(rechecks, 1)
            XCTAssertEqual(shell.transfers.waits[waiting.task.id]?.needsRecheck, true)
            XCTAssertTrue(harness.terminalRestarts.isEmpty, "a reset is no reading")

            setStandings([claude, .init(.codex, used: 10)], in: harness, now: now)
            shell.runQuotaHandoffs(snapshot: ProcessSnapshot(), now: now + 2010)
            harness.waitUntil("Codex starts") { shell.transfers.records[waiting.task.id]?.process != nil }
            XCTAssertNil(shell.transfers.waits[waiting.task.id])
            waiting.submitReceipt(try XCTUnwrap(shell.transfers.records[waiting.task.id]).prompt, agent: .codex)
            harness.waitUntil("Codex has it") { shell.transfers.records[waiting.task.id]?.phase == .committed && shell.resumingTasks.isEmpty }
            XCTAssertEqual(harness.terminalRestarts.count, 1)
        }
    }

    /// Claude's window ended and nothing read the next one: the wait stays in
    /// sight until the user goes on.
    func testAWaitOutlivesItsResetUntilTheUserGoesOn() throws {
        try withWaitingTask(codexResetsIn: 5 * 3600) { harness, waiting, now in
            let shell = harness.shell
            setStandings([.init(.codex, used: 100, resetsIn: 5 * 3600)], in: harness, now: now)
            shell.runQuotaHandoffs(snapshot: ProcessSnapshot(), now: now + 4 * 3600 + 5)
            XCTAssertEqual(shell.transfers.waits[waiting.task.id]?.needsRecheck, true)
            XCTAssertEqual(shell.handoffOffer(of: waiting.task, snapshot: ProcessSnapshot())?.detail, "Waiting for a fresh reading")
            waiting.claudeHook(.userPromptSubmit)
            shell.runQuotaHandoffs(snapshot: ProcessSnapshot(), now: now + 4 * 3600 + 10)
            XCTAssertNil(shell.transfers.waits[waiting.task.id])
            XCTAssertTrue(harness.terminalRestarts.isEmpty)
        }
    }

    /// The plan's limit cut the turn: once it resets, the room it shows
    /// doesn't make that one model's refusal.
    func testAProvenCutIsNoModelRefusalOnceThePlanHasRoom() throws {
        try withWaitingTask(codexResetsIn: 1800) { harness, waiting, now in
            let shell = harness.shell
            setStandings([.init(.claude, used: 5), .init(.codex, used: 10)], in: harness, now: now)
            shell.updateSidebar()
            XCTAssertNil(shell.quotaDiagnostic(waiting.task, snapshot: ProcessSnapshot(), now: now))
            XCTAssertNil(shell.handoffOffer(of: waiting.task, snapshot: ProcessSnapshot()))
        }
    }

    /// Claude's plan cut `waiting`'s turn, and Codex's is full.
    private func withWaitingTask(
        codexResetsIn: TimeInterval, _ body: @MainActor (UIFlowHarness, TaskFixture, TimeInterval) throws -> Void
    ) throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let lead = try harness.makeLead()
            shell.sideEffects.quotaUsesPlan = { _, _, _, _, _ in true }
            shell.sideEffects.taskExecutable = { _, _ in "/usr/bin/true" }
            let old = AgentStandIn(), replacement = AgentStandIn()
            defer {
                old.remove()
                replacement.remove()
            }
            wireStandInRestart(for: .codex, replacement: replacement, in: harness)
            shell.changeSpaceDefaults(spaceID: lead.space) { $0.quotaContinuityMode = .automatic }
            shell.refreshTaskBudgets()
            let waiting = try makeTask("Waiting on Codex", standIn: old, lead: lead, in: harness)
            waiting.claudeHook(.sessionStart)
            waiting.claudeHook(.userPromptSubmit)
            waiting.claudeHook(.stopFailure, errorKind: "rate_limit")
            let now = Date().timeIntervalSince1970
            setStandings([.init(.claude, used: 100, resetsIn: 4 * 3600), .init(.codex, used: 100, resetsIn: codexResetsIn)], in: harness, now: now)
            shell.updateSidebar()
            XCTAssertEqual(shell.transfers.waits[waiting.task.id]?.code, "hold:capacity")
            try body(harness, waiting, now)
        }
    }

    /// Durable wait survives restart, triggers recheck on reset without assuming capacity,
    /// resumes original session when Claude returns fresh, and never switches an already-moved Codex task back.
    func testDurableWaitSurvivesRestartRechecksAtResetAndNeverForcesSwitchBack() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let lead = try harness.makeLead()
            shell.sideEffects.quotaUsesPlan = { _, _, _, _, _ in true }
            shell.sideEffects.taskExecutable = { _, _ in "/usr/bin/true" }
            let now = Date().timeIntervalSince1970
            let old1 = AgentStandIn(), old2 = AgentStandIn(), replacement = AgentStandIn()
            defer { old1.remove(); old2.remove(); replacement.remove() }
            wireStandInRestart(for: .codex, replacement: replacement, in: harness)

            shell.changeSpaceDefaults(spaceID: lead.space) {
                $0.quotaContinuityMode = .automatic
                $0.continueAtPlanLimit = true
            }
            shell.refreshTaskBudgets()

            // Task 1 moves to Codex while Codex has room
            let moved = try makeTask("Already on Codex", standIn: old1, lead: lead, in: harness)
            moved.claudeHook(.sessionStart, onNiruxAccount: true)
            moved.claudeHook(.userPromptSubmit)
            moved.claudeHook(.stopFailure, errorKind: "rate_limit", atPlanLimit: true)
            setStandings([.init(.claude, used: 100), .init(.codex, used: 10)], in: harness, now: now)
            shell.updateSidebar()
            harness.waitUntil("moved launching") { shell.transfers.records[moved.task.id]?.process != nil }
            moved.submitReceipt(try XCTUnwrap(shell.transfers.records[moved.task.id]).prompt, agent: .codex)
            harness.waitUntil("moved committed") { shell.transfers.records[moved.task.id]?.phase == .committed }

            // Task 2 hits Claude limit while Codex is also out -> durable wait recorded
            let waiting = try makeTask("Waiting on reset", standIn: old2, lead: lead, in: harness)
            waiting.claudeHook(.sessionStart, onNiruxAccount: true)
            waiting.claudeHook(.userPromptSubmit)
            waiting.claudeHook(.stopFailure, errorKind: "rate_limit", atPlanLimit: true)
            setStandings([.init(.claude, used: 100, resetsIn: 600), .init(.codex, used: 100, resetsIn: 1200)], in: harness, now: now)
            shell.updateSidebar()

            let savedWait = try XCTUnwrap(shell.transfers.waits[waiting.task.id])
            XCTAssertEqual(savedWait.code, "hold:capacity")
            XCTAssertNotNil(savedWait.nextCheckAt)
            let summary = try XCTUnwrap(shell.quotaPopoverSummary())
            XCTAssertTrue(summary.hasWaiting)
            XCTAssertTrue(summary.detail?.contains("1 waiting") == true, summary.detail ?? "")

            // Simulate restart: wait persists and does not assume capacity
            shell.saveState()
            shell.transfers = QuotaTransferJournal(url: shell.transfers.url)
            shell.restoreState()
            XCTAssertEqual(shell.transfers.waits[waiting.task.id]?.id, savedWait.id)

            // Time passes reset -> triggers recheck callback, marks needsRecheck, still launches nothing blindly
            var recheckCalls = 0
            shell.triggerQuotaRecheck = { recheckCalls += 1 }
            shell.runQuotaHandoffs(snapshot: ProcessSnapshot(), now: now + 700)
            XCTAssertEqual(recheckCalls, 1)
            XCTAssertEqual(shell.transfers.waits[waiting.task.id]?.needsRecheck, true)
            XCTAssertEqual(harness.terminalRestarts.count, 1)

            // Fresh reading arrives showing Claude has room again: wait clears, original stays on Claude,
            // and the task already on Codex stays on Codex (no forced switch back).
            setStandings([.init(.claude, used: 5), .init(.codex, used: 20)], in: harness, now: now + 705)
            shell.runQuotaHandoffs(snapshot: ProcessSnapshot(), now: now + 705)
            XCTAssertNil(shell.transfers.waits[waiting.task.id])
            XCTAssertEqual(harness.terminalRestarts.count, 1, "No forced switch back for already-moved Codex task")
        }
    }
}
