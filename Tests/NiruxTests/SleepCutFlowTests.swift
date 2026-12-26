import AppKit
import NiruxCore
import os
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

        @MainActor func startTurn() { hear(.userPromptSubmit) }

        /// A turn starts, then fails on a server error.
        @MainActor func failTurn(bySleep: Bool = true) {
            startTurn()
            hear(.stopFailure, error: "server_error", cutBySleep: bySleep)
        }

        @MainActor private func hear(_ name: AgentHookEvent.Name, error: String? = nil, cutBySleep: Bool? = nil) {
            var event = AgentHookEvent(
                kind: .claude, name: name, sessionID: "s", emitterProcess: process, errorKind: error, timestamp: Date().timeIntervalSince1970
            )
            event.cutBySleep = cutBySleep
            _ = pty.applyAgentHook(event, isUserFocused: false)
        }
    }

    /// The Mac around the shell: awake with a network, unless told otherwise.
    private final class Mac {
        var isScreenOn = true
        var network = NetworkAnswer.answers
        var lookups = 0

        @MainActor init(_ shell: NiruxShellView) {
            shell.sideEffects.isScreenOn = { self.isScreenOn }
            shell.sideEffects.askNetwork = {
                self.lookups += 1
                return self.network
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
    private func check(_ nth: Int, since start: TimeInterval, _ harness: UIFlowHarness) {
        harness.shell.resumeSleepCuts(snapshot: ProcessSnapshot(), now: start + Double(nth) * NiruxShellView.sleepCutSpacing)
        harness.waitUntil("the check over") { !harness.shell.sleepCutPace.isAsking }
    }

    func testCutTurnsGoOnOnceEachAndOneAtATimeOnceTheMacIsAwake() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let mac = Mac(shell)
            let first = try cut("Taxes", in: harness), second = try cut("Moving", in: harness)
            let failed = try cut("Garden", bySleep: false, in: harness)
            let start = Date().timeIntervalSince1970

            mac.isScreenOn = false
            check(0, since: start, harness)
            XCTAssertEqual(mac.lookups, 0, "a dark wake")
            mac.isScreenOn = true
            mac.network = .offline
            check(1, since: start, harness)
            XCTAssertEqual(mac.lookups, 1)
            XCTAssertFalse(first.wentOn || second.wentOn, "no network yet")

            mac.network = .answers
            check(2, since: start, harness)
            XCTAssertEqual([first.wentOn, second.wentOn].filter { $0 }.count, 1)
            shell.resumeSleepCuts(snapshot: ProcessSnapshot(), now: start + 2 * NiruxShellView.sleepCutSpacing + 1)
            XCTAssertEqual(mac.lookups, 2, "too soon for the next")
            check(3, since: start, harness)
            for cut in [first, second] {
                XCTAssertTrue(cut.wentOn)
                harness.waitUntil("continue typed") { cut.claude.input.contains("continue") }
            }

            check(100, since: start, harness)
            XCTAssertEqual(mac.lookups, 3, "once per cut, and never another server error")
            XCTAssertFalse(failed.wentOn)
            first.failTurn()
            check(101, since: start, harness)
            XCTAssertTrue(first.wentOn, "cut again, it goes on again")
        }
    }

    /// Behind a proxy that resolves names itself, the lookup never does.
    func testANetworkThatNeverResolvesHoldsACutTurnForAFewChecksOnly() throws {
        try UIFlowHarness.run { harness in
            let mac = Mac(harness.shell)
            let cut = try cut("Taxes", in: harness)
            let start = Date().timeIntervalSince1970
            mac.network = .connected
            for nth in 1..<NiruxShellView.unresolvedChecksBeforeGoing { check(nth, since: start, harness) }
            XCTAssertFalse(cut.wentOn)
            check(NiruxShellView.unresolvedChecksBeforeGoing, since: start, harness)
            XCTAssertTrue(cut.wentOn)
        }
    }

    func testADraftHoldsACutTurn() throws {
        try UIFlowHarness.run { harness in
            _ = Mac(harness.shell)
            let cut = try cut("Taxes", in: harness)
            let start = Date().timeIntervalSince1970
            cut.pty.sendRaw("wait")
            check(1, since: start, harness)
            XCTAssertFalse(cut.wentOn, "a draft")
            cut.pty.sendRaw("\r")
            cut.failTurn()
            check(2, since: start, harness)
            XCTAssertTrue(cut.wentOn, "sent, then cut")
        }
    }

    func testACutTurnItsSpaceOrItsTaskHeldStaysTheUsers() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            _ = Mac(shell)
            let cut = try cut("Taxes", in: harness)
            let start = Date().timeIntervalSince1970

            shell.changeSpaceDefaults(spaceID: cut.task.profileID) { $0.resumeWorkOnRelaunch = false }
            check(1, since: start, harness)
            shell.changeSpaceDefaults(spaceID: cut.task.profileID) { $0.resumeWorkOnRelaunch = nil }
            check(2, since: start, harness)
            XCTAssertFalse(cut.wentOn, "its space's switch was off")
            XCTAssertNotNil(cut.pty.agentTurnFailure, "Resume is still offered")

            cut.failTurn()
            cut.task.isInactive = true
            check(3, since: start, harness)
            cut.task.isInactive = false
            check(4, since: start, harness)
            XCTAssertFalse(cut.wentOn, "it was archived")

            cut.failTurn()
            check(5, since: start, harness)
            XCTAssertTrue(cut.wentOn, "a new cut")
        }
    }

    /// Sent on, it could ask other agents: its turn answered one's question,
    /// which has heard it failed.
    func testATurnAnotherAgentsQuestionStartedStaysTheUsers() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            _ = Mac(shell)
            let cut = try cut("Health", in: harness)
            let start = Date().timeIntervalSince1970
            let column = try XCTUnwrap(cut.task.columns.first { $0.pty === cut.pty })
            cut.task.talkTurn = AgentTalkTurn(startedAt: start - 60, agentUUID: column.agentUUID, inputAt: nil)
            shell.agentTurnEnded(in: cut.task, column: column, at: start, failed: true)
            check(1, since: start, harness)
            XCTAssertFalse(cut.wentOn)

            cut.failTurn()
            shell.agentTurnEnded(in: cut.task, column: column, at: start, failed: true)
            check(2, since: start, harness)
            XCTAssertTrue(cut.wentOn, "a turn of its own")
        }
    }

    /// The turn stays whoever's it was: a question it ends on goes to the
    /// parent only when the user didn't start it.
    func testGoingOnDoesNotPassForTheUsersWords() throws {
        try UIFlowHarness.run { harness in
            _ = Mac(harness.shell)
            let given = try cut("Taxes", in: harness), typed = try cut("Moving", in: harness)
            typed.pty.sendRaw("go\r")
            typed.failTurn()
            XCTAssertEqual(typed.pty.agentLastPromptTyper, .user)
            let start = Date().timeIntervalSince1970
            for nth in 1...2 { check(nth, since: start, harness) }
            for cut in [given, typed] {
                XCTAssertTrue(cut.wentOn)
                cut.startTurn()
            }
            XCTAssertEqual(given.pty.agentLastPromptTyper, .nirux)
            XCTAssertEqual(typed.pty.agentLastPromptTyper, .user)
        }
    }

    func testASessionThatMayHaveGoneOnOnAMachineWaitsForTheServersWord() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            _ = Mac(shell)
            let cut = try cut("Taxes", in: harness), other = try self.cut("Moving", in: harness)
            let start = Date().timeIntervalSince1970
            let server = try XCTUnwrap(URL(string: "https://nirux.example.com")), key = UUID()
            var journal = CloudJournal(server: server, title: "Taxes", agent: .claude,
                                       line: .init(key: key).after(.launched(keys: UUID())).after(.started(taskID: "task_taxes")))
            journal.copy = .init(number: 1, left: .init(
                held: .init(session: "s", bytes: 1, digest: Data()), code: .init(commit: nil, head: nil, content: ""), notes: [:]
            ))
            cut.task.cloudJournal = journal
            let answer = OSAllocatedUnfairLock<String?>(initialState: nil)
            shell.sideEffects.cloudToken = { _ in .init(clientID: "test", clientSecret: "test") }
            shell.sideEffects.cloudTransport = { request in
                guard let owner = answer.withLock({ $0 }), let url = request.url,
                      let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else { throw URLError(.timedOut) }
                return (Data(#"{"copy":{"owner":"\#(owner)","number":1,"by":"mac"}}"#.utf8), response)
            }

            check(1, since: start, harness)
            XCTAssertFalse(cut.wentOn, "the server didn't answer")
            XCTAssertTrue(other.wentOn, "it holds no other")
            answer.withLock { $0 = "mac" }
            check(2, since: start, harness)
            XCTAssertTrue(cut.wentOn, "still here")
            cut.failTurn()
            answer.withLock { $0 = "cloud" }
            check(3, since: start, harness)
            XCTAssertFalse(cut.wentOn, "it goes on there")
            XCTAssertTrue(shell.cloudJournalCenter.copies.departed.contains(key))
        }
    }

    func testTheWeekBudgetHoldsACutTurnUntilTheUserLetsItGo() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            _ = Mac(shell)
            let cut = try cut("Taxes", in: harness)
            let start = Date().timeIntervalSince1970
            shell.taskBudgets = [WorkspaceProfile.defaultID: SpaceDefaults.defaultTaskBudget]
            check(1, since: start, harness)
            XCTAssertFalse(cut.wentOn, "the week's usage isn't read yet")

            let monitor = UsageMonitor(sources: UsageSources(home: harness.home), catalog: { UsageCatalog() })
            monitor.report = UsageReport(sessions: [UsageSession(
                key: UsageSessionKey(.claude, "spent"),
                attribution: UsageAttribution(spaceID: WorkspaceProfile.defaultID, taskID: cut.task.id),
                events: [UsageEvent(timestamp: start - 60, model: "claude-opus-5-5", counts: TokenCounts(input: 30_000_000))]
            )], now: start)
            shell.usageMonitor = monitor
            check(2, since: start, harness)
            XCTAssertFalse(cut.wentOn, "over budget")
            shell.takeBudgetChoice(.keepGoing, workspaceID: cut.task.id)
            check(3, since: start, harness)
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
            check(1, since: start, harness)
            XCTAssertFalse(cut.wentOn, "past its day's wakes")
            cut.task.wokeAt = []
            check(2, since: start, harness)
            XCTAssertTrue(cut.wentOn)
            XCTAssertEqual(cut.task.wokeAt.count, 1)
        }
    }
}
