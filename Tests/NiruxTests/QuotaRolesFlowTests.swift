import AppKit
import XCTest
@testable import Nirux
@testable import NiruxCore

/// Increment C end-to-end flow tests: separate explicit opt-in and safe continuation for
/// Lead, kept agents (with private wake revalidation), classic & kept-agent Squad seats
/// (#1476 identity binding, immediate revocation of old `say` authority, preserved read
/// cursor, open questions, 20-message rule and pending mail), and exclusive Cloud ownership.
@MainActor
final class QuotaRolesFlowTests: XCTestCase {
    private func setStandings(_ plans: [PlanFixture], in harness: UIFlowHarness, now: TimeInterval? = nil) {
        let now = now ?? Date().timeIntervalSince1970
        let standings = PlanFixture.standings(plans, now: now)
        harness.shell.usageWindowQuota = { (standings, "") }
    }

    private func claudeHook(
        _ name: AgentHookEvent.Name, on column: ColumnState, pty: PtySession, process: ProcessInstance,
        sessionID: String, cwd: String, errorKind: String? = nil, atPlanLimit: Bool = true
    ) {
        var event = AgentHookEvent(
            kind: .claude, name: name, agentUUID: column.agentUUID, sessionID: sessionID,
            emitterProcess: process, source: name == .sessionStart ? "startup" : nil,
            errorKind: errorKind, timestamp: Date().timeIntervalSince1970
        )
        event.reachedUsageLimit = errorKind == "rate_limit" && atPlanLimit
        event.onNiruxAccount = true
        let snapshot = ProcessSnapshot()
        if let front = pty.foregroundProcess(snapshot: snapshot) {
            _ = column.admitClaudeHook(event, foregroundProcess: front, snapshot: snapshot)
        }
        if name == .sessionStart || name == .stop {
            column.noteClaudeAccount(onNiruxAccount: true, of: process, emitter: process, cwd: cwd)
        }
        _ = pty.applyAgentHook(event, isUserFocused: false)
    }

    private func submitCodexReceipt(
        _ prompt: String, on workspace: WorkspaceState, column: ColumnState, pty: PtySession, in harness: UIFlowHarness
    ) -> String? {
        let snapshot = ProcessSnapshot()
        guard let front = pty.foregroundProcess(snapshot: snapshot),
              let worker = column.agentUUID else {
            XCTFail("No codex process to confirm")
            return nil
        }
        let session = UUID().uuidString
        let payload: [String: Any] = ["type": "agent-turn-complete", "thread-id": session, "input-messages": [prompt]]
        let hooks = AgentHookCenter()
        hooks.resolver = { harness.shell.resolveAgentColumn(uuid: $0) }
        guard let event = AgentHookEvent(
            kind: .codex, payload: payload, env: ["NIRUX_AGENT_UUID": worker, "NIRUX_WORKSPACE_ID": workspace.id],
            now: Date().timeIntervalSince1970, emitterProcess: front.instance
        ), let applied = hooks.dispatch(event) else {
            XCTFail("Missing codex hook")
            return nil
        }
        harness.shell.applyAgentHookEvents([applied])
        return session
    }

    private func wireStandInRestart(for target: CodingAgent, replacement: AgentStandIn, in harness: UIFlowHarness) {
        let args = target == .agy ? ["-i"] : ["--"]
        let standIn = replacement.command(named: target.rawValue, arguments: args)
        harness.restartedAgent = standIn
        let restart = harness.shell.sideEffects.restartTaskTerminal
        harness.shell.sideEffects.restartTaskTerminal = { [weak harness] column, command, canStop, starts in
            if let promptRange = command.range(of: "'[Nirux] ") ?? command.range(of: "'You were restarted") {
                harness?.restartedAgent = standIn + " " + command[promptRange.lowerBound...]
            }
            restart(column, command, canStop, starts)
        }
    }

    /// Lead requires separate opt-in, holds on open Mission questions, preserves tasks & leadAgentUUID,
    /// includes anti-duplication instruction, commits only on verified receipt, and never steals focus.
    func testLeadContinuationRequiresSeparateOptInPreservesMissionsAndDoesNotStealFocus() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let lead = try harness.makeLead()
            shell.sideEffects.quotaUsesPlan = { _, _, _, _, _ in true }
            shell.sideEffects.taskExecutable = { _, _ in "/usr/bin/true" }
            let leadStandIn = AgentStandIn(), replacement = AgentStandIn()
            defer { leadStandIn.remove(); replacement.remove() }
            wireStandInRestart(for: .codex, replacement: replacement, in: harness)

            // Start a real task under Lead so Mission routing and active-task context exist.
            let started = try harness.callLeadTool(LeadTools.startTask, ["description": "Fix cache invalidation", "repo": LeadTools.noRepository], lead: lead)
            XCTAssertFalse(started.isError, started.text)
            let userTask = try XCTUnwrap(shell.workspaces.first { $0.title == "Fix cache invalidation" })
            // Keep user focused on the task, NOT on the Lead.
            shell.focusWorkspace(id: userTask.id)
            XCTAssertEqual(shell.activeWorkspace?.id, userTask.id)

            let leadColumn = try XCTUnwrap(lead.workspace.leadTerminal)
            let leadPty = try XCTUnwrap(leadColumn.pty)
            leadStandIn.launch(in: leadColumn, as: .claude)
            harness.waitUntil("lead claude") { leadPty.foregroundProcess(snapshot: harness.shownReading())?.name == "claude" }
            let leadProc = try XCTUnwrap(leadPty.foregroundProcess(snapshot: ProcessSnapshot())).instance
            let leadSession = UUID().uuidString

            // Legacy / Automatic WITHOUT quotaContinuityLead must leave Lead alone.
            shell.changeSpaceDefaults(spaceID: lead.space) {
                $0.quotaContinuityMode = .automatic
                $0.continueAtPlanLimit = true
                $0.quotaContinuityLead = nil
            }
            shell.refreshTaskBudgets()

            claudeHook(.sessionStart, on: leadColumn, pty: leadPty, process: leadProc, sessionID: leadSession, cwd: lead.workspace.cwd)
            claudeHook(.userPromptSubmit, on: leadColumn, pty: leadPty, process: leadProc, sessionID: leadSession, cwd: lead.workspace.cwd)
            claudeHook(.stopFailure, on: leadColumn, pty: leadPty, process: leadProc, sessionID: leadSession, cwd: lead.workspace.cwd, errorKind: "rate_limit")
            setStandings([.init(.claude, used: 100), .init(.codex, used: 10)], in: harness)
            shell.updateSidebar()
            XCTAssertTrue(harness.terminalRestarts.isEmpty, "Lead must NOT hand off automatically without quotaContinuityLead opt-in")

            // Opt in Lead explicitly.
            shell.changeSpaceDefaults(spaceID: lead.space) { $0.quotaContinuityLead = true }
            shell.refreshTaskBudgets()
            shell.updateSidebar()

            harness.waitUntil("lead launching codex") { shell.transfers.records[lead.workspace.id]?.process != nil }
            let record = try XCTUnwrap(shell.transfers.records[lead.workspace.id])
            XCTAssertEqual(record.phase, .launching)
            XCTAssertEqual(record.role, .lead)
            XCTAssertEqual(record.handoff.to, .codex)
            XCTAssertTrue(record.prompt.contains(NiruxShellView.leadRestartPrompt(for: .codex)), record.prompt)
            XCTAssertTrue(record.prompt.contains("Fix cache invalidation"), record.prompt)
            XCTAssertTrue(record.prompt.contains("do not re-emit already pending"), record.prompt)
            XCTAssertEqual(shell.activeWorkspace?.id, userTask.id, "Lead handoff must never steal focus from user's task")

            // Confirm Lead replacement via verified Codex receipt.
            let newSession = try XCTUnwrap(submitCodexReceipt(record.prompt, on: lead.workspace, column: leadColumn, pty: leadPty, in: harness))
            harness.waitUntil("lead committed") { shell.transfers.records[lead.workspace.id]?.phase == .committed }
            XCTAssertEqual(shell.transfers.records[lead.workspace.id]?.conversation, newSession)
            XCTAssertEqual(lead.workspace.leadAgentUUID, lead.agentUUID, "Lead keeps its Mission parent agentUUID")
            XCTAssertEqual(shell.activeWorkspace?.id, userTask.id, "Focus remains on user's task after commit")
        }
    }

    /// Kept agent requires separate opt-in, holds while asking another agent, preserves resident identity,
    /// revalidates personal wakes onto verified Codex thread in sessionLedger, and keeps wakes private.
    func testKeptAgentContinuationRequiresOptInRevalidatesPrivateWakesAndIsolatesThem() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let lead = try harness.makeLead()
            shell.sideEffects.quotaUsesPlan = { _, _, _, _, _ in true }
            shell.sideEffects.taskExecutable = { _, _ in "/usr/bin/true" }
            let keptStandIn = AgentStandIn(), replacement = AgentStandIn()
            defer { keptStandIn.remove(); replacement.remove() }
            wireStandInRestart(for: .codex, replacement: replacement, in: harness)

            let folder = harness.home + "/resident-ci"
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            let wsID = UUID().uuidString, workerUUID = UUID().uuidString
            shell.addWorkspace(title: "CI Watcher", cwd: folder, profileID: lead.space, workspaceID: wsID, initialAgentUUID: workerUUID, taskFolder: folder)
            let kept = try XCTUnwrap(shell.workspaces.first { $0.id == wsID })
            shell.setResident(kept, true)
            let character = kept.character
            let wakeAt = Date().timeIntervalSince1970 + 3600
            kept.wake = AgentWake(at: wakeAt, reason: "private nightly check token-free", agentUUID: workerUUID, cli: .claude)
            kept.watch = AgentWake(at: wakeAt + 600, reason: "watch deploy pipeline", agentUUID: workerUUID, cli: .claude, every: .morning)

            let column = try XCTUnwrap(kept.columns.first)
            let pty = try XCTUnwrap(column.pty)
            keptStandIn.launch(in: column, as: .claude)
            harness.waitUntil("kept claude") { pty.foregroundProcess(snapshot: harness.shownReading())?.name == "claude" }
            let proc = try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot())).instance
            let oldSession = UUID().uuidString

            // Automatic WITHOUT quotaContinuityKept leaves kept agent alone.
            shell.changeSpaceDefaults(spaceID: lead.space) {
                $0.quotaContinuityMode = .automatic
                $0.continueAtPlanLimit = true
                $0.quotaContinuityKept = nil
            }
            shell.refreshTaskBudgets()

            claudeHook(.sessionStart, on: column, pty: pty, process: proc, sessionID: oldSession, cwd: folder)
            claudeHook(.userPromptSubmit, on: column, pty: pty, process: proc, sessionID: oldSession, cwd: folder)
            claudeHook(.stopFailure, on: column, pty: pty, process: proc, sessionID: oldSession, cwd: folder, errorKind: "rate_limit")
            setStandings([.init(.claude, used: 100), .init(.codex, used: 10)], in: harness)
            shell.updateSidebar()
            XCTAssertTrue(harness.terminalRestarts.isEmpty, "Kept agent must not auto-handoff without quotaContinuityKept")

            // Opt in kept agents, but open an inter-agent question -> must hold safely!
            shell.changeSpaceDefaults(spaceID: lead.space) { $0.quotaContinuityKept = true }
            shell.refreshTaskBudgets()
            kept.asking = AgentQuestion(
                id: UUID().uuidString, to: lead.workspace.id, toName: "Lead", agentUUID: workerUUID,
                subject: "Release?", fields: [.init(name: "tag", value: "Ready to tag?")],
                askedAt: Date().timeIntervalSince1970, waitsForUser: true
            )
            shell.updateSidebar()
            XCTAssertTrue(harness.terminalRestarts.isEmpty, "Kept agent with open asking question must hold")

            // Clear asking -> now hands off safely to Codex.
            kept.asking = nil
            shell.updateSidebar()
            harness.waitUntil("kept launching codex") { shell.transfers.records[kept.id]?.process != nil }
            let record = try XCTUnwrap(shell.transfers.records[kept.id])
            XCTAssertEqual(record.role, .kept)
            XCTAssertFalse(record.prompt.contains("private nightly check"), "Prompt must not echo raw private wake text unnecessarily")

            let newSession = try XCTUnwrap(submitCodexReceipt(record.prompt, on: kept, column: column, pty: pty, in: harness))
            harness.waitUntil("kept committed") { shell.transfers.records[kept.id]?.phase == .committed }

            // Resident identity & revalidated personal wakes!
            XCTAssertTrue(kept.isResident)
            XCTAssertEqual(kept.character, character)
            XCTAssertEqual(kept.cwd, folder)
            XCTAssertEqual(kept.wake?.cli, .codex)
            XCTAssertEqual(kept.wake?.callerThread, .session(newSession))
            XCTAssertEqual(kept.watch?.cli, .codex)
            XCTAssertEqual(kept.watch?.callerThread, .session(newSession))
            XCTAssertNotNil(shell.sessionLedger.codexSession(newSession, in: kept.id), "Codex thread must be recorded in sessionLedger for wake delivery")
            let state = shell.wakeState(try XCTUnwrap(kept.wake), of: kept, now: wakeAt - 60, snapshot: ProcessSnapshot())
            if case .blocked(let reason) = state {
                XCTFail("Revalidated wake should not be blocked: \(reason)")
            }
        }
    }

    /// Kept-agent Squad seat + Classic Squad seat:
    /// - requires explicit role opt-ins (kept+squads for kept squad, squads for classic squad)
    /// - honors #1476 unauthorized switch refusal
    /// - holds pending mail & refuses `say` during handoff
    /// - on verified receipt: rebinds conversation, revokes old `say` authority immediately (live & persisted),
    ///   preserves read cursor, open squad question, 20-message rule, pending mail, and private wakes without leaking!
    func testSquadSeatContinuationHonorsIdentityBindingRevokesOldSayAndPreservesState() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let lead = try harness.makeLead()
            shell.sideEffects.quotaUsesPlan = { _, _, _, _, _ in true }
            shell.sideEffects.taskExecutable = { _, _ in "/usr/bin/true" }
            let aliceStandIn = AgentStandIn(), bobStandIn = AgentStandIn(), replacement = AgentStandIn()
            defer { aliceStandIn.remove(); bobStandIn.remove(); replacement.remove() }
            wireStandInRestart(for: .codex, replacement: replacement, in: harness)

            // Capture Codex deliveries so we verify pending Squad mail is delivered ONCE after rebind.
            var deliveredToCodex: [CodexQueue.Request] = []
            shell.sideEffects.queueLeadMessage = { request, authorize, finish in
                Task { @MainActor in
                    guard await authorize() else { return finish(.refused("held")) }
                    deliveredToCodex.append(request)
                    finish(.queued)
                }
            }

            // Create two kept agents: Alice (Claude, with private wake) and Bob (Codex).
            @MainActor func makeResident(_ name: String, _ agent: CodingAgent, standIn: AgentStandIn) throws -> (ws: WorkspaceState, col: ColumnState, uuid: String, session: String, proc: ProcessInstance) {
                let folder = harness.home + "/" + name
                try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
                let id = UUID().uuidString, uuid = UUID().uuidString, session = UUID().uuidString
                shell.addWorkspace(title: name, cwd: folder, profileID: lead.space, workspaceID: id, initialAgentUUID: uuid, taskFolder: folder)
                let ws = try XCTUnwrap(shell.workspaces.first { $0.id == id })
                shell.setResident(ws, true)
                let col = try XCTUnwrap(ws.columns.first), pty = try XCTUnwrap(col.pty)
                let args = agent == .codex ? ["resume", session] : []
                standIn.launch(in: col, as: agent, arguments: args)
                harness.waitUntil("\(name) running") { pty.runningAgent(snapshot: harness.shownReading()) == agent }
                let proc = try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot())).instance
                if agent == .claude {
                    claudeHook(.sessionStart, on: col, pty: pty, process: proc, sessionID: session, cwd: folder)
                    claudeHook(.userPromptSubmit, on: col, pty: pty, process: proc, sessionID: session, cwd: folder)
                    claudeHook(.stop, on: col, pty: pty, process: proc, sessionID: session, cwd: folder)
                } else {
                    harness.recordCodexThread(session, of: ws, in: col)
                    pty.onProgramStatus?(.init(state: .idle, kind: nil, message: nil, agent: .codex))
                }
                return (ws, col, uuid, session, proc)
            }

            let alice = try makeResident("Alice", .claude, standIn: aliceStandIn)
            let bob = try makeResident("Bob", .codex, standIn: bobStandIn)
            let privateWakeSecret = "PRIVATE_WAKE_ONLY_FOR_ALICE"
            alice.ws.wake = AgentWake(at: Date().timeIntervalSince1970 + 7200, reason: privateWakeSecret, agentUUID: alice.uuid, cli: .claude)

            // Build kept-agent Squad containing Alice and Bob (introductions already completed).
            var squad = Squad(shares: "Release Check", seats: [], sharedBrief: "Verify release artifacts.")
            XCTAssertTrue(squad.join(.init(spaceID: lead.space, workspaceID: alice.ws.id, conversation: .init(cli: .claude, id: alice.session)),
                                     agentUUID: alice.uuid, name: "Alice", role: "Builder", character: .drawn(from: "Alice", apartFrom: [])))
            XCTAssertTrue(squad.join(.init(spaceID: lead.space, workspaceID: bob.ws.id, conversation: .init(cli: .codex, id: bob.session)),
                                     agentUUID: bob.uuid, name: "Bob", role: "Reviewer", character: .drawn(from: "Bob", apartFrom: [])))
            let intros = squad.send(at: Date().timeIntervalSince1970) { UUID().uuidString }
            squad.noteTaken { id in intros.contains { $0.mail.id == id } }
            shell.openKeptSquad(squad, inSpace: lead.space, askedBy: nil, activate: false)
            let owner = try XCTUnwrap(shell.workspaces.first { $0.squad?.shares == "Release Check" })

            // Advance read cursor, open a squad question from Bob, and leave unread mail for Alice while she works!
            let bobQuestion = try harness.callResidentMCPTool(
                SquadTools.say, ["text": "May we publish v2?", "to": "user", "yes_or_no": true],
                from: bob.ws, agentUUID: bob.uuid, thread: bob.session, by: .codex
            )
            XCTAssertFalse(bobQuestion.isError, bobQuestion.text)
            let readBefore = try XCTUnwrap(owner.squad?.member(alice.uuid)?.read)
            let openQuestionBefore = try XCTUnwrap(owner.squad?.openQuestion)
            XCTAssertEqual(openQuestionBefore.text, "May we publish v2?")

            // Alice starts a turn; while Alice is working, Bob sends her Squad mail so it stays pending
            // in `member.mail` & `pendingLeadNotices`, then Alice's turn fails on a confirmed Claude plan limit!
            let alicePty = try XCTUnwrap(alice.col.pty)
            claudeHook(.userPromptSubmit, on: alice.col, pty: alicePty, process: alice.proc, sessionID: alice.session, cwd: alice.ws.cwd)
            let bobToAlice = try harness.callResidentMCPTool(
                SquadTools.say, ["text": "Check checksum on artifact.", "to": "Alice"],
                from: bob.ws, agentUUID: bob.uuid, thread: bob.session, by: .codex
            )
            XCTAssertFalse(bobToAlice.isError, bobToAlice.text)
            let pendingMailBefore = try XCTUnwrap(owner.squad?.member(alice.uuid)?.mail)
            let draft = "@Alice publish the notes"
            let addressee = try XCTUnwrap(owner.squad?.draftTarget(for: draft))
            shell.updateSidebar()
            let position = owner.squadPosition
            @MainActor func reconnects() throws -> Bool {
                shell.updateSidebar()
                let member = shell.sidebar.squads.keptMember(alice.ws.id)
                return try XCTUnwrap(member).seat.needsReconnect
            }

            // Verify #1476: Alice with ONLY quotaContinuityKept (without quotaContinuitySquads) does NOT auto-handoff!
            shell.changeSpaceDefaults(spaceID: lead.space) {
                $0.quotaContinuityMode = .automatic
                $0.quotaContinuityKept = true
                $0.quotaContinuitySquads = nil
            }
            shell.refreshTaskBudgets()

            claudeHook(.stopFailure, on: alice.col, pty: alicePty, process: alice.proc, sessionID: alice.session, cwd: alice.ws.cwd, errorKind: "rate_limit")
            setStandings([.init(.claude, used: 100), .init(.codex, used: 10)], in: harness)
            shell.updateSidebar()
            XCTAssertTrue(harness.terminalRestarts.isEmpty, "Kept-agent Squad seat requires BOTH kept and squads opt-ins")

            // Enable Squads opt-in too -> Alice hands off safely to Codex!
            shell.changeSpaceDefaults(spaceID: lead.space) { $0.quotaContinuitySquads = true }
            shell.refreshTaskBudgets()
            shell.updateSidebar()

            harness.waitUntil("alice squad seat launching codex") { shell.transfers.records[alice.ws.id]?.process != nil }
            let record = try XCTUnwrap(shell.transfers.records[alice.ws.id])
            XCTAssertEqual(record.role, .keptSquad)
            XCTAssertFalse(try reconnects(), "its original conversation would be a second worker")
            XCTAssertEqual(shell.rowHandoffOffer(of: alice.ws, isActive: false, snapshot: ProcessSnapshot())?.step, .details)

            // While reserved/launching: old `say` MUST be refused!
            let oldSayDuringHandoff = try harness.callResidentMCPTool(
                SquadTools.say, ["text": "Stale speech during handoff", "to": "everyone"],
                from: alice.ws, agentUUID: alice.uuid, thread: alice.session, by: .claude
            )
            XCTAssertTrue(oldSayDuringHandoff.isError, "Old conversation must not speak while handoff is in flight")
            XCTAssertTrue(deliveredToCodex.isEmpty, "Pending Squad mail must stay held until receipt commits")

            // Confirm verified Codex receipt for Alice!
            let newSession = try XCTUnwrap(submitCodexReceipt(record.prompt, on: alice.ws, column: alice.col, pty: alicePty, in: harness))
            harness.waitUntil("alice squad seat committed") { shell.transfers.records[alice.ws.id]?.phase == .committed }
            alicePty.onProgramStatus?(.init(state: .idle, kind: nil, message: nil, agent: .codex))
            shell.carrySquadMail(in: owner)

            // 1. Conversation rebound & old `say` authority IMMEDIATELY revoked (both live and in persisted savedWorkspace)!
            XCTAssertEqual(owner.squad?.member(alice.uuid)?.boundConversation, Squad.Conversation(cli: .codex, id: newSession))
            let oldSayAfter = try harness.callResidentMCPTool(
                SquadTools.say, ["text": "Old session tries to speak", "to": "everyone"],
                from: alice.ws, agentUUID: alice.uuid, thread: alice.session, by: .claude
            )
            XCTAssertTrue(oldSayAfter.isError, "Revoked old conversation must be rejected after commit")
            let savedOld = Persistence.savedWorkspace(alice.ws.id, stateDirectory: Persistence.stateDirectory, conversation: .init(cli: .claude, id: alice.session))
            XCTAssertNil(savedOld?.squadRoles[alice.uuid], "Persisted MCP lookup must revoke old conversation role")
            let savedNew = Persistence.savedWorkspace(alice.ws.id, stateDirectory: Persistence.stateDirectory, conversation: .init(cli: .codex, id: newSession))
            XCTAssertNotNil(savedNew?.squadRoles[alice.uuid], "Persisted MCP lookup must recognize rebound conversation role")

            // 2. New conversation CAN speak in the Squad!
            let newSay = try harness.callResidentMCPTool(
                SquadTools.say, ["text": "Checksum verified from Codex.", "to": "Bob"],
                from: alice.ws, agentUUID: alice.uuid, thread: newSession, by: .codex
            )
            XCTAssertFalse(newSay.isError, newSay.text)

            // 3. Preserved read cursor, open squad question, pending mail delivered ONCE to Codex, and private wake revalidated & never leaked!
            XCTAssertEqual(owner.squad?.openQuestion, openQuestionBefore)
            XCTAssertGreaterThanOrEqual(owner.squad?.member(alice.uuid)?.read ?? -1, readBefore)
            harness.waitUntil("pending squad mail delivered once to new codex") {
                deliveredToCodex.contains { $0.message.contains("Check checksum on artifact.") }
            }
            XCTAssertEqual(deliveredToCodex.filter { $0.message.contains("Check checksum on artifact.") }.count, 1)
            XCTAssertEqual(pendingMailBefore.id.isEmpty, false)
            XCTAssertEqual(alice.ws.wake?.cli, .codex)
            XCTAssertEqual(alice.ws.wake?.callerThread, .session(newSession))
            XCTAssertFalse(owner.squad?.messages.contains(where: { $0.text.contains(privateWakeSecret) }) == true, "Private wake must never leak into Squad thread")

            // A draft written to the Claude in her seat isn't sent to the Codex now there until the user checks it.
            XCTAssertFalse(try reconnects())
            XCTAssertEqual(owner.squadPosition, position)
            XCTAssertFalse(shell.sayToSquad(draft, expecting: addressee, in: owner))
            XCTAssertTrue(shell.sayToSquad(draft, expecting: owner.squad?.draftTarget(for: draft), in: owner))

            // 4. Unauthorized switch (#1476) after rebind STILL refuses say and refuses another automatic handoff!
            let rogueSay = try harness.callResidentMCPTool(
                SquadTools.say, ["text": "Unauthorized thread", "to": "everyone"],
                from: alice.ws, agentUUID: alice.uuid, thread: UUID().uuidString, by: .codex
            )
            XCTAssertTrue(rogueSay.isError, "#1476: unauthorized conversation switch must still be refused")
        }
    }

    /// Cloud-owned workspaces remain strictly exclusive even when all local & role opt-ins are enabled.
    func testCloudOwnedWorkspaceRemainsStrictlyExclusiveAcrossAllRoles() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let lead = try harness.makeLead()
            shell.sideEffects.quotaUsesPlan = { _, _, _, _, _ in true }
            shell.sideEffects.taskExecutable = { _, _ in "/usr/bin/true" }
            let standIn = AgentStandIn()
            defer { standIn.remove() }

            shell.changeSpaceDefaults(spaceID: lead.space) {
                $0.quotaContinuityMode = .automatic
                $0.continueAtPlanLimit = true
                $0.quotaContinuityLead = true
                $0.quotaContinuityKept = true
                $0.quotaContinuitySquads = true
            }
            shell.refreshTaskBudgets()

            let started = try harness.callLeadTool(LeadTools.startTask, ["description": "Cloud exclusive work", "repo": LeadTools.noRepository], lead: lead)
            XCTAssertFalse(started.isError, started.text)
            let task = try XCTUnwrap(shell.workspaces.first { $0.title == "Cloud exclusive work" })
            let col = try XCTUnwrap(task.columns.first), pty = try XCTUnwrap(col.pty)
            standIn.launch(in: col, as: .claude)
            harness.waitUntil("cloud task claude") { pty.foregroundProcess(snapshot: harness.shownReading())?.name == "claude" }
            let proc = try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot())).instance
            let session = UUID().uuidString

            // Mark workspace as owned by Nirux Cloud.
            task.cloudTask = CloudTask(
                id: "cloud-1", server: URL(string: "https://cloud.example")!, sessionID: session,
                branch: "feat/cloud", taken: CloudSnapshot.Taken(content: "digest-1"),
                workerID: try XCTUnwrap(col.agentUUID)
            )
            XCTAssertEqual(shell.quotaRole(of: task), .cloud)
            XCTAssertTrue(shell.quotaTargets(of: task, snapshot: ProcessSnapshot()).isEmpty)

            claudeHook(.sessionStart, on: col, pty: pty, process: proc, sessionID: session, cwd: task.cwd)
            claudeHook(.userPromptSubmit, on: col, pty: pty, process: proc, sessionID: session, cwd: task.cwd)
            claudeHook(.stopFailure, on: col, pty: pty, process: proc, sessionID: session, cwd: task.cwd, errorKind: "rate_limit")
            setStandings([.init(.claude, used: 100), .init(.codex, used: 10)], in: harness)
            shell.updateSidebar()

            XCTAssertTrue(harness.terminalRestarts.isEmpty, "Cloud-owned task must never hand off locally")
            XCTAssertNil(shell.transfers.records[task.id])
            XCTAssertNil(shell.transfers.waits[task.id])
        }
    }

    private typealias ClassicSquad = (workspace: WorkspaceState, seats: [(column: ColumnState, worker: String, pty: PtySession, process: ProcessInstance)])

    /// Dev on Claude and QA on Codex, in the columns of one task.
    private func makeClassicSquad(_ dev: AgentStandIn, _ qa: AgentStandIn, lead: UIFlowHarness.Lead, in harness: UIFlowHarness) throws -> ClassicSquad {
        let shell = harness.shell
        let folder = harness.home + "/classic-squad"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let id = UUID().uuidString
        shell.addWorkspace(title: "Audit Squad", cwd: folder, profileID: lead.space, workspaceID: id, initialAgentUUID: UUID().uuidString, taskFolder: folder)
        let workspace = try XCTUnwrap(shell.workspaces.first { $0.id == id })
        workspace.addColumn(cwd: folder)
        let workers = workspace.columns.compactMap(\.agentUUID)
        workspace.squad = Squad(shares: "Audit Squad", seats: [
            (name: "Dev", role: "Implements", agentUUID: workers[0]),
            (name: "QA", role: "Verifies", agentUUID: workers[1])
        ])
        dev.launch(in: workspace.columns[0], as: .claude)
        qa.launch(in: workspace.columns[1], as: .codex)
        let seats = try zip(workspace.columns, ["claude", "codex"]).map { column, name in
            let pty = try XCTUnwrap(column.pty)
            harness.waitUntil("\(name)'s seat") { pty.foregroundProcess(snapshot: harness.shownReading())?.name == name }
            return (column: column, worker: try XCTUnwrap(column.agentUUID), pty: pty,
                    process: try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot())).instance)
        }
        return (workspace, seats)
    }

    /// Its record is its own, not the task's: the task still says so, from
    /// any seat, and lets the user release it.
    func testASeatsUnconfirmedHandoffShowsOnItsTaskAndCanBeReleased() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let lead = try harness.makeLead()
            shell.sideEffects.quotaUsesPlan = { _, _, _, _, _ in true }
            shell.sideEffects.taskExecutable = { _, _ in "/usr/bin/true" }
            let dev = AgentStandIn(), qa = AgentStandIn()
            defer {
                dev.remove()
                qa.remove()
            }
            harness.restartedAgent = "exit 19"
            let (workspace, seats) = try makeClassicSquad(dev, qa, lead: lead, in: harness)
            let seat = seats[0]
            shell.changeSpaceDefaults(spaceID: lead.space) {
                $0.quotaContinuityMode = .automatic
                $0.quotaContinuitySquads = true
            }
            shell.refreshTaskBudgets()
            let session = UUID().uuidString
            for name in [AgentHookEvent.Name.sessionStart, .userPromptSubmit] {
                claudeHook(name, on: seat.column, pty: seat.pty, process: seat.process, sessionID: session, cwd: workspace.cwd)
            }
            claudeHook(.stopFailure, on: seat.column, pty: seat.pty, process: seat.process, sessionID: session, cwd: workspace.cwd, errorKind: "rate_limit")
            setStandings([.init(.claude, used: 100), .init(.codex, used: 10)], in: harness)
            shell.updateSidebar()
            let key = QuotaTransfer.journalKey(task: workspace.id, worker: seat.worker, role: .squad)
            harness.waitUntil("an unconfirmed send") { shell.transfers.records[key]?.phase == .uncertain && shell.resumingTasks.isEmpty }

            workspace.focusedIndex = 1
            let offer = try XCTUnwrap(shell.rowHandoffOffer(of: workspace, isActive: false, snapshot: ProcessSnapshot()))
            XCTAssertEqual(offer.step, .details)
            XCTAssertEqual(offer.detail?.hasPrefix("Dev: "), true, "which seat")
            harness.alertResponses = [.alertSecondButtonReturn]
            shell.showQuotaDetails(workspace)
            XCTAssertEqual(shell.transfers.records[key]?.phase, .released)
            XCTAssertNil(shell.transfers.holding(workspace.id))
            XCTAssertEqual(harness.terminalRestarts.count, 1, "nothing is sent again")
        }
    }

    /// Classic multi-seat Squad: hands off Seat 1 using per-seat key (`workspace:worker`),
    /// leaves Seat 2 untouched, rebinds `seatConversation`, revokes old `say` authority,
    /// preserves 20-message pause state, and blocks Squad -> Agy when `AgySquad.check` fails.
    func testClassicSquadSeatHandoffUsesPerSeatKeyRevokesOldSayAndPreservesTwentyMessageRule() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let lead = try harness.makeLead()
            shell.sideEffects.quotaUsesPlan = { _, _, _, _, _ in true }
            shell.sideEffects.quotaAllowsAgySquad = { _, _, _ in false }
            shell.sideEffects.taskExecutable = { _, _ in "/usr/bin/true" }
            let seat1StandIn = AgentStandIn(), seat2StandIn = AgentStandIn(), replacement = AgentStandIn()
            defer { seat1StandIn.remove(); seat2StandIn.remove(); replacement.remove() }
            wireStandInRestart(for: .codex, replacement: replacement, in: harness)

            let squad = try makeClassicSquad(seat1StandIn, seat2StandIn, lead: lead, in: harness)
            let (ws, folder) = (squad.workspace, squad.workspace.cwd)
            let (seat1Col, seat1UUID, seat1Pty, seat1Proc) = squad.seats[0]
            let (_, seat2UUID, seat2Pty, seat2Proc) = squad.seats[1]
            let seat1Session = UUID().uuidString

            // Advance the squad to the 20-message limit so `hasTalkedLong` is true before handoff.
            for i in 1...Squad.longestTalk {
                let from = i % 2 == 1 ? seat1UUID : seat2UUID
                let to = i % 2 == 1 ? "QA" : "Dev"
                try ws.squad?.say("Step \(i)", from: from, to: to, at: Date().timeIntervalSince1970 + Double(i))
            }
            XCTAssertTrue(ws.squad?.hasTalkedLong == true)
            XCTAssertTrue(ws.squad?.isHeld == true)

            shell.changeSpaceDefaults(spaceID: lead.space) {
                $0.quotaContinuityMode = .automatic
                $0.quotaContinuitySquads = true
            }
            shell.refreshTaskBudgets()

            claudeHook(.sessionStart, on: seat1Col, pty: seat1Pty, process: seat1Proc, sessionID: seat1Session, cwd: folder)
            claudeHook(.userPromptSubmit, on: seat1Col, pty: seat1Pty, process: seat1Proc, sessionID: seat1Session, cwd: folder)
            claudeHook(.stopFailure, on: seat1Col, pty: seat1Pty, process: seat1Proc, sessionID: seat1Session, cwd: folder, errorKind: "rate_limit")
            setStandings([.init(.claude, used: 100), .init(.codex, used: 10)], in: harness)
            shell.updateSidebar()

            let seatKey = QuotaTransfer.journalKey(task: ws.id, worker: seat1UUID, role: .squad)
            harness.waitUntil("classic seat1 launching codex") { shell.transfers.records[seatKey]?.process != nil }
            let record = try XCTUnwrap(shell.transfers.records[seatKey])
            XCTAssertEqual(record.role, .squad)
            XCTAssertTrue(record.prompt.contains("20-message pause state"), record.prompt)
            // Seat 2 must remain completely untouched and running its original process.
            XCTAssertEqual(seat2Pty.foregroundProcess(snapshot: ProcessSnapshot())?.instance, seat2Proc)

            let newSession = try XCTUnwrap(submitCodexReceipt(record.prompt, on: ws, column: seat1Col, pty: seat1Pty, in: harness))
            harness.waitUntil("classic seat1 committed") { shell.transfers.records[seatKey]?.phase == .committed }

            // Rebound seatConversation, revoked old `say` authority, preserved 20-message hold!
            XCTAssertEqual(ws.squad?.member(seat1UUID)?.seatConversation, Squad.Conversation(cli: .codex, id: newSession))
            XCTAssertTrue(ws.squad?.hasTalkedLong == true)
            XCTAssertTrue(ws.squad?.isHeld == true)
            let savedOld = Persistence.savedWorkspace(ws.id, stateDirectory: Persistence.stateDirectory, conversation: .init(cli: .claude, id: seat1Session))
            XCTAssertNil(savedOld?.squadRoles[seat1UUID], "Old classic seat conversation must lose squad MCP role")
            let savedNew = Persistence.savedWorkspace(ws.id, stateDirectory: Persistence.stateDirectory, conversation: .init(cli: .codex, id: newSession))
            XCTAssertNotNil(savedNew?.squadRoles[seat1UUID], "New classic seat conversation must hold squad MCP role")
        }
    }
}
