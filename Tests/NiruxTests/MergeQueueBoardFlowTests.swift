import AppKit
import Security
import NiruxCore
import XCTest
@testable import Nirux

/// The merge queue from the board, in a real window: a line's Merge station, Start,
/// the confirmation sheet read off the main thread and reordered, the
/// queue run by the real driver over the real `gh` client, whose scripted
/// GitHub answers on another queue (the #48 path), then Stop. Every queue
/// here is a dry run: nothing is ever merged. Clicks are hit-tested by
/// hand, since a window that is never shown (CI) drops events sent with
/// `sendEvent`.
final class MergeQueueBoardFlowTests: XCTestCase {
    private(set) var root: String!

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("nirux-merge-queue-board-flow-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        root = try XCTUnwrap(base.path.realPath)
    }

    override func tearDown() {
        MergeQueueController.waitForFiles()
        if let root { try? FileManager.default.removeItem(atPath: root) }
        super.tearDown()
    }

    static let a = MQ.sha("a")
    static let b = MQ.sha("b")
    /// The Board's list once #14 closed and #16 opened.
    private static let withPullRequest16 = boardPullRequests.replacingOccurrences(of: "\"number\": 14", with: "\"number\": 16")

    /// What the board reads: #12 on the login worktree, #14 with no worktree.
    static let boardPullRequests = """
    [
      {"number": 12, "state": "OPEN", "headRefName": "feat/login", "headRefOid": "\(a)",
       "headRepository": {"name": "widgets"}, "headRepositoryOwner": {"login": "acme"}, "baseRefName": "main",
       "isDraft": false, "mergeable": "MERGEABLE", "url": "https://github.com/acme/widgets/pull/12",
       "statusCheckRollup": []},
      {"number": 14, "state": "OPEN", "headRefName": "feat/api", "headRefOid": "\(b)",
       "headRepository": {"name": "widgets"}, "headRepositoryOwner": {"login": "acme"}, "baseRefName": "main",
       "isDraft": false, "mergeable": "MERGEABLE", "url": "https://github.com/acme/widgets/pull/14",
       "statusCheckRollup": []}
    ]
    """

    /// #14 based on `feat/old`, whose #10 merged.
    private static let retargetPullRequests = """
    [
      {"number": 12, "state": "OPEN", "headRefName": "feat/login", "headRefOid": "\(a)",
       "headRepository": {"name": "widgets"}, "headRepositoryOwner": {"login": "acme"}, "baseRefName": "main",
       "isDraft": false, "mergeable": "MERGEABLE", "url": "https://github.com/acme/widgets/pull/12",
       "statusCheckRollup": []},
      {"number": 14, "state": "OPEN", "headRefName": "feat/api", "headRefOid": "\(b)",
       "headRepository": {"name": "widgets"}, "headRepositoryOwner": {"login": "acme"}, "baseRefName": "feat/old",
       "baseRefOid": "\(MQ.sha("c"))", "isDraft": false, "mergeable": "MERGEABLE", "url": "https://github.com/acme/widgets/pull/14",
       "statusCheckRollup": []}
    ]
    """
    private static let mergedBase = """
    [{"number": 10, "state": "MERGED", "headRefName": "feat/old", "headRefOid": "\(MQ.sha("c"))",
      "headRepository": {"name": "widgets"}, "headRepositoryOwner": {"login": "acme"}, "baseRefName": "main",
      "url": "https://github.com/acme/widgets/pull/10"}]
    """

    // MARK: - Flows

    @MainActor
    func callQueueTool(
        _ arguments: String, tool: String = LeadTools.queueMerge, shell: NiruxShellView, duringRead: () throws -> Void = {}
    ) throws -> (text: String, isError: Bool) {
        let lead = try XCTUnwrap(shell.workspaces.first { $0.title == "widgets" })
        lead.isLead = true
        let request = LeadChannel.Request(id: UUID().uuidString, tool: tool, arguments: arguments,
                                          workspaceID: lead.id, agentUUID: try XCTUnwrap(lead.columns.compactMap(\.agentUUID).first),
                                          createdAt: Date().timeIntervalSince1970)
        var result: (String, Bool)?
        shell.handleLeadRequest(request) { result = ($0, $1) }
        try duringRead()
        waitUntil("\(tool) answered") { result != nil }
        return try XCTUnwrap(result)
    }

    @MainActor
    func testADryRunKeepsItsSheetWhereTheLeadMayStart() throws {
        let world = MergeQueueFlowTests.GitHubWorld(pullRequests: [14: Self.b])
        try withBoard(world: world) { shell, board in
            shell.changeSpaceDefaults(spaceID: board.projectID) { $0.leadStartsMergeQueue = true }
            let response = try callQueueTool(#"{"prs":[14],"cadence":"batch_post_merge"}"#, shell: shell)
            XCTAssertFalse(response.isError, response.text)
            let sheet = try XCTUnwrap(shell.mergeQueueConfirmation)
            waitUntil("proposed cadence is visible") { sheet.confirmation != nil }
            XCTAssertEqual(sheet.confirmation?.cadence, .batchPostMerge)
            XCTAssertNil(shell.boardQueue(board, section: nil)?.engine)
            XCTAssertEqual(shell.askRequests, [])
            sheet.dismiss()
            XCTAssertTrue(world.mergedNumbers.isEmpty)
        }
    }

    @MainActor
    func testDeveloperLiveOverrideStillNeedsManualConfirmation() throws {
        let world = MergeQueueFlowTests.GitHubWorld(pullRequests: [14: Self.b])
        let override = MergeQueue.client(environment: ["NIRUX_MERGE_QUEUE_LIVE": "1"], bundleURL: Bundle.main.bundleURL,
                                         signature: .notRelease(errSecCSReqFailed), live: { _ in GitHubCLIQueueClient(gh: world.run) })
        try withBoard(queueClient: override) { shell, board in
            shell.changeSpaceDefaults(spaceID: board.projectID) { $0.leadStartsMergeQueue = true }
            let result = try callQueueTool(#"{"prs":[14]}"#, shell: shell)
            XCTAssertFalse(result.isError, result.text)
            let sheet = try XCTUnwrap(shell.mergeQueueConfirmation)
            waitUntil("the live override is ready for the user") { sheet.startButton?.isEnabled == true }
            XCTAssertEqual(sheet.confirmation?.isDryRun, false)
            XCTAssertNil(shell.boardQueue(board, section: nil)?.engine)
            XCTAssertTrue(world.mergedNumbers.isEmpty)
        }
    }

    @MainActor
    func testLiveLeadStartChecksTheWholeProposalAndKeepsStopInReach() throws {
        let client = FakeQueueClient()
        try withBoard(queueClient: client) { shell, board in
            let queue = shell.mergeQueue(projectID: board.projectID, repository: MQ.widgets)
            var green = MQ.World()
            green.pullRequests[14] = MQ.pullRequest(14, head: Self.b)
            green.details[14] = MergeQueue.PullRequestDetails(title: "API", files: ["API.swift"], hasMoreFiles: false,
                                                             head: Self.b, baseBranch: "main", allPathsKnown: true)
            green.checks[Self.b] = MQ.checks(MQ.checkRun(id: 1))
            green.baseRuns = [MQ.run(1, head: Self.a)]
            client.update { $0 = green }
            let args = #"{"prs":[14]}"#
            queue.addToSelection(12, repository: MQ.widgets)
            let replacement = #"{"prs":[14],"cadence":"batch_post_merge","replace":true}"#
            let disabled = try callQueueTool(replacement, shell: shell)
            XCTAssertTrue(disabled.isError)
            XCTAssertEqual(queue.selection, [12])
            queue.removeFromSelection(12)
            queue.addToSelection(14, repository: MQ.widgets)
            shell.requestMergeQueueStart(board: board, section: nil)
            let sheet = try XCTUnwrap(shell.mergeQueueConfirmation)
            waitUntil("manual preflight completed") { sheet.confirmation != nil }
            shell.changeSpaceDefaults(spaceID: board.projectID) { $0.leadStartsMergeQueue = true }
            let sheetOpen = try callQueueTool(#"{"prs":[12],"replace":true}"#, shell: shell)
            XCTAssertTrue(sheetOpen.isError)
            XCTAssertTrue(sheetOpen.text.contains("sheet is already open"), sheetOpen.text)
            XCTAssertEqual(queue.selection, [14])
            XCTAssertNil(queue.engine)
            sheet.dismiss()
            queue.removeFromSelection(14)
            shell.changeSpaceDefaults(spaceID: board.projectID) { $0.leadStartsMergeQueue = true }

            @MainActor func refused(_ args: String, _ reason: String, duringRead: () throws -> Void = {}) throws {
                let reply = try callQueueTool(args, shell: shell, duringRead: duringRead)
                XCTAssertTrue(reply.isError, reply.text)
                XCTAssertTrue(reply.text.localizedCaseInsensitiveContains(reason), reply.text)
                XCTAssertNil(queue.engine)
                XCTAssertTrue(client.mutations.isEmpty)
            }
            try refused(#"{"prs":[14],"cadence":"fast"}"#, "cadence")
            try refused(#"{"prs":[14],"cadence":"express_disjoint"}"#, "at least two")
            client.update { $0.details[14] = .init(title: "CI", files: [".github/workflows/test.yml"], hasMoreFiles: false,
                                                    head: Self.b, baseBranch: "main", allPathsKnown: true) }
            try refused(args, ".github/workflows/")
            client.update { $0.details[14] = .init(title: "Big", files: [], hasMoreFiles: true, head: Self.b, baseBranch: "main") }
            try refused(args, "more than 100")
            client.update { $0 = green; $0.baseRuns = [MQ.run(1, head: Self.a, conclusion: "failure")] }
            try refused(args, "failed")
            client.update { $0 = green; $0.checks[Self.b] = MQ.checks(MQ.checkRun(id: 1, conclusion: "FAILURE")) }
            try refused(args, "green")
            client.update { $0 = green }
            try refused(args, "selection changed") { queue.addToSelection(12, repository: MQ.widgets) }
            try refused(args, "preparing")
            XCTAssertEqual(queue.selection, [12])
            queue.removeFromSelection(12)
            try refused(args, "permission") { shell.changeSpaceDefaults(spaceID: board.projectID) { $0.leadStartsMergeQueue = nil } }
            shell.changeSpaceDefaults(spaceID: board.projectID) { $0.leadStartsMergeQueue = true }

            queue.addToSelection(12, repository: MQ.widgets)
            try refused(replacement, "selection changed") { queue.addToSelection(90, repository: MQ.widgets) }
            XCTAssertEqual(queue.selection, [12, 90])
            client.update { $0.baseRuns = [MQ.run(1, head: Self.a, conclusion: "failure")] }
            let review = try callQueueTool(replacement, shell: shell)
            XCTAssertFalse(review.isError, review.text)
            XCTAssertTrue(review.text.contains("confirmation sheet"), review.text)
            XCTAssertNil(queue.engine)
            XCTAssertEqual(queue.selection, [14])
            try XCTUnwrap(shell.mergeQueueConfirmation).dismiss()
            client.update { $0 = green }
            queue.proposeSelection([12], repository: MQ.widgets)
            let started = try callQueueTool(replacement, shell: shell)
            XCTAssertFalse(started.isError, started.text)
            XCTAssertNil(shell.mergeQueueConfirmation)
            XCTAssertEqual(queue.saved?.startedByLead, true)
            XCTAssertEqual(queue.engine?.cadence, .batchPostMerge)
            XCTAssertEqual(queue.engine?.entries.map(\.number), [14])
            XCTAssertEqual(shell.statusBar.queueNotice?.isRunning, true)
            XCTAssertFalse(try header(of: board).stopButton.isHidden)
            shell.stopMergeQueue(board: board, section: nil)
            MergeQueueController.waitForFiles()
            let journal = try String(contentsOf: XCTUnwrap(queue.files).journal, encoding: .utf8)
            XCTAssertTrue(journal.contains("Started by Lead"), journal)
            let clicks = AgreementLog.shared.lines.load(spaceID: board.projectID).compactMap { line in
                if case .note(let note) = line { note } else { nil }
            }
            XCTAssertEqual(clicks.map(\.word), [.no], "the Lead’s start is no yes, the user’s Stop is a no")
            XCTAssertEqual(clicks.first?.asked.map(\.pullRequest.number), [14])
        }
    }

    /// Pull requests a Lead may queue in a train without a sheet, by number,
    /// at these heads on the base's tip.
    static func addReady(_ heads: [Int: String], branches: [Int: String] = [:], to world: inout MQ.World) {
        for (number, head) in heads {
            world.pullRequests[number] = MQ.pullRequest(number, head: head, branch: branches[number], diffBase: world.mainTip, baseTip: world.mainTip)
            world.details[number] = MergeQueue.PullRequestDetails(title: "Change \(number)", files: ["Sources/\(number).swift"],
                hasMoreFiles: false, head: head, baseBranch: "main", allPathsKnown: true,
                changedFiles: 1, number: number, diffBase: world.mainTip, baseTip: world.mainTip)
            world.checks[head] = MQ.checks(MQ.checkRun(id: number))
        }
        world.baseRuns = [MQ.run(1, head: a)]
    }

    /// A train that runs, started by the Lead with #14: git never fetches, so it stays at its composition.
    @MainActor
    func withRunningTrain(
        _ body: (NiruxShellView, ProjectBoardController, MergeQueueController, FakeQueueClient) throws -> Void
    ) throws {
        let client = FakeQueueClient()
        try withBoard(queueClient: client) { shell, board in
            var green = MQ.World()
            Self.addReady([12: Self.a, 14: Self.b], to: &green)
            green.unscriptedComposition = .notFetched("offline")
            client.update { $0 = green }
            shell.changeSpaceDefaults(spaceID: board.projectID) { $0.leadStartsMergeQueue = true }
            let started = try callQueueTool(#"{"prs":[14],"cadence":"train"}"#, shell: shell)
            XCTAssertFalse(started.isError, started.text)
            let queue = shell.mergeQueue(projectID: board.projectID, repository: MQ.widgets)
            XCTAssertEqual(queue.engine?.cadence, .train)
            XCTAssertTrue(client.reads.contains(.pullRequestDetails(14, cadence: .train)))
            try body(shell, board, queue, client)
            XCTAssertTrue(queue.isRunning, String(describing: queue.engine?.phase))
            XCTAssertEqual(queue.engine.map { engine in engine.riders.map { engine.entries[$0].number } }, [14], "the train keeps its batch")
            XCTAssertFalse(client.mutations.contains { if case .publishTrain = $0 { true } else { false } })
        }
    }

    /// queue_merge while a train runs: the checks of a Start, then the pull
    /// request waits in the running queue for the train after it.
    @MainActor
    func testTheLeadAddsToARunningTrainAfterTheChecksOfAStart() throws {
        try withRunningTrain { shell, _, queue, client in
            let standard = try callQueueTool(#"{"prs":[12]}"#, shell: shell)
            XCTAssertTrue(standard.isError)
            XCTAssertTrue(standard.text.contains("is running"), standard.text)

            client.update { $0.checks[Self.a] = MQ.checks(MQ.checkRun(id: 12, conclusion: "FAILURE")) }
            let red = try callQueueTool(#"{"prs":[12],"cadence":"train"}"#, shell: shell)
            XCTAssertTrue(red.isError, red.text)
            XCTAssertTrue(red.text.hasPrefix("The Lead couldn’t add to the running train."), red.text)
            XCTAssertEqual(queue.engine?.entries.map(\.number), [14])

            client.update { $0.checks[Self.a] = MQ.checks(MQ.checkRun(id: 12)) }
            let added = try callQueueTool(#"{"prs":[14,12],"cadence":"train"}"#, shell: shell)
            XCTAssertFalse(added.isError, added.text)
            XCTAssertTrue(added.text.hasPrefix("acme/widgets's running queue has #12 for the train after the one running"), added.text)
            XCTAssertEqual(queue.engine?.entries.map(\.number), [14, 12])
            XCTAssertTrue(client.reads.contains(.pullRequestDetails(12, cadence: .train)))
            XCTAssertEqual(queue.selection, [14, 12])
            XCTAssertEqual(queue.engine?.addedByLead, true, "its own too, whoever started it")

            // Asked again, the one that waits is read again; the train's own isn't.
            let again = try callQueueTool(#"{"prs":[14,12],"cadence":"train"}"#, shell: shell)
            XCTAssertFalse(again.isError, again.text)
            XCTAssertTrue(again.text.hasPrefix("acme/widgets's running queue has #12 "), again.text)
            XCTAssertEqual(queue.engine?.entries.count, 2)
            let own = try callQueueTool(#"{"prs":[14],"cadence":"train"}"#, shell: shell)
            XCTAssertTrue(own.text.contains("already in"), own.text)
        }
    }

    /// The Lead's train of #14 runs, and the Lead adds #12 for the train
    /// after. `land`: #14 lands, then the queue looks at GitHub again until
    /// what it is given holds. `nightly`: how the one after it ends, nil for never.
    @MainActor
    private func withAdditionBehindTheLeadsTrain(
        nightly: String?, beforeIt: (NiruxShellView, ProjectBoardController) -> Void = { _, _ in },
        _ body: (NiruxShellView, ProjectBoardController, MergeQueueController, _ land: (String, () -> Bool) -> Void) throws -> Void
    ) throws {
        let landing = TrainGitHub.commit(1)
        let waiting = [12: Self.a, 16: MQ.sha("c")]
        var world = MQ.World()
        Self.addReady(waiting.merging([14: Self.b]) { first, _ in first }, to: &world)
        world.checks[landing] = MQ.checks(MQ.checkRun(id: 1, status: "IN_PROGRESS", conclusion: nil))
        var github = TrainGitHub(world: world)
        github.nightlyConclusion = nightly
        let client = TrainClient(github)
        let sixteen = """
        [{"number": 16, "state": "OPEN", "headRefName": "feat/16", "headRefOid": "\(MQ.sha("c"))",
          "headRepository": {"name": "widgets"}, "headRepositoryOwner": {"login": "acme"}, "baseRefName": "main",
          "isDraft": false, "mergeable": "MERGEABLE", "url": "https://github.com/acme/widgets/pull/16", "statusCheckRollup": []},
        """
        let boardClient = ProjectBoardFlowTests.FakeGitHub(openPullRequests: sixteen + Self.boardPullRequests.dropFirst(),
                                                           runs: ProjectBoardGitHubTests.postMergeRuns)
        try withBoard(queueClient: client, boardClient: boardClient) { shell, board in
            let waits = HeldWaits()
            let queue = shell.mergeQueue(projectID: board.projectID, repository: MQ.widgets)
            queue.clock = waits.clock(MergeQueueFlowTests.VirtualClock())
            shell.changeSpaceDefaults(spaceID: board.projectID) { $0.leadStartsMergeQueue = true }
            let started = try callQueueTool(#"{"prs":[14],"cadence":"train"}"#, shell: shell)
            XCTAssertFalse(started.isError, started.text)
            waitUntil("the train's checks") { queue.engine?.train?.step == .waitingForChecks }
            beforeIt(shell, board)
            let added = try callQueueTool(#"{"prs":[12],"cadence":"train"}"#, shell: shell)
            XCTAssertTrue(added.text.hasPrefix("acme/widgets's running queue has #12 for the train after"), added.text)
            try body(shell, board, queue) { description, isOver in
                client.update { $0.world.checks[landing] = MQ.checks(MQ.checkRun(id: 1)) }
                waitUntil(description) {
                    if isOver() { return true }
                    waits.end()
                    return false
                }
                client.update { Self.addReady(waiting, to: &$0.world) }
            }
        }
    }

    /// That train's nightly fails: #12 is left in the list.
    @MainActor
    private func withAdditionLeftByAFailedNightly(
        whileItRuns: (NiruxShellView, ProjectBoardController) -> Void = { _, _ in },
        _ body: (NiruxShellView, ProjectBoardController, MergeQueueController, _ notice: String) throws -> Void
    ) throws {
        try withAdditionBehindTheLeadsTrain(nightly: "failure") { shell, board, queue, land in
            whileItRuns(shell, board)
            land("the nightly failed") { !queue.isRunning }
            XCTAssertEqual(queue.saved?.stopReason?.kind, .postMerge)
            let intents = AgreementLog.shared.lines.load(spaceID: board.projectID).compactMap { line in
                if case .intent(let intent) = line { intent } else { nil }
            }
            XCTAssertEqual(intents.map(\.pullRequest.number), [14], "the pull request, not the train’s own")
            XCTAssertEqual(intents.map(\.heads), [[Self.b]])
            let notice = try XCTUnwrap(shell.pendingLeadNotices.map(\.text).last { $0.contains("merge queue of acme/widgets stopped") })
            try body(shell, board, queue, notice)
        }
    }

    @MainActor
    func testTheLeadQueuesAgainWhatItAddedToATrainWhoseNightlyFailed() throws {
        try withAdditionLeftByAFailedNightly { shell, board, queue, notice in
            XCTAssertEqual(queue.selection, [12])
            XCTAssertTrue(notice.hasSuffix(" #12 waited for the next train: queue it again."), notice)
            let again = try callQueueTool(#"{"prs":[16,12],"cadence":"train"}"#, shell: shell)
            XCTAssertFalse(again.isError, again.text)
            XCTAssertEqual(queue.engine?.entries.map(\.number), [16, 12])
            queue.stop(byLead: true)
            waitUntil("the second queue stopped") { !queue.isRunning }

            // Auto-start off: the user is asked, for one of them or both in another order.
            shell.changeSpaceDefaults(spaceID: board.projectID) { $0.leadStartsMergeQueue = nil }
            for numbers in ["12", "12,16"] {
                let proposed = try callQueueTool(#"{"prs":[\#(numbers)],"cadence":"train"}"#, shell: shell)
                XCTAssertFalse(proposed.isError, proposed.text)
                XCTAssertEqual(shell.askRequests.count, 1, "in the place of the last")
            }
        }
    }

    /// Relaunched, Nirux lets the Lead queue #12 again: on its own once it may start queues, on the user's card before.
    @MainActor
    private func assertTheLeadQueuesItsAdditionAgain(in shell: NiruxShellView, _ queue: MergeQueueController) throws {
        XCTAssertEqual(queue.selection, [12])
        let ask = #"{"prs":[12],"cadence":"train"}"#
        shell.changeSpaceDefaults(spaceID: queue.projectID) { $0.leadStartsMergeQueue = nil }
        let proposed = try callQueueTool(ask, shell: shell)
        XCTAssertFalse(proposed.isError, proposed.text)
        XCTAssertEqual(shell.askRequests.count, 1)
        XCTAssertFalse(queue.isRunning)

        shell.changeSpaceDefaults(spaceID: queue.projectID) { $0.leadStartsMergeQueue = true }
        let started = try callQueueTool(ask, shell: shell)
        XCTAssertFalse(started.isError, started.text)
        XCTAssertEqual(queue.engine?.entries.map(\.number), [12])
        XCTAssertEqual(queue.engine?.startedBy, .lead)
    }

    /// Killed, or crashed: no one stopped the queue or was asked to.
    @MainActor
    func testAfterACrashTheLeadQueuesAgainWhatWaitedForTheNextTrain() throws {
        try withAdditionBehindTheLeadsTrain(nightly: nil) { shell, _, queue, land in
            land("the train waits for its nightly") { if case .waitingForPostMerge? = queue.engine?.train?.step { true } else { false } }
            // The system lets go of a dead process's lock.
            try relaunch(shell, lockFolder: "/locks-let-go") { relaunched, queue in
                XCTAssertEqual(queue.saved?.stopReason?.kind, .interrupted)
                try assertTheLeadQueuesItsAdditionAgain(in: relaunched, queue)
            }
        }
    }

    /// The Board's list held the user's #16, in no queue yet: a relaunch forgets it, not that the list was theirs.
    @MainActor
    func testAfterACrashTheListTheUserAddedToIsStillTheirs() throws {
        try withAdditionBehindTheLeadsTrain(nightly: nil, beforeIt: { $0.addToMergeQueue(16, board: $1, section: nil) }, { shell, _, queue, land in
            land("the train waits for its nightly") { if case .waitingForPostMerge? = queue.engine?.train?.step { true } else { false } }
            try relaunch(shell, lockFolder: "/locks-let-go") { relaunched, queue in
                XCTAssertEqual(queue.selection, [12])
                let refused = try callQueueTool(#"{"prs":[12],"cadence":"train"}"#, shell: relaunched)
                XCTAssertTrue(refused.text.hasPrefix("The user is preparing acme/widgets's queue (#12)"), refused.text)
                XCTAssertFalse(queue.isRunning)
            }
        })
    }

    @MainActor
    func testStopQueueAndQuitLeavesTheLeadsListItsOwn() throws {
        try withAdditionBehindTheLeadsTrain(nightly: nil) { shell, _, queue, land in
            land("the train waits for its nightly") { if case .waitingForPostMerge? = queue.engine?.train?.step { true } else { false } }
            var confirm: ((Bool) -> Void)?
            var details = ""
            shell.sideEffects.comeToFront = {}
            shell.sideEffects.confirmQuitWithMergeQueue = { details = $1; confirm = $4 }
            var quits: [Bool] = []
            XCTAssertEqual(shell.mergeQueueTerminateReply { quits.append($0) }, .terminateLater)
            waitUntil("the question") { confirm != nil }
            XCTAssertTrue(details.hasSuffix("A Lead allowed to start queues can queue its own pull requests again: "
                + "press Stop before you quit to prevent that."), details)
            confirm?(true)
            waitUntil("the quit") { quits == [true] }
            try relaunch(shell) { try assertTheLeadQueuesItsAdditionAgain(in: $0, $1) }
        }
    }

    @MainActor
    func testTheLeadsLeftoverIsTheUsersOnceTheyTouchIt() throws {
        try withAdditionLeftByAFailedNightly { shell, board, queue, _ in
            @MainActor func isLeadsAfterARelaunch() -> Bool {
                MergeQueueController.waitForFiles()
                return MergeQueueController(projectID: queue.projectID, repository: queue.queueRepository, client: queue.client,
                                            local: queue.local, lockFolder: shell.mergeQueueLockFolder).nextList.isLeads
            }
            @MainActor func refused(_ list: String) throws {
                let reply = try callQueueTool(#"{"prs":[12],"cadence":"train"}"#, shell: shell)
                XCTAssertTrue(reply.isError)
                XCTAssertTrue(reply.text.hasPrefix("The user is preparing acme/widgets's queue (\(list))"), reply.text)
                XCTAssertFalse(queue.isRunning)
                XCTAssertFalse(isLeadsAfterARelaunch())
            }
            let left = try XCTUnwrap(queue.saved)
            @MainActor func leaveLeads(_ numbers: [Int]) throws {
                queue.clearSelection()
                MergeQueueController.waitForFiles()
                left.save(to: try XCTUnwrap(queue.files?.state))
                queue.reloadSaved()
                queue.proposeSelection(numbers, repository: MQ.widgets)
                XCTAssertTrue(queue.nextList.isLeads)
                XCTAssertTrue(isLeadsAfterARelaunch(), "what the Lead proposes since takes nothing from it")
            }
            shell.addToMergeQueue(16, board: board, section: nil)
            try refused("#12, #16")

            try leaveLeads([12, 16])
            shell.removeFromMergeQueue(16, board: board, section: nil)
            try refused("#12")
            queue.proposeSelection([12], repository: MQ.widgets)
            XCTAssertFalse(queue.nextList.isLeads, "the user's own list, proposed as it is")

            try leaveLeads([12])
            shell.requestMergeQueueStart(board: board, section: nil)
            try XCTUnwrap(shell.mergeQueueConfirmation).dismiss()
            try refused("#12")

            try leaveLeads([12])
            let started = try callQueueTool(#"{"prs":[12],"cadence":"train"}"#, shell: shell)
            XCTAssertFalse(started.isError, started.text)
            shell.stopMergeQueue(board: board, section: nil)
            waitUntil("the user's Stop") { !queue.isRunning }
            try refused("#12")
            try relaunch(shell) { relaunched, queue in
                let reply = try callQueueTool(#"{"prs":[12],"cadence":"train"}"#, shell: relaunched)
                XCTAssertTrue(reply.text.hasPrefix("The user is preparing acme/widgets's queue (#12)"), reply.text)
                XCTAssertFalse(queue.isRunning)
            }
        }
    }

    // MARK: - queue_pull_request

    /// The space's tasks on feat/login (#12) and feat/api (#14), both pushed, reviewed and green, beside a Lead whose own switch is on.
    @MainActor
    func withTasks(
        allowed: Bool = true, leadStarts: Bool = true, _ body: (NiruxShellView, ProjectBoardController, MergeQueueController, FakeQueueClient) throws -> Void
    ) throws {
        let client = FakeQueueClient()
        try withBoard(queueClient: client) { shell, board in
            let folder = root + "/widgets.feat-api"
            try BoardConfigSuggestionsTests.git(["worktree", "add", "-q", "-b", "feat/api", folder], at: root + "/widgets")
            try BoardConfigSuggestionsTests.git(["commit", "-q", "--allow-empty", "-m", "api"], at: folder)
            shell.addWorkspace(title: "api", cwd: folder, profileID: board.projectID)
            var ready = MQ.World()
            for (number, title) in [(12, "login"), (14, "api")] {
                let task = try XCTUnwrap(shell.workspaces.first { $0.title == title })
                let head = try BoardConfigSuggestionsTests.git(["rev-parse", "HEAD"], at: task.cwd).trimmingCharacters(in: .whitespacesAndNewlines)
                Self.addReady([number: head], branches: [number: "feat/\(title)"], to: &ready)
                Self.review(task, on: "feat/\(title)", at: head)
            }
            ready.unscriptedComposition = .notFetched("offline")
            client.update { $0 = ready }
            try XCTUnwrap(shell.workspaces.first { $0.title == "widgets" }).isLead = true
            shell.changeSpaceDefaults(spaceID: board.projectID) {
                $0.leadStartsMergeQueue = leadStarts ? true : nil
                $0.tasksQueuePullRequests = allowed ? true : nil
            }
            try body(shell, board, shell.mergeQueue(projectID: board.projectID, repository: MQ.widgets), client)
        }
    }

    @MainActor
    private static func review(_ task: WorkspaceState, on branch: String, at head: String) {
        for pass in BoardStages.Rules().requiredReviews { task.reviewRuns[pass] = ReviewRun(head: head, at: 1, branch: branch, finishedHeads: [head]) }
    }

    /// One more commit on the task's branch, pushed: its head.
    @MainActor
    func push(_ title: String, number: Int, in shell: NiruxShellView, to client: FakeQueueClient) throws -> String {
        let task = try XCTUnwrap(shell.workspaces.first { $0.title == title })
        try BoardConfigSuggestionsTests.git(["commit", "-q", "--allow-empty", "-m", "more"], at: task.cwd)
        let head = try BoardConfigSuggestionsTests.git(["rev-parse", "HEAD"], at: task.cwd).trimmingCharacters(in: .whitespacesAndNewlines)
        client.update { Self.addReady([number: head], branches: [number: "feat/\(title)"], to: &$0) }
        return head
    }

    @MainActor
    func queueOwn(_ title: String, by agentUUID: String? = nil, shell: NiruxShellView) throws -> (text: String, isError: Bool) {
        let task = try XCTUnwrap(shell.workspaces.first { $0.title == title })
        // As `git push -u` leaves it.
        try BoardConfigSuggestionsTests.git(["config", "branch.feat/\(title).remote", "origin"], at: task.cwd)
        let request = LeadChannel.Request(id: UUID().uuidString, tool: TaskTools.queuePullRequest, arguments: "{}", workspaceID: task.id,
                                          agentUUID: try XCTUnwrap(agentUUID ?? task.columns.compactMap(\.agentUUID).first),
                                          createdAt: Date().timeIntervalSince1970)
        var result: (String, Bool)?
        shell.handleLeadRequest(request) { result = ($0, $1) }
        waitUntil("queue_pull_request answered") { result != nil }
        return try XCTUnwrap(result)
    }

    /// The pass of a status refresh, `minutes` from now.
    @MainActor
    func passTaskQueues(_ shell: NiruxShellView, in minutes: Double) {
        shell.runTaskQueues(now: Date().timeIntervalSince1970 + minutes * 60)
        waitUntil("the pass") { shell.pendingQueuePreflights.isEmpty }
    }

    @MainActor
    func notices(to title: String, in shell: NiruxShellView) -> [String] {
        let id = shell.workspaces.first { $0.title == title }?.id
        return shell.pendingLeadNotices.filter { $0.workspaceID == id }.map(\.text)
    }

    /// What the user allowed the Lead says nothing of tasks.
    @MainActor
    func testATaskOnlyProposesItsPullRequestUntilTheSpaceLetsTasksQueue() throws {
        try withTasks(allowed: false) { shell, board, queue, client in
            client.update { $0.isSignedIn = false }
            let unread = try queueOwn("login", shell: shell)
            XCTAssertTrue(unread.isError, "nothing of it was checked")
            XCTAssertEqual(queue.taskAsks, [])
            client.update { $0.isSignedIn = true }
            for _ in 0..<2 {
                let proposed = try queueOwn("login", shell: shell)
                XCTAssertFalse(proposed.isError, proposed.text)
                XCTAssertTrue(proposed.text.hasPrefix("Proposed: #12 is in the list of acme/widgets’s merge queue"), proposed.text)
            }
            XCTAssertEqual(queue.selection, [12])
            XCTAssertTrue(queue.nextList.isLeads)
            XCTAssertEqual(notices(to: "widgets", in: shell).count, 1, "the Lead hears of it once")
            passTaskQueues(shell, in: 60)
            XCTAssertNil(queue.engine)
            XCTAssertTrue(client.mutations.isEmpty)

            shell.requestMergeQueueStart(board: board, section: nil)
            let sheet = try XCTUnwrap(shell.mergeQueueConfirmation)
            waitUntil("the sheet read GitHub") { sheet.confirmation != nil }
            XCTAssertEqual(sheet.confirmation?.cadence, .train)
            try click(try XCTUnwrap(sheet.startButton))
            XCTAssertEqual(queue.engine?.startedBy, .user)
            XCTAssertEqual(queue.taskAsks.map(\.stage), [.queued])
            XCTAssertEqual(queue.taskAsks.map(\.queuedBy), [.user], "no merge of the task's own")
        }
    }

    @MainActor
    func testTasksThatEndCloseTogetherShareOneTrain() throws {
        try withTasks { shell, board, queue, client in
            for title in ["login", "api"] {
                let asked = try queueOwn(title, shell: shell)
                XCTAssertFalse(asked.isError, asked.text)
                XCTAssertTrue(asked.text.contains("leaves in the next train"), asked.text)
            }
            passTaskQueues(shell, in: 5)
            XCTAssertNil(queue.engine, "others may come")
            passTaskQueues(shell, in: 11)
            XCTAssertEqual(queue.engine?.entries.map(\.number), [12, 14])
            XCTAssertEqual(queue.engine?.cadence, .train)
            XCTAssertEqual(queue.engine?.startedBy, .task)
            XCTAssertEqual(queue.taskAsks.map(\.stage), [.queued, .queued])
            XCTAssertTrue(client.reads.contains(.pullRequestDetails(14, cadence: .train)))
            XCTAssertNil(shell.mergeQueueConfirmation)
            let again = try queueOwn("login", shell: shell)
            XCTAssertTrue(again.text.contains("already in the running merge queue"), again.text)
            queue.ask(MergeQueue.TaskAsk(number: 12, workspaceID: queue.taskAsks[0].workspaceID, agentUUID: "resumed", askedAt: 0, stage: .queued))
            XCTAssertEqual(queue.taskAsks.map(\.queuedBy), [.task, .task])
            let words = AgreementLog.shared.lines.load(spaceID: board.projectID).compactMap { line in
                if case .note(let note) = line { note } else { nil }
            }
            XCTAssertEqual(words, [], "nothing here is the user's yes")
        }
    }

    @MainActor
    func testATasksPullRequestWaitsForTheTrainAfterTheOneRunning() throws {
        try withRunningTrain { shell, board, queue, client in
            shell.changeSpaceDefaults(spaceID: board.projectID) { $0.tasksQueuePullRequests = true }
            Self.review(try XCTUnwrap(shell.workspaces.first { $0.title == "login" }), on: "feat/12", at: Self.a)
            let asked = try queueOwn("login", shell: shell)
            XCTAssertTrue(asked.text.hasPrefix("#12 rides the train after the one running."), asked.text)
            passTaskQueues(shell, in: 0)
            XCTAssertEqual(queue.engine?.entries.map(\.number), [14, 12])
            XCTAssertEqual(queue.engine?.addedByLead, true, "the Lead hears of its end")
            shell.changeSpaceDefaults(spaceID: board.projectID) { $0.tasksQueuePullRequests = nil }
            let again = try queueOwn("login", shell: shell)
            XCTAssertTrue(again.text.hasPrefix("#12 is already in the running merge queue"), again.text)
            XCTAssertEqual(queue.taskAsks.map(\.stage), [.queued])

            // Pushed since: it would leave its train at the head it was confirmed at.
            shell.changeSpaceDefaults(spaceID: board.projectID) { $0.tasksQueuePullRequests = true }
            client.update { Self.addReady([12: MQ.sha("e")], to: &$0) }
            Self.review(try XCTUnwrap(shell.workspaces.first { $0.title == "login" }), on: "feat/12", at: MQ.sha("e"))
            let pushed = try queueOwn("login", shell: shell)
            XCTAssertTrue(pushed.text.hasPrefix("#12 rides the train after the one running."), pushed.text)
            passTaskQueues(shell, in: 0)
            XCTAssertEqual(queue.engine?.entries.map(\.confirmedHead), [Self.b, MQ.sha("e")])
        }
    }

    @MainActor
    func testAPullRequestMergedElsewhereEndsItsAsk() throws {
        try withTasks { shell, _, queue, client in
            _ = try queueOwn("login", shell: shell)
            client.update { $0.merge(12, as: MQ.sha("e")) }
            passTaskQueues(shell, in: 11)
            XCTAssertNil(queue.engine)
            XCTAssertEqual(queue.taskAsks, [])
            XCTAssertEqual(queue.selection, [])
            XCTAssertEqual(notices(to: "login", in: shell).filter { $0.contains("merged or closed outside the merge queue") }.count, 1)
        }
    }

    @MainActor
    func testATaskNeverTouchesTheListTheUserPrepares() throws {
        try withTasks { shell, board, queue, _ in
            shell.addToMergeQueue(14, board: board, section: nil)
            let asked = try queueOwn("login", shell: shell)
            XCTAssertTrue(asked.text.hasPrefix("#12 waits. The Board’s list is the user’s"), asked.text)
            passTaskQueues(shell, in: 60)
            XCTAssertNil(queue.engine)
            XCTAssertEqual(queue.selection, [14])
            XCTAssertFalse(queue.nextList.isLeads)

            shell.removeFromMergeQueue(14, board: board, section: nil)
            passTaskQueues(shell, in: 0)
            XCTAssertEqual(queue.selection, [12], "listed once the list is free")
            shell.removeFromMergeQueue(12, board: board, section: nil)
            XCTAssertEqual(queue.taskAsks, [], "the user took it out")
            XCTAssertEqual(notices(to: "login", in: shell).filter { $0.contains("The user took #12 of acme/widgets out") }.count, 1)
        }
    }

    @MainActor
    func testAfterAStopTasksWaitForAPersonsStart() throws {
        try withTasks { shell, _, queue, _ in
            _ = try queueOwn("login", shell: shell)
            passTaskQueues(shell, in: 11)
            XCTAssertTrue(queue.isRunning)
            queue.stop(byLead: true)
            waitUntil("the queue stopped") { !queue.isRunning }
            XCTAssertEqual(notices(to: "login", in: shell), [], "a person's word, theirs to tell")
            let asked = try queueOwn("api", shell: shell)
            XCTAssertTrue(asked.text.hasPrefix("#14 waits. The last queue stopped (user)"), asked.text)
            passTaskQueues(shell, in: 60)
            XCTAssertFalse(queue.isRunning)

            let started = try callQueueTool(#"{"prs":[14],"cadence":"train"}"#, shell: shell)
            XCTAssertFalse(started.isError, started.text)
            passTaskQueues(shell, in: 60)
            XCTAssertEqual(queue.engine?.entries.map(\.number), [14, 12])
            queue.dropTaskAsks { _ in true }
            passTaskQueues(shell, in: 61)
            XCTAssertNil(shell.taskQueueHolds[queue.key], "the next hold is told anew")
        }
    }

    @MainActor
    func testNothingStartsOnceTheUserTakesThePermissionBack() throws {
        try withTasks { shell, board, queue, _ in
            _ = try queueOwn("login", shell: shell)
            XCTAssertEqual(queue.taskAsks.map(\.stage), [.due])
            // While the pass reads GitHub, then before the next one.
            shell.runTaskQueues(now: Date().timeIntervalSince1970 + 11 * 60)
            XCTAssertFalse(shell.pendingQueuePreflights.isEmpty)
            shell.changeSpaceDefaults(spaceID: board.projectID) { $0.tasksQueuePullRequests = nil }
            waitUntil("the pass") { shell.pendingQueuePreflights.isEmpty }
            XCTAssertNil(queue.engine)
            passTaskQueues(shell, in: 60)
            passTaskQueues(shell, in: 66)
            XCTAssertNil(queue.engine)
            XCTAssertEqual(queue.taskAsks.map(\.stage), [.due])
            XCTAssertEqual(notices(to: "widgets", in: shell).filter { $0.contains("#12 of acme/widgets can’t leave by themselves") }.count, 1)
            shell.changeSpaceDefaults(spaceID: board.projectID) { $0.tasksQueuePullRequests = true }
            passTaskQueues(shell, in: 67)
            XCTAssertEqual(queue.engine?.entries.map(\.number), [12], "allowed again")
        }
    }

    /// A squad is one task: any of its agents asks for all, whatever its column, and one hears what became of it.
    @MainActor
    func testOneAgentOfASquadQueuesItsPullRequest() throws {
        try withTasks { shell, _, queue, client in
            let squad = try XCTUnwrap(shell.workspaces.first { $0.title == "login" })
            squad.addColumn(cwd: squad.cwd)
            let columns = squad.columns, uuids = try columns.map { try XCTUnwrap($0.agentUUID) }
            squad.squad = Squad(shares: "Login", seats: zip(["Maker", "Critic"], uuids).map { (name: $0, role: "works", agentUUID: $1) })
            _ = try queueOwn("login", by: uuids[0], shell: shell)
            XCTAssertEqual(queue.taskAsks.map(\.agentUUID), [uuids[0]])

            let agents = [AgentStandIn(), AgentStandIn()]
            defer { agents.forEach { $0.remove() } }
            let take = { (column: ColumnState, names: [AgentHookEvent.Name]) in
                let pty = try XCTUnwrap(column.pty), snapshot = ProcessSnapshot()
                let process = try XCTUnwrap(pty.foregroundProcess(snapshot: snapshot))
                for name in names {
                    let event = AgentHookEvent(kind: .claude, name: name, agentUUID: column.agentUUID, sessionID: column.agentUUID,
                                               emitterProcess: process.instance, source: name == .sessionStart ? "startup" : nil,
                                               timestamp: Date().timeIntervalSince1970)
                    if name == .sessionStart { _ = column.admitClaudeHook(event, foregroundProcess: process, snapshot: snapshot) }
                    _ = pty.applyAgentHook(event, isUserFocused: false)
                }
            }
            let start = { (index: Int) in
                columns[index].onAgentAttention = { _ in }
                agents[index].launch(in: columns[index])
                let pty = try XCTUnwrap(columns[index].pty)
                waitUntil("its agent") { pty.runningAgent(snapshot: shell.shownReading()) == .claude }
                try take(columns[index], [.sessionStart, .userPromptSubmit])
            }
            let fail = { (minutes: Double, times: Int) in
                client.update { $0.checks[$0.pullRequests[12]?.headOid ?? ""] = MQ.checks(MQ.checkRun(id: 12, conclusion: "FAILURE")) }
                self.passTaskQueues(shell, in: minutes)
                waitUntil("the line in its prompt") {
                    shell.typeMissionMessages()
                    return agents[1].input.components(separatedBy: "#12 of acme/widgets couldn’t join the train").count == times + 1
                }
                client.update { $0.checks[$0.pullRequests[12]?.headOid ?? ""] = MQ.checks(MQ.checkRun(id: 12)) }
            }
            try start(1)
            try take(columns[1], [.stop])
            fail(11, 1)

            _ = try queueOwn("login", by: uuids[0], shell: shell)
            let asked = try queueOwn("login", by: uuids[1], shell: shell)
            XCTAssertTrue(asked.text.contains(" A line comes when it is merged"), asked.text)
            try start(0)
            let second = try queueOwn("login", by: uuids[0], shell: shell)
            XCTAssertTrue(second.text.contains("Critic asked first, and gets a line when"), second.text)
            XCTAssertEqual(queue.taskAsks.map(\.agentUUID), [uuids[1]], "Maker no longer ran when Critic asked")

            XCTAssertEqual(shell.mergeQueueBusyAgents(in: [squad.cwd.comparablePath], allWorktrees: []).count, 1, "Maker still works")
            try take(columns[0], [.stop])
            XCTAssertEqual(shell.mergeQueueBusyAgents(in: [squad.cwd.comparablePath], allWorktrees: []), [])

            try take(columns[1], [.userPromptSubmit, .stop])
            fail(11, 2)
            XCTAssertEqual(agents[0].input, "")
        }
    }

    /// A merge landed between two reads, or git failed on a folder: no fault of the pull request.
    @MainActor
    func testAReadingThatDoesntHoldTogetherIsReadAgain() throws {
        try withTasks { shell, _, queue, client in
            _ = try queueOwn("login", shell: shell)
            let tip = MQ.World().mainTip
            client.update { $0.mainTip = MQ.sha("f") }
            let login = try XCTUnwrap(shell.workspaces.first { $0.title == "login" }), runs = login.reviewRuns
            login.reviewRuns = [:]
            let asked = queue.taskAsks, head = try XCTUnwrap(runs[.codeReview]).head
            let unreviewed = try queueOwn("login", shell: shell)
            XCTAssertTrue(unreviewed.text.hasPrefix("#12: no code review ran on its branch"), "its head is known: \(unreviewed.text)")
            login.reviewRuns = runs
            let again = try queueOwn("login", shell: shell)
            XCTAssertFalse(again.isError, again.text)
            XCTAssertEqual(queue.taskAsks, asked, "the same ask, in its place")
            queue.dropTaskAsks { _ in true }
            _ = try queueOwn("login", shell: shell)
            XCTAssertEqual(queue.taskAsks.map(\.head), [head], "a push since would need another call")
            var read: MergeQueue.PullRequestSnapshot?
            client.update { read = $0.pullRequests.removeValue(forKey: 12) }
            queue.dropTaskAsks { _ in true }
            let unread = try queueOwn("login", shell: shell)
            XCTAssertFalse(unread.isError, unread.text)
            XCTAssertEqual(queue.taskAsks.map(\.head), [Self.a], "the Board’s open pull requests, read first, say it")
            client.update { $0.pullRequests[12] = read }
            _ = try queueOwn("login", shell: shell)
            XCTAssertEqual(queue.taskAsks.map(\.head), [head])
            passTaskQueues(shell, in: 11)
            XCTAssertEqual(queue.taskAsks.map(\.stage), [.due])
            client.update { $0.mainTip = tip }

            let folder = try XCTUnwrap(shell.workspaces.first { $0.title == "login" }).cwd
            let index = URL(fileURLWithPath: try BoardConfigSuggestionsTests.git(["rev-parse", "--path-format=absolute", "--git-path", "index"], at: folder)
                .trimmingCharacters(in: .whitespacesAndNewlines))
            let intact = try Data(contentsOf: index)
            try Data("no index".utf8).write(to: index)
            passTaskQueues(shell, in: 17)
            XCTAssertNil(queue.engine)
            XCTAssertEqual(queue.taskAsks.map(\.stage), [.due])
            XCTAssertEqual(shell.taskQueueHolds[queue.key]?.reason.contains("can’t be checked"), true)
            try intact.write(to: index)
            passTaskQueues(shell, in: 23)
            XCTAssertEqual(queue.engine?.entries.map(\.number), [12])
        }
    }

    @MainActor
    func testTheLeadHearsOfAPullRequestWhoseTaskClosedBeforeItsTrain() throws {
        try withTasks { shell, _, queue, _ in
            _ = try queueOwn("login", shell: shell)
            try XCTUnwrap(shell.workspaces.first { $0.title == "login" }).isInactive = true
            passTaskQueues(shell, in: 11)
            XCTAssertNil(queue.engine)
            XCTAssertEqual(queue.taskAsks, [])
            XCTAssertEqual(notices(to: "widgets", in: shell).filter { $0.contains("queued #12 of acme/widgets was closed before its train") }.count, 1)
        }
    }

    @MainActor
    func testAnAskStaysWithTheQueueAnotherNiruxRuns() throws {
        try withTasks { shell, _, queue, _ in
            _ = try queueOwn("login", shell: shell)
            guard shell.mergeQueueLockFolder.path.hasPrefix(root + "/") else { return XCTFail("the Mac's own locks") }
            let lock = try XCTUnwrap(MergeQueueLock.acquire(repository: MQ.widgets, folder: shell.mergeQueueLockFolder))
            defer { lock.release() }
            var engine = MergeQueue.Engine(settings: MQ.settings(), entries: [MQ.entry(12, head: Self.a)], cadence: .train)
            _ = engine.handle(.start, now: 0)
            MergeQueue.SavedQueue(engine: engine, dryRun: false, savedAt: Date()).save(to: try XCTUnwrap(queue.files?.state))
            queue.queueTaskAsks([12], by: .task)
            passTaskQueues(shell, in: 0)
            XCTAssertTrue(queue.runsElsewhere)
            XCTAssertEqual(queue.taskAsks.map(\.stage), [.queued])
        }
    }

    @MainActor
    func testATrainLeavesWithoutThePullRequestThatCantRide() throws {
        try withTasks { shell, _, queue, client in
            for title in ["login", "api"] { _ = try queueOwn(title, shell: shell) }
            client.update { $0.isSignedIn = false }
            passTaskQueues(shell, in: 11)
            XCTAssertNil(queue.engine)
            XCTAssertNotNil(shell.taskQueueHolds[queue.key], "gh isn't asked again at each refresh")
            client.update {
                $0.isSignedIn = true
                $0.baseRuns = [MQ.run(2, head: Self.a, conclusion: "failure")]
            }
            passTaskQueues(shell, in: 16)
            XCTAssertNil(queue.engine, "main is red")
            XCTAssertEqual(queue.taskAsks.map(\.stage), [.due, .due])
            let status = try callQueueTool("{}", tool: LeadTools.mergeQueueStatus, shell: shell).text
            XCTAssertTrue(status.contains("Asked by their tasks: #12 (leaves by itself), #14 (leaves by itself). Waiting: The last nightly"), status)

            client.update {
                $0.baseRuns = [MQ.run(3, head: Self.a)]
                $0.checks[$0.pullRequests[14]?.headOid ?? ""] = MQ.checks(MQ.checkRun(id: 14, conclusion: "FAILURE"))
            }
            passTaskQueues(shell, in: 17)
            XCTAssertNil(queue.engine, "read again every five minutes only")
            passTaskQueues(shell, in: 21)
            XCTAssertEqual(queue.engine?.entries.map(\.number), [12])
            XCTAssertEqual(queue.selection, [12])
            XCTAssertEqual(queue.taskAsks.map(\.number), [12])
            XCTAssertEqual(notices(to: "api", in: shell).filter { $0.contains("#14 of acme/widgets couldn’t join") }.count, 1)
            XCTAssertEqual(notices(to: "widgets", in: shell).filter { $0.contains("“api” isn’t running to read this: #14") }.count, 1)
            let refused = try queueOwn("api", shell: shell)
            XCTAssertTrue(refused.isError, refused.text)
            XCTAssertTrue(refused.text.contains("isn’t green on #14"), refused.text)
        }
    }

    /// A folder that left the branch is no way past its review.
    @MainActor
    func testATasksPullRequestNeedsItsCommitsAndItsReview() throws {
        try withTasks { shell, _, queue, _ in
            let login = try XCTUnwrap(shell.workspaces.first { $0.title == "login" })
            try "draft".write(toFile: login.cwd + "/draft.txt", atomically: true, encoding: .utf8)
            try BoardConfigSuggestionsTests.git(["add", "draft.txt"], at: login.cwd)
            let uncommitted = try queueOwn("login", shell: shell)
            XCTAssertTrue(uncommitted.isError, uncommitted.text)
            XCTAssertTrue(uncommitted.text.hasSuffix("they can still queue #12 on the Board."), uncommitted.text)

            login.reviewRuns = [:]
            let unreviewed = try queueOwn("api", shell: shell)
            XCTAssertFalse(unreviewed.isError, unreviewed.text)
            try XCTUnwrap(shell.workspaces.first { $0.title == "api" }).reviewRuns = [:]
            passTaskQueues(shell, in: 11)
            XCTAssertNil(queue.engine)
            XCTAssertEqual(notices(to: "api", in: shell).filter { $0.contains("couldn’t join") }.count, 1)
            let again = try queueOwn("api", shell: shell)
            XCTAssertTrue(again.isError, again.text)
            XCTAssertTrue(again.text.contains("no code review ran on its branch"), again.text)
            XCTAssertEqual(queue.taskAsks, [])
        }
    }

    /// Nobody reviewed what was pushed since: the train leaves without it, and its agent asks again after a review there.
    @MainActor
    func testATasksPullRequestNeedsACodeReviewOfItsHead() throws {
        try withTasks { shell, _, queue, client in
            let login = try XCTUnwrap(shell.workspaces.first { $0.title == "login" })
            let reviewed = try XCTUnwrap(login.reviewRuns[.codeReview]).head
            for title in ["login", "api"] { _ = try queueOwn(title, shell: shell) }
            let head = try push("login", number: 12, in: shell, to: client)
            let short = { MergeQueue.Engine.short($0) }
            let stale = "its code review ran on \(short(reviewed)), and its head is now \(short(head)): run /code-review again there."
            let told = { self.notices(to: "login", in: shell).filter { $0.contains("#12 of acme/widgets couldn’t join the train: " + stale) }.count }

            // A red nightly holds both: a review now may not be the last one it needs.
            client.update { $0.baseRuns = [MQ.run(2, head: Self.a, conclusion: "failure")] }
            passTaskQueues(shell, in: 11)
            XCTAssertEqual(queue.taskAsks.map(\.number), [12, 14])
            XCTAssertEqual(told(), 0)
            client.update { $0.baseRuns = [MQ.run(3, head: Self.a)] }
            passTaskQueues(shell, in: 17)
            XCTAssertEqual(queue.engine?.entries.map(\.number), [14])
            XCTAssertEqual(queue.taskAsks.map(\.number), [14])
            XCTAssertEqual(told(), 1)

            let refused = try queueOwn("login", shell: shell)
            XCTAssertTrue(refused.isError)
            XCTAssertTrue(refused.text.hasPrefix("#12: " + stale), refused.text)
            Self.review(login, on: "feat/login", at: head)
            let asked = try queueOwn("login", shell: shell)
            XCTAssertFalse(asked.isError, asked.text)

            // Reviewed again since, but its agent may not have read that review.
            let last = try push("login", number: 12, in: shell, to: client)
            Self.review(login, on: "feat/login", at: last)
            passTaskQueues(shell, in: 23)
            XCTAssertEqual(queue.engine?.entries.map(\.number), [14])
            XCTAssertEqual(notices(to: "login", in: shell).filter { $0.contains("pushed to since you asked, and its head is now \(short(last)).") }.count, 1)
            _ = try queueOwn("login", shell: shell)
            passTaskQueues(shell, in: 29)
            XCTAssertEqual(queue.engine?.entries.map(\.number), [14, 12])
            XCTAssertEqual(queue.engine?.entries.last?.confirmedHead, last)
        }
    }

    /// The user's rule for the Board and the Lead: a review on the branch.
    @MainActor
    func testAnEarlierReviewStillCountsForAProposalAndTheLead() throws {
        try withTasks(allowed: false) { shell, _, queue, client in
            _ = try push("login", number: 12, in: shell, to: client)
            let proposed = try queueOwn("login", shell: shell)
            XCTAssertTrue(proposed.text.hasPrefix("Proposed: #12"), proposed.text)
            XCTAssertFalse(proposed.text.contains("code review"), proposed.text)
            let started = try callQueueTool(#"{"prs":[12],"cadence":"train"}"#, shell: shell)
            XCTAssertFalse(started.isError, started.text)
            XCTAssertEqual(queue.engine?.entries.map(\.number), [12])
        }
    }

    @MainActor
    func testOnlyAnOpenTaskOnThisMacQueuesItsPullRequest() throws {
        try withTasks { shell, _, queue, _ in
            let login = try XCTUnwrap(shell.workspaces.first { $0.title == "login" })
            shell.addWorkspace(title: "linked", cwd: login.cwd, profileID: login.profileID, startedOutsideNirux: true)
            let outside = try queueOwn("linked", shell: shell)
            XCTAssertTrue(outside.isError)
            XCTAssertTrue(outside.text.contains("can't queue a pull request"), outside.text)
            login.isInactive = true
            let archived = try queueOwn("login", shell: shell)
            XCTAssertTrue(archived.isError)
            login.isInactive = false
            _ = try queueOwn("login", shell: shell)
            login.isInactive = true
            passTaskQueues(shell, in: 60)
            XCTAssertNil(queue.engine, "archived since")
            XCTAssertEqual(queue.taskAsks, [])
        }
    }

    @MainActor
    func testWhatATaskAskedOutlivesARelaunch() throws {
        try withTasks { shell, _, _, _ in
            _ = try queueOwn("login", shell: shell)
            try relaunch(shell) { relaunched, queue in
                XCTAssertEqual(queue.taskAsks.map(\.number), [12])
                passTaskQueues(relaunched, in: 11)
                XCTAssertEqual(queue.engine?.entries.map(\.number), [12])
                XCTAssertEqual(queue.engine?.startedBy, .task)
            }
        }
    }

    /// #14 lands, then its nightly fails before the train of #12.
    @MainActor
    func testATasksAgentHearsWhatBecameOfItsPullRequest() throws {
        try withAdditionBehindTheLeadsTrain(nightly: "failure", beforeIt: { shell, board in
            let queue = shell.mergeQueue(projectID: board.projectID, repository: MQ.widgets)
            guard let login = shell.workspaces.first(where: { $0.title == "login" }), let agent = login.columns.first?.agentUUID else { return }
            for (number, stage) in [(14, MergeQueue.TaskAsk.Stage.queued), (12, .due)] {
                queue.ask(.init(number: number, workspaceID: login.id, agentUUID: agent, askedAt: 1, stage: stage, queuedBy: .task))
            }
        }, { shell, board, queue, land in
            land("the nightly failed") { !queue.isRunning }
            let told = notices(to: "login", in: shell)
            XCTAssertEqual(told.filter { $0.contains("#14 of acme/widgets is merged") }.count, 1, "\(told)")
            XCTAssertEqual(told.filter { $0.contains("stopped (postMerge) before #12 merged") }.count, 1, "\(told)")
            XCTAssertEqual(queue.taskAsks.map(\.stage), [.due])
            shell.changeSpaceDefaults(spaceID: board.projectID) { $0.tasksQueuePullRequests = true }
            for minutes in [60.0, 62, 66, 72] { passTaskQueues(shell, in: minutes) }
            XCTAssertFalse(queue.isRunning, "a queue that stopped by itself is the Lead’s or the user’s to start again")
            XCTAssertEqual(shell.pendingLeadNotices.filter { $0.text.contains("#12 of acme/widgets can’t leave by themselves yet") }.count, 1)
            let intents = AgreementLog.shared.lines.load(spaceID: board.projectID).compactMap { line in
                if case .intent(let intent) = line { intent } else { nil }
            }
            XCTAssertEqual(intents.map(\.isAskedByTask), [true])
        })
    }

    /// What Nirux tells the Lead agrees with what queue_merge answers.
    @MainActor
    func testTheLeadIsToldWhenTheListItsAdditionWaitsInBecameTheUsers() throws {
        try withAdditionLeftByAFailedNightly(whileItRuns: { $0.addToMergeQueue(16, board: $1, section: nil) }, { shell, _, queue, notice in
            XCTAssertEqual(queue.selection, [12, 16])
            XCTAssertTrue(notice.hasSuffix(" The Board's list is the user's now, so queue_merge would be refused: suggest yours to them "
                + "in this conversation."), notice)
            let refused = try callQueueTool(#"{"prs":[12],"cadence":"train"}"#, shell: shell)
            XCTAssertTrue(refused.text.hasPrefix("The user is preparing acme/widgets's queue (#12, #16)"), refused.text)
        })
    }

    /// On the Board: the list takes a pull request while a train runs, and
    /// the repository's menu confirms it in a sheet of the train's cadence.
    @MainActor
    func testTheBoardAddsToARunningTrainThroughTheSheet() throws {
        try withRunningTrain { shell, board, queue, _ in
            shell.addToMergeQueue(12, board: board, section: nil)
            XCTAssertEqual(queue.additions, [12])
            waitUntil("the menu offers it") {
                board.view.stages.content?.sections.first?.menu.contains(.addToTrain(count: 1, blocked: nil)) == true
            }
            shell.requestMergeQueueStart(board: board, section: nil)
            let sheet = try XCTUnwrap(shell.mergeQueueConfirmation)
            waitUntil("the sheet read GitHub") { sheet.confirmation != nil }
            XCTAssertEqual(sheet.confirmation?.joinsRunningTrain, true)
            XCTAssertEqual(sheet.confirmation?.entries.map(\.number), [12])
            XCTAssertEqual(sheet.cadencePicker?.itemTitles, ["Train"])
            XCTAssertEqual(sheet.startButton?.title, "Add to Next Train")
            try click(try XCTUnwrap(sheet.startButton))
            XCTAssertNil(shell.mergeQueueConfirmation, "added: the sheet is gone")
            XCTAssertEqual(queue.engine?.entries.map(\.number), [14, 12])
            XCTAssertEqual(queue.additions, [])
            XCTAssertEqual(sheet.isAskedByLead, false)
            XCTAssertEqual(queue.engine?.addedByLead, false, "the user's own addition")
        }
    }

    @MainActor
    func testLeadAutoStartOptInIgnoresOnlyMissingLocalReview() throws {
        let client = FakeQueueClient()
        try withBoard(queueClient: client) { shell, board in
            let login = try XCTUnwrap(shell.projectWorkspaces(of: board.projectID).first { $0.title == "login" })
            shell.refreshGitContextNow(for: login)
            waitUntil("login git context") { login.gitBranch == "feat/login" && login.gitContext?.identity.head != nil }
            let loginHead = try XCTUnwrap(login.gitContext?.identity.head)
            let queue = shell.mergeQueue(projectID: board.projectID, repository: MQ.widgets)

            var green = MQ.World()
            green.pullRequests[12] = MQ.pullRequest(12, head: loginHead, branch: "feat/login")
            green.details[12] = MergeQueue.PullRequestDetails(
                title: "Login", files: ["Login.swift"], hasMoreFiles: false, head: loginHead, baseBranch: "main", allPathsKnown: true
            )
            green.checks[loginHead] = MQ.checks(MQ.checkRun(id: 1))
            green.baseRuns = [MQ.run(1, head: Self.a)]
            client.update { $0 = green }

            _ = try callQueueTool(#"{"prs":[12]}"#, shell: shell)
            guard case .ask(let id, let card)? = shell.askRequests.first?.kind else { return XCTFail("the user is asked") }
            XCTAssertTrue(card.lines.first?.warnings.first?.contains("No code review yet") == true, "\(card.lines)")
            shell.answerAsk(id, .no)

            shell.changeSpaceDefaults(spaceID: board.projectID) { $0.leadStartsMergeQueue = true }
            let refused = try callQueueTool(#"{"prs":[12]}"#, shell: shell)
            XCTAssertTrue(refused.isError, refused.text)
            XCTAssertTrue(refused.text.contains("No code review yet"), refused.text)
            XCTAssertNil(queue.engine)

            // Turning on the opt-in still enforces other warnings like workflow edits.
            shell.changeSpaceDefaults(spaceID: board.projectID) { $0.leadStartsMergeQueueWithoutLocalReview = true }
            client.update {
                $0.details[12] = .init(
                    title: "Login CI", files: [".github/workflows/test.yml"], hasMoreFiles: false,
                    head: loginHead, baseBranch: "main", allPathsKnown: true
                )
            }
            let workflowBlocked = try callQueueTool(#"{"prs":[12]}"#, shell: shell)
            XCTAssertTrue(workflowBlocked.isError, workflowBlocked.text)
            XCTAssertTrue(workflowBlocked.text.contains(".github/workflows/"), workflowBlocked.text)
            XCTAssertNil(queue.engine)

            // With only missing local review remaining, opt-in allows Lead auto-start.
            client.update { $0 = green }
            let started = try callQueueTool(#"{"prs":[12]}"#, shell: shell)
            XCTAssertFalse(started.isError, started.text)
            XCTAssertEqual(queue.engine?.entries.map(\.number), [12])
            shell.stopMergeQueue(board: board, section: nil)
        }
    }

    /// A train paused for want of a runner, or with its checks not done, goes on from the Board's button, or when the Lead asks for its pull
    /// requests again: no second confirmation, and nothing composed, opened or run again.
    @MainActor
    func testAPausedTrainIsResumedFromTheBoardAndByTheLeadWithoutASheet() throws {
        let client = FakeQueueClient()
        try withBoard(queueClient: client) { shell, board in
            let queue = shell.mergeQueue(projectID: board.projectID, repository: MQ.widgets)
            let settings = try XCTUnwrap(board.sections.first.flatMap { board.loaded(for: $0)?.queueSettings })
            let head = MQ.sha("9")
            let engine = MergeQueue.Engine(settings: settings, entries: [MQ.entry(12, head: Self.a), MQ.entry(14, head: Self.b)],
                                           cadence: .train)
            var paused = MergeQueue.SavedQueue(engine: engine, dryRun: false, savedAt: Date())
            paused.status = .stopped
            paused.train = MergeQueue.Train(
                branch: "nirux-train/paused", base: MQ.sha("0"), head: head,
                parts: [.init(number: 12, commit: MQ.sha("7")), .init(number: 14, commit: head)],
                number: 900, commits: [MQ.sha("7"), head, Self.a, Self.b], step: .waitingForChecks
            )
            client.update {
                $0.pullRequests[12] = MQ.pullRequest(12, head: Self.a, branch: "feat/login")
                $0.pullRequests[14] = MQ.pullRequest(14, head: Self.b, branch: "feat/api")
                $0.pullRequests[900] = MQ.pullRequest(900, head: head, branch: "nirux-train/paused")
                $0.checks[head] = MQ.checks(MQ.checkRun(id: 1, status: "IN_PROGRESS", conclusion: nil))
            }
            let header = try self.header(of: board)
            @MainActor func pause(_ kind: MergeQueue.StopReason.Kind = .runner) throws {
                MergeQueueController.waitForFiles()
                let reason = MergeQueue.StopReason(kind: kind, message: "Train #900 waits.")
                paused.stopReason = reason
                for index in paused.entries.indices { paused.entries[index].step = .stopped(reason) }
                paused.save(to: try XCTUnwrap(queue.files?.state))
                queue.reloadSaved()
                queue.onChange?()
                waitUntil("Resume on the Board") { header.startButton.title == "Resume Train #900" }
            }
            @MainActor func resumed() {
                XCTAssertNil(shell.mergeQueueConfirmation, "no second confirmation")
                XCTAssertTrue(queue.isRunning)
                waitUntil("the train's checks read again") { client.reads.contains(.checks(head)) }
                XCTAssertEqual(queue.engine?.train?.number, 900)
                XCTAssertEqual(queue.engine?.entries.map(\.step), [.inTrain, .inTrain])
            }
            let ask = #"{"prs":[12,14],"cadence":"train"}"#

            try pause(.checksUnfinished)
            XCTAssertEqual(queue.selection, [12, 14])
            // A Lead that may not start queues leaves it to the user.
            let told = try callQueueTool(ask, shell: shell)
            XCTAssertFalse(told.isError, told.text)
            XCTAssertTrue(told.text.hasSuffix("waits to be resumed with #12, #14: tell the user, who presses Resume on the Board."), told.text)
            XCTAssertFalse(queue.isRunning)
            try BoardStagesClicks.click(header.startButton)
            resumed()
            shell.stopMergeQueue(board: board, section: nil)
            waitUntil("the queue stopped") { !queue.isRunning }
            XCTAssertNil(queue.resumableTrain, "a queue the user stopped is never resumed")
            let clicks = AgreementLog.shared.lines.load(spaceID: board.projectID).compactMap { line in
                if case .note(let note) = line { note } else { nil }
            }
            XCTAssertEqual(clicks.map(\.word), [.yes, .no], "Resume, then Stop")
            XCTAssertEqual(clicks.first?.asked.map(\.pullRequest.number), [12, 14])

            try pause(.checksUnfinished)
            shell.changeSpaceDefaults(spaceID: board.projectID) { $0.leadStartsMergeQueue = true }
            let answer = try callQueueTool(ask, shell: shell)
            XCTAssertFalse(answer.isError, answer.text)
            XCTAssertTrue(answer.text.hasPrefix("Resumed "), answer.text)
            resumed()
            XCTAssertEqual(queue.engine?.addedByLead, true, "the Lead hears of the end of what it resumed")
            shell.stopMergeQueue(board: board, section: nil)
            waitUntil("the queue stopped again") { !queue.isRunning }

            // Taken back meanwhile, the Lead isn't told to queue it again.
            try pause(.checksUnfinished)
            queue.takeBack([14], agreed: [14], at: [Self.b], heardBy: [])
            let rest = try callQueueTool(ask, shell: shell)
            XCTAssertTrue(rest.text.hasSuffix("The user took back their yes to #14: leave it out unless they bring it up."), rest.text)
            XCTAssertFalse(rest.text.contains("queue it again"), rest.text)
            shell.stopMergeQueue(board: board, section: nil)
            waitUntil("it stopped too") { !queue.isRunning }
            queue.clearSelection()

            // Unless the user agreed again since.
            try pause(.checksUnfinished)
            queue.takeBack([14], agreed: [14], at: [Self.b], heardBy: [])
            shell.mergeAsks.yeses.note([MergeVersion(number: 14, head: Self.b)], on: nil, by: nil, answer: "again", at: Date().timeIntervalSince1970,
                                       as: .standing, in: queue.key)
            let agreed = try callQueueTool(ask, shell: shell)
            XCTAssertTrue(agreed.text.hasSuffix(" #14 isn't in this queue: queue it again now, for the train after."), agreed.text)
            shell.stopMergeQueue(board: board, section: nil)
            waitUntil("it stopped once more") { !queue.isRunning }
            queue.clearSelection()

            // With other Board Settings the train isn't the Lead's to resume: its call is a Start like any other.
            var other = paused
            other.requiredChecks = ["another"]
            MergeQueueController.waitForFiles()
            other.save(to: try XCTUnwrap(queue.files?.state))
            queue.reloadSaved()
            let ordinary = try callQueueTool(ask, shell: shell)
            XCTAssertTrue(ordinary.text.hasPrefix("The user is preparing acme/widgets's queue (#12, #14)"), ordinary.text)
            XCTAssertFalse(queue.isRunning)

            // A train the Lead resumed that often already is the user's to resume.
            paused.train?.resumes = MergeQueue.Limits.leadResumes
            try pause()
            let capped = try callQueueTool(ask, shell: shell)
            XCTAssertTrue(capped.isError, capped.text)
            XCTAssertTrue(capped.text.hasSuffix("was 3 times already: tell the user, who presses Resume on the Board."), capped.text)
            XCTAssertFalse(queue.isRunning)

            // Stop Queue and Quit leaves a train that waits for its checks as it is: the next launch offers to resume it.
            try BoardStagesClicks.click(header.startButton)
            resumed()
            var confirm: ((Bool) -> Void)?
            shell.sideEffects.comeToFront = {}
            shell.sideEffects.confirmQuitWithMergeQueue = { _, _, _, _, answer in confirm = answer }
            var quits: [Bool] = []
            XCTAssertEqual(shell.mergeQueueTerminateReply { quits.append($0) }, .terminateLater)
            waitUntil("the question") { confirm != nil }
            confirm?(true)
            waitUntil("the quit") { quits == [true] }
            XCTAssertEqual(queue.saved?.stopReason?.kind, .interrupted)
            XCTAssertEqual(queue.resumableTrain?.number, 900)
        }
    }

    /// Even in a list of its own, a Lead's other queue would leave open the train that waits to be resumed.
    @MainActor
    func testALeadsOtherQueueDoesNotTakeThePlaceOfItsTrainLeftToResume() throws {
        let client = FakeQueueClient()
        client.update { Self.addReady([12: Self.a], to: &$0) }
        try withBoard(queueClient: client) { shell, board in
            let queue = shell.mergeQueue(projectID: board.projectID, repository: MQ.widgets)
            let settings = try XCTUnwrap(board.sections.first.flatMap { board.loaded(for: $0)?.queueSettings })
            let engine = MergeQueue.Engine(settings: settings, entries: [MQ.entry(14, head: Self.b)], cadence: .train)
            var paused = MergeQueue.SavedQueue(engine: engine, dryRun: false, savedAt: Date())
            let reason = MergeQueue.StopReason(kind: .runner, message: "Train #900 waits.")
            paused.status = .stopped
            paused.stopReason = reason
            paused.entries[0].step = .stopped(reason)
            paused.train = MergeQueue.Train(branch: "nirux-train/paused", base: MQ.sha("0"), head: MQ.sha("9"),
                                            parts: [.init(number: 14, commit: MQ.sha("9"))], number: 900,
                                            commits: [MQ.sha("9"), Self.b], step: .waitingForChecks)
            queue.proposeSelection([14], repository: MQ.widgets)
            @MainActor func leave(_ saved: MergeQueue.SavedQueue) throws {
                MergeQueueController.waitForFiles()
                saved.save(to: try XCTUnwrap(queue.files?.state))
                queue.reloadSaved()
                XCTAssertEqual(queue.resumableTrain?.number, 900)
                XCTAssertTrue(queue.nextList.isLeads)
            }
            let another = #"{"prs":[12],"cadence":"train"}"#
            @MainActor func refused(_ arguments: String, _ next: String) throws {
                let reply = try callQueueTool(arguments, shell: shell)
                XCTAssertEqual(reply.text, "acme/widgets's train #900 waits to be resumed, and another queue would leave it open: " + next)
                XCTAssertTrue(reply.isError)
                XCTAssertEqual(queue.selection, [14], "Resume stays on the Board")
            }
            let usersResume = "tell the user, who presses Resume on the Board."
            let leadsResume = "first queue #14 again with cadence train, then the others ride the train after."

            try leave(paused)
            _ = try callQueueTool(another, shell: shell)
            guard case .ask(let id, let card)? = shell.askRequests.first?.kind else { return XCTFail("the user decides") }
            XCTAssertEqual(card.warnings.first, "This takes the place of train #900, which waits to be resumed: it stays open on GitHub.")
            shell.answerAsk(id, .no)
            shell.changeSpaceDefaults(spaceID: board.projectID) { $0.leadStartsMergeQueue = true }
            try refused(another, leadsResume)
            try refused(#"{"prs":[14]}"#, leadsResume)
            var resumedOften = paused
            resumedOften.train?.resumes = MergeQueue.Limits.leadResumes
            try leave(resumedOften)
            try refused(another, usersResume)
            // Other Board Settings since: all its pull requests go through a Start, nothing less.
            var otherSettings = paused
            otherSettings.requiredChecks = ["another"]
            try leave(otherSettings)
            try refused(another, leadsResume)
            let start = try callQueueTool(#"{"prs":[14,12],"cadence":"train"}"#, shell: shell)
            XCTAssertTrue(start.text.hasPrefix("The Lead couldn’t start the queue."), start.text)
        }
    }

    @MainActor
    func testLeadStatusAndStopFollowAnInFlightMergeThroughItsJournal() throws {
        var world = MQ.World()
        world.pullRequests[14] = MQ.pullRequest(14, head: Self.b)
        world.checks[Self.b] = MQ.checks(MQ.checkRun(id: 1))
        let client = HeldMutationClient(world: world)
        try withBoard(queueClient: client) { shell, board in
            let queue = shell.mergeQueue(projectID: board.projectID, repository: MQ.widgets)
            let status = { try self.callQueueTool("{}", tool: LeadTools.mergeQueueStatus, shell: shell).text }
            let stop = { try self.callQueueTool("{}", tool: LeadTools.stopMergeQueue, shell: shell) }
            queue.addToSelection(90, repository: MQ.widgets)
            let idle = try status()
            XCTAssertTrue(idle.contains("Phase: idle"), idle)
            XCTAssertTrue(idle.contains("#90 (closed or stale)"), idle)
            XCTAssertTrue(idle.contains("Lead auto-start: disabled"), idle)
            shell.changeSpaceDefaults(spaceID: board.projectID) { $0.leadStartsMergeQueue = true }
            let enabledStatus = try status()
            XCTAssertTrue(enabledStatus.contains("Lead auto-start: enabled\n"), enabledStatus)
            shell.changeSpaceDefaults(spaceID: board.projectID) { $0.leadStartsMergeQueueWithoutLocalReview = true }
            let withoutReviewStatus = try status()
            XCTAssertTrue(withoutReviewStatus.contains("Lead auto-start: enabled (without local review required)\n"), withoutReviewStatus)
            shell.changeSpaceDefaults(spaceID: board.projectID) { $0.leadStartsMergeQueueWithoutLocalReview = nil }
            let noRun = try stop()
            XCTAssertTrue(noRun.isError)
            XCTAssertTrue(noRun.text.contains("No queue is running here"), noRun.text)
            XCTAssertNil(queue.start(settings: MQ.settings(), entries: [MQ.entry(14, head: Self.b), MQ.entry(12, head: Self.a)]))
            defer { client.release() }
            waitUntil("merge command in flight") { client.isHoldingMutation }
            let running = try status()
            for field in ["Phase: running", "Cadence: Standard", "Current PR: #14", "merging #14", "Remaining PRs: #12", "Started by: user"] {
                XCTAssertTrue(running.contains(field), running)
            }
            shell.changeSpaceDefaults(spaceID: board.projectID) { $0.leadStartsMergeQueue = nil }
            let disabled = try stop()
            XCTAssertTrue(disabled.isError)
            XCTAssertTrue(disabled.text.contains("Space Settings › Lead"), disabled.text)
            XCTAssertEqual(queue.engine?.phase, .running)
            shell.changeSpaceDefaults(spaceID: board.projectID) { $0.leadStartsMergeQueue = true }
            let accepted = try stop()
            XCTAssertFalse(accepted.isError, accepted.text)
            XCTAssertTrue(accepted.text.contains("next command"), accepted.text)
            XCTAssertTrue(try status().contains("Phase: stopping"))
            client.release()
            waitUntil("in-flight merge answered") { !queue.isRunning }
            let ended = try status()
            for field in ["Phase: ended", "Current PR: #14", "Stopped by Lead", "already sent, answered"] {
                XCTAssertTrue(ended.contains(field), ended)
            }
            let journal = try XCTUnwrap(ended.components(separatedBy: "Recent journal entries:\n").last)
            XCTAssertTrue(journal.contains("Stopped by Lead"), journal)
            XCTAssertLessThanOrEqual(journal.split(separator: "\n").count, 10)
        }
    }

    @MainActor
    func testLeadStatusReadsClosedBoardAndReportsMissingSettings() throws {
        let lines = (1...12).map { MergeQueue.Journal.Line(time: "now", pr: nil, step: "queue", result: "entry-\($0).") }
        try withBoard(previousJournal: lines) { shell, board in
            let location = try XCTUnwrap(shell.projectBoardLocation(projectID: board.projectID))
            location.workspace.closeColumn(at: try XCTUnwrap(location.workspace.columns.firstIndex { $0 === location.column }))
            XCTAssertNil(shell.projectBoardLocation(projectID: board.projectID))
            let status = try callQueueTool(#"{"repo":"ACME/WIDGETS"}"#, tool: LeadTools.mergeQueueStatus, shell: shell)
            XCTAssertFalse(status.isError, status.text)
            XCTAssertTrue(status.text.contains("Phase: idle"), status.text)
            XCTAssertTrue(status.text.contains("Build: dry run"), status.text)
            XCTAssertFalse(status.text.contains("entry-2."), status.text)
            XCTAssertTrue(status.text.contains("entry-3."), status.text)
            XCTAssertTrue(status.text.hasSuffix("entry-12."), status.text)
            try FileManager.default.removeItem(at: XCTUnwrap(BoardConfigStore(spaceID: board.projectID)).fileURL)
            let missing = try callQueueTool("{}", tool: LeadTools.mergeQueueStatus, shell: shell)
            XCTAssertTrue(missing.isError)
            XCTAssertTrue(missing.text.contains(ChangeSetupTool.name), missing.text)
        }
    }

    @MainActor
    func testLeadRefusesToStopOrReplaceAQueueRunningElsewhere() throws {
        try withBoard(queueClient: FakeQueueClient()) { shell, board in
            let queue = shell.mergeQueue(projectID: board.projectID, repository: MQ.widgets)
            let lock = try XCTUnwrap(MergeQueueLock.acquire(repository: MQ.widgets, folder: shell.mergeQueueLockFolder))
            defer { lock.release() }
            let engine = MergeQueue.Engine(settings: MQ.settings(), entries: [MQ.entry(14, head: Self.b)])
            MergeQueue.SavedQueue(engine: engine, dryRun: false, savedAt: Date()).save(to: try XCTUnwrap(queue.files?.state))
            shell.changeSpaceDefaults(spaceID: board.projectID) { $0.leadStartsMergeQueue = true }
            let status = try callQueueTool("{}", tool: LeadTools.mergeQueueStatus, shell: shell)
            XCTAssertTrue(status.text.contains("Phase: running elsewhere"), status.text)
            let stop = try callQueueTool("{}", tool: LeadTools.stopMergeQueue, shell: shell)
            XCTAssertTrue(stop.isError)
            XCTAssertTrue(stop.text.contains("another Nirux"), stop.text)
            let replace = try callQueueTool(#"{"prs":[12],"replace":true}"#, shell: shell)
            XCTAssertTrue(replace.isError)
            XCTAssertTrue(queue.selection.isEmpty)
        }
    }

    @MainActor
    func testBoardPrunesClosedLeftoversFromAStoppedQueue() throws {
        let engine = MergeQueue.Engine(settings: MQ.settings(), entries: [14, 99, 12].map { MQ.entry($0, head: Self.a) })
        var saved = MergeQueue.SavedQueue(engine: engine, dryRun: true, savedAt: Date())
        saved.status = .stopped
        let world = MergeQueueFlowTests.GitHubWorld(pullRequests: [12: Self.a, 14: Self.b])
        try withBoard(world: world, saved: saved) { shell, board in
            let queue = shell.mergeQueue(projectID: board.projectID, repository: MQ.widgets)
            XCTAssertEqual(queue.selection, [14, 12])
            XCTAssertEqual(queue.saved?.entries.map(\.number), [14, 99, 12])
        }
    }

    @MainActor
    func testLeadQueueMergePrunesClosedNumbersAndProtectsAnOpenUserSelection() throws {
        let world = MergeQueueFlowTests.GitHubWorld(pullRequests: [12: Self.a, 14: Self.b])
        try withBoard(world: world) { shell, board in
            let queue = shell.mergeQueue(projectID: board.projectID, repository: MQ.widgets)
            let proposal = #"{"prs":[14]}"#
            [99, 12].forEach { queue.addToSelection($0, repository: MQ.widgets) }
            let refused = try callQueueTool(proposal, shell: shell)
            XCTAssertTrue(refused.isError)
            XCTAssertTrue(refused.text.contains("queue (#12)"), refused.text)
            XCTAssertEqual(queue.selection, [12])
            XCTAssertNil(shell.mergeQueueConfirmation)

            queue.clearSelection()
            queue.addToSelection(99, repository: MQ.widgets)
            let accepted = try callQueueTool(proposal, shell: shell)
            XCTAssertFalse(accepted.isError, accepted.text)
            XCTAssertEqual(queue.selection, [])
            XCTAssertEqual(shell.askRequests.count, 1)
        }
    }

    /// A pull request opened since the Board's last read, the Board off
    /// screen: queue_merge reads the open pull requests then, and proposes it.
    @MainActor
    func testTheLeadQueuesAPullRequestOpenedWhileTheBoardWasOffScreen() throws {
        try withBoardOffScreen { shell, _, client, openReads in
            client.openPullRequests = Self.withPullRequest16
            let queued = try callQueueTool(#"{"prs":[16]}"#, shell: shell)
            XCTAssertFalse(queued.isError, queued.text)
            XCTAssertTrue(queued.text.contains("to merge #16 at ccccccc of acme/widgets"), queued.text)
            XCTAssertEqual(openReads(), 1)
        }
    }

    @MainActor
    func testTheLeadsQueueRefusesAPullRequestNotOpenOnlyAfterReading() throws {
        try withBoardOffScreen { shell, board, _, openReads in
            let refused = try callQueueTool(#"{"prs":[99]}"#, shell: shell) { board.reload() }
            XCTAssertTrue(refused.isError)
            XCTAssertEqual(refused.text, "#99 isn't an open pull request of acme/widgets.")
            XCTAssertEqual(openReads(), 1, "one read, a Refresh during it all the same")
        }
    }

    @MainActor
    func testTheLeadsQueueSaysWhenTheOpenReadFails() throws {
        try withBoardOffScreen { shell, _, client, _ in
            client.failures = ["acme/widgets": .noAnswer("gh took longer than 30 s")]
            let failed = try callQueueTool(#"{"prs":[16]}"#, shell: shell)
            XCTAssertTrue(failed.isError)
            XCTAssertEqual(failed.text, "Nirux couldn't read the open pull requests of acme/widgets (gh took longer than 30 s): "
                + "nothing was queued, try again.")
            client.failures = ["acme/widgets": .notSignedIn(nil)]
            let signedOut = try callQueueTool(#"{"prs":[16]}"#, shell: shell)
            XCTAssertTrue(signedOut.text.hasSuffix(": nothing was queued, tell the user."), signedOut.text)
            let reset = Date(timeIntervalSince1970: 1_790_619_350)
            client.failures = ["acme/widgets": .rateLimited(resetAt: reset)]
            let limited = try callQueueTool(#"{"prs":[16]}"#, shell: shell)
            XCTAssertTrue(limited.text.hasSuffix(", try again after \(reset.formatted(date: .omitted, time: .shortened))."), limited.text)
        }
    }

    /// Board Settings saved with another repository while queue_merge reads:
    /// nothing is proposed for a repository the Lead didn't ask for.
    @MainActor
    func testTheLeadsQueueStopsWhenTheRepositoryChangesDuringItsRead() throws {
        try withBoardOffScreen { shell, board, client, _ in
            client.openPullRequests = Self.withPullRequest16
            let hold = DispatchGroup()
            hold.enter()
            client.holdOpenReads = hold
            let changed = try callQueueTool(#"{"prs":[16]}"#, shell: shell) {
                defer { hold.leave() }
                let gadgets = BoardConfig(
                    repository: "acme/gadgets", baseBranch: "main", requiredChecks: ["test"], postMergeWorkflow: .workflow("nightly.yml")
                )
                if case .failure(let error) = try XCTUnwrap(BoardConfigStore(spaceID: board.projectID)).save(gadgets) { XCTFail(error.message) }
                board.reload()
                waitUntil("Board Settings name acme/gadgets") { board.reads.values.contains { $0.name == "acme/gadgets" } }
            }
            XCTAssertEqual(changed.text, "acme/widgets's Board closed or its queue settings changed while Nirux read its pull requests: "
                + "check the Board, then try again.")
            XCTAssertTrue(changed.isError)
            XCTAssertNil(shell.mergeQueueConfirmation)
        }
    }

    /// An open list with a row Nirux can't read is incomplete: it can't say
    /// a pull request isn't open, so the preflight decides, and reading it
    /// again while it stands wouldn't say more.
    @MainActor
    func testAnIncompleteOpenListLeavesThePullRequestToThePreflight() throws {
        try withBoardOffScreen { shell, _, client, openReads in
            client.openPullRequests = #"[{"number": 20},"# + Self.boardPullRequests.dropFirst()
            let proposed = try callQueueTool(#"{"prs":[16]}"#, shell: shell)
            XCTAssertFalse(proposed.isError, proposed.text)
            XCTAssertEqual(openReads(), 1)
            let again = try callQueueTool(#"{"prs":[18]}"#, shell: shell)
            XCTAssertTrue(again.text.hasPrefix("The user wasn’t asked. #18: "), again.text)
            XCTAssertEqual(openReads(), 1)
        }
    }

    @MainActor
    func testClearQueueMenuWorksForInvisibleSelectionsAndRespectsConfirmationAndQuit() throws {
        let world = MergeQueueFlowTests.GitHubWorld(pullRequests: [12: Self.a])
        try withBoard(world: world) { shell, board in
            let queue = shell.mergeQueue(projectID: board.projectID, repository: MQ.widgets)
            let header = try self.header(of: board)
            XCTAssertNil(header.contextMenu()?.item(withTitle: "Clear Queue"))
            queue.addToSelection(99, repository: MQ.widgets)
            try BoardStagesClicks.choose("Clear Queue", in: header.contextMenu())
            XCTAssertTrue(queue.selection.isEmpty)
            XCTAssertNil(header.contextMenu()?.item(withTitle: "Clear Queue"))

            queue.addToSelection(12, repository: MQ.widgets)
            try BoardStagesClicks.click(header.startButton)
            let sheet = try XCTUnwrap(shell.mergeQueueConfirmation)
            let blocked = try XCTUnwrap(header.contextMenu()?.item(withTitle: "Clear Queue"))
            XCTAssertFalse(blocked.isEnabled)
            XCTAssertTrue(blocked.toolTip?.contains("confirmation sheet") == true)
            queue.addToSelection(99, repository: MQ.widgets)
            let lastRead = board.reads.values.first?.pullRequestsReadAt
            board.reload()
            waitUntil("the Board refreshed with the sheet open") { board.reads.values.first?.pullRequestsReadAt != lastRead }
            XCTAssertEqual(queue.selection, [12, 99])
            sheet.dismiss()
            shell.mergeQueueQuit = .init { _ in }
            shell.renderProjectBoard(board)
            let quitting = try XCTUnwrap(header.contextMenu()?.item(withTitle: "Clear Queue"))
            XCTAssertFalse(quitting.isEnabled)
            XCTAssertTrue(quitting.toolTip?.contains("quit") == true)
            shell.mergeQueueQuit = nil
        }
    }

    @MainActor
    func testAQueueStartsFromTheBoardThroughTheSheetInTheUsersOrder() throws {
        let world = MergeQueueFlowTests.GitHubWorld(pullRequests: [12: Self.a, 14: Self.b])
        try withBoard(world: world) { shell, board in
            // A click on a line's Merge station, Add to Queue in another's menu: the list goes by number.
            try BoardStagesClicks.pressMerge(try line("feat/api", in: board))
            waitUntil("#14 is queued") { (BoardStagesClicks.shownLine("feat/api", in: board)?.line.offer?.change) == .remove }
            try BoardStagesClicks.choose("Add to Queue", in: try line("login", in: board).contextMenu())
            waitUntil("#12 is queued") { (BoardStagesClicks.shownLine("login", in: board)?.line.offer?.change) == .remove }
            let queue = shell.mergeQueue(projectID: board.projectID, repository: MQ.widgets)
            XCTAssertEqual(queue.selection, [12, 14])
            XCTAssertEqual(try line("login", in: board).line.tooltips.stations[.merge], "Remove from Queue")
            let header = try self.header(of: board)
            BoardStagesClicks.layOut(header)
            XCTAssertFalse(header.dryRunBadge.isHidden, "a dev build's queue is a dry run, and says so")
            XCTAssertTrue(header.dryRunBadge.toolTip?.hasSuffix("\nThis build: NIRUX_STATE_DIR is set.") == true,
                          "and why: \(header.dryRunBadge.toolTip ?? "")")
            XCTAssertEqual(header.startButton.title, "Start Dry Run… · 2")
            XCTAssertEqual(header.queueLabel.stringValue, "2 pull requests queued")

            XCTAssertTrue(header.journalButton.isHidden)
            try BoardStagesClicks.click(header.startButton)
            let sheet = try XCTUnwrap(shell.mergeQueueConfirmation)
            XCTAssertFalse(header.startButton.isEnabled, "one sheet at a time")
            waitUntil("the sheet read GitHub") { sheet.confirmation != nil }
            let confirmation = try XCTUnwrap(sheet.confirmation)
            XCTAssertEqual(confirmation.refusals, [])
            XCTAssertEqual(confirmation.entries.map(\.number), [12, 14])
            XCTAssertEqual(confirmation.entries.map(\.head), [Self.a, Self.b], "the heads GitHub has now")
            XCTAssertEqual(Array(sheet.lines.prefix(2)), [
                MergeQueueConfirmationPanel.dryRunExplanation, "This build: NIRUX_STATE_DIR is set."
            ])
            XCTAssertTrue(sheet.lines.contains("1. #12  Change 12"), "\(sheet.lines)")
            XCTAssertTrue(sheet.lines.contains("A real queue would publish 2 nightlies, one after each merge. This dry run publishes none."))
            XCTAssertEqual(sheet.startButton?.title, "Start Dry Run")
            XCTAssertTrue(world.answeredOffMain, "the sheet read GitHub off the main thread")

            // The user's order: #14 first.
            try click(try XCTUnwrap(sheet.moveButtons.first?.down))
            XCTAssertEqual(sheet.confirmation?.entries.map(\.number), [14, 12])
            XCTAssertTrue(sheet.lines.contains("1. #14  Change 14"))
            try click(try XCTUnwrap(sheet.startButton))
            XCTAssertNil(shell.mergeQueueConfirmation, "started: the sheet is gone")

            XCTAssertEqual(queue.engine?.entries.map(\.number), [14, 12])
            waitUntil("the dry run stops at its first mutation") { !queue.isRunning }
            guard case .stopped(let reason)? = queue.engine?.phase else { return XCTFail("not stopped") }
            XCTAssertEqual(reason.kind, .dryRun)
            XCTAssertTrue(reason.message.contains("gh pr merge 14"), reason.message)
            XCTAssertEqual(world.mergedNumbers, [], "a dry run merges nothing")
            XCTAssertEqual(world.forbiddenCalls, [])
            XCTAssertFalse(world.allCalls.contains { $0.first == "pr" && $0.dropFirst().first == "merge" })

            waitUntil("the board shows where it stopped") { header.queueLabel.stringValue.hasPrefix("Stopped: Dry run") }
            XCTAssertEqual(queue.selection, [14, 12], "both still in the next Start's list, in the user's order")
            XCTAssertEqual(header.startButton.title, "Start Dry Run… · 2")
            let notice = try XCTUnwrap(shell.statusBar.queueNotice)
            XCTAssertTrue(notice.text.hasPrefix("Queue (dry run) stopped: Dry run"), notice.text)
        }
    }

    @MainActor
    func testEverySheetOpensInStandardAndStartsOnlyTheSelectedCadenceAsADryRun() throws {
        let world = MergeQueueFlowTests.GitHubWorld(pullRequests: [12: Self.a, 14: Self.b])
        try withBoard(world: world) { shell, board in
            try BoardStagesClicks.pressMerge(try line("login", in: board))
            waitUntil("#12 is queued") { BoardStagesClicks.shownLine("login", in: board)?.line.offer?.change == .remove }
            try BoardStagesClicks.pressMerge(try line("feat/api", in: board))
            waitUntil("#14 is queued") { BoardStagesClicks.shownLine("feat/api", in: board)?.line.offer?.change == .remove }
            let header = try self.header(of: board)
            let queue = shell.mergeQueue(projectID: board.projectID, repository: MQ.widgets)
            for cadence in [MergeQueue.Cadence.batchPostMerge, .expressDisjoint, .train] {
                try BoardStagesClicks.click(header.startButton)
                let sheet = try XCTUnwrap(shell.mergeQueueConfirmation)
                waitUntil("the cadence picker is ready") { sheet.cadencePicker != nil }
                let picker = try XCTUnwrap(sheet.cadencePicker)
                XCTAssertEqual(sheet.confirmation?.cadence, .standard)
                XCTAssertEqual(picker.titleOfSelectedItem, "Standard")
                XCTAssertTrue(sheet.lines.contains { $0.contains("publish 2 nightlies") })
                XCTAssertTrue(try XCTUnwrap(picker.item(withTitle: cadence.title)).isEnabled)
                picker.selectItem(withTitle: cadence.title)
                XCTAssertTrue(picker.sendAction(picker.action, to: picker.target))
                XCTAssertEqual(sheet.confirmation?.cadence, cadence)
                XCTAssertTrue(sheet.lines.contains(cadence == .train
                    ? "A real queue would land 2 pull requests into main in one train: one run of the required checks, then nightly.yml once. This dry run changes nothing on GitHub."
                    : "A real queue would verify nightly.yml once, on the final merge of 2 pull requests. This dry run publishes nothing."))
                try click(try XCTUnwrap(sheet.startButton))
                waitUntil("the dry run stops") { !queue.isRunning }
                guard case .stopped(let reason)? = queue.engine?.phase else { return XCTFail("queue did not stop") }
                XCTAssertEqual(reason.kind, .dryRun)
                if cadence == .train {
                    XCTAssertTrue(reason.message.contains("git push --porcelain --force-with-lease=refs/heads/nirux-train/"), reason.message)
                }
                XCTAssertEqual(queue.saved?.effectiveCadence, cadence)
                XCTAssertEqual(world.mergedNumbers, [])
                waitUntil("Start is ready again") { header.startButton.isEnabled && !header.startButton.isHidden }
            }
        }
    }

    @MainActor
    func testStopFromTheBoardEndsAWaitingQueue() throws {
        // Checks still running: the queue waits between looks.
        let world = MergeQueueFlowTests.GitHubWorld(pullRequests: [12: Self.a, 14: Self.b], testConclusion: nil)
        try withBoard(world: world) { shell, board in
            try BoardStagesClicks.pressMerge(try line("login", in: board))
            waitUntil("#12 is queued") { (BoardStagesClicks.shownLine("login", in: board)?.line.offer?.change) == .remove }
            let header = try self.header(of: board)
            try BoardStagesClicks.click(header.startButton)
            let sheet = try XCTUnwrap(shell.mergeQueueConfirmation)
            waitUntil("the sheet read GitHub") { sheet.startButton?.isEnabled == true }
            try click(try XCTUnwrap(sheet.startButton))

            let queue = shell.mergeQueue(projectID: board.projectID, repository: MQ.widgets)
            waitUntil("the queue waits for the checks between two looks") { queue.waitsBetweenLooks }
            waitUntil("the line says so") { (BoardStagesClicks.shownLine("login", in: board)?.line.phrase.text) == "Auto · Waiting for checks" }
            BoardStagesClicks.layOut(header)
            XCTAssertTrue(header.startButton.isHidden)
            XCTAssertFalse(header.stopButton.isHidden, "Stop is in reach while it runs")
            XCTAssertEqual(board.view.stages.runningQueueViews.map(\.queue.title), ["acme/widgets"], "and at the Board's foot")
            XCTAssertNil(header.contextMenu()?.item(withTitle: "Clear Queue"))
            try BoardStagesClicks.click(header.journalButton)
            let runningJournal = try XCTUnwrap(board.view.window?.attachedSheet as? MergeQueueJournalPanel)
            waitUntil("the running journal was read") { runningJournal.snapshot != nil }
            XCTAssertFalse(runningJournal.resolveButton.isEnabled)
            XCTAssertTrue(runningJournal.resolveButton.toolTip?.contains("queue is running") == true)
            try click(runningJournal.doneButton)
            waitUntil("the running journal closed") { board.view.window?.attachedSheet == nil }
            try BoardStagesClicks.click(header.stopButton)
            XCTAssertFalse(queue.isRunning)
            XCTAssertEqual(header.queueLabel.stringValue, "Stopped: Stopped by the user. · 1 pull request queued")
            BoardStagesClicks.layOut(header)
            XCTAssertTrue(header.stopButton.isHidden)
            XCTAssertEqual(header.startButton.isEnabled, true, "a new Start opens a new sheet")
            XCTAssertEqual(board.view.stages.runningQueueViews.count, 0)

            try BoardStagesClicks.click(header.journalButton)
            let journal = try XCTUnwrap(board.view.window?.attachedSheet as? MergeQueueJournalPanel)
            waitUntil("the journal includes Stop") { journal.snapshot?.entriesText.contains("Stopped by the user.") == true }
            let snapshot = try XCTUnwrap(journal.snapshot)
            XCTAssertTrue(journal.resolveButton.isHidden)
            XCTAssertEqual(snapshot.status, "Stopped: Stopped by the user.")
            XCTAssertTrue(snapshot.title.contains("Dry Run"))
            XCTAssertEqual(snapshot.link?.absoluteString, "https://github.com/acme/widgets/pull/12")
            journal.pasteboard = NSPasteboard.withUniqueName()
            defer { journal.pasteboard.releaseGlobally() }
            try click(journal.copyButton)
            XCTAssertEqual(journal.pasteboard.string(forType: .string), snapshot.copyText)

            let files = try XCTUnwrap(queue.files)
            MergeQueue.Journal(url: files.journal).append([.init(time: "later", pr: 12, step: "queue", result: "refreshed")])
            try click(journal.refreshButton)
            waitUntil("Refresh reads the latest line") { journal.snapshot?.entriesText.hasSuffix("refreshed") == true }
            try click(journal.doneButton)
            waitUntil("the journal closed") { board.view.window?.attachedSheet == nil }
        }
    }

    @MainActor
    func testJournalOpensFromItsRotatedFileWithoutSavedState() throws {
        let world = MergeQueueFlowTests.GitHubWorld(pullRequests: [12: Self.a])
        let last = MergeQueue.Journal.Line(time: "now", pr: 12, step: "preflight", result: "Stopped: draft")
        try withBoard(world: world, isDryRun: false, previousJournal: [last]) { shell, board in
            let header = try self.header(of: board)
            waitUntil("the Board found the rotated live journal") { !header.journalButton.isHidden }
            var opened: [URL] = []
            shell.sideEffects.openURL = { opened.append($0) }
            try BoardStagesClicks.click(header.journalButton)
            let panel = try XCTUnwrap(board.view.window?.attachedSheet as? MergeQueueJournalPanel)
            waitUntil("the stop is shown") { panel.copyButton.isEnabled }
            let snapshot = try XCTUnwrap(panel.snapshot)
            XCTAssertEqual(snapshot.status, last.result)
            XCTAssertFalse(snapshot.title.contains("Dry Run"))
            let scroll = try XCTUnwrap(panel.contentView?.subviews.compactMap { $0 as? NSScrollView }.first)
            let text = try XCTUnwrap(scroll.documentView as? NSTextView)
            XCTAssertTrue(text.string.hasPrefix("Stopped: draft\nOpen on GitHub"))
            XCTAssertTrue(text.string.hasSuffix("now · #12 · preflight · Stopped: draft"))
            let index = (text.string as NSString).range(of: "Open on GitHub").location
            let link = try XCTUnwrap(text.textStorage?.attribute(.link, at: index, effectiveRange: nil) as? URL)
            XCTAssertTrue(panel.textView(text, clickedOnLink: link, at: index))
            XCTAssertEqual(opened.map(\.absoluteString), ["https://github.com/acme/widgets/pull/12"])
            try click(panel.doneButton)
        }
    }

    /// #14 is based on #10's branch, merged: Retarget bases it on `main`
    /// off the main thread, then the board reads the pull requests again.
    /// No queue starts, so the live client is never called.
    @MainActor
    func testRetargetFromTheBoardChangesTheBaseThenReadsAgain() throws {
        let client = ProjectBoardFlowTests.FakeGitHub(
            openPullRequests: Self.retargetPullRequests, mergedPullRequests: Self.mergedBase,
            runs: ProjectBoardGitHubTests.postMergeRuns
        )
        let world = MergeQueueFlowTests.GitHubWorld(pullRequests: [12: Self.a, 14: Self.b])
        try withBoard(world: world, boardClient: client, isDryRun: false) { shell, board in
            waitUntil("#10 reads merged") {
                (BoardStagesClicks.shownLine("feat/api", in: board)?.line.phrase.link) == .retarget(number: 14, onto: "main")
            }
            XCTAssertEqual(try line("feat/api", in: board).line.phrase.text, "Base #10 merged · Retarget to main")
            // GitHub refuses: the repository's pill says why, until Refresh.
            client.retargetFailure = .refused(status: 422, message: "Validation Failed")
            try BoardStagesClicks.pressLink(try line("feat/api", in: board))
            let header = try self.header(of: board)
            waitUntil("the refusal shows") { header.pill.status?.toolTip?.contains("Retarget #14: Validation Failed (HTTP 422)") == true }
            XCTAssertEqual(header.pill.status?.tone, .error)
            XCTAssertTrue(board.view.refreshButton.toolTip?.contains("Retarget #14: Validation Failed (HTTP 422)") == true, "and under Refresh")
            client.retargetFailure = nil
            try BoardStagesClicks.click(board.view.refreshButton)
            waitUntil("Refresh clears it") { header.pill.status?.tone != .error && BoardStagesClicks.wasUpdated(board) }

            let callsBeforeRetarget = client.calls.count
            try BoardStagesClicks.choose("Retarget to main", in: try line("feat/api", in: board).contextMenu())
            waitUntil("the pull requests are read after retargeting") {
                let calls = client.calls.dropFirst(callsBeforeRetarget).map(\.what)
                guard let retarget = calls.firstIndex(of: "retarget acme/widgets #14 main") else { return false }
                return calls[retarget...].contains("pr open acme/widgets")
            }
            XCTAssertEqual(client.calls.filter { $0.what.hasPrefix("retarget") }.map(\.what),
                           ["retarget acme/widgets #14 main", "retarget acme/widgets #14 main"])
            // A pull request none of the section's lines has: not retargeted.
            let section = try XCTUnwrap(board.view.stages.content?.sections.first?.id)
            shell.performBoardLink(.retarget(number: 99, onto: "main"), line: nil, section: section, board: board)
            RunLoop.main.run(until: Date().addingTimeInterval(1))
            XCTAssertFalse(client.calls.contains { $0.what.contains("#99") })

            // The confirmation sheet locks the list: the link held under the pointer, or the offer of a line held so,
            // changes nothing, and says why.
            try BoardStagesClicks.pressMerge(try line("login", in: board))
            waitUntil("#12 is queued") { (BoardStagesClicks.shownLine("login", in: board)?.line.offer?.change) == .remove }
            try BoardStagesClicks.click(header.startButton)
            XCTAssertNotNil(shell.mergeQueueConfirmation)
            waitUntil("the link goes") { (BoardStagesClicks.shownLine("feat/api", in: board)?.line.phrase.link) == nil }
            let locked = "The confirmation sheet is open: change the list once it closes."
            shell.performBoardLink(.retarget(number: 14, onto: "main"), line: nil, section: section, board: board)
            XCTAssertEqual(shell.toast?.message, locked)
            shell.toast?.removeFromSuperview()
            shell.toast = nil
            shell.performBoardOffer(BoardStages.QueueOffer(change: .remove, number: 12), section: section, board: board)
            XCTAssertEqual(shell.toast?.message, locked)
            XCTAssertEqual(shell.mergeQueue(projectID: board.projectID, repository: MQ.widgets).selection, [12])
            RunLoop.main.run(until: Date().addingTimeInterval(0.5))
            XCTAssertEqual(client.calls.filter { $0.what.hasPrefix("retarget") }.count, 2, "no third retarget")
            XCTAssertFalse(client.calls.contains(where: \.onMainThread), "gh never runs on the main thread")
        }
    }

    /// A dev build can't retarget: the words stay, as no link, the menu's
    /// item is disabled and says why.
    @MainActor
    func testADryRunBuildDoesNotRetarget() throws {
        let client = ProjectBoardFlowTests.FakeGitHub(
            openPullRequests: Self.retargetPullRequests, mergedPullRequests: Self.mergedBase,
            runs: ProjectBoardGitHubTests.postMergeRuns
        )
        let world = MergeQueueFlowTests.GitHubWorld(pullRequests: [12: Self.a, 14: Self.b])
        try withBoard(world: world, boardClient: client) { shell, board in
            waitUntil("#10 reads merged") {
                (BoardStagesClicks.shownLine("feat/api", in: board)?.line.phrase.text) == "Base #10 merged · Retarget to main"
            }
            let api = try line("feat/api", in: board)
            BoardStagesClicks.layOut(api)
            XCTAssertNil(api.line.phrase.link)
            XCTAssertTrue(api.linkLabel.isHidden)
            let item = try XCTUnwrap(api.contextMenu()?.items.first { $0.title == "Retarget to main" })
            XCTAssertFalse(item.isEnabled)
            XCTAssertNotNil(item.toolTip)
            // Even if it were clicked, the shell refuses.
            let section = try XCTUnwrap(board.view.stages.content?.sections.first?.id)
            shell.performBoardLink(.retarget(number: 14, onto: "main"), line: api.line.id, section: section, board: board)
            shell.performProjectBoardAction(.retarget(number: 14, base: "main"), board: board)
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            XCTAssertFalse(client.calls.contains { $0.what.hasPrefix("retarget") })
        }
    }

    @MainActor
    func testRestoredTimeoutOpensConfirmationForOnlyTheRemainingPR() throws {
        let head = "8c757e0" + String(repeating: "a", count: 33)
        let timeout = MergeQueue.StopReason(kind: .checks, message:
            "After 30 minutes, required checks are still missing or running on 8c757e0: test. If runners are busy, raise the checks timeout in Board Settings.")
        let engine = MergeQueue.Engine(settings: MQ.settings(), entries: [
            MQ.entry(660, head: Self.a), MQ.entry(708, head: Self.b, branch: "feat/login")
        ])
        var saved = MergeQueue.SavedQueue(engine: engine, dryRun: false, savedAt: Date().addingTimeInterval(-3 * 3600))
        saved.status = .stopped
        saved.current = 1
        saved.stopReason = timeout
        saved.entries[0].step = .done
        saved.entries[0].mergeCommit = MQ.sha("c")
        saved.entries[1].heads.append(head)
        saved.entries[1].step = .stopped(timeout)
        let open = """
        [{"number":708,"state":"OPEN","headRefName":"feat/login","headRefOid":"\(head)","baseRefName":"main",
          "title":"Speed up macOS tests","headRepository":{"name":"widgets"},"headRepositoryOwner":{"login":"acme"},
          "isDraft":false,"mergeable":"MERGEABLE","url":"https://github.com/acme/widgets/pull/708",
          "statusCheckRollup":[{"name":"test","workflowName":"Tests","status":"COMPLETED","conclusion":"SUCCESS"}]},
         {"number":14,"state":"OPEN","headRefName":"feat/api","headRefOid":"\(Self.b)","baseRefName":"main",
          "title":"Update the API","headRepository":{"name":"widgets"},"headRepositoryOwner":{"login":"acme"},
          "isDraft":true,"mergeable":"MERGEABLE","url":"https://github.com/acme/widgets/pull/14","statusCheckRollup":[]}]
        """
        let client = ProjectBoardFlowTests.FakeGitHub(openPullRequests: open, runs: ProjectBoardGitHubTests.postMergeRuns)
        let world = MergeQueueFlowTests.GitHubWorld(pullRequests: [708: head])
        try withBoard(world: world, boardClient: client, isDryRun: false, saved: saved) { shell, board in
            let header = try self.header(of: board)
            XCTAssertTrue(header.queueLabel.stringValue.contains("#708 queue timed out"))
            XCTAssertTrue(header.queueLabel.stringValue.hasSuffix("test passed on 8c757e0"))
            XCTAssertEqual(header.startButton.title, "Retry #708…")
            let login = try line("login", in: board).line
            XCTAssertEqual(login.phrase.text, "Queued · awaiting Start")
            var inputs = try XCTUnwrap(board.builtStages.last?.key.inputs)
            let aged = board.keptStagesContent(inputs, now: Date().addingTimeInterval(3600))
            let stale = try XCTUnwrap(aged.sections.first)
            XCTAssertTrue(stale.queue?.status?.hasSuffix("Current checks unknown") == true)
            XCTAssertEqual(stale.queue?.start?.title, "Start… · 1")
            XCTAssertEqual(stale.lines.units.flatMap(\.lines).first { $0.id == login.id }?.phrase.text, "GitHub status outdated")

            inputs.readings[login.id, default: .init()].activity = .needsYou("Ship this version?", action: .decide)
            let asking = board.stagesContent(inputs).content
            XCTAssertEqual(asking.inputStatus, "1 needs you · login")
            let current = try XCTUnwrap(asking.sections.first)
            XCTAssertEqual(current.lines.units.flatMap(\.lines).first { $0.id == login.id }?.phrase.text, "Decide · Ship this version?")
            XCTAssertEqual(current.queue?.start?.title, "Retry #708…")
            XCTAssertEqual(world.callCount, 0)
            try BoardStagesClicks.click(header.startButton)
            let sheet = try XCTUnwrap(shell.mergeQueueConfirmation)
            waitUntil("the retry read #708") { sheet.confirmation != nil }
            let confirmation = try XCTUnwrap(sheet.confirmation)
            XCTAssertEqual(confirmation.entries.map(\.number), [708])
            XCTAssertEqual(confirmation.entries.map(\.head), [head])
            XCTAssertEqual(confirmation.settings.requiredChecks, ["test"])
            XCTAssertFalse(shell.mergeQueue(projectID: board.projectID, repository: MQ.widgets).isRunning)
            sheet.dismiss()
            XCTAssertEqual(world.mergedNumbers, [])
            XCTAssertEqual(world.forbiddenCalls, [])
        }
    }

    @MainActor
    func testJournalRefusesMissingWorktreeAndRechecksTheRepositoryLockAndSavedStop() throws {
        let saved = MQ.stoppedConflict(number: 14, branch: "feat/api")
        let world = MergeQueueFlowTests.GitHubWorld(pullRequests: [14: Self.b])
        try withBoard(world: world, isDryRun: false, saved: saved) { shell, board in
            let header = try self.header(of: board)
            try BoardStagesClicks.click(header.journalButton)
            let panel = try XCTUnwrap(board.view.window?.attachedSheet as? MergeQueueJournalPanel)
            waitUntil("the stopped journal was read") { panel.snapshot != nil }
            XCTAssertFalse(panel.resolveButton.isEnabled)
            XCTAssertTrue(panel.resolveButton.toolTip?.contains("No worktree") == true)

            let queue = shell.mergeQueue(projectID: board.projectID, repository: MQ.widgets)
            let conflict = try XCTUnwrap(MergeQueue.Conflict(saved: saved, repository: MQ.widgets, dryRun: false))
            let lock = try XCTUnwrap(MergeQueueLock.acquire(repository: MQ.widgets, folder: shell.mergeQueueLockFolder))
            guard case .failure(.lockedElsewhere) = queue.lockForResolution(of: conflict) else {
                return XCTFail("Another Nirux holds the live repository lock")
            }
            lock.release()
            var replaced = saved
            replaced.status = .finished
            replaced.save(to: try XCTUnwrap(queue.files?.state))
            guard case .failure(.invalidEntry) = queue.lockForResolution(of: conflict) else {
                return XCTFail("A newer queue replaced the conflict shown")
            }
            try click(panel.doneButton)
        }
    }

    @MainActor
    func testStoppedConflictPreparesOnlyTheChosenAgentsDraft() throws {
        let saved = MQ.stoppedConflict()
        let world = MergeQueueFlowTests.GitHubWorld(pullRequests: [12: Self.a])
        try withBoard(world: world, isDryRun: false, saved: saved) { shell, board in
            let login = try XCTUnwrap(shell.projectWorkspaces(of: board.projectID).first { $0.title == "login" })
            let main = try XCTUnwrap(shell.projectWorkspaces(of: board.projectID).first { $0.title == "widgets" })
            let header = try self.header(of: board)
            try BoardStagesClicks.click(header.journalButton)
            let panel = try XCTUnwrap(board.view.window?.attachedSheet as? MergeQueueJournalPanel)
            let id = try XCTUnwrap(board.view.stages.content?.sections.first?.id)
            board.view.stages.onJournal?(id)
            XCTAssertEqual(board.view.window?.sheets, [panel])
            waitUntil("the stopped journal was read") { panel.snapshot != nil }
            XCTAssertFalse(panel.resolveButton.isEnabled)
            XCTAssertTrue(panel.resolveButton.toolTip?.contains("No agent") == true)

            let agents = [AgentStandIn(), AgentStandIn(), AgentStandIn()]
            defer { agents.forEach { $0.remove() } }
            var columns: [ColumnState] = []
            for (agent, space) in zip(agents, [main, login, login]) {
                space.addColumn(command: agent.command(), cwd: space.cwd)
                let column = try XCTUnwrap(space.columns.last)
                let pty = try XCTUnwrap(column.pty)
                waitUntil("Claude in the new terminal") { pty.foregroundProcess(snapshot: shell.shownReading())?.name == "claude" }
                let process = try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot())).instance
                for name in [AgentHookEvent.Name.sessionStart, .userPromptSubmit, .stop] {
                    _ = pty.applyAgentHook(.init(kind: .claude, name: name, sessionID: "s", emitterProcess: process,
                                                 timestamp: Date().timeIntervalSince1970), isUserFocused: false)
                }
                columns.append(column)
            }
            panel.refreshResolution(snapshot: ProcessSnapshot())
            let menu = try XCTUnwrap(panel.resolveButton.menu)
            XCTAssertEqual(menu.items.count, 2)
            XCTAssertTrue(menu.items.allSatisfy { $0.title.contains("login") })
            let selected = try XCTUnwrap(menu.items.last)
            let pty = try XCTUnwrap(columns[2].pty)
            // Keep the old menu item, then type a draft before choosing it.
            pty.sendRaw("my draft")
            try BoardStagesClicks.choose(selected.title, in: menu)
            let queue = shell.mergeQueue(projectID: board.projectID, repository: MQ.widgets)
            waitUntil("the remaining agent is offered") { panel.resolveButton.isEnabled && panel.resolveButton.menu == nil }
            XCTAssertEqual(agents[2].input, "my draft")
            XCTAssertIdentical(board.view.window?.attachedSheet, panel)

            try BoardConfigSuggestionsTests.git(["switch", "-q", "-c", "another-branch"], at: login.cwd)
            try click(panel.resolveButton)
            waitUntil("the checkout change refused the paste") { panel.resolveButton.isEnabled && panel.sheetParent != nil }
            XCTAssertEqual(agents[1].input, "")
            try BoardConfigSuggestionsTests.git(["switch", "-q", "feat/login"], at: login.cwd)
            try click(panel.resolveButton)
            let expected = "PR #12 conflicts with `main`. Run `git pull`, then `git merge origin/main`, "
                + "resolve the conflicts, run the tests, commit and push. Don't rebase or force-push."
            waitUntil("the selected column is focused with the complete draft") {
                shell.activeWorkspace === login && login.columns[login.focusedIndex] === columns[1]
                    && agents[1].input.hasSuffix("\u{1b}[201~")
            }
            XCTAssertEqual(agents[1].input, "\u{1b}[200~" + expected + "\u{1b}[201~")
            XCTAssertEqual(agents[0].input, "")
            XCTAssertEqual(agents[2].input, "my draft")
            XCTAssertFalse(queue.isRunning)
            XCTAssertEqual(queue.saved?.stopReason, saved.stopReason)
            XCTAssertEqual(queue.saved?.entries, saved.entries)
            XCTAssertEqual(queue.selection, [12])
            XCTAssertEqual(world.callCount, 0)
        }
    }

    // MARK: - Helpers

    /// A shell in a window with the board of a project whose repository is
    /// acme/widgets, a workspace in its main checkout and one in the login
    /// worktree, the board read.
    @MainActor
    func withBoard(
        world: MergeQueueFlowTests.GitHubWorld = .init(pullRequests: [:]),
        queueClient injectedClient: (any MergeQueueGitHub)? = nil,
        boardClient: ProjectBoardFlowTests.FakeGitHub? = nil,
        isDryRun: Bool = true,
        saved: MergeQueue.SavedQueue? = nil,
        previousJournal: [MergeQueue.Journal.Line] = [],
        _ body: (NiruxShellView, ProjectBoardController) throws -> Void
    ) throws {
        let stateDirectory = root + "/state"
        try FileManager.default.createDirectory(atPath: stateDirectory, withIntermediateDirectories: true)
        useStateFolder(stateDirectory)
        let queueClient = GitHubCLIQueueClient(gh: world.run, git: MQ.git)
        let shell = makeShell(
            queueClient: injectedClient
                ?? (isDryRun ? DryRunQueueClient(wrapped: queueClient, reason: "NIRUX_STATE_DIR is set") : queueClient),
            boardClient: boardClient ?? ProjectBoardFlowTests.FakeGitHub(
                openPullRequests: Self.boardPullRequests, runs: ProjectBoardGitHubTests.postMergeRuns
            )
        )
        let window = show(shell)
        defer { close(shell, window) }
        let space = shell.workspaceStore.createProfile(named: "Board")
        shell.setTeam(true, spaceID: space.id)
        if saved != nil || !previousJournal.isEmpty {
            let files = try XCTUnwrap(MergeQueue.Files(projectID: space.id, repository: MQ.widgets,
                                                       stateDirectory: URL(fileURLWithPath: stateDirectory), dryRun: isDryRun))
            saved?.save(to: files.state)
            MergeQueue.Journal(url: files.journal.appendingPathExtension("1")).append(previousJournal)
        }
        let repo = root + "/widgets"
        try BoardConfigSuggestionsTests.makeRepository(at: repo, remote: "https://github.com/acme/widgets.git")
        let login = root + "/widgets.feat-login"
        try BoardConfigSuggestionsTests.git(["worktree", "add", "-q", "-b", "feat/login", login], at: repo)
        let store = try XCTUnwrap(BoardConfigStore(spaceID: space.id))
        let config = BoardConfig(
            repository: "acme/widgets", baseBranch: "main", requiredChecks: ["test"], postMergeWorkflow: .workflow("nightly.yml")
        )
        if case .failure(let error) = store.save(config) { XCTFail(error.message) }
        shell.addWorkspace(title: "widgets", cwd: repo, profileID: space.id)
        shell.addWorkspace(title: "login", cwd: login, profileID: space.id)
        shell.switchToWorkspace(try XCTUnwrap(shell.workspaces.firstIndex { $0.title == "widgets" }))
        shell.openProjectBoard()
        let board = try XCTUnwrap(shell.projectBoardLocation(projectID: space.id)?.board)
        // Git commands run one after another: a loaded runner takes seconds to start each one.
        waitUntil("the worktrees listed", timeout: .gitWork) { board.local != nil }
        waitUntil("the lines") {
            board.view.stages.content?.sections.first?.lines.withoutTask.flatMap(\.lines).contains { $0.pullRequest == "#14" } == true
        }
        // #14 has no worktree: under "Pull requests without a task", folded.
        let section = try XCTUnwrap(board.view.stages.content?.sections.first?.id)
        try BoardStagesClicks.click(try XCTUnwrap(board.view.stages.foldButton(section: section)))
        try body(shell, board)
    }

    @MainActor
    private func makeShell(
        queueClient: (any MergeQueueGitHub)?, boardClient: any ProjectBoardGitHub, lockFolder: String = "/locks", willRestoreState: Bool = false
    ) -> NiruxShellView {
        _ = NSApplication.shared
        let shell = NiruxShellView(frame: NSRect(x: 0, y: 0, width: 1600, height: 900), willRestoreState: willRestoreState)
        shell.stopHeartbeat()
        shell.projectBoardClient = boardClient
        shell.mergeQueueClient = queueClient
        shell.mergeQueueLockFolder = URL(fileURLWithPath: root + lockFolder)
        return shell
    }

    @MainActor
    private func show(_ shell: NiruxShellView) -> NSWindow {
        let window = NSWindow(contentRect: shell.frame, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = shell
        return window
    }

    @MainActor
    private func close(_ shell: NiruxShellView, _ window: NSWindow) {
        for queue in shell.mergeQueues.values { queue.stop() }
        shell.mergeQueueConfirmation?.dismiss()
        window.close()
    }

    /// A new shell on the files `shell` wrote, its Board back and read, and the space's queue there.
    @MainActor
    private func relaunch(
        _ shell: NiruxShellView, lockFolder: String = "/locks", _ body: (NiruxShellView, MergeQueueController) throws -> Void
    ) throws {
        let projectID = try XCTUnwrap(shell.projectBoardLocations.first).board.projectID
        shell.saveState(snapshot: ProcessSnapshot())
        MergeQueueController.waitForFiles()
        let relaunched = makeShell(queueClient: shell.mergeQueueClient, boardClient: shell.projectBoardClient, lockFolder: lockFolder,
                                   willRestoreState: true)
        let window = show(relaunched)
        defer { close(relaunched, window) }
        relaunched.restoreState()
        let board = try XCTUnwrap(relaunched.projectBoardLocation(projectID: projectID)?.board)
        waitUntil("the Board's settings") { board.loaded != nil }
        try body(relaunched, relaunched.mergeQueue(projectID: projectID, repository: MQ.widgets))
    }

    /// `withBoard`, its workspace then left: the Board, off screen, reads
    /// nothing on its own. `openReads` counts its open reads since.
    @MainActor
    private func withBoardOffScreen(
        _ body: (NiruxShellView, ProjectBoardController, ProjectBoardFlowTests.FakeGitHub, _ openReads: () -> Int) throws -> Void
    ) throws {
        let client = ProjectBoardFlowTests.FakeGitHub(openPullRequests: Self.boardPullRequests, runs: ProjectBoardGitHubTests.postMergeRuns)
        try withBoard(world: MergeQueueFlowTests.GitHubWorld(pullRequests: [16: MQ.sha("c")]), boardClient: client) { shell, board in
            shell.switchToWorkspace(try XCTUnwrap(shell.workspaces.firstIndex { $0.title == "login" }))
            XCTAssertFalse(shell.isProjectBoardShown(board))
            let count = { client.calls.filter { $0.what == "pr open acme/widgets" }.count }
            let before = count()
            try body(shell, board, client) { count() - before }
        }
    }

    @MainActor
    private func line(_ title: String, in board: ProjectBoardController) throws -> BoardStagesLineView {
        try BoardStagesClicks.line(title, in: board)
    }

    /// The repository's header.
    @MainActor
    private func header(of board: ProjectBoardController) throws -> BoardStagesSectionHeaderView {
        let section = try XCTUnwrap(board.view.stages.content?.sections.first?.id)
        return try XCTUnwrap(board.view.stages.sectionHeader(section: section))
    }

    /// The button must be what its window hit-tests under the pointer, as
    /// AppKit finds it for a real click; then `performClick`, since a
    /// button's own tracking never ends in a window that isn't shown.
    @MainActor
    func click(_ button: NSButton) throws {
        let window = try XCTUnwrap(button.window)
        let contentView = try XCTUnwrap(window.contentView)
        let frameView = try XCTUnwrap(contentView.superview)
        let location = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
        let hitView = try XCTUnwrap(frameView.hitTest(location))
        XCTAssertTrue(hitView === button, "\(hitView) is under the pointer, not \(button.title)")
        XCTAssertTrue(button.isEnabled, "\(button.title) is disabled")
        (hitView as? NSButton)?.performClick(nil)
    }
}
