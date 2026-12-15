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
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        /// How many times the pull request has been read, this one included.
        func ask(_ arguments: [String], taking seconds: TimeInterval) -> Int {
            state.withLock { state in
                state.gh.append(arguments)
                state.clock += seconds
                return state.gh.filter { $0.first == "pr" }.count
            }
        }

        func sleep(_ seconds: TimeInterval) {
            state.withLock { state in
                state.sleeps.append(seconds)
                state.clock += seconds
            }
        }

        var now: TimeInterval { state.withLock { $0.clock } }
        var gh: [[String]] { state.withLock { $0.gh } }
        var sleeps: [TimeInterval] { state.withLock { $0.sleeps } }
    }

    private func call(_ arguments: [String: Any], _ world: World, _ calls: Calls = Calls()) -> NiruxMCPServer.ToolResult {
        let effects = CIStatusTool.Effects(
            gh: { call in
                let arguments = call.arguments
                let isPullRequest = arguments.first == "pr"
                let reads = calls.ask(arguments, taking: isPullRequest ? 0 : world.runReadTime)
                let run = arguments.count > 2 ? Int(arguments[2]) : nil
                let answer: String?
                if isPullRequest {
                    let pullRequest: String? = world.pullRequests.isEmpty ? nil : world.pullRequests[min(reads, world.pullRequests.count) - 1]
                    answer = arguments[1] == "list" ? pullRequest.map { "[" + (world.forks + [$0]).joined(separator: ",") + "]" } : pullRequest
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
            pushed: { _, _ in world.pushed },
            sleep: { calls.sleep($0) }, now: { calls.now }
        )
        let context = NiruxMCPServer.Context(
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
        repository: String = CIStatusToolTests.repository
    ) -> [String: Any] {
        var check: [String: Any] = [
            "__typename": "CheckRun", "name": name, "workflowName": workflow, "status": status, "conclusion": conclusion,
            "startedAt": "2026-12-14T10:00:00Z"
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
            Pass wait (seconds) to wait for them.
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

    // MARK: - Waiting

    private static let running = pullRequest([check("lint", run: 10, status: "IN_PROGRESS")])

    /// A wait ends once no check runs or waits for a runner: one waiting for
    /// a person's approval isn't waited for.
    func testAWaitEndsOnceNoCheckIsPending() {
        let calls = Calls()
        let result = call(["wait": 600], World(pullRequests: [Self.running, Self.running, Self.passing]), calls)
        XCTAssertEqual(result.text, "PR #52 (open) at aaaaaaa: 1 passed.\nPassed: Tests / lint")
        XCTAssertEqual(calls.sleeps, [30, 30])

        let approval = Calls()
        let waiting = call(["wait": 600], World(pullRequests: [Self.pullRequest([Self.check("deploy", run: 10, status: "WAITING")])]), approval)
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
            Still pending after 45 s: call ci_status again with wait to keep waiting.
            """)
        XCTAssertEqual(calls.sleeps, [30, 15])

        XCTAssertEqual(call(["wait": 45], World(pullRequests: [Self.running, nil])).text, """
            PR #52 (open) at aaaaaaa: 1 running.
            Reading GitHub again failed (gh: Not Found (HTTP 404)): this is what it said 45 s ago.
            Running: Tests / lint
            Still pending after 45 s: call ci_status again with wait to keep waiting.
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
        XCTAssertEqual(call(["wait": 600], world, calls).text, "PR #52 (open) at bbbbbbb: 1 passed.\nPassed: Tests / lint")
        XCTAssertEqual(calls.sleeps, [30, 30])

        world.pullRequests = [Self.passing]
        (world.ancestors, world.others) = ([], [Self.head])
        let notShown = Calls()
        XCTAssertEqual(call(["wait": 600], world, notShown).text, """
            PR #52 (open) at aaaaaaa: 1 passed.
            GitHub doesn't show your push of bbbbbbb on the pull request yet: these checks don't test it.
            Passed: Tests / lint
            """)
        XCTAssertEqual(notShown.sleeps, [30, 30])

        (world.pushed, world.ancestors, world.others) = (Self.head, [Self.head], [])
        let unpushed = Calls()
        XCTAssertEqual(call(["wait": 600], world, unpushed).text, """
            PR #52 (open) at aaaaaaa: 1 passed.
            Your checkout's HEAD bbbbbbb is past the pull request's head: push it.
            Passed: Tests / lint
            """)
        XCTAssertEqual(unpushed.sleeps, [])

        (world.pushed, world.ancestors) = (Self.pushed, [])
        let behind = Calls()
        XCTAssertEqual(call(["wait": 600], world, behind).text, """
            PR #52 (open) at aaaaaaa: 1 passed.
            Your checkout's HEAD is bbbbbbb, not the pull request's head: these checks don't test it.
            Passed: Tests / lint
            """)
        XCTAssertEqual(behind.sleeps, [])
    }

    /// Reads of failed runs start within `readTime` of the wait's end, so a
    /// call ends within Codex's timeout.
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
    func testANamedPullRequestIsReadByItsNumberAndBadArgumentsAreRefused() {
        var world = World(pullRequests: [Self.pullRequest([Self.check("lint", run: 10, conclusion: "SUCCESS")], number: 53, branch: "feature/other")])
        world.checkout = Self.checkout(head: Self.pushed)
        world.ancestors = [Self.head]
        let calls = Calls()
        XCTAssertEqual(call(["pull_request": 53], world, calls).text, "PR #53 (open) at aaaaaaa: 1 passed.\nPassed: Tests / lint")
        XCTAssertEqual(calls.gh.first, ["pr", "view", "53", "--json", CIStatusTool.fields])
        world.pullRequests = [Self.passing]
        XCTAssertEqual(call(["pull_request": 52], world).text, """
            PR #52 (open) at aaaaaaa: 1 passed.
            Your checkout's HEAD bbbbbbb is past the pull request's head: push it.
            Passed: Tests / lint
            """)
        for arguments: [String: Any] in [["wait": 601], ["wait": -1], ["wait": true], ["wait": 1.5], ["pull_request": 0], ["pull_request": "52"], ["since": 1]] {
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
