import AppKit
import XCTest
@testable import Nirux

/// The queue's next Start's list, and what the confirmation sheet reads.
/// What the Board says of the queue is in `BoardStagesFactsTests`.
final class MergeQueueBoardTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nirux-merge-queue-board-\(UUID().uuidString)")
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        MergeQueueController.waitForFiles()
        if let root { try? FileManager.default.removeItem(at: root) }
        super.tearDown()
    }

    // MARK: - The next Start's list

    @MainActor
    private func controller(
        _ client: any MergeQueueGitHub = FakeQueueClient(isDryRun: true), repository: GitHubRepository = MQ.widgets
    ) -> MergeQueueController {
        let controller = MergeQueueController(
            projectID: "project", repository: repository, client: client,
            local: MergeQueueLocalAccess(folders: { [] }, busyAgents: { _, _ in [] }, reviewTasks: { [] }),
            stateDirectory: root.appendingPathComponent("state"), lockFolder: root.appendingPathComponent("locks"),
            gate: { _ in nil }
        )
        controller.beginActivity = { NSObject() }
        controller.endActivity = { _ in }
        return controller
    }

    @MainActor
    func testTheListKeepsNumberOrderUntilTheUserReordersIt() {
        let queue = controller()
        let widgets = MQ.widgets
        var changes = 0
        queue.onChange = { changes += 1 }

        queue.addToSelection(12, repository: widgets)
        queue.addToSelection(7, repository: widgets)
        queue.addToSelection(7, repository: widgets)
        XCTAssertEqual(queue.selection(for: widgets), [7, 12], "oldest first by default")
        queue.removeFromSelection(12)
        XCTAssertEqual(queue.selection(for: widgets), [7])
        XCTAssertEqual(changes, 3)

        queue.addToSelection(3, repository: widgets)
        XCTAssertNil(queue.start(settings: MQ.settings(), entries: [MQ.entry(7, head: MQ.sha("a"))], pass: .yes))
        XCTAssertEqual(queue.selection(for: widgets), [7], "the confirmed list: what the sheet left out leaves it")
        queue.addToSelection(9, repository: widgets)
        queue.pruneSelection(keepingOpen: [])
        queue.clearSelection()
        XCTAssertEqual(queue.selection(for: widgets), [7], "nothing joins a running queue")
        queue.stop()

        XCTAssertNil(queue.start(settings: MQ.settings(), entries: [
            MQ.entry(9, head: MQ.sha("b")), MQ.entry(7, head: MQ.sha("a"))
        ], pass: .yes))
        queue.stop()
        queue.addToSelection(8, repository: widgets)
        XCTAssertEqual(queue.selection(for: widgets), [9, 7, 8], "after the user's order, additions go at the end")

        queue.removeFromSelection(9)
        queue.addToSelection(5, repository: widgets)
        XCTAssertEqual(queue.selection(for: widgets), [7, 8, 5], "a removal keeps the user's order")
        [7, 8, 5].forEach(queue.removeFromSelection)
        queue.addToSelection(5, repository: widgets)
        queue.addToSelection(2, repository: widgets)
        XCTAssertEqual(queue.selection(for: widgets), [2, 5], "an emptied list starts over by number")
    }

    @MainActor
    func testATrainThatRunsTakesPullRequestsForTheTrainAfterItAndKeepsItsOwn() {
        let queue = controller()
        let widgets = MQ.widgets
        XCTAssertNil(queue.start(settings: MQ.settings(), entries: [MQ.entry(7, head: MQ.sha("a"))], cadence: .train, pass: .yes))
        XCTAssertTrue(queue.takesAdditions)
        queue.addToSelection(9, repository: widgets)
        queue.addToSelection(3, repository: widgets)
        XCTAssertEqual(queue.additions, [3, 9])
        queue.removeFromSelection(7)
        queue.removeFromSelection(3)
        XCTAssertEqual(queue.selection(for: widgets), [7, 9], "the queue’s own stay in the list")

        XCTAssertEqual(queue.add(settings: MQ.settings(), entries: [MQ.entry(7, head: MQ.sha("a"))], pass: .yes),
                       .invalidEntry("#7 is already in this queue."))
        XCTAssertEqual(queue.add(settings: MQ.settings(postMergeWorkflow: nil), entries: [MQ.entry(9, head: MQ.sha("b"))], pass: .yes),
                       .invalidSettings(["Board Settings changed since this queue started: add these once it ends."]))
        XCTAssertEqual(queue.engine?.entries.map(\.number), [7])
        XCTAssertNil(queue.add(settings: MQ.settings(), entries: [MQ.entry(11, head: MQ.sha("c")), MQ.entry(9, head: MQ.sha("b"))], pass: .yes))
        XCTAssertEqual(queue.engine?.entries.map(\.number), [7, 11, 9])
        XCTAssertEqual(queue.selection(for: widgets), [7, 11, 9], "as confirmed")
        XCTAssertEqual(queue.additions, [])
        queue.clearSelection()
        XCTAssertEqual(queue.selection(for: widgets), [7, 11, 9])

        queue.stop()
        XCTAssertFalse(queue.takesAdditions)
        XCTAssertEqual(queue.add(settings: MQ.settings(), entries: [MQ.entry(13, head: MQ.sha("d"))], pass: .yes),
                       .invalidEntry("The train ended before these were added: Cancel, then start a queue with them."))
    }

    @MainActor
    func testPruningAndClearingNotifyOnceAndResetOrderOnlyWhenEmpty() {
        let queue = controller()
        queue.proposeSelection([12, 7, 9], repository: MQ.widgets)
        var changes = 0
        queue.onChange = { changes += 1 }
        queue.pruneSelection(keepingOpen: [12, 9])
        queue.pruneSelection(keepingOpen: [12, 9])
        XCTAssertEqual(queue.selection, [12, 9])
        XCTAssertEqual(changes, 1)
        queue.addToSelection(3, repository: MQ.widgets)
        XCTAssertEqual(queue.selection, [12, 9, 3])
        queue.clearSelection()
        queue.clearSelection()
        XCTAssertEqual(changes, 3)
        XCTAssertTrue(queue.selection.isEmpty)

        queue.addToSelection(9, repository: MQ.widgets)
        queue.addToSelection(3, repository: MQ.widgets)
        XCTAssertEqual(queue.selection, [3, 9])
        queue.proposeSelection([9, 3], repository: MQ.widgets)
        queue.pruneSelection(keepingOpen: [])
        queue.addToSelection(9, repository: MQ.widgets)
        queue.addToSelection(3, repository: MQ.widgets)
        XCTAssertEqual(queue.selection, [3, 9])
    }

    func testTheListIsTheLeadsAsLongAsTheUserChangesNothingOfIt() {
        // The user's train of #7; what the Lead adds waits behind it.
        var list = MergeQueue.NextList()
        list.set([7], by: .user)
        list.add(9, by: .lead)
        list.add(3, by: .lead)
        XCTAssertEqual(list.numbers, [3, 7, 9])
        var reordered = list
        // Its sheet, confirmed as it was, or in another order.
        list.append([3, 9], by: .user)
        reordered.append([9, 3], by: .user)
        XCTAssertFalse(list.isLeads, "#7 is the user's")
        for number in [7, 3] { list.remove { $0 == number } }
        reordered.remove { $0 == 7 }
        XCTAssertTrue(list.isLeads, "what GitHub merged or closed changes no owner")
        XCTAssertFalse(reordered.isLeads)

        list.append([11], by: .lead)
        XCTAssertTrue(list.isLeads)
        let before = list
        list.add(8, by: .user)
        list.remove { $0 == 8 }
        XCTAssertEqual(list.numbers, before.numbers)
        XCTAssertNotEqual(list, before, "the same numbers, the user's now")

        list.append([9, 4], by: .lead)
        list.remove { $0 == 11 }
        XCTAssertFalse(list.isLeads, "#9 stays the user's, whoever confirms it")
        list.set(list.numbers, by: .lead)
        XCTAssertTrue(list.isLeads, "the user's own list, which they had the Lead start")
        list.set([4], by: .user)
        XCTAssertTrue(list.isLeads, "the Lead's proposal, started without what the sheet left out")
        list.set([4, 6], by: .user)
        XCTAssertFalse(list.isLeads)
        list.remove { _ in true }
        XCTAssertTrue(list.isLeads, "an empty list is anyone's")
    }

    @MainActor
    func testTheListBelongsToItsRepository() {
        let queue = controller()
        queue.addToSelection(7, repository: MQ.widgets)
        XCTAssertEqual(queue.selection(for: GitHubRepository(owner: "ACME", name: "Widgets")), [7], "GitHub ignores case")
        let gadgets = GitHubRepository(owner: "acme", name: "gadgets")
        XCTAssertEqual(queue.selection(for: gadgets), [], "#7 of widgets isn’t #7 of gadgets")
        XCTAssertEqual(queue.selection(for: nil), [])
        queue.addToSelection(3, repository: gadgets)
        XCTAssertEqual(queue.selection(for: gadgets), [], "a queue never mixes repositories")
        XCTAssertEqual(queue.selection(for: MQ.widgets), [7])
    }

    @MainActor
    private func saveStoppedQueue(for controller: MergeQueueController, order: [Int], leads: [Int]? = nil) throws {
        let conflict = MergeQueue.StopReason(kind: .conflict, message: "#4 conflicts with main.")
        var engine = MergeQueue.Engine(settings: MQ.settings(), entries: order.map { MQ.entry($0, head: MQ.sha("a")) })
        _ = engine.handle(.start, now: 0)
        var saved = MergeQueue.SavedQueue(engine: engine, leads: leads, dryRun: true, savedAt: Date())
        saved.repository = controller.queueRepository.ownerAndName
        saved.status = .stopped
        saved.stopReason = conflict
        saved.entries[0].step = .done
        saved.entries[1].step = .stopped(conflict)
        saved.save(to: try XCTUnwrap(controller.files?.state))
    }

    @MainActor
    func testARelaunchProposesWhatTheLastQueueDidNotMergeInItsOrder() throws {
        try saveStoppedQueue(for: controller(), order: [1, 9, 5])

        let relaunched = controller()
        XCTAssertEqual(relaunched.selection(for: MQ.widgets), [9, 5], "for the saved queue’s repository")
        relaunched.addToSelection(8, repository: MQ.widgets)
        XCTAssertEqual(relaunched.selection(for: MQ.widgets), [9, 5, 8], "the user's order survives the relaunch")
        XCTAssertEqual(relaunched.selection(for: GitHubRepository(owner: "acme", name: "gadgets")), [])
    }

    @MainActor
    func testARelaunchProposesTheLeadsListOnlyWhenTheSavedQueueSaysAllOfItIs() throws {
        for (leads, isLeads) in [(nil, false), ([9], false), ([5, 9], true)] as [([Int]?, Bool)] {
            try saveStoppedQueue(for: controller(), order: [1, 9, 5], leads: leads)
            XCTAssertEqual(controller().selection, [9, 5])
            XCTAssertEqual(controller().nextList.isLeads, isLeads, String(describing: leads))
        }
    }

    /// Nirux died while the train merged: its pull request may still be open.
    func testATrainLeftOnGitHubThatNoResumeTakesUpLeavesTheListToTheUser() {
        let engine = MergeQueue.Engine(settings: MQ.settings(), entries: [MQ.entry(9, head: MQ.sha("a"))], cadence: .train)
        var saved = MergeQueue.SavedQueue(engine: engine, leads: [9], dryRun: false, savedAt: Date())
        saved.status = .stopped
        saved.stopReason = MergeQueue.StopReason(kind: .interrupted, message: "Nirux quit.")
        for (step, isLeads) in [(.waitingForChecks, true), (.merging, false)] as [(MergeQueue.Train.Step, Bool)] {
            saved.train = MergeQueue.Train(branch: "nirux-train/left", base: MQ.sha("0"), head: MQ.sha("9"),
                                           parts: [.init(number: 9, commit: MQ.sha("9"))], number: 900,
                                           commits: [MQ.sha("9"), MQ.sha("a")], step: step)
            XCTAssertEqual(MergeQueue.NextList(leftBy: saved).isLeads, isLeads, "\(step)")
        }
    }

    @MainActor
    func testTheUsersChangeInOneRepositoryLeavesTheOthersListToTheLead() throws {
        let gadgets = GitHubRepository(owner: "acme", name: "gadgets")
        for repository in [MQ.widgets, gadgets] {
            try saveStoppedQueue(for: controller(repository: repository), order: [1, 9, 5], leads: [5, 9])
        }
        controller().removeFromSelection(5)
        MergeQueueController.waitForFiles()
        XCTAssertFalse(controller().nextList.isLeads)
        XCTAssertTrue(controller(repository: gadgets).nextList.isLeads)
    }

    /// Nirux waited for a call GitHub never answered, then stopped the queue for good.
    @MainActor
    func testAQuitLeavesTheListAsItWasUnlessItGivesUpOnTheQueue() {
        let queue = controller()
        XCTAssertNil(queue.start(settings: MQ.settings(), entries: [MQ.entry(7, head: MQ.sha("a"))], cadence: .standard, by: .lead, pass: .rights([.leadStartsQueue])))
        queue.stop(quitting: true)
        MergeQueueController.waitForFiles()
        XCTAssertEqual(controller().selection, [7])
        XCTAssertTrue(controller().nextList.isLeads)
        queue.stop()
        MergeQueueController.waitForFiles()
        XCTAssertFalse(controller().nextList.isLeads)
    }

    @MainActor
    func testTheListDoesNotChangeWhileAnotherNiruxRunsTheQueue() throws {
        let lockFolder = root.appendingPathComponent("locks")
        let live = MergeQueueController(
            projectID: "project", repository: MQ.widgets, client: FakeQueueClient(),
            local: MergeQueueLocalAccess(folders: { [] }, busyAgents: { _, _ in [] }, reviewTasks: { [] }),
            stateDirectory: root.appendingPathComponent("state"), lockFolder: lockFolder,
            gate: { _ in nil }
        )
        var engine = MergeQueue.Engine(settings: MQ.settings(), entries: [MQ.entry(4, head: MQ.sha("a"))])
        _ = engine.handle(.start, now: 0)
        MergeQueue.SavedQueue(engine: engine, dryRun: false, savedAt: Date()).save(to: try XCTUnwrap(live.files?.state))
        // Another Nirux holds the repository's lock: its queue runs.
        let lock = try XCTUnwrap(MergeQueueLock.acquire(repository: MQ.widgets, folder: lockFolder))
        defer { lock.release() }

        live.addToSelection(5, repository: MQ.widgets)
        live.reloadSaved()
        XCTAssertTrue(live.runsElsewhere)
        live.addToSelection(7, repository: MQ.widgets)
        live.pruneSelection(keepingOpen: [])
        live.clearSelection()
        XCTAssertEqual(live.selection(for: MQ.widgets), [5])
    }

    @MainActor
    func testTheLocalChecksKeepTheFoldersTheProjectHadAtStart() throws {
        let folders = FolderList(["/tmp/app", "/tmp/app.feat-4"])
        final class Inspected: @unchecked Sendable {
            private let lock = NSLock()
            private var recorded: [[String]] = []
            func append(_ folders: [String]) { lock.withLock { recorded.append(folders) } }
            var first: [String]? { lock.withLock { recorded.first } }
        }
        let inspected = Inspected()
        let queue = controller(FakeQueueClient(world: {
            var world = MQ.World()
            world.pullRequests[4] = MQ.pullRequest(4, head: MQ.sha("a"))
            world.checks[MQ.sha("a")] = MQ.checks(MQ.checkRun(id: 1, status: "IN_PROGRESS", conclusion: nil))
            return world
        }(), isDryRun: true))
        queue.local.folders = { folders.value }
        queue.local.inspect = { folders, _, _, _, _ in
            inspected.append(folders)
            return .success(MergeQueue.LocalInspection())
        }
        XCTAssertNil(queue.start(settings: MQ.settings(), entries: [MQ.entry(4, head: MQ.sha("a"))], pass: .yes))
        // The space deleted, or its last workspace closed, mid-queue.
        folders.value = ["/tmp/other"]
        let deadline = Date().addingTimeInterval(10)
        while inspected.first == nil, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        queue.stop()
        XCTAssertEqual(inspected.first, ["/tmp/app", "/tmp/app.feat-4", "/tmp/other"])
    }

    // MARK: - What the sheet reads

    @MainActor
    func testTheSheetReadsEachPullRequestAndSkipsWhatALeftOutOneNeeds() throws {
        var world = MQ.World()
        world.pullRequests[1] = MQ.pullRequest(1, head: MQ.sha("a"))
        world.pullRequests[2] = MQ.pullRequest(2, head: MQ.sha("b"), isDraft: true)
        world.behind[MQ.sha("a")] = 2
        let client = FakeQueueClient(world: world, isDryRun: true)
        let queue = controller(client)
        var busyAsked: [[String]] = []
        queue.local.busyAgents = { worktrees, _ in
            busyAsked.append(worktrees)
            XCTAssertTrue(Thread.isMainThread)
            return []
        }
        // Its task, on its branch, recorded a code review on an earlier branch; another task, elsewhere now, records one later.
        var tasks = [
            MergeQueue.ReviewTask(branch: "feat/1", runs: [.codeReview: ReviewRun(head: MQ.sha("e"), at: 1, branch: "feat/earlier")]),
            MergeQueue.ReviewTask(branch: "main", runs: [:])
        ]
        queue.local.reviewTasks = {
            XCTAssertTrue(Thread.isMainThread)
            return tasks
        }
        queue.local.inspect = { _, branch, _, _, _ in
            .success(MergeQueue.LocalInspection(
                worktrees: [MergeQueue.LocalWorktree(path: "/tmp/\(branch)", problem: nil)], allWorktreePaths: []
            ))
        }

        let reading = ReadingBox()
        queue.readConfirmation(settings: MQ.settings(), numbers: [2, 1]) { reading.value = $0 }
        let deadline = Date().addingTimeInterval(10)
        while reading.value == nil, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }

        let read = try XCTUnwrap(reading.value)
        XCTAssertTrue(read.isDryRun)
        XCTAssertEqual(read.candidates.map(\.number), [2, 1], "in the list's order")
        XCTAssertEqual(busyAsked, [["/tmp/feat/1"]])
        let confirmation = MergeQueue.confirmation(read)
        XCTAssertEqual(confirmation.entries.map(\.number), [1])
        XCTAssertEqual(confirmation.excluded.map(\.reason), ["It is a draft."])
        XCTAssertEqual(confirmation.items.first?.notes, ["Behind main by 2 commits."])
        XCTAssertEqual(confirmation.items.first?.warnings(in: .standard), ["No code review yet: Nirux saw none run on its branch."])
        // One recorded on its branch counts, whichever task ran it.
        tasks[1] = MergeQueue.ReviewTask(branch: "main", runs: [.codeReview: ReviewRun(head: MQ.sha("a"), at: 2, branch: "feat/1")])
        let again = ReadingBox()
        queue.readConfirmation(settings: MQ.settings(), numbers: [1]) { again.value = $0 }
        let until = Date().addingTimeInterval(10)
        while again.value == nil, Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertEqual(MergeQueue.confirmation(try XCTUnwrap(again.value)).items.first?.warnings(in: .standard), [])
        let reads = client.reads
        XCTAssertEqual(Array(reads.prefix(4)), [.auth, .rateLimit, .baseMergeQueue, .baseRuns], "the queue's own reads first")
        XCTAssertFalse(reads.contains(.checks(MQ.sha("b"))), "a draft is left out: its checks aren’t read")
        XCTAssertTrue(reads.contains(.checks(MQ.sha("a"))))
        XCTAssertTrue(reads.contains(.pullRequestDetails(2)), "its title, for the list of those left out")
        XCTAssertEqual(client.mutations, [], "reading changes nothing")
    }

    @MainActor
    func testASignedOutGhStopsTheSheetBeforeAnyPullRequestIsRead() {
        final class SignedOut: MergeQueueGitHub, @unchecked Sendable {
            var isDryRun: Bool { false }
            private let lock = NSLock()
            private var recorded: [MergeQueue.Read] = []
            var reads: [MergeQueue.Read] { lock.withLock { recorded } }
            func read(_ read: MergeQueue.Read, settings: BoardConfig.QueueSettings)
                -> Result<MergeQueue.ReadResult, GitHub.CLI.Failure> {
                lock.withLock { recorded.append(read) }
                return .failure(.notSignedIn("You are not logged into any GitHub hosts."))
            }
            func mutate(_ mutation: MergeQueue.Mutation, settings: BoardConfig.QueueSettings) -> MergeQueue.MutationResult {
                XCTFail("no mutation")
                return .refused(status: nil, message: "")
            }
            func commandLine(_ mutation: MergeQueue.Mutation, settings: BoardConfig.QueueSettings) -> String { "" }
        }
        let client = SignedOut()
        let fetch = MergeQueueController.fetchConfirmation(
            settings: MQ.settings(), numbers: [1, 2], isDryRun: false, client: client, folders: [],
            inspect: { _, _, _, _, _ in XCTFail("no local read"); return .success(MergeQueue.LocalInspection()) }
        )
        XCTAssertEqual(client.reads, [.auth])
        XCTAssertEqual(fetch.reading.candidates, [])
        XCTAssertEqual(MergeQueue.confirmation(fetch.reading).refusals, [
            "gh isn’t signed in to github.com (You are not logged into any GitHub hosts.): run gh auth login in a terminal, "
                + "then Start again."
        ])
    }

    func testTheSheetRefusesWhenASetupReadAnswersSomethingElse() {
        final class Confused: MergeQueueGitHub, @unchecked Sendable {
            var isDryRun: Bool { true }
            func read(_ read: MergeQueue.Read, settings: BoardConfig.QueueSettings)
                -> Result<MergeQueue.ReadResult, GitHub.CLI.Failure> { .success(.signedIn) }
            func mutate(_ mutation: MergeQueue.Mutation, settings: BoardConfig.QueueSettings) -> MergeQueue.MutationResult {
                .refused(status: nil, message: "")
            }
            func commandLine(_ mutation: MergeQueue.Mutation, settings: BoardConfig.QueueSettings) -> String { "" }
        }
        let fetch = MergeQueueController.fetchConfirmation(
            settings: MQ.settings(), numbers: [1], isDryRun: true, client: Confused(), folders: [],
            inspect: { _, _, _, _, _ in .success(MergeQueue.LocalInspection()) }
        )
        XCTAssertEqual(fetch.reading.setupError, "GitHub’s answers were incomplete. Start again to retry.")
        XCTAssertFalse(MergeQueue.confirmation(fetch.reading).canStart, "no rate limit read is no rate limit checked")
    }

    /// The project's folders as a test changes them.
    @MainActor
    private final class FolderList {
        var value: [String]
        init(_ value: [String]) { self.value = value }
    }

    /// What a completion on the main actor hands back.
    @MainActor
    private final class ReadingBox {
        var value: MergeQueue.ConfirmationReading?
    }

    @MainActor
    func testAClosedSheetStopsItsReadsAndHearsNoAnswer() {
        let cancelled = MergeQueueReadCancellation()
        cancelled.cancel()
        let client = FakeQueueClient(isDryRun: true)
        _ = MergeQueueController.fetchConfirmation(
            settings: MQ.settings(), numbers: [1, 2], isDryRun: true, client: client, folders: [],
            inspect: { _, _, _, _, _ in .success(MergeQueue.LocalInspection()) }, cancellation: cancelled
        )
        XCTAssertEqual(client.reads, [], "nothing is read for a sheet already closed")

        var world = MQ.World()
        world.pullRequests[1] = MQ.pullRequest(1, head: MQ.sha("a"))
        let queue = controller(FakeQueueClient(world: world, isDryRun: true))
        let answered = ReadingBox()
        let reading = queue.readConfirmation(settings: MQ.settings(), numbers: [1]) { answered.value = $0 }
        reading.cancel()
        MergeQueueController.waitForFiles()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertNil(answered.value, "a closed sheet hears no answer")
    }

    // MARK: - The details read

    private static let base = "f7c2ef20ef5be796a5bd101820cf87a92b01eb7e"

    private func page(_ number: Int, head: String, count: Int, offset: Int, added: Int = 0,
                      base: String = MergeQueueBoardTests.base, tip: String = MergeQueueBoardTests.base) -> String {
        let end = min(offset + 100, count)
        let nodes = (offset..<end).map { index in
            let type = index < added ? "ADDED" : "MODIFIED"
            return #"{"path":"Sources/\#(number)/\#(index).swift","changeType":"\#(type)"}"#
        }
        return """
        {"data":{"repository":{"pullRequest":{"number":\(number),"title":"Change","headRefOid":"\(head)",
        "baseRefName":"main","baseRefOid":"\(base)","baseRef":{"target":{"oid":"\(tip)"}},"changedFiles":\(count),"files":{
        "pageInfo":{"hasNextPage":\(end < count),"endCursor":"cursor-\(end)"},"nodes":[\(nodes.joined(separator: ","))]}}}}}
        """
    }

    private func revision(_ number: Int, head: String, count: Int) -> String {
        """
        {"number":\(number),"headRefOid":"\(head)","baseRefName":"main","baseRefOid":"\(Self.base)","changedFiles":\(count)}
        """
    }

    private func readFiles(_ number: Int, gh: ScriptedGH, cadence: MergeQueue.Cadence = .train) throws -> MergeQueue.PullRequestDetails {
        let client = GitHubCLIQueueClient(gh: gh.run)
        let result = try client.read(.pullRequestDetails(number, cadence: cadence), settings: MQ.settings()).get()
        guard case .pullRequestDetails(let details) = result else { throw GitHub.CLI.Failure.unreadable("details") }
        return details
    }

    @MainActor
    func testLeadStartsAndAddsTheLargePullRequestsOnTheSameBase() throws {
        var world = MQ.World()
        world.mainTip = Self.base
        world.unscriptedComposition = .notFetched("offline")
        for (number, head, count, added) in [
            (1225, "9590346f21b89ab1ddc34936fb961b8b24fed6bc", 116, 15),
            (1227, "7ce1b17cb2627cf8b5b5dcb0ed8e25de5931a856", 129, 23),
            (1226, "282a8699aa81c25e14453800281399233936e67c", 136, 26)
        ] {
            let gh = ScriptedGH()
            for offset in [0, 100] {
                gh.answer(prefix: ["api", "graphql"], containing: offset == 0 ? "changedFiles" : "after=cursor-100",
                          stdout: page(number, head: head, count: count, offset: offset, added: added))
            }
            gh.answer(prefix: ["api", "--hostname", "github.com", "repos/acme/widgets/pulls/\(number)"],
                      stdout: revision(number, head: head, count: count))
            world.pullRequests[number] = MQ.pullRequest(number, head: head, diffBase: Self.base, baseTip: Self.base)
            world.details[number] = try readFiles(number, gh: gh)
            XCTAssertEqual(world.details[number]?.files.count, count)
            world.checks[head] = MQ.checks(MQ.checkRun(id: number))
        }
        let client = FakeQueueClient(world: world)
        let queue = controller(client)
        defer { queue.stop() }
        func reading(_ numbers: [Int]) -> MergeQueue.ConfirmationReading {
            var reading = MergeQueueController.fetchConfirmation(
                settings: MQ.settings(postMergeWorkflow: nil), numbers: numbers, cadence: .train, isDryRun: false, client: client, folders: [],
                inspect: { _, _, _, _, _ in .success(MergeQueue.LocalInspection()) }
            ).reading
            for index in reading.candidates.indices { reading.candidates[index].local = MergeQueue.LocalState() }
            return reading
        }
        let group = reading([1225, 1227, 1226])
        for cadence in [MergeQueue.Cadence.standard, .expressDisjoint, .batchPostMerge] {
            XCTAssertNotNil(group.leadStartRefusal(confirmation: MergeQueue.confirmation(group), numbers: [1225, 1227, 1226], cadence: cadence))
        }
        let blockers: [(inout MergeQueue.ConfirmationReading.Candidate) -> Void] = [
            { $0.details?.number = 1227 }, { $0.details?.head = MQ.sha("f") }, { $0.details?.diffBase = nil },
            { $0.details?.diffBase = MQ.sha("b") }, { $0.details?.changedFiles = 115 }, { $0.details?.allPathsKnown = false },
            { $0.pullRequest?.diffBase = nil },
            { $0.comparison = .some(.init(status: "ahead", aheadBy: 1, behindBy: 0, baseCommit: MQ.sha("b"))) },
            { $0.details?.movedFrom = [".github/workflows/old.yml"] }
        ]
        for block in blockers {
            var blocked = group
            block(&blocked.candidates[0])
            let sheet = MergeQueue.confirmation(blocked)
            XCTAssertTrue(sheet.canStart)
            XCTAssertNotNil(blocked.leadStartRefusal(confirmation: sheet, numbers: [1225, 1227, 1226], cadence: .train,
                                                     allowWithoutLocalReview: true))
        }
        XCTAssertNil(group.leadStartRefusal(confirmation: MergeQueue.confirmation(group), numbers: [1225, 1227, 1226], cadence: .train))
        XCTAssertNil(queue.startUnattended(reading([1225, 1227]), numbers: [1225, 1227], cadence: .train, pass: .rights([.leadStartsQueue])))
        var uncertain = reading([1226])
        uncertain.candidates[0].details?.allPathsKnown = false
        XCTAssertNotNil(queue.addUnattended(uncertain, numbers: [1226], pass: .yes))
        XCTAssertEqual(queue.engine?.entries.map(\.number), [1225, 1227])
        XCTAssertNil(queue.addUnattended(reading([1226]), numbers: [1226], pass: .rights([.leadStartsQueue])))
        XCTAssertEqual(queue.engine?.entries.map(\.number), [1225, 1227, 1226])
    }

    private static let advanced = "9b70830f46d988ac2d2a2e49545873e54a14435c"

    private func advancedReading(
        _ number: Int, head: String, count: Int, effective: Int, base: String = MergeQueueBoardTests.base,
        tip: String = MergeQueueBoardTests.advanced, secondTip: String? = nil, comparedTip: String? = nil, lastFile: String? = nil
    ) -> MergeQueue.ConfirmationReading {
        let gh = ScriptedGH()
        let rest = ["api", "--hostname", "github.com"]
        gh.answer(prefix: ["auth"], stdout: "")
        gh.answer(prefix: rest + ["rate_limit"], stdout: MergeQueueGitHubTests.rateLimit)
        gh.answer(prefix: rest, containing: "/rules/branches/", stdout: "[]")
        gh.answer(prefix: ["api", "graphql"], containing: "mergeQueue(branch", stdout: #"{"data":{"repository":{"mergeQueue":null}}}"#)
        gh.answer(prefix: ["api", "graphql"], containing: "checkSuites", stdout: MergeQueueGitHubTests.checks)
        let snapshot = MergeQueueFlowTests.GitHubWorld.pullRequestJSON(number, .init(head: head))
            .replacingOccurrences(of: #""baseRefName":"main""#, with:
                #""baseRefName":"main","baseRefOid":"\#(base)","baseRef":{"target":{"oid":"\#(tip)"}}"#)
        gh.answer(prefix: ["api", "graphql"], containing: "isInMergeQueue", stdout: snapshot)
        for offset in stride(from: 0, to: count, by: 100) {
            let current = offset == 0 ? tip : secondTip ?? tip
            let json = page(number, head: head, count: count, offset: offset, base: base, tip: current)
            gh.answer(prefix: ["api", "graphql"], containing: offset == 0 ? "changedFiles" : "after=cursor-\(offset)", stdout: json)
        }
        gh.answer(prefix: rest + ["repos/acme/widgets/pulls/\(number)"],
                  stdout: revision(number, head: head, count: count).replacingOccurrences(of: Self.base, with: base))
        let files = (0..<effective).map { index in
            if index == effective - 1, let lastFile { return lastFile }
            return #"{"filename":"Sources/\#(number)/\#(index).swift","status":"modified"}"#
        }
        gh.answer(prefix: rest + ["repos/acme/widgets/compare/main...\(head)"], stdout: """
        {"status":"diverged","ahead_by":2,"behind_by":6,"base_commit":"\(comparedTip ?? tip)",
         "head":"\(head)","merge_base":"d8c9ff5f76c6592be81ea00c23d655f273cfec94","files":[\(files.joined(separator: ","))]}
        """)
        var reading = MergeQueueController.fetchConfirmation(
            settings: MQ.settings(postMergeWorkflow: nil), numbers: [number], cadence: .train, isDryRun: false,
            client: GitHubCLIQueueClient(gh: gh.run), folders: [], inspect: { _, _, _, _, _ in .success(.init()) }
        ).reading
        XCTAssertTrue(gh.calls.contains { $0.last?.contains("previous_filename") == true })
        for index in reading.candidates.indices { reading.candidates[index].local = .init() }
        return reading
    }

    @MainActor
    func testLeadStartsAndAddsAfterMainAdvancedPastDifferentPRBases() throws {
        var group = advancedReading(1225, head: "9590346f21b89ab1ddc34936fb961b8b24fed6bc", count: 116, effective: 25)
        let small = advancedReading(1231, head: "36381a1ee97fe0394e02c00b453df44d5cebae76", count: 14, effective: 14)
        let later = advancedReading(1227, head: "7ce1b17cb2627cf8b5b5dcb0ed8e25de5931a856", count: 129, effective: 44,
                                    base: "d8c9ff5f76c6592be81ea00c23d655f273cfec94")
        group.candidates += small.candidates + later.candidates
        let addition = advancedReading(1226, head: "282a8699aa81c25e14453800281399233936e67c", count: 136, effective: 53)
        var world = MQ.World()
        world.mainTip = Self.advanced
        world.unscriptedComposition = .notFetched("offline")
        for candidate in group.candidates + addition.candidates { world.pullRequests[candidate.number] = candidate.pullRequest }
        let queue = controller(FakeQueueClient(world: world))
        defer { queue.stop() }
        XCTAssertNil(small.leadStartRefusal(confirmation: MergeQueue.confirmation(small), numbers: [1231], cadence: .train))
        XCTAssertNil(queue.startUnattended(group, numbers: [1225, 1231, 1227], cadence: .train, pass: .yes))
        XCTAssertNil(queue.addUnattended(addition, numbers: [1226], pass: .yes))
        XCTAssertEqual(queue.engine?.entries.map(\.number), [1225, 1231, 1227, 1226])
    }

    func testTrainRequiresOneLiveTipThroughoutTheReadAndAcrossTheGroup() {
        let head = MQ.sha("a")
        let other = MQ.sha("b")
        func refusal(_ reading: MergeQueue.ConfirmationReading) -> String? {
            reading.leadStartRefusal(confirmation: MergeQueue.confirmation(reading), numbers: reading.candidates.map(\.number), cadence: .train)
        }
        let good = advancedReading(12, head: head, count: 116, effective: 25)
        XCTAssertNil(refusal(good))
        XCTAssertNotNil(refusal(advancedReading(12, head: head, count: 116, effective: 25, secondTip: other)))
        XCTAssertNotNil(refusal(advancedReading(12, head: head, count: 14, effective: 14, comparedTip: other)))
        XCTAssertNotNil(refusal(advancedReading(12, head: head, count: 116, effective: 25, comparedTip: Self.base)))
        var stale = good
        stale.candidates[0].pullRequest?.baseTip = other
        XCTAssertNotNil(refusal(stale))
        var wrongHead = good
        wrongHead.candidates[0].comparison = .some(.init(
            status: "diverged", aheadBy: 2, behindBy: 6, baseCommit: Self.advanced, diff: .init(head: other, paths: ["file"])
        ))
        XCTAssertNotNil(refusal(wrongHead))
        let later = advancedReading(14, head: MQ.sha("c"), count: 1, effective: 1, tip: other)
        XCTAssertNil(refusal(later))
        var group = good
        group.candidates += later.candidates
        XCTAssertNotNil(refusal(group))
    }

    func testEffectiveDiffChecksWorkflowRenamesAndRejectsUncertainLists() {
        let head = MQ.sha("a")
        func read(_ count: Int, last: String? = nil) -> MergeQueue.ConfirmationReading {
            advancedReading(12, head: head, count: 14, effective: count, lastFile: last)
        }
        func refusal(_ reading: MergeQueue.ConfirmationReading) -> String? {
            reading.leadStartRefusal(confirmation: MergeQueue.confirmation(reading), numbers: [12], cadence: .train,
                                     allowWithoutLocalReview: true)
        }
        XCTAssertNil(refusal(read(299)))
        XCTAssertNotNil(refusal(read(300)))
        XCTAssertNotNil(refusal(read(0)))
        for last in [
            #"{"filename":"Sources/12/0.swift","status":"modified"}"#,
            #"{"filename":"new","status":"renamed"}"#,
            #"{"filename":"new","status":"renamed","previous_filename":"Sources/12/0.swift"}"#,
            #"{"filename":"new","status":"modified","previous_filename":"old"}"#,
            #"{"filename":"new","status":"unknown"}"#,
            #"{"filename":"","status":"added"}"#
        ] {
            XCTAssertNotNil(refusal(read(2, last: last)), last)
        }
        for last in [
            #"{"filename":"new","status":"renamed","previous_filename":".github/workflows/old.yml"}"#,
            #"{"filename":".github/workflows/new.yml","status":"renamed","previous_filename":"old"}"#,
            #"{"filename":".github/workflows/test.yml","status":"modified"}"#
        ] {
            let reading = read(2, last: last)
            XCTAssertTrue(MergeQueue.confirmation(reading).canStart)
            XCTAssertTrue(refusal(reading)?.contains(".github/workflows/") == true, last)
        }
    }

    private func scriptedFiles(_ count: Int) -> ScriptedGH {
        let gh = ScriptedGH()
        let head = MQ.sha("a")
        for offset in stride(from: 0, to: count, by: 100) {
            gh.answer(prefix: ["api", "graphql"], containing: offset == 0 ? "changedFiles" : "after=cursor-\(offset)",
                      stdout: page(12, head: head, count: count, offset: offset))
        }
        gh.answer(prefix: ["api", "--hostname", "github.com", "repos/acme/widgets/pulls/12"],
                  stdout: revision(12, head: head, count: count))
        return gh
    }

    func testOnlyTrainReadsBeyondOnePageAndStopsAtTheLimit() throws {
        for (count, calls) in [(1, 1), (100, 1), (101, 3), (200, 3), (241, 4), (3000, 31), (3001, 1)] {
            let gh = scriptedFiles(count)
            let details = try readFiles(12, gh: gh)
            XCTAssertEqual(details.allPathsKnown, count <= 3000)
            XCTAssertEqual(details.hasMoreFiles, count > 3000)
            XCTAssertEqual(details.files.count, count > 3000 ? 100 : count)
            XCTAssertEqual(gh.calls.count, calls)
        }
        for cadence in [MergeQueue.Cadence.standard, .expressDisjoint, .batchPostMerge] {
            let gh = scriptedFiles(101)
            XCTAssertFalse(try readFiles(12, gh: gh, cadence: cadence).allPathsKnown)
            XCTAssertEqual(gh.calls.count, 1)
        }
    }

    func testTrainRequiresConsistentCompletePagesAndAStableRevision() throws {
        let head = MQ.sha("a")
        let first = page(12, head: head, count: 201, offset: 0)
        let second = page(12, head: head, count: 201, offset: 100)
        let last = page(12, head: head, count: 201, offset: 200)
        let after = revision(12, head: head, count: 201)
        let changes = [(head, MQ.sha("b")), (Self.base, MQ.sha("c")), ("main", "other"),
                       (#""number":12"#, #""number":13"#), (#""changedFiles":201"#, #""changedFiles":202"#)]
        for (from, to) in changes {
            let changed = scriptedFiles(201)
            changed.answer(prefix: ["api", "graphql"], containing: "after=cursor-100",
                           stdout: second.replacingOccurrences(of: from, with: to))
            XCTAssertFalse(try readFiles(12, gh: changed).allPathsKnown, from)
            let moved = scriptedFiles(201)
            moved.answer(prefix: ["api", "--hostname", "github.com", "repos/acme/widgets/pulls/12"],
                         stdout: after.replacingOccurrences(of: from, with: to))
            XCTAssertFalse(try readFiles(12, gh: moved).allPathsKnown, from)
        }
        for (offset, bad) in [
            (0, first.replacingOccurrences(of: "cursor-100", with: "")),
            (100, second.replacingOccurrences(of: "cursor-200", with: "cursor-100")),
            (100, second.replacingOccurrences(of: "true", with: "false")),
            (100, first), (100, last), (100, ""), (100, "{}"),
            (200, last.replacingOccurrences(of: "cursor-201", with: "cursor-200")),
            (200, last.replacingOccurrences(of: "false", with: "true")),
            (200, last.replacingOccurrences(of: "Sources/12/200.swift", with: "")),
            (200, last.replacingOccurrences(of: "200.swift", with: "0.swift")),
            (200, last.replacingOccurrences(of: "MODIFIED", with: "UNKNOWN")),
            (200, last.replacingOccurrences(of: #""data":"#, with: #""errors":[{}],"data":"#))
        ] {
            let gh = scriptedFiles(201)
            gh.answer(prefix: ["api", "graphql"], containing: offset == 0 ? "changedFiles" : "after=cursor-\(offset)", stdout: bad)
            let details = try readFiles(12, gh: gh)
            XCTAssertFalse(details.allPathsKnown)
            XCTAssertTrue(details.hasMoreFiles)
            XCTAssertLessThanOrEqual(gh.calls.count, 3)
        }
        let failed = scriptedFiles(201)
        failed.answer(prefix: ["api", "graphql"], containing: "after=cursor-100", status: 1, stderr: "gh: Server Error (HTTP 502)")
        XCTAssertFalse(try readFiles(12, gh: failed).allPathsKnown)
        XCTAssertEqual(failed.calls.count, 2)
    }

    func testWorkflowsOnPageTwoIncludeBothSidesOfARename() throws {
        let head = MQ.sha("a")
        let workflow = ".github/workflows/test.yml"
        let second = page(12, head: head, count: 101, offset: 100)
        let modified = scriptedFiles(101)
        modified.answer(prefix: ["api", "graphql"], containing: "after=cursor-100",
                        stdout: second.replacingOccurrences(of: "Sources/12/100.swift", with: workflow))
        let changed = try readFiles(12, gh: modified)
        XCTAssertTrue(changed.changesWorkflows)

        let first = (0..<100).map { #"{"filename":"Sources/12/\#($0).swift","status":"modified"}"# }
        let renamed = #"{"filename":"Sources/12/100.swift","status":"renamed","previous_filename":".github/workflows/test.yml"}"#
        func readRename(_ file: String) throws -> MergeQueue.PullRequestDetails {
            let gh = scriptedFiles(101)
            gh.answer(prefix: ["api", "graphql"], containing: "after=cursor-100",
                      stdout: second.replacingOccurrences(of: "MODIFIED", with: "RENAMED"))
            gh.answer(prefix: ["api"], containing: "/files?per_page=100&page=1", stdout: "[\(first.joined(separator: ","))]")
            gh.answer(prefix: ["api"], containing: "/files?per_page=100&page=2", stdout: "[\(file)]")
            return try readFiles(12, gh: gh)
        }
        let moved = try readRename(renamed)
        XCTAssertEqual(moved.movedFrom, [workflow])
        for details in [changed, moved] {
            XCTAssertTrue(details.allPathsKnown)
            var candidate = MergeQueue.ConfirmationReading.Candidate(number: 12)
            candidate.pullRequest = MQ.pullRequest(12, head: head, diffBase: Self.base, baseTip: Self.base)
            candidate.comparison = .some(.init(status: "ahead", aheadBy: 1, behindBy: 0, baseCommit: Self.base))
            candidate.checks = MQ.checks()
            candidate.details = details
            XCTAssertEqual(MergeQueue.strictCandidateRefusal(for: [candidate], settings: MQ.settings(), cadence: .train),
                           "#12 changes \(workflow).")
        }
        for file in ["", first[0], renamed + "," + renamed,
                     renamed.replacingOccurrences(of: workflow, with: ""),
                     renamed.replacingOccurrences(of: workflow, with: "Sources/12/0.swift"),
                     renamed.replacingOccurrences(of: "100.swift", with: "101.swift"),
                     #"{"filename":"Sources/12/100.swift","status":"modified"}"#] {
            XCTAssertFalse(try readRename(file).allPathsKnown, file)
        }
    }

    func testFileEvidenceIncludesTheHeadAndRejectsRenamesMissingPathsAndShortPages() throws {
        let head = MQ.sha("a")
        for (type, count, known) in [("ADDED", 1, true), ("RENAMED", 1, false), ("", 1, false), ("MODIFIED", 2, false)] {
            let json = """
            {"data":{"repository":{"pullRequest":{"number":12,"baseRefOid":"\(Self.base)","baseRef":{"target":{"oid":"\(Self.base)"}},
            "title":"Change",
            "headRefOid":"\(head)","baseRefName":"main","changedFiles":\(count),
            "files":{"pageInfo":{"hasNextPage":false},"nodes":[{"path":"new.swift","changeType":"\(type)"}]}}}}}
            """
            let gh = ScriptedGH()
            gh.answer(prefix: ["api", "graphql"], stdout: json)
            let details = try readFiles(12, gh: gh)
            XCTAssertEqual(details.head, head)
            XCTAssertEqual(details.baseBranch, "main")
            XCTAssertEqual(details.allPathsKnown, known)
        }
    }

    /// #1167 moved OwnerCheck.swift and TaskList.swift into Model: GraphQL named their new paths only.
    func testARenamedFilesOldPathComesFromRESTsListWhenThatListIsWholeAndOfTheSameHead() throws {
        let head = MQ.sha("a")
        let json = """
        {"data":{"repository":{"pullRequest":{"number":12,"baseRefOid":"\(Self.base)","baseRef":{"target":{"oid":"\(Self.base)"}},
        "title":"Follow",
        "headRefOid":"\(head)","baseRefName":"main","changedFiles":3,
        "files":{"pageInfo":{"hasNextPage":false},"nodes":[{"path":"Apps/iOS/Nirux/Model/OwnerCheck.swift","changeType":"RENAMED"},
        {"path":"Apps/iOS/Nirux/Model/TaskList.swift","changeType":"RENAMED"},{"path":"README.md","changeType":"MODIFIED"}]}}}}}
        """
        func completing(_ files: String, headAfter: String?) throws -> MergeQueue.PullRequestDetails {
            let gh = ScriptedGH()
            gh.answer(prefix: ["api", "graphql"], stdout: json)
            gh.answer(prefix: ["api"], containing: "/files?", stdout: files)
            if let headAfter {
                gh.answer(prefix: ["api", "--hostname", "github.com", "repos/acme/widgets/pulls/12"],
                          stdout: revision(12, head: headAfter, count: 3))
            }
            return try readFiles(12, gh: gh)
        }
        let details = try completing("", headAfter: nil)
        XCTAssertFalse(details.allPathsKnown)
        func files(_ entries: [String]) -> String { "[\(entries.joined(separator: ","))]" }
        let owner = #"{"filename":"Apps/iOS/Nirux/Model/OwnerCheck.swift","previous_filename":"Apps/iOS/Nirux/OwnerCheck.swift","status":"renamed"}"#
        let list = #"{"filename":"Apps/iOS/Nirux/Model/TaskList.swift","previous_filename":"Apps/iOS/Nirux/TaskList.swift","status":"renamed"}"#
        let readme = #"{"filename":"README.md","previous_filename":null,"status":"modified"}"#
        let whole = try completing(files([owner, list, readme]), headAfter: head)
        XCTAssertTrue(whole.allPathsKnown)
        XCTAssertEqual(whole.movedFrom, ["Apps/iOS/Nirux/OwnerCheck.swift", "Apps/iOS/Nirux/TaskList.swift"])
        XCTAssertEqual(whole.paths.count, 5)
        XCTAssertFalse(whole.changesWorkflows)
        let fromWorkflows = owner.replacingOccurrences(of: "Apps/iOS/Nirux/OwnerCheck.swift", with: ".github/workflows/old.yml")
        XCTAssertTrue(try completing(files([fromWorkflows, list, readme]), headAfter: head).changesWorkflows)

        let unchanged: [(String, String, String?)] = [
            ("a head that moved meanwhile", files([owner, list, readme]), MQ.sha("b")),
            ("no head read after", files([owner, list, readme]), nil),
            ("a file missing", files([owner, list]), head),
            ("another file", files([owner, list, #"{"filename":"LICENSE","status":"modified"}"#]), head),
            ("a file twice", files([owner, owner, readme]), head),
            ("a source twice", files([owner, list.replacingOccurrences(of: "Nirux/TaskList", with: "Nirux/OwnerCheck"), readme]), head),
            ("a rename without its old path",
             files([owner, #"{"filename":"Apps/iOS/Nirux/Model/TaskList.swift","status":"renamed"}"#, readme]), head),
            ("a status Nirux doesn’t know", files([owner, list, #"{"filename":"README.md","status":"unmerged"}"#]), head),
            ("not a list", #"{"message":"Server Error"}"#, head),
        ]
        for (name, data, after) in unchanged {
            XCTAssertEqual(try completing(data, headAfter: after), details, name)
        }
    }

    func testTheDetailsQueryReadsTheTitleAndFilesAndFailsClosed() throws {
        let json = """
        {"data":{"repository":{"pullRequest":{"number":12,"headRefOid":"\(MQ.sha("a"))","baseRefName":"main",
        "baseRefOid":"\(Self.base)","changedFiles":101,"title":"Fix the nightly","files":{"pageInfo":{"hasNextPage":true},
        "nodes":[{"path":".github/workflows/nightly.yml","changeType":"MODIFIED"},{"path":"README.md","changeType":"ADDED"}]}}}}}
        """
        let gh = ScriptedGH()
        gh.answer(prefix: ["api", "graphql"], stdout: json)
        let details = try readFiles(12, gh: gh)
        XCTAssertEqual(details.title, "Fix the nightly")
        XCTAssertEqual(details.files, [".github/workflows/nightly.yml", "README.md"])
        XCTAssertTrue(details.hasMoreFiles)
        XCTAssertTrue(details.changesWorkflows)
        let noPageInfo = #"{"data":{"repository":{"pullRequest":{"title":"x","files":{"nodes":[]}}}}}"#
        XCTAssertNil(MergeQueue.parsePullRequestDetails(Data(noPageInfo.utf8)))
        XCTAssertTrue(GitHubCLIQueueClient.pullRequestDetailsArguments(repository: "acme/widgets", number: 7)
            .contains("number=7"))
    }
}
