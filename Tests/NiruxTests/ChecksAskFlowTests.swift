import AppKit
import XCTest
@testable import Nirux

/// An agent that ended its turn on a ci_status wait (NiruxShellView+ChecksAsk),
/// in a real window on throwaway state, its Claude a stand-in: Nirux types
/// how the checks ended, once, when its turn is over.
@MainActor
final class ChecksAskFlowTests: XCTestCase {
    private nonisolated static let url = "https://github.com/acme/widgets/pull/7"
    private nonisolated static let first = String(repeating: "a", count: 40)
    private nonisolated static let second = String(repeating: "b", count: 40)

    private final class GitHubAnswer {
        var conclusion = ""
        var head = ChecksAskFlowTests.first
        var state = "OPEN"
    }

    func testAnAgentIsToldHowItsChecksEndedOnceItsTurnIsOver() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let hooks = AgentHookCenter.shared
            hooks.resolver = { [weak shell] in shell?.resolveAgentColumn(uuid: $0) }
            defer { hooks.resolver = nil }
            shell.addWorkspace(title: "Gears", cwd: harness.worktree)
            let task = try XCTUnwrap(shell.workspaces.first { $0.title == "Gears" })
            let claude = AgentStandIn()
            defer { claude.remove() }
            let agent = UUID().uuidString
            task.addColumn(command: claude.command(), agentUUID: agent, cwd: harness.worktree)
            let column = try XCTUnwrap(task.columns.first { $0.agentUUID == agent })
            // A turn's end would post a system notification, which xctest can't.
            column.onAgentAttention = { _ in }
            harness.waitUntil("its claude") { column.pty?.runningAgent(snapshot: harness.shownReading()) == .claude }
            @MainActor func hook(_ name: AgentHookEvent.Name) throws {
                let process = try XCTUnwrap(column.pty?.foregroundProcess(snapshot: ProcessSnapshot()))
                let event = AgentHookEvent(
                    kind: .claude, name: name, agentUUID: agent, sessionID: agent, emitterProcess: process.instance,
                    source: name == .sessionStart ? "startup" : nil, timestamp: Date().timeIntervalSince1970
                )
                shell.applyAgentHookEvents([try XCTUnwrap(hooks.dispatch(event))])
            }
            shell.refreshGitContextNow(for: task)
            harness.waitUntil("its branch") { task.gitBranch != nil }

            let answer = GitHubAnswer()
            shell.fetchPullRequest = { [weak task] _, _, _, _, done in
                guard let context = task?.gitContext else { return done(.failure) }
                let check = [
                    "__typename": "CheckRun", "name": "test", "workflowName": "Tests", "status": answer.conclusion.isEmpty ? "IN_PROGRESS" : "COMPLETED",
                    "conclusion": answer.conclusion, "detailsUrl": "https://github.com/acme/widgets/actions/runs/7/job/1"
                ]
                done(.success(context: context, info: PRDetect.pullRequestInfo(from: [
                    "number": 7, "state": answer.state, "url": Self.url, "headRefOid": answer.head, "statusCheckRollup": [check]
                ])))
            }
            // A read starts once the one in flight is over.
            @MainActor func read(until what: String, _ done: () -> Bool) {
                harness.waitUntil(what) {
                    shell.refreshPRInfo(for: [task])
                    return done()
                }
            }
            /// Asks, as if a minute ago: past the settle.
            @MainActor func ask(_ head: String, branch: String? = nil, ago: TimeInterval = 60) throws -> Bool {
                var arguments = ["url": Self.url, "head": head]
                arguments["branch"] = branch
                guard try !harness.callLeadTool(CIStatusTool.name, arguments, from: task, agentUUID: agent).isError else { return false }
                shell.prFollowUpCenter.file.update { store in
                    store.pullRequests[Self.url]?.asks = [ChecksAsk(
                        workspaceID: task.id, agentUUID: agent, sessionID: agent, head: head, shownHead: task.prInfo?.headRefOid,
                        askedAt: Date().timeIntervalSince1970 - ago
                    )]
                }
                return true
            }
            @MainActor func entry() -> PRFollowUp.Entry? { shell.prFollowUpCenter.file.value.pullRequests[Self.url] }

            // Just opened, not read yet: its branch says whose it is.
            try hook(.sessionStart)
            try hook(.userPromptSubmit)
            XCTAssertFalse(try ask(Self.first), "a pull request no workspace shows")
            let page = ["url": "https://github.com/acme/widgets", "head": Self.first, "branch": try XCTUnwrap(task.gitBranch)]
            XCTAssertTrue(try harness.callLeadTool(CIStatusTool.name, page, from: task, agentUUID: agent).isError, "no pull request's")
            XCTAssertTrue(try ask(Self.first, branch: task.gitBranch))
            XCTAssertTrue(shell.awaitedWorkspaceIDs.contains(task.id), "read at the hot cadence")
            read(until: "the running check") { task.prInfo?.ciStatus == "PENDING" }

            answer.conclusion = "SUCCESS"
            read(until: "the ended check") { task.prInfo?.ciStatus == "SUCCESS" }
            XCTAssertEqual(entry()?.asks.map(\.head), [Self.first], "held while its turn goes on")
            try hook(.stop)
            let passed = "[Nirux Mission] The checks you waited for ended. PR #7 (open) at aaaaaaa: 1 passed."
            harness.waitUntil("the green line") { claude.input.contains(passed) }
            XCTAssertEqual(entry()?.asks, [])
            XCTAssertFalse(shell.awaitedWorkspaceIDs.contains(task.id))

            // Its next push fails: told once, and no round takes the failure too.
            // Until then its row and list_tasks say what it waits for.
            try hook(.userPromptSubmit)
            XCTAssertTrue(try ask(Self.second))
            try hook(.stop)
            harness.waitUntil("its row") {
                shell.updateSidebar()
                return shell.sidebar.lastInfos.first { $0.id == task.id }?.rowSummary.status.text == "Waits for its checks · #7"
            }
            let space = try XCTUnwrap(shell.workspaceStore.profiles.first { $0.id == task.profileID })
            var reading = ProcessSnapshot()
            harness.waitUntil("its line in list_tasks") {
                reading = harness.shownReading()
                return shell.taskListHead(task, in: space, parentTitle: nil, snapshot: reading)
                    .contains(" waits for the checks of #7 (Nirux tells it when they end)")
            }
            let asked = try XCTUnwrap(entry()?.asks.first)
            let another = ChecksAsk(workspaceID: task.id, agentUUID: agent, sessionID: "another", head: asked.head, shownHead: asked.shownHead,
                                    askedAt: asked.askedAt)
            shell.prFollowUpCenter.file.update { $0.pullRequests[Self.url]?.asks = [another] }
            XCTAssertEqual(shell.awaitedChecks(in: task, snapshot: reading, now: asked.askedAt), [:], "another conversation's")
            shell.prFollowUpCenter.file.update { $0.pullRequests[Self.url]?.asks = [asked] }
            XCTAssertEqual(shell.awaitedChecks(in: task, snapshot: reading, now: asked.askedAt), [agent: 7])
            (answer.head, answer.conclusion) = (Self.second, "FAILURE")
            read(until: "the red line") {
                claude.input.contains("The checks you waited for ended. PR #7 (open) at bbbbbbb: 1 failed. ci_status says why.")
            }
            XCTAssertEqual(entry()?.userFailures, [PRFollowUp.failureSignature(try XCTUnwrap(task.prInfo))])
            XCTAssertEqual(claude.input.components(separatedBy: "The checks you waited for").count - 1, 2)

            // Nothing read of them for hours, then a pull request closed: told so.
            try hook(.userPromptSubmit)
            XCTAssertTrue(try ask(Self.second, ago: ChecksWatch.pendingLimit))
            let last = try XCTUnwrap(task.prInfo)
            task.prInfo = nil
            try hook(.stop)
            harness.waitUntil("the late line") {
                shell.tellAskers()
                return claude.input.contains("Nirux hasn't seen the checks you waited for end: \(Self.url).")
            }
            task.prInfo = last
            try hook(.userPromptSubmit)
            XCTAssertTrue(try ask(Self.second))
            shell.prFollowUpCenter.file.update { store in
                store.pullRequests[Self.url]?.rounds = [PRFollowUp.Round(kind: .ci, head: Self.second, typedAt: 1, agent: agent)]
            }
            answer.state = "CLOSED"
            read(until: "the closed pull request") { task.prInfo?.state == .closed }
            XCTAssertEqual(entry()?.asks.count, 1, "kept until its turn is over")
            XCTAssertEqual(entry()?.rounds, [], "the thread's by then")
            try hook(.stop)
            harness.waitUntil("the closed line") { claude.input.contains("isn't open any more. PR #7 (closed)") }
            XCTAssertEqual(entry()?.asks ?? [], [])

            XCTAssertTrue(try ask(Self.second))
            task.isInactive = true
            shell.tellAskers()
            XCTAssertEqual(entry()?.asks, [], "archived, its agent rests")
            XCTAssertFalse(try ask(Self.second))
        }
    }
}
