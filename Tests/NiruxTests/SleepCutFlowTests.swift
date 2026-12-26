import AppKit
import XCTest
@testable import Nirux

/// Turns the Mac's sleep cut go on by themselves
/// (NiruxShellView+SleepCuts), their Claudes stand-ins, the wake and the
/// network made up.
@MainActor
final class SleepCutFlowTests: XCTestCase {
    private struct Cut {
        let task: WorkspaceState
        let pty: PtySession
        let claude: AgentStandIn
        let process: ProcessInstance

        @MainActor var wentOn: Bool { pty.agentTurnFailure?.resumeSentAt != nil }

        /// A turn starts, then fails on a server error.
        @MainActor func failTurn(bySleep: Bool = true) {
            for name in [AgentHookEvent.Name.userPromptSubmit, .stopFailure] {
                var event = AgentHookEvent(
                    kind: .claude, name: name, sessionID: "s", emitterProcess: process,
                    errorKind: name == .stopFailure ? "server_error" : nil, timestamp: Date().timeIntervalSince1970
                )
                event.cutBySleep = name == .stopFailure ? bySleep : nil
                _ = pty.applyAgentHook(event, isUserFocused: false)
            }
        }
    }

    /// The Mac around the shell: awake with a network, unless told otherwise.
    private final class Mac {
        var isScreenOn = true
        var networkAnswers = true
        var lookups = 0

        @MainActor init(_ shell: NiruxShellView) {
            shell.sideEffects.isScreenOn = { self.isScreenOn }
            shell.sideEffects.askNetwork = { done in
                self.lookups += 1
                done(self.networkAnswers)
            }
        }
    }

    private func cut(_ title: String, bySleep: Bool = true, in harness: UIFlowHarness) throws -> Cut {
        let folder = harness.home + "/Nirux Tasks/" + title
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        harness.shell.addWorkspace(title: title, cwd: folder, profileID: WorkspaceProfile.defaultID, taskFolder: folder)
        let task = try XCTUnwrap(harness.shell.workspaces.first { $0.title == title })
        let claude = AgentStandIn()
        addTeardownBlock { claude.remove() }
        let agentUUID = UUID().uuidString
        task.addColumn(command: claude.command(), agentUUID: agentUUID, cwd: folder)
        let column = try XCTUnwrap(task.columns.first { $0.agentUUID == agentUUID })
        // It would post a system notification, which xctest can't.
        column.onAgentAttention = { _ in }
        let pty = try XCTUnwrap(column.pty)
        pty.offerSettleTime = 0
        harness.waitUntil("its claude") { pty.foregroundProcess(snapshot: harness.shownReading())?.name == "claude" }
        let process = try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot())).instance
        let cut = Cut(task: task, pty: pty, claude: claude, process: process)
        cut.failTurn(bySleep: bySleep)
        return cut
    }

    /// The nth check since `start`, each past the last one's spacing.
    private func check(_ nth: Int, since start: TimeInterval, _ shell: NiruxShellView) {
        shell.resumeSleepCuts(snapshot: ProcessSnapshot(), now: start + Double(nth) * NiruxShellView.sleepCutSpacing)
    }

    func testCutTurnsGoOnOnceEachAndOneAtATimeOnceTheMacIsAwake() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let mac = Mac(shell)
            let first = try cut("Taxes", in: harness), second = try cut("Moving", in: harness)
            let failed = try cut("Garden", bySleep: false, in: harness)
            let start = Date().timeIntervalSince1970

            mac.isScreenOn = false
            check(0, since: start, shell)
            XCTAssertEqual(mac.lookups, 0, "a dark wake")
            mac.isScreenOn = true
            mac.networkAnswers = false
            check(1, since: start, shell)
            XCTAssertEqual(mac.lookups, 1)
            XCTAssertFalse(first.wentOn || second.wentOn, "no network yet")

            mac.networkAnswers = true
            check(2, since: start, shell)
            XCTAssertEqual([first.wentOn, second.wentOn].filter { $0 }.count, 1)
            shell.resumeSleepCuts(snapshot: ProcessSnapshot(), now: start + 2 * NiruxShellView.sleepCutSpacing + 1)
            XCTAssertEqual(mac.lookups, 2, "too soon for the next")
            check(3, since: start, shell)
            for cut in [first, second] {
                XCTAssertTrue(cut.wentOn)
                harness.waitUntil("continue typed") { cut.claude.input.contains("continue") }
            }

            check(100, since: start, shell)
            XCTAssertEqual(mac.lookups, 3, "once per cut, and never another server error")
            XCTAssertFalse(failed.wentOn)
            first.failTurn()
            check(101, since: start, shell)
            XCTAssertTrue(first.wentOn, "cut again, it goes on again")
        }
    }

    func testItsSpaceItsTaskOrADraftHoldsACutTurn() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            _ = Mac(shell)
            let cut = try cut("Taxes", in: harness)
            let start = Date().timeIntervalSince1970

            shell.changeSpaceDefaults(spaceID: cut.task.profileID) { $0.resumeWorkOnRelaunch = false }
            check(1, since: start, shell)
            XCTAssertFalse(cut.wentOn, "its space's switch is off")
            shell.changeSpaceDefaults(spaceID: cut.task.profileID) { $0.resumeWorkOnRelaunch = nil }
            cut.task.isInactive = true
            check(2, since: start, shell)
            XCTAssertFalse(cut.wentOn, "archived")
            cut.task.isInactive = false
            cut.pty.sendRaw("wait")
            check(3, since: start, shell)
            XCTAssertFalse(cut.wentOn, "a draft")
            cut.pty.sendRaw("\r")
            cut.failTurn()
            check(4, since: start, shell)
            XCTAssertTrue(cut.wentOn, "sent, then cut")
        }
    }

    func testTheWeekBudgetHoldsACutTurnUntilTheUserLetsItGo() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            _ = Mac(shell)
            let cut = try cut("Taxes", in: harness)
            let start = Date().timeIntervalSince1970
            shell.taskBudgets = [WorkspaceProfile.defaultID: SpaceDefaults.defaultTaskBudget]
            check(1, since: start, shell)
            XCTAssertFalse(cut.wentOn, "the week's usage isn't read yet")

            let monitor = UsageMonitor(sources: UsageSources(home: harness.home), catalog: { UsageCatalog() })
            monitor.report = UsageReport(sessions: [UsageSession(
                key: UsageSessionKey(.claude, "spent"),
                attribution: UsageAttribution(spaceID: WorkspaceProfile.defaultID, taskID: cut.task.id),
                events: [UsageEvent(timestamp: start - 60, model: "claude-opus-5-5", counts: TokenCounts(input: 30_000_000))]
            )], now: start)
            shell.usageMonitor = monitor
            check(2, since: start, shell)
            XCTAssertFalse(cut.wentOn, "over budget")
            shell.takeBudgetChoice(.keepGoing, workspaceID: cut.task.id)
            check(3, since: start, shell)
            XCTAssertTrue(cut.wentOn)
        }
    }

    /// A kept agent's counts among its day's wakes, which hold it too.
    func testAKeptAgentsCutTurnGoesOnAsAWakeDoes() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            _ = Mac(shell)
            let cut = try cut("Health", in: harness)
            let start = Date().timeIntervalSince1970
            XCTAssertTrue(shell.workspaceStore.setResident(at: try XCTUnwrap(shell.workspaces.firstIndex { $0 === cut.task }), true))
            let monitor = UsageMonitor(sources: UsageSources(home: harness.home), catalog: { UsageCatalog() })
            monitor.report = UsageReport(sessions: [], now: start)
            shell.usageMonitor = monitor
            // A day's on each side: the check may run past a midnight.
            cut.task.wokeAt = [start, start + 60].flatMap { Array(repeating: $0, count: AgentWake.dailyCap) }
            check(1, since: start, shell)
            XCTAssertFalse(cut.wentOn, "past its day's wakes")
            cut.task.wokeAt = []
            check(2, since: start, shell)
            XCTAssertTrue(cut.wentOn)
            XCTAssertEqual(cut.task.wokeAt.count, 1)
        }
    }
}
