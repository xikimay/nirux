import AppKit
import XCTest
@testable import Nirux

/// What Registre reads of a task's sessions, pull requests and nightlies, and what a person confirms over it
/// (docs/design/product.md).
@MainActor
final class ProductEvidenceTests: XCTestCase {
    private typealias Evidence = ProductTask.Evidence

    private final class GitHubStandIn: @unchecked Sendable {
        private let lock = NSLock()
        private var answers: [String: MergeWait.LookedUp] = [:]
        private var askedFor: [String] = []
        private var isOffline = false

        var asked: [String] { lock.withLock { askedFor } }

        func goOffline(_ offline: Bool = true) { lock.withLock { isOffline = offline } }

        func set(_ number: Int, _ state: GitHub.PullRequestState, mergedAt: Date? = nil) {
            let url = ProductEvidenceTests.url(number)
            lock.withLock { answers[url] = .init(number: number, state: state, url: url, mergedAt: mergedAt, head: state == .merged ? String(repeating: "a", count: 40) : nil) }
        }

        func answer(_ url: String) -> Result<MergeWait.LookedUp?, MergeWait.LookUpFailure> {
            lock.withLock {
                askedFor.append(url)
                return isOffline ? .failure(.init(reason: "offline")) : .success(answers[url])
            }
        }
    }

    nonisolated private static func url(_ number: Int) -> String { "https://github.com/o/r/pull/\(number)" }

    private func info(
        _ number: Int = 7, _ state: GitHub.PullRequestState = .open, checks: String? = nil, mergeable: String? = nil,
        failed: [String] = [], merge: String? = nil, draft: Bool = false, mergedAt: TimeInterval? = nil
    ) -> PRInfo {
        PRInfo(
            number: number, state: state, isDraft: draft, ciStatus: checks,
            checks: failed.map { GitHub.Check(name: $0, workflowName: nil, result: .failure, startedAt: nil, url: nil) },
            reviewDecision: nil, mergeable: mergeable, mergeStateStatus: merge, url: Self.url(number), additions: nil, deletions: nil,
            changedFiles: nil, mergedAt: mergedAt
        )
    }

    func testAPullRequestReadsAsTheFirstOfItsFactsThatHolds() {
        func state(_ info: PRInfo, carried: Bool = false) -> Evidence.PullRequest.State { Evidence.PullRequest(info, isCarried: carried).state }
        XCTAssertEqual(state(info(7, .merged)), .merged)
        XCTAssertEqual(state(info(7, .merged), carried: true), .carried)
        XCTAssertEqual(state(info(7, .closed), carried: true), .closed)
        XCTAssertEqual(state(info(checks: "FAILURE", mergeable: "CONFLICTING", failed: ["test"])), .conflicts)
        XCTAssertEqual(state(info(checks: "FAILURE", failed: ["test", "lint"])), .checksFailed("test"))
        XCTAssertEqual(state(info(checks: "PENDING")), .checksRunning)
        XCTAssertEqual(state(info(checks: "SUCCESS", merge: "CLEAN")), .readyToMerge)
        XCTAssertEqual(state(info(checks: "SUCCESS", merge: "BLOCKED")), .open, "a review holds it")
        XCTAssertEqual(state(info(checks: "SUCCESS", merge: "CLEAN", draft: true)), .open)
        XCTAssertEqual(Evidence.PullRequest(info(7, .merged, mergedAt: 40), isCarried: false).mergedAt, Date(timeIntervalSince1970: 40))
    }

    func testASessionReadsAsItsAgentsDo() {
        typealias Reading = NiruxShellView.AgentReading
        func session(_ agents: Reading...) -> Evidence.Session { .init(title: "Mac", agents: agents) }
        let working = Reading(name: "Claude", status: .working, dialog: nil, failure: nil, since: 100)
        let asking = Reading(name: "Codex", status: .needsAttention, dialog: "a permission", failure: nil, since: 300)
        let stopped = Reading(name: "Claude", status: .needsAttention, dialog: nil, failure: "stopped on an API error", since: 200)
        let silent = Reading(name: "Claude", status: .needsAttention, dialog: nil, failure: nil)
        let idle = Reading(name: "Claude", status: .idle, dialog: nil, failure: nil, since: 10)
        XCTAssertEqual(session(working, stopped, asking).state, .needsUser(question: "Mac · a permission"))
        XCTAssertEqual(session(silent).state, .needsUser(question: ""))
        XCTAssertEqual(session(working, stopped).state, .failed("Claude stopped on an API error"))
        XCTAssertEqual(session(idle, working).state, .working)
        XCTAssertEqual(session().state, .idle)
        let later = Reading(name: "Codex", status: .working, dialog: nil, failure: nil, since: 150)
        XCTAssertEqual(session(later, working).since, Date(timeIntervalSince1970: 100), "at work since the first to start")
        XCTAssertEqual(session(working, stopped, asking).since, Date(timeIntervalSince1970: 300))

        func clock(_ reading: Reading, blocked: TimeInterval? = 300) -> TimeInterval? {
            reading.clock(blockedSince: blocked, turnStartedAt: 400, lastTurnEndedAt: 90)
        }
        XCTAssertEqual([asking, stopped, working, idle].map { clock($0) }, [300, 300, 400, 90])
        XCTAssertNil(clock(silent, blocked: nil), "no clock rather than another's")
    }

    /// A task checked once, with a closed session whose pull request was open.
    private func checked(_ store: ProductRegister.Store, criteria: [ProductTask.Criterion] = ["Both reply"], at date: Date) throws -> UUID {
        let id = UUID()
        try store.update {
            try $0.add(.init(title: "Pair two Macs", criteria: criteria), id: id, at: date)
            try $0.record(.session(id: "closed", title: "Pairing"), on: id, at: date)
            try $0.settle(id, [.init(number: 7, url: Self.url(7), state: .open)], at: date)
            try $0.record(.checked(criterion: "Both reply", passed: true, seen: .init(note: "On two Macs")), on: id, at: date)
        }
        return id
    }

    private func shows(_ text: String, in view: ProductRegisterView) -> Bool {
        UIFlowHarness.descendant(of: view, as: NSTextField.self) { $0.stringValue.hasPrefix(text) } != nil
    }

    private func answer(_ harness: UIFlowHarness, _ action: String, closes: Bool = true, _ fill: (NSView) throws -> Void) throws {
        harness.waitUntil("the sheet opens") { harness.window.attachedSheet != nil }
        let sheet = try XCTUnwrap(harness.window.attachedSheet)
        let root = try XCTUnwrap(sheet.contentView)
        try fill(root)
        try XCTUnwrap(UIFlowHarness.descendant(of: root, as: NSButton.self) { $0.title == action }).performClick(nil)
        harness.waitUntil("the sheet is answered") { harness.window.attachedSheet !== sheet && (harness.window.attachedSheet == nil) == closes }
    }

    func testAMergeWithNoSessionOpenAsksTheCheckAgainAndDeliversNothing() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let gitHub = GitHubStandIn()
            shell.productLookup = gitHub.answer
            shell.sideEffects.appIsActive = { true }
            let store = try XCTUnwrap(ProductRegister.Store(spaceID: shell.activeProfileID))
            let date = Date(timeIntervalSinceNow: -600)
            let id = try checked(store, at: date)
            shell.showProductRegister()
            let view = try XCTUnwrap(shell.productRegister)
            XCTAssertEqual(view.status(try XCTUnwrap(view.selected)).word, "PR open")
            harness.waitUntil("GitHub says nothing new") { gitHub.asked.count == 1 && view.lookUps.next > Date() && view.lookUps.next < .distantFuture }
            XCTAssertEqual(view.selected?.check?.passed, true)

            gitHub.set(7, .merged, mergedAt: date.addingTimeInterval(60))
            view.lookUpPullRequests()
            XCTAssertEqual(gitHub.asked.count, 1, "asked a moment ago")
            shell.sideEffects.appIsActive = { false }
            let next = view.lookUps.next
            view.lookUpPullRequests(at: next)
            XCTAssertEqual(view.lookUps.next, next, "behind another app, it asks nothing")
            shell.sideEffects.appIsActive = { true }
            view.lookUpPullRequests(at: view.lookUps.next)
            harness.waitUntil("the merge is noted") { view.selected?.isMerged == true }
            let item = try XCTUnwrap(view.selected)
            XCTAssertEqual(try store.load().item(id), item)
            XCTAssertNil(item.check)
            XCTAssertNil(item.delivery)
            XCTAssertEqual(view.group(item), "To test")
            XCTAssertEqual(view.status(item).word, "To verify")
            XCTAssertTrue(shows("Merged since your check: verify it again", in: view))
            view.lookUpPullRequests(at: view.lookUps.next)
            harness.waitUntil("nothing left to ask") { view.lookUps.next < .distantFuture }
            XCTAssertEqual(gitHub.asked.count, 2, "a merge is final")
        }
    }

    func testAClosedPullRequestIsStillAskedAboutAndAnOldAnswerNeverComesBack() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let workspace = try XCTUnwrap(shell.activeWorkspace)
            let gitHub = GitHubStandIn()
            shell.productLookup = gitHub.answer
            shell.sideEffects.appIsActive = { true }
            let store = try XCTUnwrap(ProductRegister.Store(spaceID: shell.activeProfileID))
            let id = try checked(store, at: Date(timeIntervalSinceNow: -600))
            gitHub.set(7, .closed)
            try shell.recordProductStart(workspace.id, title: workspace.title, task: id, in: shell.activeProfileID)
            shell.showProductRegister()
            let view = try XCTUnwrap(shell.productRegister)
            var standing: ProductTask.PullRequest.Standing? { view.selected?.pullRequests.first?.standing }
            harness.waitUntil("closed on GitHub") { standing == .closed }
            gitHub.set(7, .open)
            view.lookUpPullRequests(at: view.lookUps.next)
            harness.waitUntil("opened again") { standing == .open && view.lookUps.next < .distantFuture }

            view.lookUpPullRequests(at: view.lookUps.next)
            workspace.prInfo = info(7, .closed)
            view.refreshSessions()
            XCTAssertEqual(standing, .closed, "its session follows it")
            harness.waitUntil("GitHub answers after its session") { view.lookUps.next < .distantFuture }
            XCTAssertEqual(standing, .closed, "what its session says is more recent")
            workspace.prInfo = nil
            view.refreshSessions()
            XCTAssertEqual(standing, .closed, "what GitHub said before is past")
        }
    }

    func testAClosedPullRequestIsFollowedUntilItMergesWithNoSessionOpen() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let gitHub = GitHubStandIn()
            shell.productLookup = gitHub.answer
            shell.sideEffects.appIsActive = { true }
            let store = try XCTUnwrap(ProductRegister.Store(spaceID: shell.activeProfileID))
            let date = Date(timeIntervalSinceNow: -600)
            let id = try checked(store, at: date)
            try store.update { try $0.settle(id, [.init(number: 8, url: Self.url(8), state: .merged, mergedAt: date, head: String(repeating: "a", count: 40))], at: date) }
            gitHub.set(7, .closed)
            shell.showProductRegister()
            let view = try XCTUnwrap(shell.productRegister)
            @MainActor func standing() throws -> ProductTask.PullRequest.Standing? {
                harness.waitUntil("GitHub answered") { view.lookUps.next > .distantPast && view.lookUps.next < .distantFuture }
                return try store.load().item(id)?.pullRequests.first { $0.number == 7 }?.standing
            }
            @MainActor func standingAskedAgain() throws -> ProductTask.PullRequest.Standing? {
                view.lookUpPullRequests(at: view.lookUps.next)
                return try standing()
            }
            XCTAssertEqual(try standing(), .closed)
            XCTAssertEqual(view.selected?.isMerged, true, "#8 is all it has")

            gitHub.set(7, .open)
            XCTAssertEqual(try standingAskedAgain(), .open)
            XCTAssertEqual(view.selected?.isMerged, false)
            gitHub.goOffline()
            XCTAssertEqual(try standingAskedAgain(), .open, "no answer changes nothing")

            gitHub.goOffline(false)
            gitHub.set(7, .merged, mergedAt: Date(timeIntervalSinceNow: -60))
            XCTAssertEqual(try standingAskedAgain(), .merged)
            XCTAssertEqual(view.selected?.isMerged, true)
            XCTAssertEqual(try standingAskedAgain(), .merged)
            XCTAssertEqual(gitHub.asked, Array(repeating: Self.url(7), count: 4), "a merge is final")
        }
    }

    func testAMergedTaskWaitsForTheNightlyThatCarriesIt() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let gitHub = GitHubStandIn()
            shell.productLookup = gitHub.answer
            let cache = FileManager.default.temporaryDirectory.appendingPathComponent("changelog-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: cache) }
            let published = try JSONEncoder().encode(Changelog(entries: [
                .init(pullRequest: 7, title: "Pair two Macs", why: nil, kind: .new, build: 202612160100)
            ]))
            let changelog = try XCTUnwrap(ChangelogStore(
                feed: "https://github.com/o/r/releases/download/nightly/appcast.xml", cache: cache, load: { _ in published }, onChange: {}
            ))
            shell.changelogStore = changelog
            let store = try XCTUnwrap(ProductRegister.Store(spaceID: shell.activeProfileID))
            let date = Date(timeIntervalSinceNow: -600)
            let id = UUID()
            try store.update {
                try $0.add(.init(title: "Pair two Macs", criteria: ["Both reply", .init("In a nightly", means: .nightly)]), id: id, at: date)
                try $0.record(.session(id: "closed", title: "Pairing"), on: id, at: date)
                try $0.settle(id, [.init(number: 7, url: Self.url(7), state: .merged, mergedAt: date, head: String(repeating: "a", count: 40))], at: date)
            }
            shell.showProductRegister()
            let view = try XCTUnwrap(shell.productRegister)
            XCTAssertTrue(view.canWaitForANightly(try XCTUnwrap(view.selected)))
            XCTAssertEqual(view.status(try XCTUnwrap(view.selected)).word, "Nightly")
            harness.waitUntil("the nightlies' changelog is fetched") { changelog.hasFetched && view.lookUps.next < .distantFuture }
            view.lookUpPullRequests(at: .distantFuture.addingTimeInterval(-1))
            harness.waitUntil("the nightly is noted") { view.selected?.pullRequests.first?.standing == .carried }
            XCTAssertEqual(view.status(try XCTUnwrap(view.selected)).word, "To verify")
            XCTAssertTrue(gitHub.asked.isEmpty, "a merge is final")
        }
    }

    func testAMergeThatCannotBeSavedIsSaidOnceAndNotShown() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let gitHub = GitHubStandIn()
            shell.productLookup = gitHub.answer
            shell.sideEffects.appIsActive = { true }
            let store = try XCTUnwrap(ProductRegister.Store(spaceID: shell.activeProfileID))
            _ = try checked(store, at: Date(timeIntervalSinceNow: -600))
            gitHub.set(7, .merged, mergedAt: Date(timeIntervalSinceNow: -60))
            let folder = store.fileURL.deletingLastPathComponent().path
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder) }
            shell.showProductRegister()
            let view = try XCTUnwrap(shell.productRegister)
            harness.waitUntil("the refusal is told") { shell.toast != nil }
            XCTAssertEqual(view.selected?.isMerged, false)
            XCTAssertEqual(view.selected?.check?.passed, true)
            shell.toast = nil
            view.lookUpPullRequests(at: view.lookUps.next)
            harness.waitUntil("GitHub is asked again") { gitHub.asked.count == 2 && view.lookUps.next < .distantFuture }
            XCTAssertNil(shell.toast, "said once")
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)
            view.lookUpPullRequests(at: view.lookUps.next)
            harness.waitUntil("the merge is noted") { view.selected?.isMerged == true }
        }
    }

    func testLeadRequestThroughCommitNightlyAndHumanDelivery() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let lead = try harness.makeLead()
            let store = try XCTUnwrap(ProductRegister.Store(spaceID: lead.space))
            let started = try harness.callLeadTool(LeadTools.startTask, [
                "description": "Reply from phone",
                "product": ["key": "reply", "launch": "reply-mac", "title": "Phone replies", "criteria": ["Both answer"]] as [String: Any]
            ], lead: lead)
            XCTAssertFalse(started.isError, started.text)
            let task = try XCTUnwrap(store.load().items.first)
            XCTAssertEqual(task.stage, .build)
            let session = try XCTUnwrap(task.sessions.first)
            let workspace = try XCTUnwrap(shell.workspaces.first { $0.id == session.id })
            let head = String(repeating: "a", count: 40)
            var pr = info(7, .merged, mergedAt: Date().timeIntervalSince1970)
            pr.headRefOid = head
            workspace.prInfo = pr
            let tests = ProductEvidence.tests(.init(runs: [
                run(1, 101, "test (selected)", "SUCCESS"), run(2, 101, "riders", "SKIPPED")
            ]))
            shell.productCheck = { url, sha in url == Self.url(7) && sha == head ? tests : nil }
            let cache = URL(fileURLWithPath: harness.root).appendingPathComponent("changelog.json")
            let published = try JSONEncoder().encode(Changelog(entries: [
                .init(pullRequest: 7, title: "Phone replies", why: nil, kind: .new, build: 202612160100)
            ]))
            try published.write(to: cache)
            shell.changelogStore = ChangelogStore(feed: "https://github.com/o/r/releases/download/nightly/appcast.xml",
                                                   cache: cache, load: { _ in published }, onChange: {})
            shell.showProductRegister()
            let view = try XCTUnwrap(shell.productRegister)
            harness.waitUntil("Commit checks reach the inspector") { view.selected?.pullRequests.first?.tests == tests }
            let ready = try XCTUnwrap(view.selected)
            XCTAssertEqual(ready.stage, .proof)
            XCTAssertEqual(ready.pullRequests.first?.build, 202612160100)
            XCTAssertNil(ready.delivery)
            XCTAssertEqual(tests.map(\.result), [.skipped, .passed])
            XCTAssertEqual(view.status(ready).word, "To verify")
            XCTAssertFalse(ready.events.contains { $0.by == .user })
            view.verify(ready)
            try answer(harness, "Record") { root in
                try XCTUnwrap(UIFlowHarness.descendant(of: root, as: NSPopUpButton.self)).selectItem(withTitle: "Passed")
                try XCTUnwrap(UIFlowHarness.descendant(of: root, as: NSTextView.self) { $0.isEditable }).string = "Both devices received a reply"
            }
            let verified = try XCTUnwrap(view.selected)
            XCTAssertNil(verified.delivery)
            XCTAssertEqual(verified.reading(.init()).word, "Verified")
            XCTAssertEqual(view.status(verified).word, "Deliver")
            view.verify(verified)
            try answer(harness, "Mark delivered") { root in
                try XCTUnwrap(UIFlowHarness.descendant(of: root, as: NSTextField.self) { $0.isEditable }).stringValue = "1.2"
            }
            let finished = try XCTUnwrap(store.load().item(task.id))
            XCTAssertEqual(finished.stage, .delivered)
            XCTAssertEqual(finished.delivery?.version, "1.2")
            XCTAssertEqual(finished.events.filter { $0.by == .user }.count, 2)
        }
    }

    private func run(_ job: Int, _ run: Int, _ name: String, _ result: String?) -> MergeQueue.CommitChecks.CheckRun {
        .init(id: job, name: name, workflow: "Tests", workflowID: 1, app: "github-actions", workflowRunID: run,
              status: result == nil ? "QUEUED" : "COMPLETED", conclusion: result)
    }

    func testSeparateSkippedRunPreservesTheRunThatTestedTheCommit() {
        let first = [run(1, 101, "core", "FAILURE"), run(2, 101, "test (selected)", "SUCCESS")]
        let empty = [run(3, 102, "core", "SKIPPED"), run(4, 102, "test (selected)", "SKIPPED")]
        let tests = ProductEvidence.tests(.init(runs: empty + first))
        XCTAssertEqual(tests.filter { $0.run == 101 }.map(\.result), [.failed, .passed])
        XCTAssertEqual(tests.filter { $0.run == 102 }.map(\.result), [.skipped, .skipped])
        let retry = run(5, 101, "core", "SUCCESS")
        let updated = ProductEvidence.tests(.init(runs: first + empty + [retry]))
        XCTAssertEqual(updated.filter { $0.name == "Tests / core" }.map(\.result), [.passed])
        let mixed = ProductEvidence.tests(.init(runs: first + [empty[0], run(4, 102, "test (selected)", "SUCCESS")]))
        XCTAssertEqual(mixed.map(\.result), [.skipped, .passed])
    }

    func testOnlyLatestAttemptOfTheSameRunForTheCurrentHeadCanAppear() {
        let url = Self.url(7)
        var news = ProductEvidence.News()
        for (result, expected) in [(nil, ProductTask.TestRun.Result.pending), ("SKIPPED", .skipped), ("CANCELLED", .cancelled),
                                   ("NEUTRAL", .neutral), ("FAILURE", .failed), ("SUCCESS", .passed)] {
            let runs = ProductEvidence.tests(.init(runs: [run(2, 101, "core", result), run(1, 101, "core", "FAILURE")]))
            news.tested[url] = ("old", runs)
            XCTAssertEqual(news.tests(url, "old")?.map(\.result), [expected])
            XCTAssertEqual(runs.first?.run, 101)
            XCTAssertNil(news.tests(url, "new"))
        }
    }

    func testOnlyAReadCanReportNoCI() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let store = try XCTUnwrap(ProductRegister.Store(spaceID: shell.activeProfileID))
            let id = try checked(store, at: Date())
            let head = String(repeating: "a", count: 40)
            try store.update { try $0.settle(id, [.init(number: 7, url: Self.url(7), state: .merged, head: head)], at: Date()) }
            shell.sideEffects.appIsActive = { true }
            shell.productCheck = { _, _ in nil }
            shell.showProductRegister()
            let view = try XCTUnwrap(shell.productRegister)
            @MainActor func shows(_ word: String) -> Bool {
                UIFlowHarness.button(titled: "aaaaaaaa  ·  \(word)", in: view.inspector) != nil
            }
            harness.waitUntil("Product has no answer") { view.lookUps.next < .distantFuture && shows("CI not read yet") }
            shell.productCheck = { _, _ in [] }
            view.lookUpPullRequests(at: view.lookUps.next)
            harness.waitUntil("the empty answer is shown") { shows("No CI reported") }
            XCTAssertNotNil(try store.load().item(id)?.checkDates[Self.url(7)])
        }
    }

    func testClosedTasksFromOlderJournalsKeepTheNoCILabel() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let store = try XCTUnwrap(ProductRegister.Store(spaceID: shell.activeProfileID))
            let id = try checked(store, at: Date())
            let head = String(repeating: "a", count: 40)
            try store.update {
                try $0.settle(id, [.init(number: 7, url: Self.url(7), state: .merged, head: head, tests: [])], at: Date())
                try $0.record(.dropped(why: "Superseded"), on: id, at: Date())
            }
            shell.productCheck = { _, _ in
                XCTFail("Closed tasks are not polled")
                return nil
            }
            shell.showProductRegister()
            let view = try XCTUnwrap(shell.productRegister)
            harness.waitUntil("closed task shown") {
                view.lookUps.next < .distantFuture && UIFlowHarness.button(titled: "aaaaaaaa  ·  No CI reported", in: view.inspector) != nil
            }
        }
    }

    func testAnHourInFrontWithNoCI() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let store = try XCTUnwrap(ProductRegister.Store(spaceID: shell.activeProfileID))
            let start = Date(), id = UUID()
            try store.update { register in
                try register.add(.init(title: "Offline"), id: id, at: start)
                try register.started(.init(id: "mac", title: "Mac"), on: id, at: start)
                for n in 1...120 {
                    let head = String(format: "%040x", n)
                    try register.settle(id, [.init(number: n, url: Self.url(n), state: .merged,
                                                   mergedAt: start, head: head, tests: [])], at: start)
                }
            }
            let github = GitHubStandIn()
            shell.sideEffects.appIsActive = { true }
            shell.productLookup = { _ in
                XCTFail("Already merged")
                return .success(nil)
            }
            shell.productCheck = { url, _ in
                _ = github.answer(url)
                return []
            }
            shell.nextProductRead = start
            for minute in 0..<60 {
                shell.refreshProductEvidence(at: start.addingTimeInterval(Double(minute) * 60))
                harness.waitUntil("Product read completed") { shell.productReads.isEmpty }
            }
            XCTAssertEqual(Set(github.asked).count, 120)
            XCTAssertEqual(github.asked.count, 360)
            shell.refreshProductEvidence(at: start.addingTimeInterval(3600))
            harness.waitUntil("Product read completed") { shell.productReads.isEmpty }
            XCTAssertEqual(github.asked.count, 360)
        }
    }

    func testAStaleSessionCannotRestartChecksOrHideAMergedHead() throws {
        let id = UUID(), start = Date(), head = String(repeating: "a", count: 40)
        var register = ProductRegister()
        try register.add(.init(title: "Replies"), id: id, at: start)
        try register.started(.init(id: "mac", title: "Mac"), on: id, at: start)
        try register.settle(id, [.init(number: 7, url: Self.url(7), state: .merged, head: head)], at: start)
        var task = try XCTUnwrap(register.item(id))
        var stale = info(7, .open)
        stale.headRefOid = head
        let date = start.addingTimeInterval(3600)
        for session in [stale, info(7, .merged)] {
            let snapshot = ProductEvidence(live: ["mac": session], past: [:])
            let news = snapshot.read([task], at: date, lookup: { _ in .success(nil) }, check: { _, _ in [] })
            XCTAssertEqual(news.tests(Self.url(7), head) != nil, task.checkDates.isEmpty)
            task.settle(snapshot.pulls(task, changelog: nil, news: news), at: date)
            XCTAssertEqual(task.checkDates[Self.url(7)], date)
        }
    }

    func testMergedCommitStopsPollingTerminalChecksWithoutInventingSuccess() throws {
        let id = UUID(), now = Date(), head = String(repeating: "a", count: 40)
        var register = ProductRegister()
        try register.add(.init(title: "Replies", criteria: ["Visible"]), id: id, at: now)
        try register.started(.init(id: "mac", title: "Mac"), on: id, at: now)
        var merged = info(7, .merged)
        merged.headRefOid = head
        let live = ProductEvidence(live: ["mac": merged], past: [:])
        let archived = ProductEvidence(live: [:], past: ["mac": [.init(number: 7, url: Self.url(7), state: "MERGED")]])
        for (result, word, refresh) in [(ProductTask.TestRun.Result.pending, "CI pending", true), (.failed, "Fix CI", true),
                                        (.cancelled, "CI cancelled", true), (.skipped, "To verify", false), (.neutral, "To verify", false)] {
            try register.settle(id, [.init(merged, build: 202612160100, tests: [.init("Tests", result)])], at: now)
            let task = try XCTUnwrap(register.item(id))
            XCTAssertEqual(task.reading(.init()).word, word)
            XCTAssertFalse(task.isProven)
            XCTAssertEqual(task.pullRequests.first?.tests.map(\.result), [result])
            for snapshot in [live, archived] {
                let news = snapshot.read([task], at: now, lookup: { _ in
                    XCTFail("Already merged")
                    return .success(nil)
                }, check: { _, _ in [] })
                XCTAssertEqual(news.tests(Self.url(7), head) != nil, refresh)
            }
        }
    }

    func testUndoOnlyRemovesPullsExclusiveToTheAddedSessions() throws {
        let id = UUID(), now = Date()
        var register = ProductRegister()
        try register.add(.init(title: "History", criteria: ["Visible"]), id: id, at: now)
        try register.started(.init(id: "mac", title: "Mac"), on: id, at: now)
        try register.settle(id, [.init(info(7, .merged))], at: now)
        try register.record(.checked(criterion: "Visible", passed: true, seen: .init(note: "On #7")), on: id, at: now)
        try register.associate([.init(id: "web", title: "Web")], on: id, by: .lead, at: now)
        let web = "https://github.com/o/web/pull/8"
        let snapshot = ProductEvidence(live: ["mac": info(8, .merged, mergedAt: now.timeIntervalSince1970 + 1)],
                                       past: ["web": [.init(number: 8, url: web, state: "MERGED")]])
        let news = ProductEvidence.News(found: [web: .init(number: 8, state: .merged, url: web, head: String(repeating: "b", count: 40))])
        let reads = snapshot.pulls(try XCTUnwrap(register.item(id)), changelog: nil, news: news)
        let later = now.addingTimeInterval(2)
        for macChanged in [false, true] {
            var current = register
            try current.settle(id, reads.filter { macChanged || $0.url == web }, at: later)
            current = try JSONDecoder().decode(ProductRegister.self, from: JSONEncoder().encode(current))
            try current.undoLinks(on: id, at: later)
            let task = try XCTUnwrap(current.item(id))
            XCTAssertEqual(task.sessions.map(\.id), ["mac"])
            XCTAssertEqual(task.pullRequests.map(\.url), macChanged ? [Self.url(7), Self.url(8)] : [Self.url(7)])
            XCTAssertEqual(task.isProven, !macChanged)
            XCTAssertEqual(try JSONDecoder().decode(ProductRegister.self, from: JSONEncoder().encode(current)), current)
        }

        try register.settle(id, reads.filter { $0.url == web }, at: later)
        let shared = ProductEvidence(live: [:], past: ["mac": [.init(number: 8, url: web, state: "MERGED")]])
        let updates = shared.pulls(try XCTUnwrap(register.item(id)), changelog: nil)
        try register.settle(id, updates, at: later)
        try register.undoLinks(on: id, at: later)
        let kept = try XCTUnwrap(register.item(id))
        XCTAssertEqual(kept.pullRequests.map(\.url), [Self.url(7), web])
        XCTAssertNil(kept.pullRequests.last?.mergedAt)
        XCTAssertFalse(kept.isProven)
    }

    func testADeliveryWaitsForTheMergeAndAPersonConfirmsWhatChangedUnderTheForm() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let gitHub = GitHubStandIn()
            shell.productLookup = gitHub.answer
            let store = try XCTUnwrap(ProductRegister.Store(spaceID: shell.activeProfileID))
            let date = Date(timeIntervalSinceNow: -600)
            let id = try checked(store, at: date)
            shell.showProductRegister()
            let view = try XCTUnwrap(shell.productRegister)
            @MainActor func action(_ title: String) -> NSButton? {
                UIFlowHarness.descendant(of: view.content, as: NSButton.self) { $0.title == title }
            }
            XCTAssertNotNil(action("Deliver…"), "nothing asks for the merge yet")
            view.edit(view.selected)
            try answer(harness, "Save") { root in
                let wait = UIFlowHarness.descendant(of: root, as: NSPopUpButton.self) { $0.accessibilityLabel() == "Delivery requires" }
                XCTAssertEqual(wait?.itemTitles, ["No extra check", "The merge"], "no nightly comes from this repository")
                try XCTUnwrap(wait).selectItem(withTitle: "The merge")
            }
            XCTAssertEqual(view.selected?.brief.fact, .merged)

            @MainActor func fill(_ root: NSView) throws {
                try XCTUnwrap(UIFlowHarness.descendant(of: root, as: NSPopUpButton.self)).selectItem(withTitle: "Passed")
                try XCTUnwrap(UIFlowHarness.descendant(of: root, as: NSTextView.self) { $0.isEditable }).string = "On two Macs"
            }
            view.verify(try XCTUnwrap(view.selected))
            harness.waitUntil("the sheet opens") { harness.window.attachedSheet != nil }
            try store.update { try $0.settle(id, [.init(number: 8, url: Self.url(8), state: .open)], at: Date()) }
            view.accept(try store.load())
            try answer(harness, "Record", closes: false, fill)
            XCTAssertNil(view.selected?.check, "it speaks for what it says, not for what moved since")
            let told = try XCTUnwrap(harness.window.attachedSheet?.contentView)
            XCTAssertNotNil(UIFlowHarness.descendant(of: told, as: NSTextField.self) { $0.stringValue.contains("Nirux read #8: open") })
            try answer(harness, "Record", fill)
            XCTAssertEqual(view.selected?.check?.passed, true)

            XCTAssertEqual(action("Waiting…")?.isEnabled, false)
            XCTAssertTrue(shows("Its pull requests are merged", in: view))
            view.verify(try XCTUnwrap(view.selected))
            XCTAssertNil(harness.window.attachedSheet)
            try store.update { register in
                let merged = [7, 8].map { Evidence.PullRequest(number: $0, url: Self.url($0), state: .merged, mergedAt: date) }
                try register.settle(id, merged + [.init(number: 9, url: Self.url(9), state: .closed)], at: Date())
            }
            view.show(try store.load(), selecting: id)
            try XCTUnwrap(action("Deliver…")).performClick(nil)
            try answer(harness, "Mark delivered") { root in
                try XCTUnwrap(UIFlowHarness.descendant(of: root, as: NSTextField.self) { $0.isEditable }).stringValue = "1.1"
            }
            XCTAssertEqual(view.selected?.delivery?.version, "1.1")
        }
    }

    func testAnUnreadProcessTableLeavesTheAgentsAsLastRead() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let workspace = try XCTUnwrap(shell.activeWorkspace)
            harness.waitForShells(of: [workspace])
            let column = try XCTUnwrap(workspace.columns.first)
            let pty = try XCTUnwrap(column.pty), pid = try XCTUnwrap(pty.shellPID)
            let table = ProcessSnapshot(entries: [.init(
                pid: pid, parentPID: 1, processGroupID: pid, terminalForegroundProcessGroupID: pid, name: "claude", startedAt: 1,
                arguments: ["claude"]
            )])
            let store = try XCTUnwrap(ProductRegister.Store(spaceID: shell.activeProfileID))
            let id = UUID()
            try store.update { try $0.add(.init(title: "Pair two Macs"), id: id, at: Date()) }
            try shell.recordProductStart(workspace.id, title: workspace.title, task: id, in: shell.activeProfileID)
            shell.showProductRegister()
            let view = try XCTUnwrap(shell.productRegister)
            _ = pty.applyAgentHook(AgentHookEvent(
                kind: .claude, name: .userPromptSubmit, agentUUID: column.agentUUID, sessionID: "pairing",
                emitterProcess: pty.foregroundProcess(snapshot: table)?.instance, timestamp: Date().timeIntervalSince1970
            ), isUserFocused: false)
            view.refreshSessions(snapshot: table)
            let read = try XCTUnwrap(view.sessions[workspace.id]?.standing)
            XCTAssertEqual(read.state, .working)
            view.refreshSessions(snapshot: ProcessSnapshot(entries: []))
            XCTAssertEqual(view.sessions[workspace.id]?.standing, read)
        }
    }
}
