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
        var pullRequest: PRInfo? { ChecksAskFlowTests.pullRequest(7, conclusion: conclusion, head: head, state: state) }
    }

    private nonisolated static func pullRequest(_ number: Int, conclusion: String, head: String = first, state: String = "OPEN") -> PRInfo? {
        let check = [
            "__typename": "CheckRun", "name": "test", "workflowName": "Tests", "status": conclusion.isEmpty ? "IN_PROGRESS" : "COMPLETED",
            "conclusion": conclusion, "detailsUrl": "https://github.com/acme/widgets/actions/runs/7/job/1"
        ]
        return PRDetect.pullRequestInfo(from: [
            "number": number, "state": state, "url": "https://github.com/acme/widgets/pull/\(number)", "headRefOid": head,
            "statusCheckRollup": [check]
        ])
    }

    /// A task, or a space's Lead, whose claude, a stand-in, is in front.
    private struct Asker {
        let harness: UIFlowHarness
        let task: WorkspaceState
        let column: ColumnState
        let agent: String
        let claude = AgentStandIn()
        let answer = GitHubAnswer()

        @MainActor
        init(_ harness: UIFlowHarness, isLead: Bool) throws {
            let (shell, answer) = (harness.shell, answer)
            let task: WorkspaceState, agent: String
            if isLead {
                let lead = try harness.makeLead()
                (task, agent) = (lead.workspace, lead.agentUUID)
                claude.launch(in: try XCTUnwrap(task.columns.first))
            } else {
                shell.addWorkspace(title: "Gears", cwd: harness.worktree)
                (task, agent) = (try XCTUnwrap(shell.workspaces.first { $0.title == "Gears" }), UUID().uuidString)
                task.addColumn(command: claude.command(), agentUUID: agent, cwd: harness.worktree)
            }
            let column = try XCTUnwrap(task.columns.first { $0.agentUUID == agent })
            // A turn's end would post a system notification, which xctest can't.
            column.onAgentAttention = { _ in }
            harness.waitUntil("its claude") { column.pty?.runningAgent(snapshot: harness.shownReading()) == .claude }
            shell.fetchAsked = { _ in nil }
            shell.refreshGitContextNow(for: task)
            harness.waitUntil("its branch") { task.gitBranch != nil }
            // The pull request is of the worktree's branch: the Lead's checkout has none.
            let worktreeBranch = harness.worktreeBranch
            shell.fetchPullRequest = { branch, _, _, context, done in
                done(.success(context: context, info: branch == worktreeBranch ? answer.pullRequest : nil))
            }
            (self.harness, self.task, self.column, self.agent) = (harness, task, column, agent)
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

    private func withAsker(isLead: Bool = false, _ body: @MainActor (Asker) throws -> Void) throws {
        try UIFlowHarness.run { harness in
            let hooks = AgentHookCenter.shared
            hooks.resolver = { [weak shell = harness.shell] in shell?.resolveAgentColumn(uuid: $0) }
            defer { hooks.resolver = nil }
            let asker = try Asker(harness, isLead: isLead)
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
            @MainActor func ask(_ head: String, ago: TimeInterval = 60) throws -> Bool {
                guard try !asker.call(["url": Self.url, "head": head]).isError else { return false }
                shell.prFollowUpCenter.file.update { store in
                    store.pullRequests[Self.url]?.asks = [ChecksAsk(
                        workspaceID: task.id, agentUUID: agent, sessionID: agent, head: head, shownHead: task.prInfo?.headRefOid,
                        askedAt: Date().timeIntervalSince1970 - ago
                    )]
                }
                return true
            }
            @MainActor func entry() -> PRFollowUp.Entry? { shell.prFollowUpCenter.file.value.pullRequests[Self.url] }

            // Just opened: its workspace hasn't read it yet.
            try hook(.sessionStart)
            try hook(.userPromptSubmit)
            XCTAssertTrue(try asker.call(["url": "https://github.com/acme/widgets", "head": Self.first]).isError, "no pull request's")
            XCTAssertTrue(try ask(Self.first))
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
                claude.input.contains("The checks you waited for ended. PR #7 (open) at bbbbbbb: 1 failed. ci_status with pull_request \(Self.url) says why.")
            }
            XCTAssertEqual(entry()?.userFailures, [PRFollowUp.failureSignature(try XCTUnwrap(task.prInfo))])
            XCTAssertEqual(claude.input.components(separatedBy: "The checks you waited for").count - 1, 2)

            // Nothing read of them for hours, then a pull request closed: told so.
            try hook(.userPromptSubmit)
            XCTAssertTrue(try ask(Self.second, ago: ChecksWatch.pendingLimit))
            let last = try XCTUnwrap(task.prInfo)
            task.prInfo = nil
            let now = Date().timeIntervalSince1970
            shell.prFollowUpCenter.reads[Self.url] = PRFollowUpCenter.AskedRead(
                triedAt: now, isReading: false, last: nil, unansweredSince: now - ChecksAsk.unreadLimit
            )
            try hook(.stop)
            harness.waitUntil("the late line") {
                shell.tellAskers()
                return claude.input.contains("Nirux hasn't seen the checks you waited for end. ci_status with pull_request \(Self.url) says where they stand.")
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
    /// While `body` runs, another Nirux's merge queue holds every pull request of widgets.
    @MainActor
    private func withQueueElsewhere(_ asker: Asker, _ body: () throws -> Void) throws {
        let shell = asker.harness.shell
        let queue = shell.mergeQueue(projectID: asker.task.profileID, repository: MQ.widgets)
        var engine = MergeQueue.Engine(settings: MQ.settings(), entries: [MQ.entry(4, head: MQ.sha("a"))])
        _ = engine.handle(.start, now: 0)
        MergeQueue.SavedQueue(engine: engine, dryRun: false, savedAt: Date()).save(to: try XCTUnwrap(queue.files?.state))
        let lock = try XCTUnwrap(MergeQueueLock.acquire(repository: MQ.widgets, folder: shell.mergeQueueLockFolder))
        defer {
            lock.release()
            queue.reloadSaved()
        }
        queue.reloadSaved()
        XCTAssertTrue(queue.runsElsewhere)
        try body()
    }

    @MainActor
    private func read(_ view: Data, at time: TimeInterval, in shell: NiruxShellView, until what: String, _ done: (RunRead) -> Bool) throws {
        let answer = try XCTUnwrap(RunRead(fromRunView: view))
        shell.fetchAsked = { _ in .run(answer) }
        waitUntil(what) {
            shell.refreshAsked(now: time)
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
            let isRead = { (answer: RunRead) in shell.prFollowUpCenter.reads[Self.run]?.last?.read == .run(answer) }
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
            try withQueueElsewhere(asker) {
                let failed = RunRead.view(attempt: 2, "completed", conclusion: "failure", updatedAt: now + 900, [("test", "completed", "failure", 3)])
                try read(failed, at: now + 900, in: shell, until: "its failure", isRead)
                XCTAssertFalse(isTold(), "the train has its pull request")
                XCTAssertEqual(shell.prFollowUpCenter.asks.count, 1)

                // Held past the 3 hours, it is told as it stands then.
                let late = now + 900 + ChecksWatch.pendingLimit
                harness.waitUntil("a read past the 3 hours") {
                    shell.refreshAsked(now: late)
                    return shell.prFollowUpCenter.reads[Self.run]?.last?.at == late
                }
                let passed = RunRead.view(attempt: 3, "completed", conclusion: "success", updatedAt: late, [("test", "completed", "success", 3)])
                try read(passed, at: late + 600, in: shell, until: "its third attempt", isRead)
            }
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
            XCTAssertFalse(try asker.call(["url": Self.url, "head": Self.first]).isError)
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
            try read(failed, at: Date().timeIntervalSince1970 + 600, in: shell, until: "the failed run") { shell.prFollowUpCenter.reads[Self.run]?.last?.read == .run($0) }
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

    /// A Lead's waits are for pull requests its own workspace isn't on: a
    /// merge train's own, which no workspace is on, and a task's, also once
    /// that task is archived.
    func testALeadIsToldHowAMergeTrainsAndATasksChecksEnded() throws {
        try withAsker(isLead: true) { asker in
            let (harness, shell, lead, claude) = (asker.harness, asker.harness.shell, asker.task, asker.claude)
            /// Its wait, from a minute ago, its turn over.
            @MainActor func wait(for url: String) throws {
                let taken = try asker.call(["url": url, "head": Self.first, "shownHead": Self.first])
                XCTAssertTrue(taken.text.hasPrefix("Nirux writes one line at your prompt when these checks end, passed or failed."), taken.text)
                let earlier = shell.prFollowUpCenter.asks.map { ask in
                    ChecksAsk(workspaceID: ask.workspaceID, agentUUID: ask.agentUUID, sessionID: ask.sessionID, head: ask.head,
                              shownHead: ask.shownHead, askedAt: ask.askedAt - 60)
                }
                shell.prFollowUpCenter.file.update { $0.pullRequests[url]?.asks = earlier }
                try asker.hook(.stop)
            }
            /// What GitHub says of the pull request no workspace is on.
            @MainActor func answer(_ pullRequest: PRInfo?) throws -> ChecksAsk.Read {
                let answer = ChecksAsk.Read.pullRequest(try XCTUnwrap(pullRequest))
                shell.fetchAsked = { _ in answer }
                return answer
            }
            /// The line starts its next turn.
            @MainActor func waitForLine(_ line: String) throws {
                harness.waitUntil(line) {
                    shell.refreshAsked(now: Date().timeIntervalSince1970 + 600)
                    shell.tellAskers()
                    return claude.input.contains("[Nirux Mission] The checks you waited for ended. " + line)
                }
                XCTAssertEqual(shell.prFollowUpCenter.asks, [])
                try asker.hook(.userPromptSubmit)
            }
            @MainActor func awaited() -> [String: ChecksAsk.Awaited] {
                shell.awaitedChecks(in: lead, snapshot: harness.shownReading(), now: Date().timeIntervalSince1970)
            }
            try asker.hook(.sessionStart)
            try asker.hook(.userPromptSubmit)

            let train = "https://github.com/acme/widgets/pull/9"
            let running = try answer(Self.pullRequest(9, conclusion: ""))
            try wait(for: train)
            harness.waitUntil("the train's checks, running") {
                shell.refreshAsked()
                return shell.prFollowUpCenter.reads[train]?.last?.read == running && awaited() == [asker.agent: .checks(pullRequest: 9)]
            }
            XCTAssertTrue(shell.awaitsAskedChecks(at: Date().timeIntervalSince1970), "the Mac stays awake for it")
            _ = try answer(Self.pullRequest(9, conclusion: "FAILURE"))
            try waitForLine("PR #9 (open) at aaaaaaa: 1 failed. ci_status with pull_request \(train) says why.")

            // The task's workspace reads its own.
            shell.addWorkspace(title: "Gears", cwd: harness.worktree)
            let task = try XCTUnwrap(shell.workspaces.first { $0.title == "Gears" })
            shell.refreshGitContextNow(for: task)
            harness.waitUntil("the task's branch") { task.gitBranch != nil }
            @MainActor func readTask(until status: String) {
                harness.waitUntil("the task's checks") {
                    shell.refreshPRInfo(for: [task])
                    return task.prInfo?.ciStatus == status
                }
            }
            shell.fetchAsked = { _ in nil }
            readTask(until: "PENDING")
            try wait(for: Self.url)
            harness.waitUntil("its wait for the task") { awaited() == [asker.agent: .checks(pullRequest: 7)] }
            shell.refreshAsked()
            XCTAssertNil(shell.prFollowUpCenter.reads[Self.url], "read once, by the task's workspace")
            asker.answer.conclusion = "SUCCESS"
            readTask(until: "SUCCESS")
            try waitForLine("PR #7 (open) at aaaaaaa: 1 passed.")

            asker.answer.conclusion = ""
            readTask(until: "PENDING")
            try wait(for: Self.url)
            task.isInactive = true
            let failed = try answer(Self.pullRequest(7, conclusion: "FAILURE"))
            try withQueueElsewhere(asker) {
                harness.waitUntil("its failure") {
                    shell.refreshAsked(now: Date().timeIntervalSince1970 + 600)
                    return shell.prFollowUpCenter.reads[Self.url]?.last?.read == failed
                }
                shell.tellAskers()
                XCTAssertEqual(shell.prFollowUpCenter.asks.count, 1, "the train has it")
            }
            try waitForLine("PR #7 (open) at aaaaaaa: 1 failed. ci_status with pull_request \(Self.url) says why.")
            XCTAssertEqual(claude.input.components(separatedBy: "[Nirux Mission]").count - 1, 3)
        }
    }

    /// Its own pull request, read by its url before its workspace shows it.
    func testNoRoundFollowsAFailureItsAgentWasToldOf() throws {
        try withAsker { asker in
            let (harness, shell, task) = (asker.harness, asker.harness.shell, asker.task)
            shell.fetchPullRequest = { _, _, _, _, done in done(.failure) }
            let head = try XCTUnwrap(task.gitContext?.identity.head)
            let failed = try XCTUnwrap(Self.pullRequest(7, conclusion: "FAILURE", head: head))
            shell.fetchAsked = { _ in .pullRequest(failed) }
            try asker.hook(.sessionStart)
            try asker.hook(.userPromptSubmit)
            XCTAssertFalse(try asker.call(["url": Self.url, "head": head]).isError)
            try asker.hook(.stop)
            harness.waitUntil("its line") {
                shell.refreshAsked(now: Date().timeIntervalSince1970 + 600)
                shell.tellAskers()
                return asker.claude.input.contains("1 failed. ci_status with pull_request \(Self.url) says why.")
            }
            XCTAssertEqual(shell.prFollowUpCenter.file.value.pullRequests[Self.url]?.userFailures, [PRFollowUp.failureSignature(failed)])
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
                    shell.prFollowUpCenter.reads[Self.run]?.isReading != true
                        && asker.column.pty?.missionPromptRefusal(runningSince: Date().timeIntervalSince1970, snapshot: ProcessSnapshot()) == nil
                }
                let earlier = shell.prFollowUpCenter.file.value.runs.mapValues { asks in
                    asks.map { ask in
                        ChecksAsk(workspaceID: ask.workspaceID, agentUUID: ask.agentUUID, sessionID: ask.sessionID, head: ask.head,
                                  shownHead: nil, askedAt: ask.askedAt - ChecksWatch.pendingLimit)
                    }
                }
                shell.prFollowUpCenter.file.update { $0.runs = earlier }
                shell.prFollowUpCenter.reads = [:]
                shell.tellAskers()
                XCTAssertEqual(shell.prFollowUpCenter.asks.count, 1, "not read yet")
            }

            try askedLongAgo()
            let failed = try XCTUnwrap(RunRead(fromRunView: RunRead.view("completed", conclusion: "failure", [("test", "completed", "failure", 3)])))
            shell.fetchAsked = { _ in .run(failed) }
            harness.waitUntil("its failure") {
                shell.refreshAsked()
                shell.tellAskers()
                return claude.input.contains("The run you waited for ended. Run 7 at aaaaaaa: failed. Jobs: 1 failed. ci_status with run \(Self.run) says why.")
            }

            shell.fetchAsked = { _ in nil }
            try askedLongAgo()
            // The network went as the Mac fell asleep, and isn't back yet.
            let now = Date().timeIntervalSince1970
            shell.prFollowUpCenter.reads[Self.run] = PRFollowUpCenter.AskedRead(
                triedAt: now - 8 * 3_600, isReading: false, last: nil, unansweredSince: now - 8 * 3_600
            )
            harness.waitUntil("a read GitHub doesn't answer") {
                shell.refreshAsked()
                return shell.prFollowUpCenter.reads[Self.run]?.unansweredSince.map { $0 >= now } == true
            }
            shell.tellAskers()
            XCTAssertEqual(shell.prFollowUpCenter.asks.count, 1, "the network may not be back yet")
            shell.prFollowUpCenter.reads[Self.run]?.unansweredSince = Date().timeIntervalSince1970 - ChecksAsk.unreadLimit
            harness.waitUntil("the late line") {
                shell.tellAskers()
                return claude.input.contains("Nirux hasn't seen the run you waited for end. ci_status with run \(Self.run) says where it stands.")
            }
            XCTAssertEqual(claude.input.components(separatedBy: "[Nirux Mission]").count - 1, 2)
        }
    }
}
