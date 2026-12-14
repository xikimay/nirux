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

    /// What gh answers.
    private struct World: Sendable {
        /// `gh pr view`'s answers in turn; the last one repeats.
        var pullRequests: [String]
        var runViews: [Int: String] = [:]
        var logs: [Int: String] = [:]
        var annotations = ""
        /// The checkout's HEAD.
        var head: String? = CIStatusToolTests.head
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
        func ask(_ arguments: [String]) -> Int {
            state.withLock { state in
                state.gh.append(arguments)
                return state.gh.filter { $0.starts(with: ["pr", "view"]) }.count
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
                let reads = calls.ask(arguments)
                let run = arguments.count > 2 ? Int(arguments[2]) : nil
                let answer: String?
                if arguments.starts(with: ["pr", "view"]) {
                    answer = world.pullRequests.isEmpty ? nil : world.pullRequests[min(reads, world.pullRequests.count) - 1]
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
            head: { _ in world.head }, sleep: { calls.sleep($0) }, now: { calls.now }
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

    private static func pullRequest(_ checks: [[String: Any]], head: String = CIStatusToolTests.head) -> String {
        json(["number": 52, "state": "OPEN", "isDraft": false, "headRefOid": head, "url": "\(repository)/pull/52", "statusCheckRollup": checks])
    }

    /// A run's current attempt, each job with the step it failed, or none
    /// run at all.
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
    /// repository that is over, its current attempt's errors or why a job
    /// ran no step. A run still going and another repository's run aren't read.
    func testEachCheckSaysWhereItStandsAndAFailedRunWhatItsLogSays() {
        let world = World(
            pullRequests: [Self.pullRequest([
                Self.check("test", run: 7, conclusion: "FAILURE"),
                Self.check("ui", run: 9, conclusion: "FAILURE"),
                Self.check("external", run: 11, conclusion: "FAILURE", repository: "https://github.com/evil/other"),
                Self.check("package", run: 8, conclusion: "CANCELLED", workflow: "Package"),
                Self.check("core", run: 9, status: "IN_PROGRESS"),
                Self.check("riders", run: 9, status: "QUEUED"),
                Self.check("lint", run: 10, conclusion: "SUCCESS"),
                Self.check("CodeQL", run: nil, conclusion: "NEUTRAL", workflow: "")
            ])],
            runViews: [
                7: Self.runView(attempt: 2, [("test", "failure", "Run tests")]),
                8: Self.runView([("package", "cancelled", nil)])
            ],
            logs: [7: Self.log([
                "Test Case '-[WidgetTests.GearTests testStops]' started.",
                #"/Users/runner/work/widgets/widgets/Tests/WidgetTests/GearTests.swift:12: error: -[WidgetTests.GearTests testStops] : XCTAssertEqual failed: ("1") is not equal to ("2")"#,
                "Test Case '-[WidgetTests.GearTests testStops]' failed (0.250 seconds).",
                "/Users/runner/work/widgets/widgets/Sources/Widgets/Gear.swift:3:5: error: cannot find 'spin' in scope"
            ])],
            annotations: "The job was not acquired by Runner of type hosted even after multiple attempts"
        )
        let calls = Calls()
        let result = call([:], world, calls)
        XCTAssertFalse(result.isError)
        XCTAssertEqual(result.text, """
            PR #52 (open) at aaaaaaa: 3 failed, 1 cancelled, 1 running, 1 queued, 1 passed, 1 skipped.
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
            Running: Tests / core
            Queued (no runner yet): Tests / riders
            Passed: Tests / lint
            Skipped or neutral: CodeQL
            Pass wait (seconds) to wait for them.
            """)
        XCTAssertEqual(calls.gh, [
            CIStatusTool.pullRequestArguments(nil),
            ["run", "view", "7", "--repo", "github.com/acme/widgets", "--json", "attempt,headSha,jobs"],
            ["run", "view", "7", "--repo", "github.com/acme/widgets", "--attempt", "2", "--log-failed"],
            ["run", "view", "8", "--repo", "github.com/acme/widgets", "--json", "attempt,headSha,jobs"],
            ["api", "--hostname", "github.com", "repos/acme/widgets/check-runs/100/annotations", "--jq", ".[].message"]
        ])
        XCTAssertEqual(calls.sleeps, [], "no wait asked")
    }

    /// The log of a run that tested another commit is still read, and says so.
    func testARunOfAnotherCommitSaysSo() {
        let world = World(
            pullRequests: [Self.pullRequest([Self.check("test", run: 7, conclusion: "FAILURE")])],
            runViews: [7: Self.runView(head: Self.pushed, [("test", "failure", "Run tests")])],
            logs: [7: Self.log(["##[error]The operation was canceled."])]
        )
        XCTAssertEqual(call([:], world).text, """
            PR #52 (open) at aaaaaaa: 1 failed.
            Failed:
            - Tests / test: run 7, attempt 1 (it tested bbbbbbb, not the head)
                Failed step: Run tests
                error: The operation was canceled.
            """)
    }

    // MARK: - Waiting

    func testAWaitEndsOnceNoCheckIsPending() {
        let running = Self.pullRequest([Self.check("lint", run: 10, status: "IN_PROGRESS")])
        let calls = Calls()
        let result = call(["wait": 600], World(pullRequests: [running, running, Self.passing]), calls)
        XCTAssertEqual(result.text, "PR #52 (open) at aaaaaaa: 1 passed.\nPassed: Tests / lint")
        XCTAssertEqual(calls.sleeps, [30, 30])
    }

    func testAWaitThatRunsOutSaysWhatIsStillPending() {
        let calls = Calls()
        let result = call(["wait": 45], World(pullRequests: [Self.pullRequest([Self.check("lint", run: 10, status: "IN_PROGRESS")])]), calls)
        XCTAssertEqual(result.text, """
            PR #52 (open) at aaaaaaa: 1 running.
            Running: Tests / lint
            Still pending after 45 s: call ci_status again with wait to keep waiting.
            """)
        XCTAssertEqual(calls.sleeps, [30, 15])
    }

    /// Just after a push, GitHub may still show the last head's checks, then
    /// none: the wait gives it a minute, not longer, as a push may never come.
    func testAWaitGivesAPushAMinuteToShow() {
        var world = World(pullRequests: [Self.passing, Self.pullRequest([], head: Self.pushed), Self.pullRequest(
            [Self.check("lint", run: 10, conclusion: "SUCCESS")], head: Self.pushed
        )])
        world.head = Self.pushed
        let calls = Calls()
        XCTAssertEqual(call(["wait": 600], world, calls).text, "PR #52 (open) at bbbbbbb: 1 passed.\nPassed: Tests / lint")
        XCTAssertEqual(calls.sleeps, [30, 30])

        world.pullRequests = [Self.passing]
        let unpushed = Calls()
        XCTAssertEqual(call(["wait": 600], world, unpushed).text, """
            PR #52 (open) at aaaaaaa: 1 passed.
            Your checkout's HEAD is bbbbbbb, not the pull request's head: push it, or call again once GitHub has it.
            Passed: Tests / lint
            """)
        XCTAssertEqual(unpushed.sleeps, [30, 30])
    }

    // MARK: - Arguments and refusals

    func testANamedPullRequestIsReadByItsNumberAndBadArgumentsAreRefused() {
        var world = World(pullRequests: [Self.passing])
        world.head = Self.pushed
        let calls = Calls()
        XCTAssertEqual(call(["pull_request": 52], world, calls).text, "PR #52 (open) at aaaaaaa: 1 passed.\nPassed: Tests / lint",
                       "another pull request's head isn't the checkout's")
        XCTAssertEqual(calls.gh.first, ["pr", "view", "52", "--json", PRDetect.pullRequestFields])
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
