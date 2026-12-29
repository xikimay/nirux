import AppKit
import os
import XCTest
@testable import Nirux

/// An agent that ended its turn on a ci_status wait (NiruxShellView+ChecksAsk),
/// in a real window on throwaway state, its Claude a stand-in: Nirux types
/// how the checks or the run ended, once, when its turn is over.
@MainActor
final class ChecksAskFlowTests: XCTestCase {
    private nonisolated static let url = "https://github.com/acme/widgets/pull/7"
    private nonisolated static let first = String(repeating: "a", count: 40)
    private nonisolated static let second = String(repeating: "b", count: 40)
    private nonisolated static let run = "https://github.com/acme/widgets/actions/runs/7"

    private final class GitHubAnswer {
        var conclusion = ""
        var head = ChecksAskFlowTests.first
        var state = "OPEN"
    }

    /// A task whose claude, a stand-in, is in front.
    private struct Asker {
        let harness: UIFlowHarness
        let task: WorkspaceState
        let column: ColumnState
        let agent = UUID().uuidString
        let claude = AgentStandIn()
        let answer = GitHubAnswer()

        @MainActor
        init(_ harness: UIFlowHarness) throws {
            let shell = harness.shell
            shell.addWorkspace(title: "Gears", cwd: harness.worktree)
            let (task, agent, answer) = (try XCTUnwrap(shell.workspaces.first { $0.title == "Gears" }), agent, answer)
            task.addColumn(command: claude.command(), agentUUID: agent, cwd: harness.worktree)
            let column = try XCTUnwrap(task.columns.first { $0.agentUUID == agent })
            // A turn's end would post a system notification, which xctest can't.
            column.onAgentAttention = { _ in }
            harness.waitUntil("its claude") { column.pty?.runningAgent(snapshot: harness.shownReading()) == .claude }
            shell.fetchRun = { _ in nil }
            shell.refreshGitContextNow(for: task)
            harness.waitUntil("its branch") { task.gitBranch != nil }
            shell.fetchPullRequest = { [weak task] _, _, _, _, done in
                guard let context = task?.gitContext else { return done(.failure) }
                let check = [
                    "__typename": "CheckRun", "name": "test", "workflowName": "Tests", "status": answer.conclusion.isEmpty ? "IN_PROGRESS" : "COMPLETED",
                    "conclusion": answer.conclusion, "detailsUrl": "https://github.com/acme/widgets/actions/runs/7/job/1"
                ]
                done(.success(context: context, info: PRDetect.pullRequestInfo(from: [
                    "number": 7, "state": answer.state, "url": ChecksAskFlowTests.url, "headRefOid": answer.head, "statusCheckRollup": [check]
                ])))
            }
            (self.harness, self.task, self.column) = (harness, task, column)
        }

        @MainActor
        func hook(_ name: AgentHookEvent.Name) throws {
            let process = try XCTUnwrap(column.pty?.foregroundProcess(snapshot: ProcessSnapshot()))
            let event = AgentHookEvent(
                kind: .claude, name: name, agentUUID: agent, sessionID: agent, emitterProcess: process.instance,
                source: name == .sessionStart ? "startup" : nil, timestamp: Date().timeIntervalSince1970
            )
            harness.shell.applyAgentHookEvents([try XCTUnwrap(AgentHookCenter.shared.dispatch(event))])
        }

        /// A read starts once the one in flight is over.
        @MainActor
        func read(_ what: String, _ done: () -> Bool) {
            harness.waitUntil(what) {
                harness.shell.refreshPRInfo(for: [task])
                return done()
            }
        }

        @MainActor
        func call(_ arguments: [String: Any]) throws -> (text: String, isError: Bool) {
            try harness.callLeadTool(CIStatusTool.name, arguments, from: task, agentUUID: agent)
        }
    }

    private func withAsker(_ body: @MainActor (Asker) throws -> Void) throws {
        try UIFlowHarness.run { harness in
            let hooks = AgentHookCenter.shared
            hooks.resolver = { [weak shell = harness.shell] in shell?.resolveAgentColumn(uuid: $0) }
            defer { hooks.resolver = nil }
            let asker = try Asker(harness)
            defer { asker.claude.remove() }
            try body(asker)
        }
    }

    func testAnAgentIsToldHowItsChecksEndedOnceItsTurnIsOver() throws {
        try withAsker { asker in
            let (harness, shell, task, agent, claude, answer) = (
                asker.harness, asker.harness.shell, asker.task, asker.agent, asker.claude, asker.answer
            )
            let hook = asker.hook
            let read = asker.read
            /// Asks, as if a minute ago: past the settle.
            @MainActor func ask(_ head: String, branch: String? = nil, ago: TimeInterval = 60) throws -> Bool {
                var arguments = ["url": Self.url, "head": head]
                arguments["branch"] = branch
                guard try !asker.call(arguments).isError else { return false }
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
            XCTAssertTrue(try asker.call(page).isError, "no pull request's")
            XCTAssertTrue(try ask(Self.first, branch: task.gitBranch))
            XCTAssertTrue(shell.awaitedWorkspaceIDs.contains(task.id), "read at the hot cadence")
            read("the running check") { task.prInfo?.ciStatus == "PENDING" }

            answer.conclusion = "SUCCESS"
            read("the ended check") { task.prInfo?.ciStatus == "SUCCESS" }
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
            XCTAssertEqual(shell.awaitedChecks(in: task, snapshot: reading, now: asked.askedAt), [agent: .checks(pullRequest: 7)])
            (answer.head, answer.conclusion) = (Self.second, "FAILURE")
            read("the red line") {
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
            read("the closed pull request") { task.prInfo?.state == .closed }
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

    /// Answers for the run, read at `time`, until `done`.
    @MainActor
    private func read(_ view: Data, at time: TimeInterval, in shell: NiruxShellView, until what: String, _ done: (RunRead) -> Bool) throws {
        let answer = try XCTUnwrap(RunRead(fromRunView: view))
        shell.fetchRun = { _ in answer }
        waitUntil(what) {
            shell.refreshAskedRuns(now: time)
            return done(answer)
        }
    }

    /// GitHub had no Mac for it: its rerun, a new attempt of the same run,
    /// comes within the 3 minutes, and only its end is told, once no merge
    /// train has the agent's pull request.
    func testARunIsToldAfterItsNewAttemptAndTheMergeTrain() throws {
        try withAsker { asker in
            let (harness, shell, task, claude) = (asker.harness, asker.harness.shell, asker.task, asker.claude)
            // GitHub's dates have no fraction.
            let now = Date().timeIntervalSince1970.rounded(.down)
            let isRead = { (answer: RunRead) in shell.prFollowUpCenter.runs[Self.run]?.last?.read == answer }
            let isTold = { claude.input.contains("The run you waited for") }
            try asker.hook(.sessionStart)
            try asker.hook(.userPromptSubmit)
            XCTAssertTrue(try asker.call(["run": Self.url, "head": Self.first]).isError, "no run's")
            let taken = try asker.call(["run": Self.run, "head": Self.first])
            XCTAssertTrue(taken.text.hasPrefix("Nirux writes one line at your prompt when this run ends, passed or failed."), taken.text)
            try asker.hook(.stop)
            harness.waitUntil("its prompt, free") { asker.column.pty?.missionPromptRefusal(runningSince: Date().timeIntervalSince1970, snapshot: ProcessSnapshot()) == nil }

            try read(RunRead.view("in_progress", [("test", "in_progress", "", 1)]), at: now, in: shell, until: "the running run", isRead)
            harness.waitUntil("its row") {
                shell.updateSidebar()
                return shell.sidebar.lastInfos.first { $0.id == task.id }?.rowSummary.status.text == "Waits for Flake gate"
            }
            let space = try XCTUnwrap(shell.workspaceStore.profiles.first { $0.id == task.profileID })
            harness.waitUntil("its line in list_tasks") {
                shell.taskListHead(task, in: space, parentTitle: nil, snapshot: harness.shownReading()).contains(" waits for run 7 (Nirux tells it when it ends)")
            }

            let noRunner = RunRead.view("completed", conclusion: "cancelled", updatedAt: now + 200, [("test", "completed", "cancelled", 0)])
            try read(noRunner, at: now + 200 + ChecksAsk.cancelledSettle - 1, in: shell, until: "the run no runner took", isRead)
            XCTAssertFalse(isTold(), "a rerun may come")
            XCTAssertEqual(shell.prFollowUpCenter.asks.count, 1)
            try read(RunRead.view(attempt: 2, "queued", [("test", "queued", "", 0)]), at: now + 600, in: shell, until: "its new attempt", isRead)
            XCTAssertFalse(isTold())

            task.prInfo = PRDetect.pullRequestInfo(from: ["number": 4, "state": "OPEN", "url": "https://github.com/acme/widgets/pull/4"])
            let queue = shell.mergeQueue(projectID: task.profileID, repository: MQ.widgets)
            var engine = MergeQueue.Engine(settings: MQ.settings(), entries: [MQ.entry(4, head: MQ.sha("a"))])
            _ = engine.handle(.start, now: 0)
            MergeQueue.SavedQueue(engine: engine, dryRun: false, savedAt: Date()).save(to: try XCTUnwrap(queue.files?.state))
            let lock = try XCTUnwrap(MergeQueueLock.acquire(repository: MQ.widgets, folder: shell.mergeQueueLockFolder))
            var released = false
            defer { if !released { lock.release() } }
            queue.reloadSaved()
            XCTAssertTrue(queue.runsElsewhere)
            let failed = RunRead.view(attempt: 2, "completed", conclusion: "failure", updatedAt: now + 900, [("test", "completed", "failure", 3)])
            try read(failed, at: now + 900, in: shell, until: "its failure", isRead)
            XCTAssertFalse(isTold(), "the train has its pull request")
            XCTAssertEqual(shell.prFollowUpCenter.asks.count, 1)

            // Held past the 3 hours, it is told as it stands then.
            let late = now + 900 + ChecksWatch.pendingLimit
            harness.waitUntil("a read past the 3 hours") {
                shell.refreshAskedRuns(now: late)
                return shell.prFollowUpCenter.runs[Self.run]?.last?.at == late
            }
            let passed = RunRead.view(attempt: 3, "completed", conclusion: "success", updatedAt: late, [("test", "completed", "success", 3)])
            try read(passed, at: late + 600, in: shell, until: "its third attempt", isRead)

            lock.release()
            released = true
            queue.reloadSaved()
            harness.waitUntil("its line") {
                shell.tellAskers()
                return claude.input.contains("[Nirux Mission] The run you waited for ended. Run 7 (attempt 3) at aaaaaaa: passed. Jobs: 1 passed.")
            }
            XCTAssertEqual(shell.prFollowUpCenter.asks, [])
            XCTAssertEqual(claude.input.components(separatedBy: "The run you waited for").count - 1, 1)
        }
    }

    /// Its pull request's checks passed and its flake gate failed: a line
    /// each, a turn each.
    func testARunAndThePullRequestsChecksAreToldOnALineEach() throws {
        try withAsker { asker in
            let (harness, shell, task, claude) = (asker.harness, asker.harness.shell, asker.task, asker.claude)
            try asker.hook(.sessionStart)
            try asker.hook(.userPromptSubmit)
            XCTAssertFalse(try asker.call(["url": Self.url, "head": Self.first, "branch": try XCTUnwrap(task.gitBranch)]).isError)
            XCTAssertFalse(try asker.call(["run": Self.run, "head": Self.first]).isError)
            // Asked long enough ago for its checks to have started.
            let earlier = shell.prFollowUpCenter.file.value.pullRequests[Self.url]?.asks.map { ask in
                ChecksAsk(workspaceID: ask.workspaceID, agentUUID: ask.agentUUID, sessionID: ask.sessionID, head: ask.head,
                          shownHead: nil, askedAt: ask.askedAt - 60)
            }
            shell.prFollowUpCenter.file.update { $0.pullRequests[Self.url]?.asks = earlier ?? [] }
            asker.read("the running check") { task.prInfo?.ciStatus == "PENDING" }
            harness.waitUntil("both waits") {
                shell.awaitedChecks(in: task, snapshot: harness.shownReading(), now: Date().timeIntervalSince1970) == [asker.agent: .checks(pullRequest: 7)]
            }
            asker.answer.conclusion = "SUCCESS"
            asker.read("the passed check") { task.prInfo?.ciStatus == "SUCCESS" }
            let failed = RunRead.view("completed", conclusion: "failure", [("test", "completed", "failure", 3)])
            try read(failed, at: Date().timeIntervalSince1970 + 600, in: shell, until: "the failed run") { shell.prFollowUpCenter.runs[Self.run]?.last?.read == $0 }
            XCTAssertEqual(shell.prFollowUpCenter.asks.count, 2, "held while its turn goes on")

            let lines = [
                "[Nirux Mission] The checks you waited for ended. PR #7 (open) at aaaaaaa: 1 passed.",
                "[Nirux Mission] The run you waited for ended. Run 7 at aaaaaaa: failed. Jobs: 1 failed. ci_status with run \(Self.run) says why."
            ]
            for left in [1, 0] {
                try asker.hook(.stop)
                harness.waitUntil("a line") {
                    shell.tellAskers()
                    return lines.filter(claude.input.contains).count == 2 - left
                }
                XCTAssertEqual(shell.prFollowUpCenter.asks.count, left)
                try asker.hook(.userPromptSubmit)
            }
            XCTAssertEqual(claude.input.components(separatedBy: "[Nirux Mission]").count - 1, 2)
        }
    }

    /// Nirux closed, or the Mac asleep, past the 3 hours: the run is read
    /// before it is given up.
    func testARunThatEndedMeanwhileIsReadBeforeItIsGivenUp() throws {
        try withAsker { asker in
            let (harness, shell, claude) = (asker.harness, asker.harness.shell, asker.claude)
            try asker.hook(.sessionStart)
            /// Its ask, from 3 hours ago, and no read since, in one go: no
            /// heartbeat comes in between.
            @MainActor func askedLongAgo() throws {
                try asker.hook(.userPromptSubmit)
                XCTAssertFalse(try asker.call(["run": Self.run, "head": Self.first]).isError)
                try asker.hook(.stop)
                harness.waitUntil("its prompt, free, and no heartbeat's read under way") {
                    shell.prFollowUpCenter.runs[Self.run]?.isReading != true
                        && asker.column.pty?.missionPromptRefusal(runningSince: Date().timeIntervalSince1970, snapshot: ProcessSnapshot()) == nil
                }
                let earlier = shell.prFollowUpCenter.file.value.runs.mapValues { asks in
                    asks.map { ask in
                        ChecksAsk(workspaceID: ask.workspaceID, agentUUID: ask.agentUUID, sessionID: ask.sessionID, head: ask.head,
                                  shownHead: nil, askedAt: ask.askedAt - ChecksWatch.pendingLimit)
                    }
                }
                shell.prFollowUpCenter.file.update { $0.runs = earlier }
                shell.prFollowUpCenter.runs = [:]
                shell.tellAskers()
                XCTAssertEqual(shell.prFollowUpCenter.asks.count, 1, "not read yet")
            }

            try askedLongAgo()
            let failed = try XCTUnwrap(RunRead(fromRunView: RunRead.view("completed", conclusion: "failure", [("test", "completed", "failure", 3)])))
            shell.fetchRun = { _ in failed }
            harness.waitUntil("its failure") {
                shell.refreshAskedRuns()
                shell.tellAskers()
                return claude.input.contains("The run you waited for ended. Run 7 at aaaaaaa: failed. Jobs: 1 failed. ci_status with run \(Self.run) says why.")
            }

            shell.fetchRun = { _ in nil }
            try askedLongAgo()
            // The network went as the Mac fell asleep, and isn't back yet.
            let now = Date().timeIntervalSince1970
            shell.prFollowUpCenter.runs[Self.run] = PRFollowUpCenter.AskedRun(
                triedAt: now - 8 * 3_600, isReading: false, last: nil, unansweredSince: now - 8 * 3_600
            )
            harness.waitUntil("a read GitHub doesn't answer") {
                shell.refreshAskedRuns()
                return shell.prFollowUpCenter.runs[Self.run]?.unansweredSince.map { $0 >= now } == true
            }
            shell.tellAskers()
            XCTAssertEqual(shell.prFollowUpCenter.asks.count, 1, "the network may not be back yet")
            shell.prFollowUpCenter.runs[Self.run]?.unansweredSince = Date().timeIntervalSince1970 - ChecksAsk.unreadLimit
            harness.waitUntil("the late line") {
                shell.tellAskers()
                return claude.input.contains("Nirux hasn't seen the run you waited for end. ci_status with run \(Self.run) says where it stands.")
            }
            XCTAssertEqual(claude.input.components(separatedBy: "[Nirux Mission]").count - 1, 2)
        }
    }
}
