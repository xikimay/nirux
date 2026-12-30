import os
import XCTest
@testable import Nirux

/// ci_status (CIStatusTool): what an agent reads of a pull request's checks
/// and failed runs, how long it waits, and what of GitHub's text reaches it.
/// GitHub is a stand-in, every log made up.
final class CIStatusToolTests: XCTestCase {
    private static let head = String(repeating: "a", count: 40)
    private static let pushed = String(repeating: "b", count: 40)
    private static let repository = "https://github.com/acme/widgets"
    private static let branch = "feature/gears"

    /// What gh and git answer.
    private struct World: Sendable {
        /// The pull request as gh gives it in turn, `gh pr list`'s first;
        /// the last one repeats; nil: gh fails.
        var pullRequests: [String?]
        /// What else `gh pr list --head` finds: a fork's branch of the same name.
        var forks: [String] = []
        var runViews: [Int: String] = [:]
        var logs: [Int: String] = [:]
        var annotations = ""
        /// Seconds each read of a run takes.
        var runReadTime: TimeInterval = 0
        var checkout: GitContext? = CIStatusToolTests.checkout(head: CIStatusToolTests.head)
        /// Commits the checkout's HEAD holds besides itself.
        var ancestors: Set<String> = []
        var remotes = [GitHubRepository(owner: "acme", name: "widgets")]
        /// By repository, the name GitHub gives it now.
        var renamed: [String: String] = [:]
        /// Commits the checkout has that its HEAD doesn't hold.
        var others: Set<String> = []
        /// What the branch was last pushed as.
        var pushed: String?
    }

    private static func checkout(head: String) -> GitContext {
        GitContext(
            branch: branch, identity: GitIdentity(repositoryRoot: "/nonexistent/repo", head: head),
            upstreamRepository: GitHubRepository(owner: "acme", name: "widgets")
        )
    }

    /// What was asked of gh, the waits, and the clock they move.
    private final class Calls: Sendable {
        private struct State {
            var gh: [[String]] = []
            var sleeps: [TimeInterval] = []
            var clock: TimeInterval = 0
            var latestEnd: TimeInterval = 0
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        /// How many times the pull request has been read, this one included.
        func ask(_ call: GitHub.CLI.Call, taking seconds: TimeInterval) -> Int {
            state.withLock { state in
                state.gh.append(call.arguments)
                state.latestEnd = max(state.latestEnd, state.clock + call.timeout)
                state.clock += seconds
                return state.gh.filter { $0.first == "pr" }.count
            }
        }

        /// Run at each wait.
        let onSleep: @Sendable () -> Void

        init(onSleep: @escaping @Sendable () -> Void = {}) {
            self.onSleep = onSleep
        }

        func sleep(_ seconds: TimeInterval) {
            state.withLock { state in
                state.sleeps.append(seconds)
                state.clock += seconds
            }
            onSleep()
        }

        var now: TimeInterval { state.withLock { $0.clock } }
        var gh: [[String]] { state.withLock { $0.gh } }
        var sleeps: [TimeInterval] { state.withLock { $0.sleeps } }
        /// When the last of gh's reads would time out.
        var latestEnd: TimeInterval { state.withLock { $0.latestEnd } }
    }

    private func call(
        _ arguments: [String: Any], _ world: World, _ calls: Calls = Calls(), context: NiruxMCPServer.Context? = nil
    ) -> NiruxMCPServer.ToolResult {
        let effects = CIStatusTool.Effects(
            gh: { call in
                let arguments = call.arguments
                let isPullRequest = arguments.first == "pr"
                let reads = calls.ask(call, taking: isPullRequest ? 0 : world.runReadTime)
                if arguments.contains("--log-failed"), world.runReadTime > call.timeout { return .failure(.noAnswer("too slow")) }
                let run = arguments.count > 2 ? Int(arguments[2]) : nil
                let answer: String?
                if isPullRequest {
                    let pullRequest: String? = world.pullRequests.isEmpty ? nil : world.pullRequests[min(reads, world.pullRequests.count) - 1]
                    answer = arguments[1] == "list" ? pullRequest.map { "[" + (world.forks + [$0]).joined(separator: ",") + "]" } : pullRequest
                } else if arguments.first == "api", arguments[1].components(separatedBy: "/").count == 3 {
                    answer = world.renamed[arguments[1]]
                } else if arguments.first == "api" {
                    answer = world.annotations
                } else if arguments.contains("--log-failed") {
                    answer = run.flatMap { world.logs[$0] }
                } else {
                    answer = run.flatMap { world.runViews[$0] }
                }
                return .success(GitHub.CLI.Output(
                    status: answer == nil ? 1 : 0, standardOutput: Data((answer ?? "").utf8),
                    standardError: Data((answer == nil ? "HTTP 404: Not Found" : "").utf8)
                ))
            },
            checkout: { _ in world.checkout },
            holds: { _, commit in
                commit == world.checkout?.identity.head || world.ancestors.contains(commit) ? true : world.others.contains(commit) ? false : nil
            },
            pushed: { _, _ in world.pushed }, remotes: { _ in world.remotes },
            sleep: { calls.sleep($0) }, now: { calls.now }, date: { calls.now }
        )
        let context = context ?? NiruxMCPServer.Context(
            workingDirectory: "/nonexistent/repo", environment: [:], stateDirectory: URL(fileURLWithPath: "/nonexistent/state"),
            claudeProjects: URL(fileURLWithPath: "/nonexistent/projects")
        )
        return CIStatusTool.call(arguments, context: context, effects: effects)
    }

    // MARK: - Fixtures

    private static func json(_ object: Any) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: object)) ?? Data(), as: UTF8.self)
    }

    private static func check(
        _ name: String, run: Int?, status: String = "COMPLETED", conclusion: String = "", workflow: String = "Tests",
        repository: String = CIStatusToolTests.repository, startedAt: String = "2026-12-14T10:00:00Z"
    ) -> [String: Any] {
        var check: [String: Any] = [
            "__typename": "CheckRun", "name": name, "workflowName": workflow, "status": status, "conclusion": conclusion,
            "startedAt": startedAt
        ]
        if let run { check["detailsUrl"] = "\(repository)/actions/runs/\(run)/job/\(run * 10)" }
        return check
    }

    private static func pullRequest(
        _ checks: [[String: Any]], number: Int = 52, head: String = CIStatusToolTests.head, owner: String = "acme",
        branch: String = CIStatusToolTests.branch
    ) -> String {
        json([
            "number": number, "state": "OPEN", "isDraft": false, "headRefOid": head, "headRefName": branch,
            "headRepositoryOwner": ["login": owner], "headRepository": ["name": "widgets"],
            "url": "\(repository)/pull/\(number)", "statusCheckRollup": checks
        ])
    }

    /// A run's current attempt, each job with the step it stopped at, or
    /// none run at all.
    private static func runView(attempt: Int = 1, head: String = CIStatusToolTests.head, _ jobs: [(name: String, conclusion: String, failedStep: String?)]) -> String {
        json(["attempt": attempt, "headSha": head, "jobs": jobs.enumerated().map { index, job in
            [
                "databaseId": 100 + index, "name": job.name, "conclusion": job.conclusion,
                "steps": job.failedStep.map { [["name": "Check out", "conclusion": "success"], ["name": $0, "conclusion": "failure"]] } ?? []
            ] as [String: Any]
        }])
    }

    /// Lines of `gh run view --log-failed` for the job "test".
    private static func log(_ lines: [String]) -> String {
        lines.map { "test\tRun tests\t2026-12-14T10:00:00.0000000Z \($0)" }.joined(separator: "\n")
    }

    private static let passing = pullRequest([check("lint", run: 10, conclusion: "SUCCESS")])

    // MARK: - Reading

    /// Each check by where it stands, and for each failed run of the
    /// repository that is over, its current attempt's errors, or why a job
    /// ran no step or was stopped. A run still going and another
    /// repository's run aren't read.
    func testEachCheckSaysWhereItStandsAndAFailedRunWhatItsLogSays() {
        let world = World(
            pullRequests: [Self.pullRequest([
                Self.check("test", run: 7, conclusion: "FAILURE"),
                Self.check("ui", run: 9, conclusion: "FAILURE"),
                Self.check("external", run: 11, conclusion: "FAILURE", repository: "https://github.com/evil/other"),
                Self.check("package", run: 8, conclusion: "CANCELLED", workflow: "Package"),
                Self.check("deploy", run: 8, conclusion: "CANCELLED", workflow: "Package"),
                Self.check("core", run: 9, status: "IN_PROGRESS"),
                Self.check("riders", run: 9, status: "QUEUED"),
                Self.check("lint", run: 10, conclusion: "SUCCESS"),
                Self.check("CodeQL", run: nil, conclusion: "NEUTRAL", workflow: "")
            ])],
            runViews: [
                7: Self.runView(attempt: 2, [("test", "failure", "Run tests")]),
                8: Self.runView([("package", "cancelled", nil), ("deploy", "cancelled", "Deploy")])
            ],
            logs: [7: Self.log([
                "Test Case '-[WidgetTests.GearTests testStops]' started.",
                #"/Users/runner/work/widgets/widgets/Tests/WidgetTests/GearTests.swift:12: error: -[WidgetTests.GearTests testStops] : XCTAssertEqual failed: ("1") is not equal to ("2")"#,
                "Test Case '-[WidgetTests.GearTests testStops]' failed (0.250 seconds).",
                "/Users/runner/work/widgets/widgets/Sources/Widgets/Gear.swift:3:5: error: cannot find 'spin' in scope"
            ])],
            annotations: """
                The job was not acquired by Runner of type hosted even after multiple attempts
                The job running on runner GitHub Actions 7 has exceeded the maximum execution time of 30 minutes.
                """
        )
        let calls = Calls()
        let result = call([:], world, calls)
        XCTAssertFalse(result.isError)
        XCTAssertEqual(result.text, """
            PR #52 (open) at aaaaaaa: 3 failed, 2 cancelled, 1 running, 1 queued, 1 passed, 1 skipped.
            Failed:
            - Tests / test: run 7, attempt 2
                Failed step: Run tests
                GearTests.testStops: Tests/WidgetTests/GearTests.swift:12: XCTAssertEqual failed: ("1") is not equal to ("2")
                Sources/Widgets/Gear.swift:3: error: cannot find 'spin' in scope
            - Tests / ui: its run 9 is still going; its log is read once the run is over.
            - Tests / external: not a GitHub Actions run of this repository, so Nirux doesn't read it.
            Cancelled (no verdict):
            - Package / package: run 8, attempt 1
                No runner took the job: no step ran.
            - Package / deploy: run 8, attempt 1
                It went past its time limit (timeout-minutes): a hang, or a slow runner.
            Running: Tests / core
            Queued (no runner yet): Tests / riders
            Passed: Tests / lint
            Skipped or neutral: CodeQL
            Pass wait (seconds) to be told when they end.
            """)
        XCTAssertEqual(calls.gh, [
            ["pr", "list", "--head", Self.branch, "--state", "open", "--json", CIStatusTool.fields, "--limit", "100"],
            ["run", "view", "7", "--repo", "github.com/acme/widgets", "--json", "attempt,headSha,jobs"],
            ["run", "view", "7", "--repo", "github.com/acme/widgets", "--attempt", "2", "--log-failed"],
            ["run", "view", "8", "--repo", "github.com/acme/widgets", "--json", "attempt,headSha,jobs"],
            ["api", "--hostname", "github.com", "repos/acme/widgets/check-runs/100/annotations", "--jq", ".[].message"],
            ["api", "--hostname", "github.com", "repos/acme/widgets/check-runs/101/annotations", "--jq", ".[].message"]
        ])
        XCTAssertEqual(calls.sleeps, [], "no wait asked")
    }

    /// The log of a run that tested another commit is still read, and says
    /// so; a red check whose job isn't red in the run's attempt may have
    /// started again.
    func testARunThatMovedOnSaysSo() {
        let world = World(
            pullRequests: [Self.pullRequest([Self.check("test", run: 7, conclusion: "FAILURE"), Self.check("ui", run: 7, conclusion: "FAILURE")])],
            runViews: [7: Self.runView(head: Self.pushed, [("test", "failure", "Run tests"), ("ui", "", nil)])],
            logs: [7: Self.log(["##[error]The operation was canceled."])]
        )
        XCTAssertEqual(call([:], world).text, """
            PR #52 (open) at aaaaaaa: 2 failed.
            Failed:
            - Tests / test: run 7, attempt 1 (it tested bbbbbbb, not the head)
                Failed step: Run tests
                error: The operation was canceled.
            - Tests / ui: run 7, attempt 1 (it tested bbbbbbb, not the head)
                Not red in this attempt: a new one may be running.
            """)
    }

    // MARK: - A wait Nirux takes over

    /// The running app as the tool sees it: what it was asked, each request
    /// given `answer`, until the test ends. Without one, it takes none.
    private func startApp(
        answer: @escaping @Sendable () -> (text: String, isError: Bool)? = { ("Noted.", false) }
    ) throws -> (context: NiruxMCPServer.Context, asked: OSAllocatedUnfairLock<[LeadChannel.Request]>) {
        let state = FileManager.default.temporaryDirectory.appendingPathComponent("nirux-ci-status-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        let asked = OSAllocatedUnfairLock(initialState: [LeadChannel.Request]())
        let answerRequests: @Sendable () -> Void = {
            while !Thread.current.isCancelled {
                if let answer = answer() {
                    for request in LeadChannel.takeRequests(stateDirectory: state) {
                        asked.withLock { $0.append(request) }
                        LeadChannel.respond(.init(id: request.id, text: answer.text, isError: answer.isError), stateDirectory: state)
                    }
                }
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
        let app = Thread(block: answerRequests)
        app.start()
        addTeardownBlock {
            app.cancel()
            try? FileManager.default.removeItem(at: state)
        }
        var context = NiruxMCPServer.Context(
            workingDirectory: "/nonexistent/repo",
            environment: ["NIRUX_WORKSPACE_ID": "task", "NIRUX_AGENT_UUID": "agent-1", NiruxLaunchAuthorization.environmentKey: "launch"],
            stateDirectory: state, claudeProjects: state
        )
        context.leadTimeout = 10
        return (context, asked)
    }

    func testAWaitForPendingChecksIsNiruxsAndTheCallAnswersAtOnce() throws {
        let app = try startApp()
        let running = World(pullRequests: [Self.pullRequest([Self.check("core", run: 7, status: "IN_PROGRESS")])])
        let calls = Calls()
        XCTAssertEqual(call(["wait": 45], running, calls, context: app.context).text, """
            PR #52 (open) at aaaaaaa: 1 running.
            Noted.
            Running: Tests / core
            """)
        XCTAssertEqual(calls.sleeps, [])
        let request = try XCTUnwrap(app.asked.withLock { $0 }.first)
        XCTAssertEqual(request.tool, CIStatusTool.name)
        XCTAssertEqual(request.argumentObject as NSDictionary, [
            "url": "\(Self.repository)/pull/52", "head": Self.head, "shownHead": Self.head
        ])

        // Just pushed: the checks to come are the pushed commit's.
        var pushed = running
        pushed.checkout = Self.checkout(head: Self.pushed)
        pushed.ancestors = [Self.head]
        pushed.pushed = Self.pushed
        XCTAssertTrue(call(["wait": 45], pushed, context: app.context).text.contains("\nNoted.\n"))
        let last = app.asked.withLock { $0 }.last?.argumentObject
        XCTAssertEqual(last?["head"] as? String, Self.pushed)
        XCTAssertEqual(last?["shownHead"] as? String, Self.head)

        // The first read took longer than the wait.
        let slow = World(pullRequests: [], runViews: [7: Self.run("in_progress", [("test", "in_progress", "", 1)])], runReadTime: 5)
        XCTAssertTrue(call(["run": 7, "wait": 1], slow, context: app.context).text.contains("\nNoted.\n"))

        // Read once, and with nothing pending: nothing to take over.
        _ = call([:], running, context: app.context)
        _ = call(["wait": 45], World(pullRequests: [Self.pullRequest([Self.check("core", run: 7, conclusion: "SUCCESS")])]), context: app.context)
        XCTAssertEqual(app.asked.withLock { $0 }.count, 3)
    }

    /// The Lead or a task's agent, a pull request or a run: the call never
    /// waits in Nirux's place.
    func testAWaitNiruxRefusesSaysWhyAtOnce() throws {
        let app = try startApp { ("No prompt here.", true) }
        let world = World(pullRequests: [Self.pullRequest([Self.check("core", run: 7, status: "IN_PROGRESS")])],
                          runViews: [7: String(decoding: RunRead.view("in_progress", [("core", "in_progress", "", 1)]), as: UTF8.self)])
        let calls = Calls()
        let refusal = "Nirux didn't take the wait over, so no line will come: No prompt here. Don't wait awake: go on with other work "
            + "and read them once later, or end your turn and say what is pending."
        var lead = app.context
        lead.environment[LeadChannel.environmentKey] = "1"
        for context in [app.context, lead] {
            XCTAssertEqual(call(["wait": CIStatusTool.maxWait], world, calls, context: context).text, """
                PR #52 (open) at aaaaaaa: 1 running.
                \(refusal)
                Running: Tests / core
                """)
            let run = call(["run": "\(Self.repository)/actions/runs/7", "wait": CIStatusTool.maxWait], world, calls, context: context).text
            XCTAssertTrue(run.contains("\n\(refusal)\n"), run)
        }
        XCTAssertEqual(calls.sleeps, [])
    }

    /// Closed, or starting: the call waits in its place until it takes the wait.
    func testAWaitNiruxCantTakeYetIsHandedOverOnceItCan() throws {
        for early in [nil, LeadChannel.Passing.writtenBefore, .notReady] {
            let isReady = OSAllocatedUnfairLock(initialState: false)
            var context = try startApp { isReady.withLock { $0 } ? ("Noted.", false) : early.map { ($0.rawValue, true) } }.context
            context.leadTimeout = 0.5
            let running = World(pullRequests: [Self.pullRequest([Self.check("core", run: 7, status: "IN_PROGRESS")])])
            let waiting = Calls()
            XCTAssertTrue(call(["wait": 45], running, waiting, context: context).text.hasSuffix("call ci_status again with wait to keep waiting."))
            XCTAssertEqual(waiting.sleeps, [30, 15])

            let taken = Calls { isReady.withLock { $0 = true } }
            XCTAssertTrue(call(["wait": CIStatusTool.maxWait], running, taken, context: context).text.contains("\nNoted.\n"))
            XCTAssertFalse(taken.sleeps.isEmpty)
        }
    }

    // MARK: - A run

    private static func run(
        attempt: Int = 1, _ status: String, conclusion: String = "", repository: String = CIStatusToolTests.repository,
        _ jobs: [RunRead.Job]
    ) -> String {
        String(decoding: RunRead.view(attempt: attempt, status, conclusion: conclusion, repository: repository, jobs), as: UTF8.self)
    }

    /// By its url or its id: where it stands, and what its failed jobs' log
    /// says, as for a pull request's checks.
    func testARunSaysWhereItStandsAndWhatItsLogSays() {
        let failed = Self.run(attempt: 2, "completed", conclusion: "failure", [("lint", "completed", "success", 3), ("test", "completed", "failure", 3)])
        let world = World(pullRequests: [], runViews: [7: failed], logs: [7: Self.log(["##[error]The operation was canceled."])])
        let text = """
            Run 7 (attempt 2) at aaaaaaa: failed. Jobs: 1 failed, 1 passed.
            Failed:
            - Flake gate / test: run 7, attempt 2
                error: The operation was canceled.
            Passed: Flake gate / lint
            """
        let calls = Calls()
        XCTAssertEqual(call(["run": "\(Self.repository)/actions/runs/7/job/70?pr=52"], world, calls).text, text)
        XCTAssertEqual(calls.gh.first, RunRead.arguments(id: 7, repository: "github.com/acme/widgets"))
        for id: Any in ["7", 7] {
            let calls = Calls()
            XCTAssertEqual(call(["run": id, "wait": 45], world, calls).text, text)
            XCTAssertEqual(calls.gh.first, RunRead.arguments(id: 7, repository: nil), "the folder's repository")
            XCTAssertEqual(calls.sleeps, [], "already over")
        }
        XCTAssertEqual(call(["run": 7], World(pullRequests: [], runViews: [7: Self.run("queued", [])])).text, """
            Run 7 at aaaaaaa: queued. No job yet.
            Pass wait (seconds) to be told when they end.
            """)
        // GitHub lists a job that needs others only once they ended.
        let reads = Calls()
        XCTAssertEqual(call(["run": 7], World(pullRequests: [], runViews: [7: Self.run("in_progress", [("test", "completed", "failure", 3)])]), reads).text, """
            Run 7 at aaaaaaa: running. Jobs: 1 failed.
            Failed:
            - Flake gate / test: its run 7 is still going; its log is read once the run is over.
            Pass wait (seconds) to be told when they end.
            """)
        XCTAssertEqual(reads.gh.count, 1)
        XCTAssertEqual(call(["run": 7], World(pullRequests: [], runViews: [7: Self.run("completed", conclusion: "startup_failure", [])])).text,
                       "Run 7 at aaaaaaa: failed. No job ran.")
    }

    /// gh reads with the user's account: another repository's run is never
    /// asked for by its url, nor shown by an id gh finds there.
    func testARunOfARepositoryOutsideTheSpaceIsRefused() {
        let elsewhere = "https://github.com/acme/secrets"
        let world = World(pullRequests: [], runViews: [7: Self.run("in_progress", repository: elsewhere, [("deploy", "in_progress", "", 1)])])
        let calls = Calls()
        let refusal = "github.com/acme/secrets is no remote of your folder or of a repository of your space: Nirux reads GitHub with "
            + "the user's account, so it opens no other repository for an agent."
        for arguments in [["run": elsewhere + "/actions/runs/7"], ["pull_request": elsewhere + "/pull/52"]] {
            let named = call(arguments, world, calls)
            XCTAssertEqual(named.text, refusal)
            XCTAssertTrue(named.isError)
        }
        XCTAssertEqual(calls.gh.map(\.first), ["api", "api"], "only whether its remote was renamed")
        XCTAssertEqual(call(["run": 7], world).text, refusal)

        for arguments: [String: Any] in [["run": 0], ["run": true], ["run": 1.5], ["run": "nightly.yml"], ["run": "\(Self.repository)/pull/52"],
                                         ["run": 7, "pull_request": 52], ["run": 8]] {
            XCTAssertTrue(call(arguments, world).isError, "\(arguments)")
        }
    }

    /// Its remote still has the old name, which GitHub redirects.
    func testARunOfARenamedRepositoryIsRead() {
        let renamed = "https://github.com/acme/gadgets"
        var world = World(pullRequests: [], runViews: [7: Self.run("completed", conclusion: "success", repository: renamed, [])])
        world.renamed = ["repos/acme/widgets": renamed + "\n"]
        for run: Any in [7, renamed + "/actions/runs/7"] {
            XCTAssertEqual(call(["run": run], world).text, "Run 7 at aaaaaaa: passed. No job ran.")
        }
    }

    /// The remotes of the agent's folder and of its space's repositories, and
    /// what `gh repo set-default` chose, whatever another space holds.
    func testASpacesRepositoriesAreThoseItsRemotesName() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("nirux-ci-space-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        func repository(_ name: String, remote: String) throws -> URL {
            let folder = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for arguments in [["init", "-q"], ["remote", "add", "origin", remote], ["config", "remote.origin.gh-resolved", "acme/" + name]] {
                XCTAssertEqual(WorktreeCleanup.git(arguments, in: folder.path, tools: .installed).status, 0)
            }
            return folder
        }
        let own = try repository("own", remote: "https://github.example.com/acme/widgets.git")
        let sibling = try repository("sibling", remote: "git@github.com:acme/Gears.git")
        let other = try repository("other", remote: "https://github.com/acme/secrets")
        let spaces: [[String: Any]] = [("space", sibling), ("another", other)].map { id, folder in
            ["id": id, "name": id, "anchors": [["kind": "gitRepository", "commonDir": folder.appendingPathComponent(".git").path, "name": id]]]
        }
        try JSONSerialization.data(withJSONObject: ["schemaVersion": 2, "projects": spaces]).write(to: root.appendingPathComponent("projects.json"))
        let context = NiruxMCPServer.Context(
            workingDirectory: own.path, environment: ["NIRUX_PROFILE_ID": "space"], stateDirectory: root, claudeProjects: root
        )
        XCTAssertEqual(Set(CIStatusTool.spaceRemotes(context)), [
            GitHubRepository(host: "github.example.com", owner: "acme", name: "widgets"), GitHubRepository(owner: "acme", name: "gears"),
            GitHubRepository(owner: "acme", name: "sibling")
        ])
    }

    func testAWaitForARunIsNiruxsToo() throws {
        let world = World(pullRequests: [], runViews: [7: Self.run("in_progress", [("test", "in_progress", "", 1)])])
        let app = try startApp()
        let calls = Calls()
        XCTAssertEqual(call(["run": 7, "wait": 45], world, calls, context: app.context).text, """
            Run 7 at aaaaaaa: running. Jobs: 1 running.
            Noted.
            Running: Flake gate / test
            """)
        XCTAssertEqual(calls.sleeps, [])
        XCTAssertEqual(app.asked.withLock { $0 }.map { $0.argumentObject as NSDictionary }, [
            ["run": "\(Self.repository)/actions/runs/7", "head": Self.head]
        ])
    }

    /// No runner took it a moment ago: its rerun has the same id. Read as
    /// ended at 0, it is given 3 minutes, by Nirux or by the call.
    func testAWaitForARunThatMayRunAgainGoesOn() throws {
        let cancelled = World(pullRequests: [], runViews: [7: Self.run("completed", conclusion: "cancelled", [("test", "completed", "cancelled", 0)])])
        let app = try startApp()
        XCTAssertTrue(call(["run": 7, "wait": 45], cancelled, context: app.context).text.hasPrefix("""
            Run 7 at aaaaaaa: cancelled. Jobs: 1 cancelled.
            Noted.
            No job failed once started: it may run again in the next 3 minutes.
            """))
        let calls = Calls()
        XCTAssertFalse(call(["run": 7, "wait": CIStatusTool.maxWait], cancelled, calls).text.contains("may run again"))
        XCTAssertEqual(calls.sleeps.reduce(0, +), ChecksAsk.cancelledSettle)
    }

    /// As GitHub holds a deployment, and a first contribution's run.
    func testARunThatNeedsAnApprovalSaysNobodyWaitsForIt() throws {
        let app = try startApp()
        for (status, conclusion) in [("waiting", ""), ("completed", "action_required")] {
            let world = World(pullRequests: [], runViews: [7: Self.run(status, conclusion: conclusion, [])])
            let text = call(["run": 7, "wait": 45], world, context: app.context).text
            XCTAssertTrue(text.hasPrefix("Run 7 at aaaaaaa: awaiting approval. No job "), text)
            XCTAssertTrue(text.hasSuffix("\nIt needs an approval, which may take days: Nirux doesn't wait for it. "
                + "Once it has one, call ci_status with run \(Self.repository)/actions/runs/7 and wait."), text)
        }
        XCTAssertTrue(app.asked.withLock { $0 }.isEmpty)
    }

    // MARK: - A separate run that skipped every job

    private static let later = "2026-12-14T10:05:00Z"
    private static var skippedCore: [String: Any] { check("core", run: 8, conclusion: "SKIPPED", startedAt: later) }

    func testASkippedRunDoesNotEraseTheRunThatTestedTheHead() {
        let expression = "(github.event.action != 'labeled' || github.event.label.name == 'full-test') && "
            + "(startsWith(github.head_ref, 'nirux-train/') || contains(github.event.pull_request.labels.*.name, 'full-test')) "
            + "&& 'test' || 'test (selected)'"
        let pullRequest = Self.pullRequest([
            Self.check("riders", run: 7, conclusion: "SKIPPED"),
            Self.check("riders", run: 8, conclusion: "SKIPPED", startedAt: Self.later),
            Self.skippedCore,
            Self.check("core", run: 7, conclusion: "SUCCESS"),
            Self.check(expression, run: 8, conclusion: "SKIPPED", startedAt: Self.later),
            Self.check("test (selected)", run: 7, conclusion: "SUCCESS")
        ])
        let calls = Calls()
        let result = call(["pull_request": 52, "wait": CIStatusTool.maxWait], World(pullRequests: [pullRequest]), calls)
        XCTAssertEqual(result.text, """
            PR #52 (open) at aaaaaaa: 2 passed, 3 skipped.
            Passed: Tests / core (run 7), Tests / test (selected)
            Skipped or neutral: Tests / riders, Tests / core (run 8, all reported jobs skipped), Tests / \(expression)
            """)
        XCTAssertEqual(calls.gh.count, 1)
        XCTAssertEqual(calls.sleeps, [])
    }

    func testASkippedRunDoesNotEndAWaitOrCarryResultsToAnotherHead() {
        let running = Self.pullRequest([Self.check("core", run: 7, status: "IN_PROGRESS"), Self.skippedCore])
        let calls = Calls()
        let result = call(["wait": 45], World(pullRequests: [running]), calls)
        XCTAssertEqual(result.text, """
            PR #52 (open) at aaaaaaa: 1 running, 1 skipped.
            Running: Tests / core (run 7)
            Skipped or neutral: Tests / core (run 8, all reported jobs skipped)
            Still pending after 45 s, and Nirux can't tell you when they end: call ci_status again with wait to keep waiting.
            """)
        XCTAssertEqual(calls.sleeps, [30, 15])
        XCTAssertEqual(calls.gh.count, 3)

        let next = Self.pullRequest([Self.check("core", run: 9, conclusion: "SKIPPED")], head: Self.pushed)
        let moved = Calls()
        let world = World(pullRequests: [running, next], checkout: nil)
        XCTAssertEqual(call(["pull_request": 52, "wait": CIStatusTool.maxWait], world, moved).text, """
            PR #52 (open) at bbbbbbb: 1 skipped.
            Skipped or neutral: Tests / core
            """)
        XCTAssertEqual(moved.sleeps, [30])
    }

    func testOnlyTheLatestAttemptBehindASkipIsRead() {
        let earlier = Self.check("core", run: 6, conclusion: "SUCCESS", startedAt: "2026-12-14T09:00:00Z")
        for conclusion in ["FAILURE", "CANCELLED"] {
            let red = Self.check("core", run: 7, conclusion: conclusion)
            let calls = Calls()
            let world = World(
                pullRequests: [Self.pullRequest([red, Self.skippedCore, earlier])],
                runViews: [7: Self.runView(attempt: 2, [("core", conclusion.lowercased(), nil)])]
            )
            let result = call([:], world, calls)
            let title = conclusion == "FAILURE" ? "Failed" : "Cancelled (no verdict)"
            XCTAssertTrue(result.text.contains("\(title):\n- Tests / core: run 7, attempt 2"), result.text)
            XCTAssertTrue(result.text.contains("Tests / core (run 8, all reported jobs skipped)"), result.text)
            XCTAssertFalse(result.text.contains("passed"), result.text)
            XCTAssertEqual(calls.gh.filter { $0.first == "run" }.map { $0[2] }, ["7"])
        }
    }

    func testARerunStillReplacesThePreviousResult() {
        let old = Self.check("core", run: 7, conclusion: "FAILURE")
        let calls = Calls()
        let retry = Self.check("core", run: 7, conclusion: "SUCCESS", startedAt: "2026-12-14T10:01:00Z")
        let text = call([:], World(pullRequests: [Self.pullRequest([retry, old, Self.skippedCore])]), calls).text
        XCTAssertTrue(text.contains("Passed: Tests / core (run 7)"), text)
        XCTAssertFalse(text.contains("failed"), text)
        XCTAssertEqual(calls.gh.count, 1)

        let queued = Self.check("core", run: 7, status: "QUEUED", startedAt: "0001-01-01T00:00:00Z")
        let waiting = call([:], World(pullRequests: [Self.pullRequest([queued, old, Self.skippedCore])]))
        XCTAssertTrue(waiting.text.contains("Queued (no runner yet): Tests / core (run 7)"), waiting.text)
        XCTAssertTrue(waiting.text.contains("Tests / core (run 8, all reported jobs skipped)"), waiting.text)
    }

    func testTiedStartsShowBothRunsInEitherOrderAndDeferTheLog() {
        let running = Self.check("core", run: 7, status: "IN_PROGRESS", startedAt: Self.later)
        let failed = Self.check("lint", run: 7, conclusion: "FAILURE")
        for pair in [[Self.skippedCore, running], [running, Self.skippedCore]] {
            let calls = Calls()
            let text = call([:], World(pullRequests: [Self.pullRequest(pair + [failed])]), calls).text
            XCTAssertTrue(text.contains("Running: Tests / core (run 7)"), text)
            XCTAssertTrue(text.contains("Tests / core (run 8, all reported jobs skipped)"), text)
            XCTAssertTrue(text.contains("its run 7 is still going"), text)
            XCTAssertEqual(calls.gh.count, 1)
        }
    }

    func testAGenuineSkipStillReplacesThePreviousResult() {
        let old = Self.check("core", run: 7, conclusion: "FAILURE")
        let other = Self.check("core", run: 9, conclusion: "SUCCESS", workflow: "Package")
        let mixed = Self.pullRequest([old, Self.skippedCore, Self.check("lint", run: 8, conclusion: "SUCCESS"), other])
        XCTAssertEqual(call([:], World(pullRequests: [mixed])).text, """
            PR #52 (open) at aaaaaaa: 2 passed, 1 skipped.
            Passed: Tests / lint, Package / core
            Skipped or neutral: Tests / core
            """)
        for skip in [
            Self.check("core", run: 7, conclusion: "SKIPPED", startedAt: Self.later),
            Self.check("core", run: nil, conclusion: "SKIPPED", startedAt: Self.later),
            Self.check("core", run: 8, conclusion: "SKIPPED", repository: "https://github.com/acme/other", startedAt: Self.later)
        ] {
            XCTAssertEqual(call([:], World(pullRequests: [Self.pullRequest([old, skip])])).text, """
                PR #52 (open) at aaaaaaa: 1 skipped.
                Skipped or neutral: Tests / core
                """)
        }
    }

    func testANewerRunSupersedesAnEarlierSkip() {
        let earlier = Self.check("core", run: 6, conclusion: "SKIPPED")
        let later = Self.check("core", run: 7, conclusion: "SUCCESS", startedAt: Self.later)
        let other = Self.check("core", run: 8, conclusion: "SKIPPED", workflow: "Package")
        XCTAssertEqual(call([:], World(pullRequests: [Self.pullRequest([later, earlier, other])])).text, """
            PR #52 (open) at aaaaaaa: 1 passed, 1 skipped.
            Passed: Tests / core
            Skipped or neutral: Package / core
            """)
    }

    func testFailuresBehindASkippedRunShareTheSameReadLimit() {
        let checks = (1...4).flatMap { (id: Int) in
            [Self.check("build \(id)", run: id, conclusion: "FAILURE"),
             Self.check("build \(id)", run: 8, conclusion: "SKIPPED", startedAt: Self.later)]
        }
        let calls = Calls()
        let text = call([:], World(pullRequests: [Self.pullRequest(checks)]), calls).text
        XCTAssertTrue(text.contains("4 failed, 4 skipped"), text)
        XCTAssertTrue(text.contains("Tests / build 4: run 4, not read"), text)
        XCTAssertEqual(calls.gh.filter { $0.first == "run" }.map { $0[2] }, ["1", "2", "3"])
    }

    // MARK: - Waiting

    private static let running = pullRequest([check("lint", run: 10, status: "IN_PROGRESS")])

    /// A wait ends once no check runs or waits for a runner: one waiting for
    /// a person's approval isn't waited for.
    func testAWaitEndsOnceNoCheckIsPending() {
        let calls = Calls()
        let result = call(["wait": CIStatusTool.maxWait], World(pullRequests: [Self.running, Self.running, Self.passing]), calls)
        XCTAssertEqual(result.text, "PR #52 (open) at aaaaaaa: 1 passed.\nPassed: Tests / lint")
        XCTAssertEqual(calls.sleeps, [30, 30])

        let approval = Calls()
        let waiting = call(["wait": CIStatusTool.maxWait], World(pullRequests: [Self.pullRequest([Self.check("deploy", run: 10, status: "WAITING")])]), approval)
        XCTAssertEqual(waiting.text, "PR #52 (open) at aaaaaaa: 1 awaiting approval.\nWaiting for an approval: Tests / deploy")
        XCTAssertEqual(approval.sleeps, [])
    }

    /// What is still pending, and when GitHub couldn't be read again, how
    /// old the last reading is.
    func testAWaitThatRunsOutSaysWhatIsStillPending() {
        let calls = Calls()
        let result = call(["wait": 45], World(pullRequests: [Self.running]), calls)
        XCTAssertEqual(result.text, """
            PR #52 (open) at aaaaaaa: 1 running.
            Running: Tests / lint
            Still pending after 45 s, and Nirux can't tell you when they end: call ci_status again with wait to keep waiting.
            """)
        XCTAssertEqual(calls.sleeps, [30, 15])

        XCTAssertEqual(call(["wait": 45], World(pullRequests: [Self.running, nil])).text, """
            PR #52 (open) at aaaaaaa: 1 running.
            Reading GitHub again failed (gh: Not Found (HTTP 404)): this is what it said 45 s ago.
            Running: Tests / lint
            Still pending after 45 s, and Nirux can't tell you when they end: call ci_status again with wait to keep waiting.
            """)
    }

    /// Just after a push, GitHub may still show the last head's checks, then
    /// none: the wait gives it a minute, not longer. A force push too. A HEAD
    /// not pushed, or a head GitHub moved on, isn't waited for.
    func testAWaitGivesAPushAMinuteToShow() {
        var world = World(pullRequests: [Self.passing, Self.pullRequest([], head: Self.pushed), Self.pullRequest(
            [Self.check("lint", run: 10, conclusion: "SUCCESS")], head: Self.pushed
        )])
        world.checkout = Self.checkout(head: Self.pushed)
        world.ancestors = [Self.head]
        world.pushed = Self.pushed
        let calls = Calls()
        XCTAssertEqual(call(["wait": CIStatusTool.maxWait], world, calls).text, "PR #52 (open) at bbbbbbb: 1 passed.\nPassed: Tests / lint")
        XCTAssertEqual(calls.sleeps, [30, 30])

        world.pullRequests = [Self.passing]
        (world.ancestors, world.others) = ([], [Self.head])
        let notShown = Calls()
        XCTAssertEqual(call(["wait": CIStatusTool.maxWait], world, notShown).text, """
            PR #52 (open) at aaaaaaa: 1 passed.
            GitHub doesn't show your push of bbbbbbb on the pull request yet: these checks don't test it.
            Passed: Tests / lint
            """)
        XCTAssertEqual(notShown.sleeps, [30, 30])

        (world.pushed, world.ancestors, world.others) = (Self.head, [Self.head], [])
        let unpushed = Calls()
        XCTAssertEqual(call(["wait": CIStatusTool.maxWait], world, unpushed).text, """
            PR #52 (open) at aaaaaaa: 1 passed.
            Your checkout's HEAD bbbbbbb is past the pull request's head: push it.
            Passed: Tests / lint
            """)
        XCTAssertEqual(unpushed.sleeps, [])

        (world.pushed, world.ancestors) = (Self.pushed, [])
        let behind = Calls()
        XCTAssertEqual(call(["wait": CIStatusTool.maxWait], world, behind).text, """
            PR #52 (open) at aaaaaaa: 1 passed.
            Your checkout's HEAD is bbbbbbb, not the pull request's head: these checks don't test it.
            Passed: Tests / lint
            """)
        XCTAssertEqual(behind.sleeps, [])
    }

    /// Claude Code drops the answer of a call from a script after 600 s: a
    /// whole wait that ends red still answers before, however slow GitHub is.
    func testAWholeWaitAnswersBeforeClaudeCodesLimit() {
        let polls = CIStatusTool.maxWait / Int(CIStatusTool.pollInterval)
        var world = World(
            pullRequests: Array(repeating: Self.running, count: polls)
                + [Self.pullRequest([Self.check("test", run: 7, conclusion: "FAILURE")])],
            runViews: [7: Self.runView([("test", "failure", "Run tests")])]
        )
        world.runReadTime = 26
        let calls = Calls()
        XCTAssertEqual(call(["wait": CIStatusTool.maxWait], world, calls).text, """
            PR #52 (open) at aaaaaaa: 1 failed.
            Failed:
            - Tests / test: run 7, attempt 1
                Its log couldn't be read: no time was left in this call, call ci_status again without wait
            """)
        XCTAssertLessThan(calls.latestEnd, 600)
    }

    /// Reads of failed runs start within `readTime` of the wait's end.
    func testReadsAfterTheWaitStopInTime() {
        var world = World(
            pullRequests: [Self.pullRequest([Self.check("test", run: 7, conclusion: "FAILURE"), Self.check("other", run: 8, conclusion: "FAILURE")])],
            runViews: [7: Self.runView([("test", "failure", "Run tests")]), 8: Self.runView([("other", "failure", "Run tests")])]
        )
        world.runReadTime = 100
        let calls = Calls()
        XCTAssertEqual(call([:], world, calls).text, """
            PR #52 (open) at aaaaaaa: 2 failed.
            Failed:
            - Tests / test: run 7, attempt 1
                Its log wasn't read: no time was left in this call.
            - Tests / other: run 8, not read: a call reads 3 runs, in 90 s at most.
            """)
        XCTAssertEqual(calls.gh.count, 2, "the pull request, then run 7's jobs")
    }

    // MARK: - Arguments and refusals

    /// Your branch's pull request is the open one from your repository, not
    /// a fork's branch of the same name.
    func testYourBranchsPullRequestIsTheOneFromYourRepository() {
        let fork = Self.pullRequest([Self.check("lint", run: 10, conclusion: "FAILURE")], number: 60, owner: "fork")
        XCTAssertEqual(call([:], World(pullRequests: [Self.passing], forks: [fork])).text, "PR #52 (open) at aaaaaaa: 1 passed.\nPassed: Tests / lint")

        let onlyFork = call([:], World(pullRequests: [fork]))
        XCTAssertEqual(onlyFork.text, "No open pull request for feature/gears in acme/widgets: open one, or pass pull_request.")
        XCTAssertTrue(onlyFork.isError)
        var detached = World(pullRequests: [Self.passing])
        detached.checkout = nil
        XCTAssertEqual(call([:], detached).text, "Your folder isn't on a branch: pass pull_request.")
    }

    /// Named, your own pull request still says when GitHub doesn't have your
    /// HEAD yet; another one's head isn't your checkout's.
    func testANamedPullRequestIsReadAndBadArgumentsAreRefused() {
        var world = World(pullRequests: [Self.pullRequest([Self.check("lint", run: 10, conclusion: "SUCCESS")], number: 53, branch: "feature/other")])
        world.checkout = Self.checkout(head: Self.pushed)
        world.ancestors = [Self.head]
        let calls = Calls()
        XCTAssertEqual(call(["pull_request": 53], world, calls).text, "PR #53 (open) at aaaaaaa: 1 passed.\nPassed: Tests / lint")
        XCTAssertEqual(calls.gh.first, ["pr", "view", "53", "--json", CIStatusTool.fields])
        // Another repository of the space: by its url.
        let gadgets = "https://github.com/acme/gadgets/pull/53"
        world.remotes.append(GitHubRepository(owner: "acme", name: "gadgets"))
        let elsewhere = Calls()
        XCTAssertFalse(call(["pull_request": gadgets], world, elsewhere).isError)
        XCTAssertEqual(elsewhere.gh, [["pr", "view", gadgets, "--json", CIStatusTool.fields]])
        world.pullRequests = [Self.passing]
        XCTAssertEqual(call(["pull_request": 52], world).text, """
            PR #52 (open) at aaaaaaa: 1 passed.
            Your checkout's HEAD bbbbbbb is past the pull request's head: push it.
            Passed: Tests / lint
            """)
        for arguments: [String: Any] in [["wait": CIStatusTool.maxWait + 1], ["wait": -1], ["wait": true], ["wait": 1.5], ["pull_request": 0], ["pull_request": true],
                                         ["pull_request": "main"], ["pull_request": "\(Self.repository)/actions/runs/7"], ["since": 1]] {
            let refused = call(arguments, world)
            XCTAssertTrue(refused.isError, "\(arguments)")
        }
        let none = call([:], World(pullRequests: []), Calls())
        XCTAssertTrue(none.isError)
    }

    // MARK: - GitHub's text

    /// A check's name and a log line are anyone's text: escapes and other
    /// invisible characters reach the agent as code points, never as such.
    func testGitHubTextReachesTheAgentWithoutEscapes() {
        let name = "lint\u{1B}]0;title\u{07}\u{202E}"
        let world = World(
            pullRequests: [Self.pullRequest([Self.check(name, run: 7, conclusion: "FAILURE")])],
            runViews: [7: Self.runView([(name, "failure", "Run\u{1B}[2J tests")])],
            logs: [7: [name, "Run tests", "2026-12-14T10:00:00.0000000Z \u{1B}[31merror: \u{1B}]8;;https://x\u{07}red\u{1B}[0m"].joined(separator: "\t")]
        )
        let text = call([:], world).text
        XCTAssertFalse(text.unicodeScalars.contains { $0 != "\n" && ($0.properties.generalCategory == .control || $0.properties.generalCategory == .format) }, text)
        XCTAssertTrue(text.contains("lint⟨U+001B⟩]0;title⟨U+0007⟩⟨U+202E⟩"), text)
        XCTAssertTrue(text.contains("error: 8;;https://x⟨U+0007⟩red"), text)
    }
}

extension RunRead {
    typealias Job = (name: String, status: String, conclusion: String, steps: Int)

    /// What `gh run view --json` prints of the run 7.
    static func view(
        attempt: Int = 1, _ status: String, conclusion: String = "", head: String = String(repeating: "a", count: 40),
        updatedAt: TimeInterval = 0, repository: String = "https://github.com/acme/widgets", workflow: String = "Flake gate", _ jobs: [Job]
    ) -> Data {
        let url = "\(repository)/actions/runs/7"
        let run: [String: Any] = [
            "databaseId": 7, "attempt": attempt, "status": status, "conclusion": conclusion, "headSha": head, "event": "workflow_dispatch",
            "url": url, "workflowName": workflow, "updatedAt": Date(timeIntervalSince1970: updatedAt).ISO8601Format(),
            "jobs": jobs.enumerated().map { index, job in
                [
                    "databaseId": 70 + index, "name": job.name, "status": job.status, "conclusion": job.conclusion,
                    "url": "\(url)/job/\(70 + index)", "steps": Array(repeating: ["name": "Run tests", "conclusion": ""], count: job.steps)
                ] as [String: Any]
            }
        ]
        return (try? JSONSerialization.data(withJSONObject: run)) ?? Data()
    }
}
