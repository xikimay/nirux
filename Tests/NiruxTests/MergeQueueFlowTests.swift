import AppKit
import Security
import XCTest
@testable import Nirux

/// The real driver and controller, with the real `gh` client over a
/// scripted GitHub that answers on background threads: the path of the
/// #48 crash (a main-actor closure called back off the main thread, which
/// CI's Swift 6.1 traps). Waits run on a virtual clock: no fixed sleeps.
final class MergeQueueFlowTests: XCTestCase {
    private var root: URL!
    private var stateDirectory: URL!
    private var lockFolder: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nirux-merge-queue-flow-\(UUID().uuidString)")
            .resolvingSymlinksInPath()
        stateDirectory = root.appendingPathComponent("state")
        lockFolder = root.appendingPathComponent("locks")
        try FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        MergeQueueController.waitForFiles()
        if let root { try? FileManager.default.removeItem(at: root) }
        super.tearDown()
    }

    // MARK: A scripted GitHub

    /// GitHub as `gh` shows it: pull requests, checks, runs. A merge makes
    /// a merge commit on main, whose push run succeeds.
    final class GitHubWorld: @unchecked Sendable {
        struct PullRequest {
            var head: String
            var state = "OPEN"
            var mergeCommit: String?
            var parents: [String] = []
        }

        private let lock = NSLock()
        private var pullRequests: [Int: PullRequest]
        private var mainTip = MQ.sha("0")
        private var mergeCount = 0
        /// The `test` check's conclusion per commit; nil: still running.
        private var testConclusion: String?
        /// What it says to each merge instead of doing it.
        private let mergeRefusal: String?
        private(set) var calls: [[String]] = []
        private(set) var merged: [Int] = []
        private(set) var forbidden: [String] = []
        private(set) var threads: Set<String> = []

        init(pullRequests: [Int: String], testConclusion: String? = "SUCCESS", mergeRefusal: String? = nil) {
            self.pullRequests = pullRequests.mapValues { PullRequest(head: $0) }
            self.mergeRefusal = mergeRefusal
            self.testConclusion = testConclusion
        }

        var callCount: Int { lock.withLock { calls.count } }
        var mergedNumbers: [Int] { lock.withLock { merged } }
        var forbiddenCalls: [String] { lock.withLock { forbidden } }
        var allCalls: [[String]] { lock.withLock { calls } }
        var answeredOffMain: Bool { lock.withLock { !threads.contains("main") && !threads.isEmpty } }

        var run: GitHub.CLI.Runner {
            { [self] call in
                let arguments = call.arguments
                // Answered on another queue, as a slow gh would.
                let answered = DispatchSemaphore(value: 0)
                var result: Result<GitHub.CLI.Output, GitHub.CLI.Failure> = .failure(.noAnswer("unanswered"))
                let calledOnMain = Thread.isMainThread
                DispatchQueue(label: "scripted-gh").async {
                    result = self.respond(arguments, onMain: calledOnMain)
                    answered.signal()
                }
                answered.wait()
                return result
            }
        }

        private func respond(_ arguments: [String], onMain: Bool) -> Result<GitHub.CLI.Output, GitHub.CLI.Failure> {
            lock.lock()
            defer { lock.unlock() }
            calls.append(arguments)
            threads.insert(onMain ? "main" : "background")
            if let problem = ForbiddenCalls.problem(arguments) { forbidden.append(problem) }
            let joined = arguments.joined(separator: " ")
            func ok(_ json: String) -> Result<GitHub.CLI.Output, GitHub.CLI.Failure> {
                .success(.init(status: 0, standardOutput: Data(json.utf8), standardError: Data()))
            }
            func value(after flag: String, prefix: String) -> String? {
                arguments.first { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
            }
            switch arguments.first {
            case "auth":
                return ok("")
            case "pr" where arguments.count > 2 && arguments[1] == "merge":
                if let mergeRefusal { return .success(.init(status: 1, standardOutput: Data(), standardError: Data(mergeRefusal.utf8))) }
                guard let number = Int(arguments[2]), var pullRequest = pullRequests[number],
                      let index = arguments.firstIndex(of: "--match-head-commit"), arguments[index + 1] == pullRequest.head
                else {
                    return .success(.init(status: 1, standardOutput: Data(),
                                          standardError: Data("GraphQL: Head branch was modified.\n".utf8)))
                }
                mergeCount += 1
                let commit = String(repeating: String(mergeCount), count: 40)
                pullRequest.state = "MERGED"
                pullRequest.mergeCommit = commit
                pullRequest.parents = [mainTip, pullRequest.head]
                pullRequests[number] = pullRequest
                mainTip = commit
                merged.append(number)
                return ok("")
            case "run":
                // The push run of a merge commit succeeded; nothing else runs.
                guard let commitIndex = arguments.firstIndex(of: "--commit") else { return ok("[]") }
                let commit = arguments[commitIndex + 1]
                return ok("""
                [{"conclusion":"success","databaseId":\(700 + mergeCount),"displayTitle":"Merge","event":"push",\
                "headSha":"\(commit)","status":"completed","url":"https://github.com/acme/widgets/actions/runs/1"}]
                """)
            case "api":
                if joined.contains("rate_limit") { return ok(MergeQueueGitHubTests.rateLimit) }
                if joined.contains("/rules/branches/") {
                    return ok(#"[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"test"}]}}]"#)
                }
                if joined.contains("mergeQueue(branch") { return ok(#"{"data":{"repository":{"mergeQueue":null}}}"#) }
                if joined.contains("files(first:"), let number = value(after: "-F", prefix: "number=").flatMap(Int.init),
                   let pr = pullRequests[number] {
                    return ok(#"{"data":{"repository":{"pullRequest":{"title":"Change \#(number)","number":\#(number),"#
                        + #""baseRefOid":"\#(mainTip)","#
                        + #""headRefOid":"\#(pr.head)","baseRefName":"main","changedFiles":1,"#
                        + #""files":{"pageInfo":{"hasNextPage":false},"nodes":[{"path":"\#(number).swift","changeType":"MODIFIED"}]}}}}}"#)
                }
                if joined.contains("pullRequest(number"), let number = value(after: "-F", prefix: "number=").flatMap(Int.init),
                   let pullRequest = pullRequests[number] {
                    return ok(Self.pullRequestJSON(number, pullRequest))
                }
                if joined.contains("checkSuites"), value(after: "-f", prefix: "oid=") != nil {
                    return ok(Self.checksJSON(conclusion: testConclusion))
                }
                if joined.contains("ref(qualifiedName") {
                    let tip = value(after: "-f", prefix: "ref=") == "refs/heads/main" ? #"{"target":{"oid":"\#(mainTip)"}}"# : "null"
                    return ok(#"{"data":{"repository":{"ref":\#(tip)}}}"#)
                }
                if joined.contains("/compare/") {
                    return ok(#"{"status":"ahead","ahead_by":1,"behind_by":0,"base_commit":"\#(mainTip)"}"#)
                }
                if joined.contains("pulls?state=open") {
                    return ok(pullRequests.filter { $0.value.state == "OPEN" }.map { "\($0.key) \($0.value.head)\n" }.sorted().joined())
                }
                if arguments.contains("user") { return ok(#"{"id":7,"login":"octo","name":"Octo Cat"}"#) }
                return .success(.init(status: 1, standardOutput: Data(), standardError: Data("gh: Not Found (HTTP 404)\n".utf8)))
            default:
                return .failure(.noAnswer("unscripted \(joined)"))
            }
        }

        static func pullRequestJSON(_ number: Int, _ pullRequest: PullRequest) -> String {
            let mergeCommit = pullRequest.mergeCommit.map { commit in
                #"{"oid":"\#(commit)","parents":{"nodes":[\#(pullRequest.parents.map { #"{"oid":"\#($0)"}"# }.joined(separator: ","))]}}"#
            } ?? "null"
            return """
            {"data":{"repository":{"pullRequest":{"number":\(number),"state":"\(pullRequest.state)","isDraft":false,\
            "url":"https://github.com/acme/widgets/pull/\(number)","headRefName":"feat/\(number)",\
            "headRefOid":"\(pullRequest.head)","baseRefName":"main","headRepository":{"name":"widgets","owner":{"login":"acme"}},\
            "mergeable":"MERGEABLE","isInMergeQueue":false,\
            "autoMergeRequest":null,"mergeCommit":\(mergeCommit)}}}}
            """
        }

        static func checksJSON(conclusion: String?) -> String {
            let status = conclusion == nil ? "IN_PROGRESS" : "COMPLETED"
            let conclusionJSON = conclusion.map { #""\#($0)""# } ?? "null"
            return """
            {"data":{"repository":{"object":{"checkSuites":{"pageInfo":{"hasNextPage":false},"nodes":[\
            {"app":{"slug":"github-actions"},"workflowRun":{"databaseId":900,"workflow":{"name":"Tests"}},\
            "checkRuns":{"pageInfo":{"hasNextPage":false},"nodes":[\
            {"databaseId":5000,"name":"test","status":"\(status)","conclusion":\(conclusionJSON)}]}}]},"status":null}}}}
            """
        }
    }

    /// Seconds of `systemUptime` that pass only when the queue waits.
    final class VirtualClock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: TimeInterval = 1_000

        var now: TimeInterval { lock.withLock { value } }

        func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }

        var queueClock: MergeQueueClock {
            MergeQueueClock(
                now: { [self] in now },
                date: { [self] in Date(timeIntervalSince1970: 1_790_000_000 + now) },
                after: { [self] delay, work in
                    advance(delay)
                    VirtualClock.onMain(work)
                }
            )
        }

        nonisolated static func onMain(_ work: @escaping @MainActor @Sendable () -> Void) {
            DispatchQueue.main.async { @MainActor in work() }
        }
    }

    @MainActor
    private func controller(
        _ client: any MergeQueueGitHub, clock: VirtualClock, projectID: String = "project",
        gate: @escaping ([MergeQueue.MergePart]) -> MergeQueue.Withheld? = { _ in nil }
    ) -> MergeQueueController {
        let controller = MergeQueueController(
            projectID: projectID,
            repository: MQ.widgets,
            client: client,
            local: MergeQueueLocalAccess(folders: { [] }, busyAgents: { _, _ in [] }, reviewTasks: { [] }),
            stateDirectory: stateDirectory,
            lockFolder: lockFolder,
            gate: gate
        )
        controller.clock = clock.queueClock
        return controller
    }

    // MARK: Tests

    @MainActor
    func testTheDriverMergesAQueueEndToEndWithoutTrapping() throws {
        let a = MQ.sha("a")
        let b = MQ.sha("b")
        let world = GitHubWorld(pullRequests: [52: a, 53: b])
        let clock = VirtualClock()
        var told: [(merge: MergeQueue.MergePart, mergedThen: [Int])] = []
        let queue = controller(GitHubCLIQueueClient(gh: world.run), clock: clock) { parts in
            told += parts.map { ($0, world.mergedNumbers) }
            return nil
        }
        var began = 0
        var ended = 0
        queue.beginActivity = {
            began += 1
            return NSObject()
        }
        queue.endActivity = { _ in ended += 1 }
        var changes = 0
        queue.onChange = { changes += 1 }
        queue.onMergeRefused = { XCTFail("\($0)") }

        XCTAssertNil(queue.start(settings: MQ.settings(), entries: [MQ.entry(52, head: a), MQ.entry(53, head: b)], pass: .yes))
        XCTAssertTrue(queue.isRunning)
        XCTAssertFalse(queue.isDryRun)
        XCTAssertTrue(MergeQueueLock.isHeld(repository: MQ.widgets, folder: lockFolder))
        XCTAssertEqual(queue.start(settings: MQ.settings(), entries: [MQ.entry(54, head: a)], pass: .yes), .alreadyRunning)

        waitUntil("the queue to stop") { !queue.isRunning }
        XCTAssertEqual(queue.engine?.phase, .finished)
        XCTAssertEqual(world.mergedNumbers, [52, 53])
        XCTAssertEqual(told.map(\.merge), [
            .init(number: 52, heads: [a], isAskedByTask: false, pass: .yes), .init(number: 53, heads: [b], isAskedByTask: false, pass: .yes)
        ])
        XCTAssertEqual(told.map(\.mergedThen), [[], [52]], "each asked about before its call")
        XCTAssertTrue(world.forbiddenCalls.isEmpty, "\(world.forbiddenCalls)")
        XCTAssertTrue(world.answeredOffMain)
        XCTAssertEqual(world.allCalls.filter { $0.starts(with: ["pr", "merge"]) },
                       [["pr", "merge", "52", "--repo", "github.com/acme/widgets", "--merge", "--match-head-commit", a],
                        ["pr", "merge", "53", "--repo", "github.com/acme/widgets", "--merge", "--match-head-commit", b]])
        XCTAssertFalse(MergeQueueLock.isHeld(repository: MQ.widgets, folder: lockFolder))
        XCTAssertEqual(began, 1)
        XCTAssertEqual(ended, 1)
        XCTAssertGreaterThan(changes, 5)
        // The nightly's first look waited 10 s of the queue's clock, not of the test's.
        XCTAssertGreaterThanOrEqual(clock.now - 1_000, 20)

        MergeQueueController.waitForFiles()
        let files = try XCTUnwrap(queue.files)
        let journal = try String(contentsOf: files.journal, encoding: .utf8)
        XCTAssertTrue(journal.contains(#""command":"gh pr merge 52 --repo github.com/acme/widgets --merge --match-head-commit \#(a)""#))
        XCTAssertTrue(journal.contains(#""result":"done""#))
        // The step's note, then the call it sent.
        let merging = try XCTUnwrap(journal.range(of: "Merging aaaaaaa"))
        XCTAssertNotNil(journal.range(of: "sent, waiting for the answer", range: merging.upperBound..<journal.endIndex))
        XCTAssertTrue(journal.contains("Finished: 2 merged"))
        XCTAssertEqual(MergeQueue.SavedQueue.load(from: files.state)?.status, .finished)
    }

    @MainActor
    func testAMergeGitHubRefusesIsToldAgain() {
        let world = GitHubWorld(pullRequests: [52: MQ.sha("a")], mergeRefusal: "gh: Resource not accessible (HTTP 403)\n")
        var told: [String] = []
        let queue = controller(GitHubCLIQueueClient(gh: world.run), clock: VirtualClock()) { parts in
            told += parts.map { "asked #\($0.number)" }
            return nil
        }
        queue.beginActivity = { NSObject() }
        queue.endActivity = { _ in }
        queue.onMergeRefused = { parts in told += parts.map { "refused #\($0.number)" } }
        XCTAssertNil(queue.start(settings: MQ.settings(), entries: [MQ.entry(52, head: MQ.sha("a"))], pass: .yes))
        waitUntil("the queue to stop") { !queue.isRunning }
        XCTAssertEqual(told, ["asked #52", "refused #52"])
    }

    /// GitHub never hears of what the gate keeps back: one the user refused leaves the others go, and the queue stops on one
    /// nothing allows any more.
    @MainActor
    func testTheGateKeepsAMergeFromGitHub() throws {
        let world = GitHubWorld(pullRequests: [52: MQ.sha("a"), 53: MQ.sha("b"), 54: MQ.sha("c")])
        let queue = controller(GitHubCLIQueueClient(gh: world.run), clock: VirtualClock()) { parts in
            switch parts.map(\.number) {
            case [52]: .init(refused: [52])
            case [54]: .init(stop: .withheld("A setting is off."))
            default: nil
            }
        }
        queue.beginActivity = { NSObject() }
        queue.endActivity = { _ in }
        let entries = [MQ.entry(52, head: MQ.sha("a")), MQ.entry(53, head: MQ.sha("b")), MQ.entry(54, head: MQ.sha("c"))]
        XCTAssertNil(queue.start(settings: MQ.settings(), entries: entries, pass: .rights([.leadStartsQueue])))
        waitUntil("the queue to stop") { !queue.isRunning }
        XCTAssertEqual(world.mergedNumbers, [53])
        XCTAssertEqual(world.allCalls.filter { $0.starts(with: ["pr", "merge"]) }.count, 1)
        let stop = MergeQueue.StopReason.withheld("A setting is off.")
        XCTAssertEqual(queue.engine?.entries.map(\.step), [.stopped(.takenBack), .done, .stopped(stop)])
        XCTAssertEqual(queue.engine?.phase, .stopped(stop))
        XCTAssertEqual(queue.selection, [54], "what the user refused isn't in the next list")
        MergeQueueController.waitForFiles()
        let saved = try XCTUnwrap(MergeQueue.SavedQueue.load(from: try XCTUnwrap(queue.files?.state)))
        XCTAssertEqual(saved.stopReason?.isWithheld, true)
        XCTAssertNil(saved.inFlight)
    }

    @MainActor
    func testStopEndsAWaitingQueueAndReleasesItsLock() throws {
        let a = MQ.sha("a")
        let world = GitHubWorld(pullRequests: [52: a], testConclusion: nil)
        let queue = controller(GitHubCLIQueueClient(gh: world.run), clock: VirtualClock())
        var ended = 0
        queue.beginActivity = { NSObject() }
        queue.endActivity = { _ in ended += 1 }
        // Stopped as soon as it waits for the checks: on the virtual clock
        // it would otherwise reach their timeout within milliseconds.
        var stoppedWhileRunning = false
        queue.onChange = { [weak queue] in
            guard let queue, queue.isRunning, queue.engine?.entries.first?.step == .waitingForChecks(a),
                  case .read(_, let delay)? = queue.engine?.request?.action, delay > 0 else { return }
            stoppedWhileRunning = true
            queue.stop()
        }
        XCTAssertNil(queue.start(settings: MQ.settings(), entries: [MQ.entry(52, head: a)], pass: .yes))
        waitUntil("the queue to stop") { !queue.isRunning }
        XCTAssertTrue(stoppedWhileRunning)
        XCTAssertEqual(queue.engine?.phase, .stopped(MergeQueue.StopReason(kind: .user, message: "Stopped by the user.")))
        XCTAssertFalse(MergeQueueLock.isHeld(repository: MQ.widgets, folder: lockFolder))
        XCTAssertEqual(ended, 1)
        // Nothing more is read once stopped.
        let calls = world.callCount
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(world.callCount, calls)
        XCTAssertTrue(world.mergedNumbers.isEmpty)
        XCTAssertTrue(world.forbiddenCalls.isEmpty, "\(world.forbiddenCalls)")
    }

    /// A listener that stops the queue as it hears of a merge comes after
    /// the call went out: Stop never lands between a decision and its call.
    @MainActor
    func testAStopFromAListenerComesAfterTheMergeWasSent() {
        let a = MQ.sha("a")
        var world = MQ.World()
        world.pullRequests[52] = MQ.pullRequest(52, head: a)
        world.checks[a] = MQ.checks(MQ.checkRun(id: 1))
        let driver = MergeQueueDriver(
            engine: MergeQueue.Engine(settings: MQ.settings(), entries: [MQ.entry(52, head: a)]),
            client: FakeQueueClient(world: world),
            local: MergeQueueLocalAccess(folders: { [] }, busyAgents: { _, _ in [] }, reviewTasks: { [] }),
            clock: VirtualClock().queueClock, gate: { _ in nil }
        )
        var phaseWhenSent: MergeQueue.Phase?
        driver.onMutation = { [weak driver] _, _, result in
            if result == nil { phaseWhenSent = driver?.engine.phase }
        }
        driver.onUpdate = { [weak driver] engine, _ in
            guard engine.phase == .running, case .mutate(.merge)? = engine.request?.action else { return }
            driver?.stop()
        }
        driver.start()
        waitUntil("the driver to stop") { !driver.engine.phase.isActive }
        XCTAssertEqual(phaseWhenSent, .running)
        guard case .stopped(let reason) = driver.engine.phase else { return XCTFail("\(driver.engine.phase)") }
        XCTAssertEqual(reason.kind, .user)
        XCTAssertTrue(reason.message.contains("Check #52 on GitHub: it may be merged."), reason.message)
    }

    @MainActor
    func testADryRunReadsGitHubButNeverChangesItNorTakesTheLock() throws {
        let a = MQ.sha("a")
        let world = GitHubWorld(pullRequests: [52: a])
        let dryRun = MergeQueue.client(environment: [:], bundleURL: URL(fileURLWithPath: "/Applications/Nirux.app"),
                                       signature: .notRelease(errSecCSReqFailed),
                                       live: { _ in GitHubCLIQueueClient(gh: world.run) })
        let queue = controller(dryRun, clock: VirtualClock())
        queue.beginActivity = { NSObject() }
        queue.endActivity = { _ in }
        XCTAssertTrue(queue.isDryRun)
        XCTAssertNil(queue.start(settings: MQ.settings(), entries: [MQ.entry(52, head: a)], pass: .yes))
        XCTAssertFalse(MergeQueueLock.isHeld(repository: MQ.widgets, folder: lockFolder))
        waitUntil("the queue to stop") { !queue.isRunning }
        guard case .stopped(let reason)? = queue.engine?.phase else { return XCTFail("\(String(describing: queue.engine?.phase))") }
        XCTAssertEqual(reason.kind, .dryRun)
        XCTAssertTrue(reason.message.contains("gh pr merge 52 --repo github.com/acme/widgets --merge --match-head-commit \(a)"))
        XCTAssertTrue(world.mergedNumbers.isEmpty)
        XCTAssertFalse(world.allCalls.contains { $0.starts(with: ["pr", "merge"]) })

        MergeQueueController.waitForFiles()
        let files = try XCTUnwrap(queue.files)
        XCTAssertEqual(files.journal.lastPathComponent, "queue.dry-run.log")
        XCTAssertEqual(files.state.lastPathComponent, "queue-state.dry-run.json")
        XCTAssertTrue(try String(contentsOf: files.journal, encoding: .utf8).contains("not sent, a dry run because not the notarized release"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.journal.deletingLastPathComponent()
            .appendingPathComponent("queue.log").path))
    }

    @MainActor
    func testARestartShowsTheQueueInterruptedAndNeverResumesIt() throws {
        let a = MQ.sha("a")
        var world = MQ.World()
        world.pullRequests[52] = MQ.pullRequest(52, head: a)
        world.checks[a] = MergeQueue.CommitChecks()
        var engine = MQ.Harness(entries: [MQ.entry(52, head: a)])
        engine.start()
        engine.answer(world, until: { $0.pendingDelay == 20 })
        let files = try XCTUnwrap(MergeQueue.Files(
            projectID: "project", repository: MQ.widgets, stateDirectory: stateDirectory, dryRun: false
        ))
        MergeQueue.SavedQueue(engine: engine.engine, dryRun: false, savedAt: Date()).save(to: files.state)

        let client = FakeQueueClient(world: world)
        let restored = controller(client, clock: VirtualClock())
        XCTAssertFalse(restored.isRunning)
        XCTAssertFalse(restored.runsElsewhere)
        XCTAssertEqual(restored.saved?.status, .stopped)
        XCTAssertEqual(restored.saved?.stopReason?.message, "Interrupted while waiting for the checks of #52: Nirux quit.")
        MergeQueueController.waitForFiles()
        XCTAssertEqual(MergeQueue.SavedQueue.load(from: files.state)?.status, .stopped)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(client.reads.isEmpty)

        // Saved as running while another Nirux holds the lock: it still runs there.
        MergeQueue.SavedQueue(engine: engine.engine, dryRun: false, savedAt: Date()).save(to: files.state)
        let elsewhere = try XCTUnwrap(MergeQueueLock.acquire(repository: MQ.widgets, folder: lockFolder))
        let second = controller(client, clock: VirtualClock())
        XCTAssertTrue(second.runsElsewhere)
        XCTAssertEqual(second.saved?.status, .running)
        XCTAssertEqual(second.start(settings: MQ.settings(), entries: [MQ.entry(52, head: a)], pass: .yes), .lockedElsewhere)
        elsewhere.release()
        // Once that Nirux let go, the board reads it as interrupted.
        second.reloadSaved()
        XCTAssertFalse(second.runsElsewhere)
        XCTAssertEqual(second.saved?.stopReason?.kind, .interrupted)
    }

    @MainActor
    func testStartRefusesAnInvalidList() {
        let queue = controller(FakeQueueClient(), clock: VirtualClock())
        XCTAssertEqual(queue.start(settings: MQ.settings(), entries: [], pass: .yes), .nothingToQueue)
        guard case .invalidEntry = queue.start(settings: MQ.settings(),
                                               entries: [MQ.entry(52, head: MQ.sha("a")), MQ.entry(52, head: MQ.sha("b"))], pass: .yes)
        else { return XCTFail("a duplicate") }
        guard case .invalidEntry = queue.start(settings: MQ.settings(), entries: [MQ.entry(52, head: "main")], pass: .yes)
        else { return XCTFail("a head that isn't a SHA") }
        guard case .invalidEntry = queue.start(settings: MQ.settings(), entries: [MQ.entry(52, head: MQ.sha("a"), branch: "-x")], pass: .yes)
        else { return XCTFail("a branch git would read as an option") }
        guard case .invalidSettings = queue.start(settings: MQ.settings(requiredChecks: []), entries: [MQ.entry(52, head: MQ.sha("a"))], pass: .yes)
        else { return XCTFail("no required check would make every head green") }
        XCTAssertFalse(queue.isRunning)
    }

    /// A queue an older Nirux saved in the space's own file, before one
    /// queue per repository: read for its repository only, when it is the
    /// newer one, and never written again.
    @MainActor
    func testTheSpaceFileOfAnOlderNiruxIsReadForItsRepository() throws {
        let a = MQ.sha("a")
        var engine = MQ.Harness(entries: [MQ.entry(52, head: a)])
        engine.start()
        let files = try XCTUnwrap(MergeQueue.Files(
            projectID: "project", repository: MQ.widgets, stateDirectory: stateDirectory, dryRun: false
        ))
        XCTAssertEqual(files.legacyState.deletingLastPathComponent(), files.state.deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent())
        let legacy = MergeQueue.SavedQueue(engine: engine.engine, dryRun: false, savedAt: Date())
        legacy.save(to: files.legacyState)
        let legacyBytes = try Data(contentsOf: files.legacyState)

        let restored = controller(FakeQueueClient(), clock: VirtualClock())
        XCTAssertEqual(restored.saved?.stopReason?.kind, .interrupted, "running when that Nirux quit")
        MergeQueueController.waitForFiles()
        XCTAssertEqual(MergeQueue.SavedQueue.load(from: files.state)?.status, .stopped, "settled in its own file")
        XCTAssertEqual(try Data(contentsOf: files.legacyState), legacyBytes, "the older file stays as it was")

        // Another repository's queue in the space file isn't this one's.
        try FileManager.default.removeItem(at: files.state)
        var gadgets = legacy
        gadgets.repository = "acme/gadgets"
        gadgets.save(to: files.legacyState)
        XCTAssertNil(controller(FakeQueueClient(), clock: VirtualClock()).saved)

        // An older space file than the queue's own is ignored.
        var older = legacy
        older.savedAt = Date().addingTimeInterval(-3600)
        older.save(to: files.legacyState)
        var own = legacy
        own.status = .finished
        own.save(to: files.state)
        XCTAssertEqual(controller(FakeQueueClient(), clock: VirtualClock()).saved?.status, .finished)

        // The older Nirux ran a queue since: its file is the newer one.
        var newer = legacy
        newer.status = .stopped
        newer.savedAt = Date().addingTimeInterval(3600)
        newer.save(to: files.legacyState)
        XCTAssertEqual(controller(FakeQueueClient(), clock: VirtualClock()).saved?.status, .stopped)
    }

    @MainActor
    func testTheShellOwnsOneQueuePerProjectAndOnePerRepository() throws {
        useStateFolder(stateDirectory.path)
        _ = NSApplication.shared
        let shell = NiruxShellView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        shell.stopHeartbeat()
        let client = FakeQueueClient(isDryRun: true)
        shell.mergeQueueClient = client
        shell.mergeQueueLockFolder = lockFolder

        let first = shell.mergeQueue(projectID: "first", repository: MQ.widgets)
        XCTAssertTrue(shell.mergeQueue(projectID: "first", repository: GitHubRepository(owner: "Acme", name: "Widgets")) === first)
        let second = shell.mergeQueue(projectID: "second", repository: MQ.widgets)
        XCTAssertFalse(first === second)
        let gadgets = shell.mergeQueue(projectID: "first", repository: GitHubRepository(owner: "acme", name: "gadgets"))
        XCTAssertFalse(first === gadgets)
        gadgets.beginActivity = { NSObject() }
        gadgets.endActivity = { _ in }
        XCTAssertTrue(first.isDryRun)
        first.beginActivity = { NSObject() }
        first.endActivity = { _ in }

        XCTAssertNil(first.start(settings: MQ.settings(), entries: [MQ.entry(52, head: MQ.sha("a"))], pass: .yes))
        XCTAssertEqual(second.start(settings: MQ.settings(), entries: [MQ.entry(53, head: MQ.sha("b"))], pass: .yes), .repositoryBusy)
        XCTAssertEqual(gadgets.start(settings: MQ.settings(), entries: [MQ.entry(53, head: MQ.sha("b"))], pass: .yes), .otherRepository,
                       "a queue never mixes repositories")
        XCTAssertNil(gadgets.start(settings: MQ.settings(repository: "acme/gadgets"), entries: [MQ.entry(54, head: MQ.sha("c"))], pass: .yes),
                     "another repository's queue runs beside it")
        XCTAssertTrue(first.isRunning && gadgets.isRunning)
        XCTAssertEqual(shell.runningMergeQueues.count, 2)
        first.stop()
        gadgets.stop()
        XCTAssertFalse(first.isRunning)
        XCTAssertEqual(first.files?.state.pathComponents.suffix(5), ["first", "queues", "acme", "widgets", "queue-state.dry-run.json"])
        XCTAssertNotEqual(first.files?.state, gadgets.files?.state)
        // Nothing reached GitHub for real: the fake answered, and no queue changed anything.
        XCTAssertTrue(client.mutations.isEmpty)
    }
}
