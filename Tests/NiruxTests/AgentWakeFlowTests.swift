import AppKit
import XCTest
@testable import Nirux

/// A kept agent's wake (NiruxShellView+Wakes), in a real window on
/// throwaway state (see UIFlowHarness), its Claude a stand-in: wake_me
/// notes it, and at its time Nirux types it into its prompt, a free one
/// only, or starts it afresh once it rested past the hour.
@MainActor
final class AgentWakeFlowTests: XCTestCase {
    private struct Kept {
        let task: WorkspaceState
        let pty: PtySession
        let agentUUID: String
        let claude: AgentStandIn
    }

    /// A task without a repository the user keeps as an agent, its claude
    /// a stand-in whose first turn ended: at a free prompt.
    private func keptAgent(_ harness: UIFlowHarness) throws -> Kept {
        let shell = harness.shell
        let folder = harness.home + "/Nirux Tasks/Health"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        shell.addWorkspace(title: "Health", cwd: folder, profileID: WorkspaceProfile.defaultID, taskFolder: folder)
        let task = try XCTUnwrap(shell.workspaces.first { $0.title == "Health" })
        let claude = AgentStandIn()
        addTeardownBlock { claude.remove() }
        let agentUUID = UUID().uuidString
        task.addColumn(command: claude.command(), agentUUID: agentUUID, cwd: folder)
        let column = try XCTUnwrap(task.columns.first { $0.agentUUID == agentUUID })
        // A turn's end would post a system notification, which xctest can't.
        column.onAgentAttention = { _ in }
        let pty = try XCTUnwrap(column.pty)
        harness.waitUntil("its claude") { pty.runningAgent(snapshot: ProcessSnapshot()) == .claude }
        let process = try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot())).instance
        for name in [AgentHookEvent.Name.sessionStart, .userPromptSubmit, .stop] {
            _ = pty.applyAgentHook(AgentHookEvent(
                kind: .claude, name: name, agentUUID: agentUUID, sessionID: agentUUID, emitterProcess: process,
                timestamp: Date().timeIntervalSince1970
            ), isUserFocused: false)
        }
        XCTAssertTrue(shell.workspaceStore.setResident(at: try XCTUnwrap(shell.workspaces.firstIndex { $0 === task }), true))
        return Kept(task: task, pty: pty, agentUUID: agentUUID, claude: claude)
    }

    private func row(of task: WorkspaceState, in shell: NiruxShellView) throws -> WorkspaceInfo {
        shell.updateSidebar()
        return try XCTUnwrap(shell.sidebar.lastInfos.first { $0.id == task.id })
    }

    /// `time` as an agent writes it: local, to the minute.
    private func local(_ time: TimeInterval) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm"
        return formatter.string(from: Date(timeIntervalSince1970: time))
    }

    /// wake_me notes the next wake; its row says it, its eyes shut; a time
    /// refused notes nothing and says why; the wake outlives a relaunch;
    /// let go, the task loses it and can't note another.
    func testAKeptAgentNotesItsNextWake() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let kept = try keptAgent(harness)
            let at = (Date().timeIntervalSince1970 / 60).rounded(.down) * 60 + 3 * 86_400
            let noted = try harness.callLeadTool(
                ResidentTools.wakeMe, ["at": local(at), "reason": "prescription renewal"], from: kept.task, agentUUID: kept.agentUUID
            )
            XCTAssertFalse(noted.isError, noted.text)
            XCTAssertTrue(noted.text.hasPrefix("Noted: Nirux wakes you on "), noted.text)
            XCTAssertEqual(kept.task.wake, AgentWake(at: at, reason: "prescription renewal"))
            let asleep = try row(of: kept.task, in: shell)
            XCTAssertTrue(asleep.rowSummary.status.text.hasPrefix("Next: "), asleep.rowSummary.status.text)
            XCTAssertTrue(asleep.rowSummary.status.text.hasSuffix(" · prescription renewal"), asleep.rowSummary.status.text)
            XCTAssertTrue(asleep.sleeps)

            let replaced = try harness.callLeadTool(
                ResidentTools.wakeMe, ["at": local(at + 86_400), "reason": "check-up"], from: kept.task, agentUUID: kept.agentUUID
            )
            XCTAssertTrue(replaced.text.contains("It replaces your wake of "), replaced.text)
            let past = try harness.callLeadTool(
                ResidentTools.wakeMe, ["at": "2020-01-01T09:00", "reason": "late"], from: kept.task, agentUUID: kept.agentUUID
            )
            XCTAssertTrue(past.isError)
            XCTAssertTrue(past.text.hasPrefix("That time has passed"), past.text)
            XCTAssertEqual(kept.task.wake, AgentWake(at: at + 86_400, reason: "check-up"), "nothing noted")

            shell.saveState()
            shell.restoreState()
            let restored = try XCTUnwrap(shell.workspaces.first { $0.id == kept.task.id })
            XCTAssertEqual(restored.wake, AgentWake(at: at + 86_400, reason: "check-up"), "read back at launch")
            shell.demoteResident(restored)
            XCTAssertNil(restored.wake, "a task let go has no wake")
        }
    }

    /// Another task's agent is told why it can't: only a kept one wakes.
    func testOnlyAKeptAgentNotesAWake() throws {
        try UIFlowHarness.run { harness in
            let kept = try keptAgent(harness)
            harness.shell.demoteResident(kept.task)
            let refused = try harness.callLeadTool(
                ResidentTools.wakeMe, ["at": local(Date().timeIntervalSince1970 + 86_400), "reason": "r"],
                from: kept.task, agentUUID: kept.agentUUID
            )
            XCTAssertTrue(refused.isError)
            XCTAssertTrue(refused.text.contains("Promote to Agent…"), refused.text)
            XCTAssertNil(kept.task.wake)
        }
    }

    /// Its wake is typed at its time into a free prompt, once; not before,
    /// nor over the user's draft, which its row says it waits for.
    func testAWakeIsTypedAtItsTimeIntoAFreePromptOnly() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let kept = try keptAgent(harness)
            let now = Date().timeIntervalSince1970
            kept.task.wake = AgentWake(at: now + 60, reason: "renewal")
            shell.checkAgentWakes(now: now)
            XCTAssertNotNil(kept.task.wake, "not its time")
            shell.checkAgentWakes(now: now + 60)
            harness.waitUntil("the wake in its prompt") { kept.claude.input.contains("You asked to wake for: renewal.") }
            XCTAssertTrue(kept.claude.input.hasPrefix("\u{1B}[200~[Nirux] "), kept.claude.input)
            XCTAssertNil(kept.task.wake, "spent")
            shell.checkAgentWakes(now: now + 120)
            XCTAssertEqual(kept.claude.input.components(separatedBy: "[Nirux]").count, 2, "once")
        }
    }

    func testAWakeWaitsForTheUsersDraft() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let kept = try keptAgent(harness)
            kept.pty.sendRaw("half a prompt")
            harness.waitUntil("the draft") { kept.pty.hasPromptDraft }
            let now = Date().timeIntervalSince1970
            kept.task.wake = AgentWake(at: now - 1, reason: "renewal")
            shell.checkAgentWakes(now: now)
            XCTAssertEqual(kept.task.wake, AgentWake(at: now - 1, reason: "renewal"), "still noted")
            XCTAssertEqual(try row(of: kept.task, in: shell).rowSummary.status.text, "Waking · waits for a free prompt")
            XCTAssertFalse(kept.claude.input.contains("[Nirux]"), kept.claude.input)
        }
    }

    /// Its time comes during a turn: the wake waits, and goes once that
    /// turn ends, through the app's hook drain, before the minute's check.
    func testAWakeDueDuringATurnGoesAtItsEnd() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            AgentHookCenter.shared.resolver = { [weak shell] in shell?.resolveAgentColumn(uuid: $0) }
            addTeardownBlock { @MainActor in AgentHookCenter.shared.resolver = nil }
            let kept = try keptAgent(harness)
            @MainActor func hook(_ name: AgentHookEvent.Name) throws {
                let claude = try XCTUnwrap(kept.pty.foregroundProcess(snapshot: ProcessSnapshot()))
                let applied = AgentHookCenter.shared.dispatch(AgentHookEvent(
                    kind: .claude, name: name, agentUUID: kept.agentUUID, sessionID: kept.agentUUID, emitterProcess: claude.instance,
                    source: name == .sessionStart ? "startup" : nil, timestamp: Date().timeIntervalSince1970
                ))
                shell.applyAgentHookEvents([try XCTUnwrap(applied)])
            }
            try hook(.sessionStart)
            try hook(.userPromptSubmit)
            kept.task.wake = AgentWake(at: Date().timeIntervalSince1970 - 1, reason: "renewal")
            shell.checkAgentWakes()
            XCTAssertNotNil(kept.task.wake, "it works")
            try hook(.stop)
            harness.waitUntil("the wake in its prompt") { kept.claude.input.contains("You asked to wake for: renewal.") }
        }
    }

    /// Nirux closed or the Mac asleep at its time: the wake is typed once
    /// on return, saying so.
    func testAMissedWakeIsCaughtUpOnce() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let kept = try keptAgent(harness)
            let now = Date().timeIntervalSince1970
            kept.task.wake = AgentWake(at: now - 1_800, reason: "renewal")
            shell.checkAgentWakes(now: now)
            harness.waitUntil("the wake in its prompt") { kept.claude.input.contains("Nirux was closed or the Mac asleep then") }
            XCTAssertNil(kept.task.wake)
            shell.checkAgentWakes(now: now + 60)
            XCTAssertEqual(kept.claude.input.components(separatedBy: "[Nirux]").count, 2, "once")
        }
    }

    /// Past its space's week budget, the wake waits and its row says so;
    /// Wake Now goes all the same, and Cancel Wake drops it.
    func testTheWeekBudgetHoldsAWakeButWakeNowGoes() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let kept = try keptAgent(harness)
            let now = Date().timeIntervalSince1970
            let monitor = UsageMonitor(sources: UsageSources(home: harness.home), catalog: { UsageCatalog() })
            monitor.report = UsageReport(sessions: [UsageSession(
                key: UsageSessionKey(.claude, "spent"),
                attribution: UsageAttribution(spaceID: WorkspaceProfile.defaultID, taskID: kept.task.id),
                events: [UsageEvent(timestamp: now - 60, model: "claude-opus-5-5", counts: TokenCounts(input: 30_000_000))]
            )], now: now)
            shell.usageMonitor = monitor
            shell.taskBudgets = [WorkspaceProfile.defaultID: SpaceDefaults.defaultTaskBudget]
            XCTAssertTrue(shell.isOverBudget(kept.task))
            kept.task.wake = AgentWake(at: now - 1, reason: "renewal")
            shell.checkAgentWakes(now: now)
            XCTAssertNotNil(kept.task.wake, "held")
            XCTAssertEqual(try row(of: kept.task, in: shell).rowSummary.status.text, "Wake held · past its week budget")
            XCTAssertFalse(kept.claude.input.contains("[Nirux]"))

            shell.wakeNow(kept.task)
            harness.waitUntil("the wake in its prompt") { kept.claude.input.contains("[Nirux] The user wakes you now.") }
            XCTAssertNil(kept.task.wake)
            kept.task.wake = AgentWake(at: now + 3_600, reason: "renewal")
            shell.cancelWake(of: kept.task)
            XCTAssertNil(kept.task.wake)
        }
    }

    /// Rested past Claude's hour-long cache, it wakes in a new
    /// conversation that opens on the wake.
    func testAColdAgentWakesInANewConversation() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let kept = try keptAgent(harness)
            let fresh = AgentStandIn()
            defer { fresh.remove() }
            harness.restartedAgent = fresh.command()
            let now = Date().timeIntervalSince1970
            kept.task.wake = AgentWake(at: now - 60, reason: "renewal")
            shell.checkAgentWakes(now: now + 2 * UsageSummary.hourCacheLifetime)
            harness.waitUntil("the fresh claude's launch") { harness.terminalRestarts.contains { $0.contains("You asked to wake") } }
            let launch = try XCTUnwrap(harness.terminalRestarts.last)
            XCTAssertTrue(launch.contains("for: renewal."), launch)
            XCTAssertFalse(launch.contains("Continue the existing Nirux task"), "the wake opens it")
            harness.waitUntil("the wake spent") { kept.task.wake == nil }
            XCTAssertFalse(kept.claude.input.contains("[Nirux]"), "not typed into the old conversation")
        }
    }
}
