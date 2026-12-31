import XCTest
@testable import Nirux

/// A section's facts from what the app holds (docs/design/board-stages.md,
/// section 6): today's rows, the queue's state and what each task's sidebar
/// row reads. Pure: rows, entries and readings are given.
final class BoardStagesFactsTests: XCTestCase {
    private let head = String(repeating: "a", count: 40)
    private let updated = String(repeating: "b", count: 40)
    private let moved = String(repeating: "c", count: 40)
    private let mergeCommit = String(repeating: "d", count: 40)

    private func pullRequest(
        _ number: Int, _ branch: String = "feat/x", state: GitHub.PullRequestState = .open, base: String? = "main", draft: Bool = false,
        mergeable: String = "MERGEABLE", checks: [GitHub.Check] = [], title: String = "", mergedAt: Date? = nil,
        fork: Bool = false, oid: String? = nil
    ) -> ProjectBoard.PullRequest {
        ProjectBoard.PullRequest(
            number: number, state: state, headRefName: branch, headOid: oid ?? head, baseRefName: base, isDraft: draft,
            mergeable: mergeable, checks: checks, url: url(number),
            isFromConfiguredRepository: !fork, title: title, mergedAt: mergedAt
        )
    }

    /// A row of today's Board: a worktree with its workspaces (by id), or a pull request alone.
    private func row(
        _ branch: String? = "feat/x", workspaces: [String] = [], pullRequest: ProjectBoard.PullRequest? = nil,
        group: ProjectBoard.RowGroup = .active, path: String? = "/p/widgets.x", inactive: Bool = false,
        stack: ProjectBoard.StackPlace? = nil, folder: String? = nil
    ) -> ProjectBoard.Row {
        ProjectBoard.Row(
            group: group, worktreePath: path, branch: branch, detachedHead: nil,
            workspaces: workspaces.map { ProjectBoard.WorkspaceRef(id: $0, title: $0.capitalized, isInactive: inactive) },
            pullRequest: pullRequest, agent: ProjectBoard.Agent(), folder: folder, stack: stack
        )
    }

    private func check(
        _ name: String, _ result: GitHub.CheckResult, workflow: String? = nil, startedAt: String? = "2026-11-11T12:00:00Z"
    ) -> GitHub.Check {
        GitHub.Check(name: name, workflowName: workflow, result: result, startedAt: startedAt, url: nil)
    }

    /// A queue's entry, confirmed at `head`; one the queue updated has that head too, and one it merged a merge commit.
    private func entry(
        _ number: Int, _ branch: String = "feat/x", step: MergeQueue.Step = .waiting, isUpdated: Bool = false, isMerged: Bool = false
    ) -> MergeQueue.Entry {
        var entry = MergeQueue.Entry(MergeQueue.ConfirmedEntry(number: number, head: head, branch: branch))
        entry.step = step
        if isUpdated { entry.heads.append(updated) }
        entry.mergeCommit = isMerged ? mergeCommit : nil
        return entry
    }

    private func queue(
        _ run: ProjectBoard.QueueState.Run, _ entries: [MergeQueue.Entry] = [], selection: [Int] = []
    ) -> ProjectBoard.QueueState {
        ProjectBoard.QueueState(run: run, isDryRun: false, entries: entries, workflow: "nightly.yml", selection: selection)
    }

    private func url(_ number: Int) -> String { "https://github.com/acme/widgets/pull/\(number)" }

    /// Why the list can't change while a queue runs here.
    private let whileRunning = BoardStages.QueueList.locked("The queue is running: change the list once it stops.")

    private func stopped(_ kind: MergeQueue.StopReason.Kind, _ message: String = "It stopped.") -> MergeQueue.Step {
        .stopped(MergeQueue.StopReason(kind: kind, message: message))
    }

    /// The section's facts; "task" is the one task unless said, and `reading` what the sidebar read of it.
    private func facts(
        _ rows: [ProjectBoard.Row], tasks: [String] = ["task"], reading: BoardStages.TaskReading? = nil,
        readings: [String: BoardStages.TaskReading] = [:], parents: [String: String] = [:], required: [String] = [],
        queue: ProjectBoard.QueueState? = nil, merged: [ProjectBoard.PullRequest] = [], heads: [String: String] = [:],
        readsPullRequests: Bool = true, baseBranch: String? = "main", cleaningUp: Set<String> = [], lead: String? = nil,
        gitHub: GitHubRepository? = nil
    ) -> BoardStages.SectionFacts {
        BoardStages.sectionFacts(
            BoardStages.RepositoryReading(
                id: "widgets", rows: rows, readsPullRequests: readsPullRequests, requiredChecks: required, baseBranch: baseBranch,
                queue: queue, merged: merged, heads: heads, cleaningUp: cleaningUp, gitHub: gitHub
            ),
            tasks: tasks, readings: reading.map { ["task": $0] } ?? readings, parents: parents, lead: lead
        )
    }

    // MARK: - Lines

    func testEachTaskIsALineInTheSidebarsOrderThenThePullRequestsWithoutOne() {
        let section = facts(
            [
                row("main", workspaces: ["lead", "import", "export"], group: .main, path: "/p/widgets"),
                row("feat/a", workspaces: ["second", "pair"], pullRequest: pullRequest(12, "feat/a")),
                row("cloud", pullRequest: pullRequest(14, "cloud", title: " \u{202E}From the\ncloud\u{7} "), path: nil),
                row("feat/b", workspaces: ["first"], path: "/p/widgets.b"),
                row("bot", pullRequest: pullRequest(15, "bot"), path: "/p/widgets.bot"),
                row("bot", pullRequest: pullRequest(15, "bot"), path: "/p/copy.bot"),
                row("feat/a", pullRequest: pullRequest(12, "feat/a"), path: "/p/copy.a"),
                row("idle", group: .otherWorktree, path: "/p/widgets.idle"),
                row("done", pullRequest: pullRequest(9, "done", state: .merged), group: .otherWorktree, path: "/p/widgets.done")
            ],
            // The sidebar's order, the Lead left out; one task is in another repository.
            tasks: ["first", "export", "elsewhere", "second", "pair", "import", "first"],
            readings: ["pair": BoardStages.TaskReading(activity: .working(since: 50)), "lead": BoardStages.TaskReading(activity: .failed("Stopped"))],
            parents: ["second": "first", "import": "lead", "export": "elsewhere", "elsewhere": "first"],
            queue: queue(.none, selection: [15, 14])
        )
        XCTAssertEqual(section.id, "widgets")
        XCTAssertEqual(section.lines.map(\.id), ["first", "export", "second", "pair", "import", "widgets#14", "widgets#15"],
                       "each task once, wherever its worktree; the Lead, a main checkout or a worktree with neither are no line")
        XCTAssertEqual(section.lines.map(\.title), ["First", "Export", "Second", "Pair", "Import", "From the cloud", "bot"],
                       "a pull request without a task is named by its title, cleaned and on one line, else its branch")
        XCTAssertEqual(section.lines.map(\.hasTask), [true, true, true, true, true, false, false])
        XCTAssertEqual(section.lines.map(\.pullRequest?.number), [nil, nil, 12, 12, nil, 14, 15],
                       "two tasks sharing a worktree share its pull request; one a task's line shows isn't listed again")
        XCTAssertEqual(section.lines.map(\.queue.order), [nil, nil, nil, nil, nil, 2, 1],
                       "a pull request without a task has its place in the queue too")
        XCTAssertEqual(section.parents, ["second": "first"], "a sub-task under its task, when both are lines here")
        let first = BoardStages.Folder(path: "/p/widgets.b", title: "feat/b", canCleanUp: true)
        XCTAssertEqual(section.lines.first, BoardStages.Facts(id: "first", title: "First", location: ["feat/b", "/p/widgets.b"], folder: first),
                       "one the sidebar hasn't read yet is at rest")
        XCTAssertEqual(section.lines.dropFirst().map(\.location), [
            ["main checkout", "main", "/p/widgets"], ["feat/a", "/p/widgets.x"], ["feat/a", "/p/widgets.x"],
            ["main checkout", "main", "/p/widgets"], ["cloud", "not checked out"], ["bot", "/p/widgets.bot"]
        ], "its branch and its worktree, for the title's tooltip")
        XCTAssertEqual(section.lines.map(\.activity), [.idle, .idle, .idle, .working(since: 50), .idle, .idle, .idle],
                       "a task says its own reading, not that of one sharing its worktree")
        XCTAssertEqual(section.lines.map(\.hasRepository), Array(repeating: true, count: 7), "a task in the main checkout has its rail")
    }

    func testATaskSaysWhatItsSidebarRowReads() {
        let runs = [ReviewPass.codeReview: ReviewRun(head: head, at: 200, branch: "feat/x")]
        var reading = BoardStages.TaskReading(activity: .needsYou("a question"))
        reading.reviews = ReviewBadges(runs: runs, head: head)
        reading.reviewsInFlight = [.premortem]
        reading.summary = "The import side"
        reading.statusLine = "Asked about the format"
        reading.nextStep = "Write the export side"
        reading.blocker = "Waits for the schema"
        reading.lastActivityAt = 400
        reading.flakyReason = "ImportTests timed out"
        var expected = BoardStages.Facts(id: "task", title: "Task", location: ["feat/x", "/p/widgets.x"])
        expected.folder = BoardStages.Folder(path: "/p/widgets.x", title: "feat/x", canCleanUp: true)
        expected.activity = .needsYou("a question")
        // Read for its row's branch: its runs count when recorded on it.
        expected.reviews = ReviewBadges(runs: runs, head: head, branch: "feat/x")
        expected.reviewsInFlight = [.premortem]
        expected.summary = "The import side"
        expected.statusLine = "Asked about the format"
        expected.nextStep = "Write the export side"
        expected.blocker = "Waits for the schema"
        expected.lastActivityAt = 400
        expected.flakyReason = "ImportTests timed out"
        XCTAssertEqual(facts([row(workspaces: ["task"])], reading: reading).lines, [expected])
        reading.gitRoot = "/p/widgets.x"
        XCTAssertEqual(facts([row(workspaces: ["task"])], reading: reading).lines, [expected], "read in the task's own worktree")

        // Its focused column is in another worktree: what the sidebar read of git there isn't about this task.
        reading.gitRoot = "/p/widgets.other"
        reading.mergedPullRequest = 20
        reading.reviewRequest = .feedback
        reading.cleanUp = .running
        expected.reviews = ReviewBadges(runs: runs, head: nil, branch: "feat/x")
        expected.flakyReason = nil
        XCTAssertEqual(facts([row(workspaces: ["task"])], reading: reading).lines, [expected],
                       "its reviews ran, on a HEAD nothing says; no pull request of elsewhere, nor its clean-up")
        let open = facts([row(workspaces: ["task"], pullRequest: pullRequest(12))], reading: reading).lines[0]
        XCTAssertEqual(open.pullRequest, BoardStages.PullRequest(number: 12, base: "main", checks: .absent, url: url(12)),
                       "nor what GitHub asks of another pull request")
        let merged = facts([row(workspaces: ["task"], pullRequest: pullRequest(9, state: .merged))], reading: reading).lines[0]
        XCTAssertEqual(merged.cleanUp, .offered, "its own merged pull request's worktree is the row's to offer")
        // A folder has no worktree: nothing read of git is about it.
        let notes = row(nil, workspaces: ["task"], group: .otherRepository, path: nil, folder: "/Users/me/Nirux Tasks/Notes")
        XCTAssertNil(facts([notes], reading: reading).lines[0].reviews?.head)
        XCTAssertEqual(facts([notes]).lines[0].location, ["/Users/me/Nirux Tasks/Notes"])
        var gone = notes
        gone.folderIsGone = true
        XCTAssertEqual(facts([gone]).lines[0].location, ["/Users/me/Nirux Tasks/Notes", "folder is gone"])
        let detached = ProjectBoard.Row(
            group: .main, worktreePath: "/p/widgets", branch: nil, detachedHead: head,
            workspaces: [ProjectBoard.WorkspaceRef(id: "task", title: "Task", isInactive: false)], pullRequest: nil,
            agent: ProjectBoard.Agent(), folder: nil
        )
        XCTAssertEqual(facts([detached]).lines[0].location, ["main checkout", "detached HEAD (aaaaaaa)", "/p/widgets"])

        XCTAssertTrue(facts([row(workspaces: ["task"], inactive: true)]).lines[0].isArchived)
        // No rail where no pull request is read: a repository not on GitHub, a workspace in no repository.
        XCTAssertEqual(facts([row(workspaces: ["task"])], readsPullRequests: false).lines.map(\.hasRepository), [false])
        let folder = row(nil, workspaces: ["notes"], group: .otherRepository, path: nil, folder: "/Users/me/Nirux Tasks/Notes")
        XCTAssertEqual(facts([row(workspaces: ["task"]), folder], tasks: ["task", "notes"]).lines.map(\.hasRepository), [true, false])
    }

    func testALineSaysWhereItsWorkIsOnDiskAndHowItsAgentGoesOn() {
        let stopped = BoardStages.Resume(kind: .afterError, column: UUID(), failedAt: 700, blocked: "Resuming…")
        var reading = BoardStages.TaskReading(activity: .failed("Stopped · API error"))
        reading.resume = stopped
        let rows = [
            row(workspaces: ["task"]),
            row("main", workspaces: ["lead"], group: .main, path: "/p/widgets"),
            row(nil, workspaces: ["notes"], group: .otherRepository, path: nil, folder: "/Users/me/Nirux Tasks/Notes"),
            row("cloud", pullRequest: pullRequest(14, "cloud"), path: nil),
            row("bot", pullRequest: pullRequest(15, "bot"), path: "/p/widgets.bot"),
            row("main", pullRequest: pullRequest(16, "main"), group: .main, path: "/p/copy"),
            row("shared", workspaces: ["lead2"], pullRequest: pullRequest(17, "shared"), path: "/p/widgets.shared")
        ]
        let section = facts(rows, tasks: ["task", "lead", "notes"], readings: ["task": reading, "notes": reading], cleaningUp: ["/p/widgets.bot"])
        XCTAssertEqual(section.lines.map(\.id), ["task", "lead", "notes", "widgets#14", "widgets#15", "widgets#16", "widgets#17"])
        XCTAssertEqual(section.lines.map(\.folder), [
            BoardStages.Folder(path: "/p/widgets.x", title: "feat/x", canCleanUp: true),
            BoardStages.Folder(path: "/p/widgets", title: "main"),
            BoardStages.Folder(path: "/Users/me/Nirux Tasks/Notes", title: "Notes"),
            nil,
            BoardStages.Folder(path: "/p/widgets.bot", title: "bot", canCleanUp: true, canOpen: true, isCleaningUp: true),
            BoardStages.Folder(path: "/p/copy", title: "main", canOpen: true),
            BoardStages.Folder(path: "/p/widgets.shared", title: "shared", canCleanUp: true)
        ], "as the table's buttons: Clean Up where a row can be cleaned up, Open where no workspace is open (the Lead's is one); "
            + "a clean-up that runs, by path")
        XCTAssertEqual(section.lines.map(\.resume), [stopped, nil, stopped, nil, nil, nil, nil], "as the sidebar offers it, repository or not")
        var gone = row(nil, workspaces: ["task"], group: .otherRepository, path: nil, folder: "/Users/me/old")
        gone.folderIsGone = true
        XCTAssertEqual(facts([gone]).lines.map(\.folder?.canCleanUp), [true], "a folder gone: Clean Up closes its workspaces")
        // A merged task's clean-up runs, as its path says: its line says so, and so would "Merged today".
        let merged = [row(workspaces: ["task"], pullRequest: pullRequest(9, state: .merged))]
        XCTAssertEqual(facts(merged).lines.map(\.cleanUp), [.offered])
        XCTAssertEqual(facts(merged, cleaningUp: ["/p/widgets.x"]).lines.map(\.cleanUp), [.running])
        XCTAssertEqual(facts(merged, cleaningUp: ["/p/widgets.other"]).lines.map(\.cleanUp), [.offered])
        XCTAssertEqual(facts([row(workspaces: ["task"])], cleaningUp: ["/p/widgets.x"]).lines.map(\.cleanUp), [nil], "nothing merged to say")
    }

    // MARK: - Pull request

    func testAPullRequestIsReadAsTheBoardShowsIt() {
        let place = ProjectBoard.StackPlace(parent: 11, chain: [11, 12], rootBase: "main", mergedBase: nil, root: 11, order: 1)
        var reading = BoardStages.TaskReading()
        reading.reviewRequest = .changesRequested
        let open = pullRequest(12, base: "feat/base", draft: true, mergeable: "CONFLICTING")
        let section = facts(
            [
                row(workspaces: ["task"], pullRequest: open, stack: place), row("cloud", pullRequest: pullRequest(14, "cloud"), path: nil),
                row("odd", pullRequest: pullRequest(16, "odd", base: nil), path: nil, stack: place)
            ],
            reading: reading
        )
        XCTAssertEqual(section.lines[0].pullRequest, BoardStages.PullRequest(
            number: 12, isMerged: false, isDraft: true, isConflicting: true, base: "feat/base", isOnBaseBranch: false,
            checks: .absent, reviewRequest: .changesRequested, stack: place, url: url(12)
        ))
        XCTAssertEqual(section.lines[1].pullRequest, BoardStages.PullRequest(number: 14, base: "main", checks: .absent, url: url(14)),
                       "on the base branch; what GitHub asks of it is a task's to know")
        XCTAssertEqual(section.lines[2].pullRequest, BoardStages.PullRequest(number: 16, base: "main", checks: .absent, stack: place, url: url(16)),
                       "a base gh didn't name holds nothing back, as for the queue; its place in a stack, task or not")
        let free = facts([row(workspaces: ["task"], pullRequest: open)], baseBranch: nil).lines[0]
        XCTAssertEqual(free.pullRequest?.isOnBaseBranch, true, "a repository without a base branch: every base is one")
    }

    func testAMergedPullRequestStaysOnTheTaskTheQueueLeftBehind() {
        let path = "/p/widgets.x"
        // At its head: the row has it, and its worktree can be cleaned up.
        let atHead = facts([row(workspaces: ["task"], pullRequest: pullRequest(9, state: .merged))], required: ["test"]).lines[0]
        XCTAssertEqual(atHead.pullRequest, BoardStages.PullRequest(number: 9, isMerged: true, base: "main", checks: .passed, url: url(9)),
                       "merged: its checks no longer hold anything")
        XCTAssertEqual(atHead.cleanUp, .offered)
        var cleaning = BoardStages.TaskReading()
        cleaning.cleanUp = .running
        XCTAssertEqual(facts([row(workspaces: ["task"], pullRequest: pullRequest(9, state: .merged))], reading: cleaning).lines[0].cleanUp,
                       .running, "what the sidebar reads of the clean-up first")
        XCTAssertNil(facts([row(workspaces: ["task"], pullRequest: pullRequest(9))]).lines[0].cleanUp, "nothing to clean up while it is open")
        let inMain = row("main", workspaces: ["task"], pullRequest: pullRequest(9, "main", state: .merged), group: .main, path: "/p/widgets")
        XCTAssertNil(facts([inMain]).lines[0].cleanUp, "a main checkout is never cleaned up")

        // The queue updated its branch, then merged it: the worktree is a commit behind, the row shows nothing.
        let entries = [entry(9, step: .waitingForPostMerge(mergeCommit), isUpdated: true, isMerged: true)]
        let running = queue(.running(isStopping: false), entries, selection: [9])
        let behind = facts([row(workspaces: ["task"])], queue: running, heads: [path: head]).lines[0]
        XCTAssertEqual(behind.pullRequest, BoardStages.PullRequest(number: 9, isMerged: true, base: "main", checks: .passed))
        XCTAssertEqual(behind.queue, BoardStages.Queue(list: whileRunning, order: 1, step: .merge("Waiting for nightly")))
        XCTAssertEqual(behind.cleanUp, .offered)
        XCTAssertEqual(facts([row(workspaces: ["task"])], queue: running, heads: [path: updated]).lines[0].pullRequest?.number, 9,
                       "at any head the queue knew")
        var elsewhere = BoardStages.TaskReading()
        elsewhere.mergedPullRequest = 20
        XCTAssertEqual(facts([row(workspaces: ["task"])], reading: elsewhere, queue: running, heads: [path: head]).lines[0].pullRequest?.number, 9,
                       "what the queue did here, before what the sidebar detected")
        // Its post-merge run failed: the stop stays on the task left behind.
        let failed = queue(.ended, [entry(9, step: stopped(.postMerge), isUpdated: true, isMerged: true)])
        XCTAssertEqual(facts([row(workspaces: ["task"])], queue: failed, heads: [path: head]).lines[0].queue.stop?.isAfterMerge, true)

        // New work on that branch since, a worktree whose HEAD isn't known, an entry the queue didn't merge: not merged.
        XCTAssertNil(facts([row(workspaces: ["task"])], queue: running, heads: [path: moved]).lines[0].pullRequest)
        XCTAssertNil(facts([row(workspaces: ["task"])], queue: running).lines[0].pullRequest)
        let waiting = queue(.running(isStopping: false), [entry(9, step: .waitingForChecks(head))], selection: [9])
        XCTAssertNil(facts([row(workspaces: ["task"])], queue: waiting, heads: [path: head]).lines[0].pullRequest)
        XCTAssertNil(facts([row("other", workspaces: ["task"])], queue: running, heads: [path: head]).lines[0].pullRequest, "another branch")

        // Nirux quit while its merge was sent: the queue never saw it merged, GitHub's list says it did, at a head the queue knew.
        let unanswered = queue(.ended, [entry(9, step: stopped(.interrupted), isUpdated: true)])
        let atAKnownHead = [pullRequest(9, state: .merged, oid: updated)]
        let found = facts([row(workspaces: ["task"])], queue: unanswered, merged: atAKnownHead, heads: [path: head]).lines[0]
        XCTAssertEqual(found.pullRequest?.number, 9)
        let atAnotherHead = [pullRequest(9, state: .merged, oid: moved)]
        XCTAssertNil(facts([row(workspaces: ["task"])], queue: unanswered, merged: atAnotherHead, heads: [path: head]).lines[0].pullRequest,
                     "merged at a head the queue never knew: nothing says the worktree is behind it")
        XCTAssertNil(facts([row(workspaces: ["task"])], queue: unanswered, merged: [pullRequest(8, state: .merged, oid: updated)],
                           heads: [path: head]).lines[0].pullRequest, "another pull request's merge")

        // No queue merged it: the task's own detection says so, and the merged list its base.
        var detected = BoardStages.TaskReading()
        detected.mergedPullRequest = 9
        let list = [pullRequest(10, "other", state: .merged, base: "develop"), pullRequest(9, state: .merged, base: "release")]
        let read = facts([row(workspaces: ["task"])], reading: detected, merged: list).lines[0]
        XCTAssertEqual(read.pullRequest, BoardStages.PullRequest(number: 9, isMerged: true, base: "release", checks: .passed, url: url(9)),
                       "its address too")
        XCTAssertEqual(facts([row(workspaces: ["task"])], reading: detected).lines[0].pullRequest?.base, "main", "beyond the list: the base branch")
        // In a folder of no repository, the number detected is another repository's: not looked up here. In another
        // repository's worktree, the task is no line (it is under Other workspaces).
        detected.gitRoot = "/p/gadgets.x"
        let cloud = row("cloud", pullRequest: pullRequest(9, "cloud"), path: nil)
        let folder = row(nil, workspaces: ["task"], group: .otherRepository, path: nil, folder: "/p/gadgets.x")
        XCTAssertEqual(facts([folder, cloud], reading: detected).lines.map(\.pullRequest?.number), [nil, 9],
                       "this repository's #9 keeps its own line")
        let foreign = row(workspaces: ["task"], group: .otherRepository, path: "/p/gadgets.x")
        XCTAssertEqual(facts([foreign, cloud], reading: detected).lines.map(\.pullRequest?.number), [9])

        // Merged by the queue before GitHub's list says so: the open list's copy reads merged. Only that one, and only once merged.
        let rows = [
            row(workspaces: ["task"], pullRequest: pullRequest(9)),
            row("next", pullRequest: pullRequest(10, "next"), path: nil), row("last", pullRequest: pullRequest(11, "last"), path: nil)
        ]
        let early = queue(.running(isStopping: false), entries + [entry(10, "next")], selection: [9, 10])
        XCTAssertEqual(facts(rows, queue: early).lines.map(\.pullRequest?.isMerged), [true, false, false])
        XCTAssertEqual(facts(rows, queue: early).lines.map(\.pullRequest?.checks), [.passed, .absent, .absent])
    }

    // MARK: - Checks

    func testChecksAreCountedByTheMergeQueuesRules() {
        let judge = { (checks: [GitHub.Check], required: [String]) in BoardStages.checks(checks, required: required) }
        XCTAssertEqual(judge([], []), .absent, "no check, none required: nothing to wait for")
        XCTAssertEqual(judge([], ["test"]), .pending(since: nil, missing: ["test"]), "a required one that hasn't reported")
        XCTAssertEqual(judge([check("test", .success)], ["test"]), .passed)
        XCTAssertEqual(judge([check("test", .success, workflow: "Tests")], ["Tests / test"]), .passed, "by its workflow's name too")
        XCTAssertEqual(judge([check("test", .success), check("lint", .pending)], ["test"]), .passed,
                       "one that isn't required may still run")
        XCTAssertEqual(judge([check("test", .success), check("lint", .pending)], []),
                       .pending(since: 1_794_398_400, missing: []), "without a required check, every one counts")
        XCTAssertEqual(judge([check("lint", .success), check("docs", .skipped)], []), .passed)

        let running = [
            check("test", .pending, startedAt: "2026-11-11T12:05:00Z"), check("build", .pending, startedAt: "2026-11-11T12:01:00Z"),
            check("deploy", .pending, startedAt: "0001-01-01T00:00:00Z"), check("lint", .pending, startedAt: "2026-11-11T11:00:00Z")
        ]
        XCTAssertEqual(judge(running, ["test", "build", "deploy", "e2e"]), .pending(since: 1_794_398_460, missing: ["e2e"]),
                       "since the oldest required one that runs started; one not started has no start")

        XCTAssertEqual(judge([check("test", .failure), check("lint", .failure, workflow: "CI"), check("build", .pending)], ["test", "build"]),
                       .failed(["test", "CI / lint"]), "the red ones by name, required or not")
        XCTAssertEqual(judge([check("test", .skipped), check("build", .neutral), check("lint", .neutral)], ["test", "build"]),
                       .failed(["test", "build"]), "a required one that ended without passing: no wait turns it green")
        let twoWorkflows = [check("test", .success, workflow: "A", startedAt: "2026-11-11T11:00:00Z"), check("test", .pending, workflow: "B")]
        XCTAssertEqual(judge(twoWorkflows, ["test"]), .pending(since: 1_794_398_400, missing: []),
                       "every check of a required name must be green; since the one that runs started")
        XCTAssertEqual(judge([check("test", .success, workflow: "A"), check("test", .skipped, workflow: "B")], ["test"]),
                       .failed(["test"]), "a success doesn't hide a skipped one of that name")
        XCTAssertEqual(judge([check("test", .failure, workflow: "A"), check("test", .pending, workflow: "B")], ["test"]),
                       .failed(["test"]), "red, whatever else of that name still runs")
        XCTAssertEqual(judge([check("test", .failure, workflow: "Tests")], ["Tests / test"]), .failed(["Tests / test"]),
                       "a red required check is named once, as it is required")
        XCTAssertEqual(judge([check("lint", .failure), check("docs", .pending)], []), .failed(["lint"]), "red, though another still runs")
        let rerun = [check("test", .failure, startedAt: "2026-11-11T12:00:00Z"), check("test", .success, startedAt: "2026-11-11T12:30:00Z")]
        XCTAssertEqual(judge(rerun, ["test"]), .passed, "only the latest run of a check counts")

        let rerunLint = [check("lint", .failure, startedAt: "2026-11-11T11:00:00Z"), check("lint", .success)]
        let line = facts([row(workspaces: ["task"], pullRequest: pullRequest(12, checks: rerunLint))], required: ["test"]).lines[0]
        XCTAssertEqual(line.pullRequest?.checks, .pending(since: nil, missing: ["test"]),
                       "with the section's required checks, and the latest run of each")
        XCTAssertEqual(line.pullRequest?.checkLines, [
            BoardStages.CheckLine(name: "test", result: "no run yet"), BoardStages.CheckLine(name: "lint", result: "✓")
        ])
    }

    /// A pull request's own run names its tests "test (selected)" (#818);
    /// a train runs "test" on its code.
    func testARequiredCheckThatRanOnlyAsSelectedCountsByThatRun() {
        let read = { (checks: [GitHub.Check]) in
            self.facts([self.row(workspaces: ["task"], pullRequest: self.pullRequest(12, checks: checks))], required: ["test"])
                .lines[0].pullRequest
        }
        XCTAssertEqual(read([check("test (selected)", .success)])?.checks, .passed)
        XCTAssertEqual(read([check("test (selected)", .success)])?.checkLines, [BoardStages.CheckLine(name: "test (selected)", result: "✓")])
        XCTAssertEqual(read([check("test (selected)", .failure)])?.checks, .failed(["test (selected)"]))
        XCTAssertEqual(read([check("test (selected)", .pending)])?.checks, .pending(since: 1_794_398_400, missing: []))
        XCTAssertEqual(read([check("lint", .success)])?.checks, .pending(since: nil, missing: ["test"]), "neither ran")
        XCTAssertEqual(read([check("test", .pending), check("test (selected)", .success)])?.checks,
                       .pending(since: 1_794_398_400, missing: []), "its own run, once there, is the one that counts")
    }

    func testEachCheckIsNamedWithItsResultThoseThatHoldItFirst() {
        let named = { (checks: [GitHub.Check], required: [String]) in
            BoardStages.checkLines(checks, required: required).map { line in
                ([line.workflow, line.name].compactMap { $0 }.joined(separator: " / ")) + ": " + line.result
            }
        }
        let checks = [
            check("build", .success), check("lint", .pending), check("test", .failure, workflow: "Tests"),
            check("docs", .skipped, workflow: "CI"), check("scan", .neutral), check("slow", .pending, workflow: "CI"),
            check("e2e", .failure), check("pages", .skipped), check("build", .failure, startedAt: "2026-11-11T11:00:00Z")
        ]
        // A required check is named by its job, or by its workflow and its job.
        let required = ["nightly", "build", "Tests / test", "docs", "scan", "CI / slow"]
        XCTAssertEqual(named(checks, required), [
            "Tests / test: ✗", "CI / docs: skipped", "scan: neutral", "e2e: ✗", "nightly: no run yet", "CI / slow: ●",
            "build: ✓", "lint: ●", "pages: skipped"
        ], "the latest run of each: what holds it (a required one that ended skipped or neutral, as a red one), what hasn't "
            + "reported, what it waits for, then the rest: one that isn't required may still run or be skipped")
        XCTAssertEqual(BoardStages.checks(checks, required: required), .failed(["Tests / test", "docs", "scan", "e2e"]),
                       "those the phrase names are listed first")
        XCTAssertEqual(named([check("docs", .skipped), check("lint", .pending), check("build", .success)], []),
                       ["lint: ●", "docs: skipped", "build: ✓"], "without a required check, every one that runs is waited for")
    }

    // MARK: - Queue

    func testAutoQueueNamesOnlyPendingRequiredChecksOnTheWatchedHead() throws {
        let pr = pullRequest(708, checks: [check("macOS checks", .pending), check("lint", .pending)])
        func phrase(watched: String) throws -> String {
            let active = queue(.running(isStopping: false), [entry(708, step: .waitingForChecks(watched))])
            let section = facts([row(workspaces: ["task"], pullRequest: pr)], required: ["macOS checks"], queue: active)
            return BoardStages.line(try XCTUnwrap(section.lines.first)).phrase.text
        }
        XCTAssertEqual(try phrase(watched: head), "Auto · macOS checks")
        XCTAssertEqual(try phrase(watched: moved), "Auto · Waiting for checks")
    }

    func testWhileATrainRunsTheListTakesPullRequestsForTheTrainAfterIt() {
        var state = queue(.running(isStopping: false), [entry(12, step: .preflight), entry(13, "next", step: .preflight)],
                          selection: [12, 13, 20])
        XCTAssertEqual(BoardStages.queue(of: 99, head: head, in: state).list, whileRunning, "a queue that isn’t a train takes none")
        state.takesAdditions = true
        state.additions = [20]
        XCTAssertEqual(BoardStages.queue(of: 20, head: head, in: state), BoardStages.Queue(list: .open, order: 3), "after the queue’s own")
        XCTAssertEqual(BoardStages.queue(of: 99, head: head, in: state), BoardStages.Queue(list: .open), "it may join the list")
        state.trainNumber = 99
        XCTAssertEqual(BoardStages.queue(of: 99, head: head, in: state).list, whileRunning, "never the train’s own pull request")
        state.trainNumber = nil
        XCTAssertEqual(BoardStages.queue(of: 12, head: head, in: state).list, whileRunning, "the queue’s own stay")
        state.entries[1].step = .stopped(.takenBack)
        XCTAssertEqual(BoardStages.queue(of: 13, head: moved, in: state).list, .open, "one taken back may join again")
        state.entries[1].step = .preflight
        XCTAssertEqual(BoardStagesView.runningQueue(id: "w", title: "w", state: state)?.status, "Auto · 1 to add to the next train")
        XCTAssertEqual(BoardStagesView.sectionQueue(state, proposed: 0).status, "Auto · 1 to add to the next train")
        state.isConfirming = true
        XCTAssertEqual(BoardStages.queue(of: 99, head: head, in: state).list,
                       .locked("The confirmation sheet is open: change the list once it closes."))
    }

    func testARunningQueueSaysEachPullRequestsPlaceAndStep() {
        let steps: [(MergeQueue.Step, BoardStages.QueueStep?)] = [
            (.preflight, .checks("Checking")), (.updating(from: head), .checks("Updating branch")),
            (.waitingForChecks(head), .checks("Waiting for checks")), (.rerunning(head), .checks("Rerunning checks")),
            (.merging(head), .merge("Merging"))
        ]
        // The queue merged #7 and is through with it: it left the next Start's list, not the queue's count.
        let through = entry(7, "other", step: .done, isMerged: true)
        for (step, expected) in steps {
            let state = queue(.running(isStopping: false), [through, entry(12, step: step)], selection: [12])
            XCTAssertEqual(BoardStages.queue(of: 12, head: head, in: state), BoardStages.Queue(list: whileRunning, order: 2, step: expected),
                           "\(step): its place as the queue counts it, not the next Start's")
        }
        // Merged, and the queue waits for its post-merge run: its number stays while the queue has it.
        let merged = queue(.running(isStopping: false), [
            through, entry(12, step: .waitingForPostMerge(mergeCommit), isMerged: true), entry(13, "next")
        ], selection: [12, 13])
        XCTAssertEqual(BoardStages.queue(of: 12, head: nil, in: merged),
                       BoardStages.Queue(list: whileRunning, order: 2, step: .merge("Waiting for nightly")))
        XCTAssertEqual(BoardStages.queue(of: 7, head: nil, in: merged), BoardStages.Queue(list: whileRunning), "the queue is through with it")
        XCTAssertEqual(BoardStages.queue(of: 13, head: head, in: merged), BoardStages.Queue(list: whileRunning, awaitsTurn: true, order: 3))
        XCTAssertEqual(BoardStages.queue(of: 99, head: head, in: merged), BoardStages.Queue(list: whileRunning), "not in the queue that runs")
        XCTAssertEqual(BoardStages.queue(of: 12, head: head, in: nil), BoardStages.Queue(), "a section without a queue has no list")
        // Run by another Nirux: its saved entries, read the same; no list for a next Start here.
        let elsewhere = queue(.elsewhere, [through, entry(12, step: .merging(head))])
        XCTAssertEqual(BoardStages.queue(of: 12, head: head, in: elsewhere), BoardStages.Queue(
            list: .locked("Another Nirux runs this repository’s queue: wait until it ends."), order: 2, step: .merge("Merging")
        ))

        let line = facts([row(workspaces: ["task"], pullRequest: pullRequest(12))],
                         queue: queue(.running(isStopping: false), [entry(12, step: .merging(head))], selection: [12])).lines[0]
        XCTAssertEqual(line.queue, BoardStages.Queue(list: whileRunning, order: 1, step: .merge("Merging")))
    }

    func testAnEndedQueueLeavesItsStopAndTheNextStartsOrder() {
        // "Changed" is a head that moved: by the Board's next read, GitHub's head is none the queue knew.
        let changed = queue(
            .ended, [entry(12, step: stopped(.changed, "#12 changed since you confirmed it.")), entry(13, "next")], selection: [13, 12]
        )
        let read = BoardStages.queue(of: 12, head: moved, in: changed)
        XCTAssertEqual(read.stop, BoardStages.QueueStop(label: "changed", message: "#12 changed since you confirmed it.", isProblem: true))
        XCTAssertEqual(read.order, 2, "its place in the next Start's list")
        XCTAssertEqual(BoardStages.queue(of: 13, head: head, in: changed), BoardStages.Queue(list: .open, order: 1))
        XCTAssertEqual(BoardStages.queue(of: 14, head: head, in: changed), BoardStages.Queue(list: .open), "in neither list")
        XCTAssertEqual(BoardStages.queue(of: 13, head: head, in: queue(.none, selection: [12, 13])), BoardStages.Queue(list: .open, order: 2),
                       "no queue ran: the next Start's list alone")

        // A stop a push answers is over once the head moved; the others stay until the next Start.
        let aboutItsHead: [MergeQueue.StopReason.Kind] = [.checks, .conflict, .merge, .update, .local, .agentBusy]
        let others: [MergeQueue.StopReason.Kind] = [.changed, .interrupted, .setup, .github, .notMergeable, .postMerge, .user, .dryRun]
        for kind in aboutItsHead + others {
            let ended = queue(.ended, [entry(12, step: stopped(kind), isUpdated: true)])
            XCTAssertNotNil(BoardStages.queue(of: 12, head: updated, in: ended).stop, "\(kind), at a head the queue knew")
            XCTAssertNotNil(BoardStages.queue(of: 12, head: nil, in: ended).stop, "\(kind): a head the Board doesn't know says nothing")
            XCTAssertEqual(BoardStages.queue(of: 12, head: moved, in: ended).stop == nil, aboutItsHead.contains(kind), "\(kind), once the head moved")
        }
        for kind in [MergeQueue.StopReason.Kind.user, .dryRun] {
            XCTAssertEqual(BoardStages.queue(of: 12, head: head, in: queue(.ended, [entry(12, step: stopped(kind))])).stop?.isProblem, false,
                           "\(kind): Stop pressed, or a dry run reaching its first change, is no problem")
        }
        // The head is the pull request's on GitHub: a task's, and one's without a task.
        let failed = queue(.ended, [entry(12, step: stopped(.checks)), entry(14, "cloud", step: stopped(.checks))])
        let pushed = [
            row(workspaces: ["task"], pullRequest: pullRequest(12, oid: moved)),
            row("cloud", pullRequest: pullRequest(14, "cloud", oid: moved), path: nil)
        ]
        XCTAssertEqual(facts(pushed, queue: failed).lines.map(\.queue.stop), [nil, nil], "a fix was pushed since")
        let still = [row(workspaces: ["task"], pullRequest: pullRequest(12)), row("cloud", pullRequest: pullRequest(14, "cloud"), path: nil)]
        XCTAssertEqual(facts(still, queue: failed).lines.map { $0.queue.stop?.label }, ["checks", "checks"])

        // After its merge, any stop still says something, and it has no place in the next Start: the others count from 1.
        let nightly = queue(.ended, [
            entry(12, step: stopped(.postMerge, "nightly failed on the merge of #12."), isMerged: true), entry(13, "next"), entry(14, "last")
        ], selection: [12, 13, 14])
        XCTAssertEqual(BoardStages.queue(of: 12, head: nil, in: nightly), BoardStages.Queue(list: .open, stop: BoardStages.QueueStop(
            label: "nightly failed", message: "nightly failed on the merge of #12.", isProblem: true, isAfterMerge: true
        )))
        XCTAssertEqual([13, 14, 15].map { BoardStages.queue(of: $0, head: head, in: nightly).order }, [1, 2, nil])
        let interrupted = queue(.ended, [entry(12, step: stopped(.interrupted), isMerged: true)])
        XCTAssertEqual(BoardStages.queue(of: 12, head: moved, in: interrupted).stop?.isAfterMerge, true)
        let afterAMergeThatFailed = queue(.ended, [entry(12, step: stopped(.merge), isMerged: true)])
        XCTAssertNotNil(BoardStages.queue(of: 12, head: moved, in: afterAMergeThatFailed).stop, "merged, though not as asked: it still needs a look")
        // The base's own run failed before this one merged: a stop from before its merge.
        let base = queue(.ended, [entry(12, step: stopped(.postMerge, "The nightly of abc1234 on main failed."))])
        XCTAssertEqual(BoardStages.queue(of: 12, head: head, in: base).stop?.isAfterMerge, false)
    }

    func testTheListIsTheUsersUnlessAQueueRunsOrItsSheetIsOpen() {
        var confirming = queue(.none, selection: [12])
        confirming.isConfirming = true
        var elsewhereToo = queue(.elsewhere)
        elsewhereToo.isConfirming = true
        let elsewhere = BoardStages.QueueList.locked("Another Nirux runs this repository’s queue: wait until it ends.")
        var runningToo = queue(.running(isStopping: false), [entry(12, step: .merging(head))])
        runningToo.isConfirming = true
        var endedToo = queue(.ended, [entry(12, step: stopped(.checks))], selection: [12])
        endedToo.isConfirming = true
        let sheet = BoardStages.QueueList.locked("The confirmation sheet is open: change the list once it closes.")
        let lists: [(ProjectBoard.QueueState, BoardStages.QueueList, String)] = [
            (queue(.none), .open, "no queue ran"),
            (queue(.ended, [entry(12, step: stopped(.checks))]), .open, "the last queue ended"),
            (queue(.running(isStopping: false)), whileRunning, "a queue runs"),
            (queue(.running(isStopping: true)), whileRunning, "until it has stopped"),
            (queue(.elsewhere), elsewhere, "another Nirux runs it"),
            (elsewhereToo, elsewhere, "what ends last is said"),
            (runningToo, whileRunning, "the queue outlasts its sheet"),
            (confirming, sheet, "the sheet shows the list as it was when it opened"),
            (endedToo, sheet, "for what the last queue stopped on too")
        ]
        for (state, list, why) in lists {
            XCTAssertEqual(BoardStages.queue(of: 12, head: head, in: state).list, list, why)
            XCTAssertEqual(BoardStages.queue(of: 99, head: head, in: state).list, list, "\(why): for one in no list too")
        }

        // A build that can't change GitHub: said where a click would.
        var dryRun = queue(.none)
        XCTAssertNil(BoardStages.queue(of: 12, head: head, in: dryRun).dryRun)
        dryRun.isDryRun = true
        XCTAssertEqual(BoardStages.queue(of: 12, head: head, in: dryRun).dryRun, "Dry run: this build doesn’t change GitHub.")
        dryRun.dryRunReason = "not the notarized release"
        let why = "Dry run: this build doesn’t change GitHub. This build: not the notarized release."
        XCTAssertEqual(BoardStages.queue(of: 99, head: head, in: dryRun).dryRun, why, "on one line: the phrase's tooltip says it")
        dryRun.run = .running(isStopping: false)
        dryRun.entries = [entry(12, step: .merging(head))]
        dryRun.isConfirming = true
        XCTAssertEqual(BoardStages.queue(of: 12, head: head, in: dryRun).dryRun, why, "whatever the queue does with it")

        // Why the queue's own rule keeps a pull request out of the list, as far as the Board knows without a call.
        let place = ProjectBoard.StackPlace(parent: 11, chain: [11, 12], rootBase: "main", mergedBase: nil, root: 11, order: 1)
        let onMerged = ProjectBoard.StackPlace(
            parent: nil, chain: [12], rootBase: "feat/base", mergedBase: ProjectBoard.MergedBase(number: 11, onto: "main"), root: 12, order: 0
        )
        var busy = row(workspaces: ["task"], pullRequest: pullRequest(12))
        busy.agent = ProjectBoard.Agent(state: .working(duration: nil))
        let refusals: [(ProjectBoard.Row, String?)] = [
            (row(workspaces: ["task"], pullRequest: pullRequest(12)), nil),
            (row(workspaces: ["task"], pullRequest: pullRequest(12, draft: true)), "draft"),
            (row(workspaces: ["task"], pullRequest: pullRequest(12, base: "feat/base"), stack: place), "after #11"),
            (row(workspaces: ["task"], pullRequest: pullRequest(12, base: "feat/base"), stack: onMerged), "base #11 merged"),
            (row(workspaces: ["task"], pullRequest: pullRequest(12, base: "feat/base", draft: true), stack: onMerged), "draft"),
            (row(workspaces: ["task"], pullRequest: pullRequest(12, base: "release")), "targets release"),
            (row(workspaces: ["task"], pullRequest: pullRequest(12, mergeable: "CONFLICTING")), "conflict"),
            (busy, nil) // the queue waits for it
        ]
        for (row, refusal) in refusals {
            XCTAssertEqual(facts([row], queue: queue(.none)).lines[0].queue.refusal, refusal)
        }
        let onRelease = facts([row(workspaces: ["task"], pullRequest: pullRequest(12, base: "release"))], queue: queue(.none), baseBranch: "release")
        XCTAssertNil(onRelease.lines[0].queue.refusal, "by the section's base branch")
        let cloud = facts([row("cloud", pullRequest: pullRequest(14, "cloud", draft: true), path: nil)], queue: queue(.none, selection: [14]))
        XCTAssertEqual(cloud.lines[0].queue, BoardStages.Queue(list: .open, order: 1, refusal: "draft"), "a pull request without a task too")
        let merged = facts([row(workspaces: ["task"], pullRequest: pullRequest(9, state: .merged))], queue: queue(.none))
        XCTAssertNil(merged.lines[0].queue.refusal, "nothing is asked of a merged one")
    }

    func testAMergedPullRequestHasNoPlaceInTheNextStart() {
        // Merged by hand while in the list, which keeps it until Start: the others count without it.
        let listed = queue(.none, selection: [12, 13, 14])
        let rows = [
            row(workspaces: ["task"], pullRequest: pullRequest(12, state: .merged)),
            row("next", workspaces: ["next"], pullRequest: pullRequest(13, "next"), path: "/p/widgets.next"),
            row("last", pullRequest: pullRequest(14, "last"), path: nil)
        ]
        let byHand = facts(rows, tasks: ["task", "next"], queue: listed)
        XCTAssertEqual(byHand.lines.map(\.queue.order), [nil, 1, 2], "the row's merged pull request")
        // Its worktree moved on, or is gone: the merged list still says so.
        let gone = facts(Array(rows.dropFirst()), tasks: ["next"], queue: listed, merged: [pullRequest(12, state: .merged)])
        XCTAssertEqual(gone.lines.map(\.queue.order), [1, 2])
        XCTAssertEqual(BoardStages.queue(of: 13, head: head, in: listed, merged: [12]).order, 1)
        XCTAssertEqual(BoardStages.queue(of: 13, head: head, in: listed).order, 2, "as far as the Board knows")
        // Only the task's own detection knows it, the merged list not read again yet: no place either, for any line.
        var detected = BoardStages.TaskReading()
        detected.mergedPullRequest = 12
        let found = facts([row(workspaces: ["task"])] + rows.dropFirst(), tasks: ["task", "next"], reading: detected, queue: listed)
        XCTAssertEqual(found.lines.map(\.pullRequest?.number), [12, 13, 14])
        XCTAssertEqual(found.lines.map(\.queue.order), [nil, 1, 2])
        XCTAssertEqual(found.knownMerged, [12], "the next Start's list has no place for it")
        // Found in another repository (a fork, where gh looked): its #12 isn't this repository's.
        let widgets = GitHubRepository(owner: "acme", name: "widgets")
        detected.mergedPullRequestRepository = GitHubRepository(owner: "me", name: "widgets")
        let inFork = facts([row(workspaces: ["task"])] + rows.dropFirst(), tasks: ["task", "next"], reading: detected, queue: listed, gitHub: widgets)
        XCTAssertEqual(inFork.lines.map(\.queue.order), [nil, 2, 3])
        XCTAssertEqual(inFork.knownMerged, [])
        detected.mergedPullRequestRepository = GitHubRepository(owner: "Acme", name: "Widgets")
        let here = facts([row(workspaces: ["task"])] + rows.dropFirst(), tasks: ["task", "next"], reading: detected, queue: listed, gitHub: widgets)
        XCTAssertEqual(here.knownMerged, [12], "its own repository, however spelled")
        detected.mergedPullRequestRepository = nil
        // A detection is one task's word: it gives a pull request no place, and doesn't make an open one merged.
        detected.mergedPullRequest = 13
        let disputed = facts([row(workspaces: ["task"])] + rows.dropFirst(), tasks: ["task", "next"], reading: detected, queue: listed)
        XCTAssertEqual(disputed.lines.map(\.pullRequest?.isMerged), [true, false, false])
        XCTAssertEqual(disputed.lines.map(\.queue.order), [nil, nil, 2])
        // Read in another worktree, in another repository, or beside a pull request the row shows, it says nothing here.
        detected.mergedPullRequest = 12
        detected.gitRoot = "/p/widgets.other"
        let elsewhere = facts([row(workspaces: ["task"])] + rows.dropFirst(), tasks: ["task", "next"], reading: detected, queue: listed)
        XCTAssertEqual(elsewhere.lines.map(\.queue.order), [nil, 2, 3])
        detected.gitRoot = nil
        let foreign = row(nil, workspaces: ["task"], group: .otherRepository, path: nil, folder: "/p/gadgets.x")
        XCTAssertEqual(facts([foreign] + rows.dropFirst(), tasks: ["task", "next"], reading: detected, queue: listed).lines.map(\.queue.order),
                       [nil, 2, 3], "another repository's #12")
        let shown = [row(workspaces: ["task"], pullRequest: pullRequest(15, "new")), row("old", pullRequest: pullRequest(12, "old"), path: nil)]
        XCTAssertEqual(facts(shown, reading: detected, queue: listed).lines.map(\.queue.order), [nil, 1],
                       "an earlier merge of a branch whose row shows its open pull request")
        // The merged list was read since the open one, which still has it: merged at once.
        let stale = facts(
            [row(workspaces: ["task"], pullRequest: pullRequest(12))] + rows.dropFirst(), tasks: ["task", "next"], queue: listed,
            merged: [pullRequest(12, state: .merged)]
        )
        XCTAssertEqual(stale.lines.map(\.pullRequest?.isMerged), [true, false, false])
        XCTAssertEqual(stale.lines.map(\.queue.order), [nil, 1, 2])
        XCTAssertEqual(stale.lines[0].pullRequest?.checks, .passed, "as any merged one")
        // While a queue runs, its own count stands, and one that isn't in it has no place: the numbers are one list's.
        let running = queue(.running(isStopping: false), [entry(12, step: .waiting), entry(13, "next")], selection: [12, 13])
        XCTAssertEqual(BoardStages.queue(of: 13, head: head, in: running, merged: [12]).order, 2)
        let other = queue(.elsewhere, [entry(12, step: .merging(head)), entry(13, "next")], selection: [20, 13])
        XCTAssertEqual([12, 13, 20].map { BoardStages.queue(of: $0, head: head, in: other).order }, [1, 2, nil],
                       "this Nirux's own list waits for the other's queue to end")
    }

    // MARK: - A repository's queue, as its header says it

    func testTimeoutComparesTheLastQueuedHeadWithNewerCheckReadings() throws {
        let then = Date(timeIntervalSince1970: 1_795_266_909)
        let now = then.addingTimeInterval(600)
        var state = queue(.ended, [
            entry(660, step: .done, isMerged: true),
            entry(708, step: .stopped(.init(kind: .checks, message: "Checks timed out", checksTimedOut: true)), isUpdated: true)
        ], selection: [708])
        state.stoppedAt = then
        var green = check("test", .success)
        green.conclusion = "SUCCESS"
        func report(_ pr: ProjectBoard.PullRequest?, read: Date? = nil) throws -> BoardStages.CheckTimeout {
            try XCTUnwrap(BoardStages.checkTimeout(
                in: state, rows: [row(pullRequest: pr)], required: ["test"], baseBranch: "main", currentRead: read, now: now
            ))
        }
        let pr = pullRequest(708, checks: [green], oid: updated)
        let passed = try report(pr, read: now)
        XCTAssertEqual(passed.reading, .passed)
        XCTAssertTrue(passed.status.contains("#708 queue timed out"))
        XCTAssertTrue(passed.status.hasSuffix("test passed on bbbbbbb"))
        XCTAssertEqual(BoardStagesView.sectionQueue(state, proposed: 1, timeout: passed).start?.title, "Retry #708…")
        state.selection.append(709)
        XCTAssertEqual(BoardStagesView.sectionQueue(state, proposed: 2, timeout: passed).start?.title, "Start… · 2")
        for early in [nil, then.addingTimeInterval(-1)] {
            XCTAssertEqual(try report(pr, read: early).reading, .unavailable)
        }
        for (result, expected) in [(GitHub.CheckResult.failure, BoardStages.CheckTimeout.Reading.failed),
                                   (.pending, .pending), (.skipped, .failed), (.neutral, .failed)] {
            let current = try report(pullRequest(708, checks: [check("test", result)], oid: updated), read: now)
            XCTAssertEqual(current.reading, expected)
            XCTAssertFalse(current.canRetry)
        }
        for oid in [head, moved] {
            XCTAssertEqual(try report(pullRequest(708, checks: [green], oid: oid), read: now).reading, .changed)
        }
        for unknown in [nil, pullRequest(709, checks: [green]), pullRequest(708, oid: updated),
                        pullRequest(708, checks: [check("test", .success)], oid: updated)] {
            XCTAssertEqual(try report(unknown, read: now).reading, .unavailable)
        }
        XCTAssertFalse(try report(pullRequest(708, draft: true, checks: [green], oid: updated), read: now).canRetry)
        var blocked = pr
        blocked.mergeIsBlocked = true
        var automatic = pr
        automatic.autoMerges = true
        var needsReview = pr
        needsReview.reviewDecision = "REVIEW_REQUIRED"
        for held in [blocked, automatic, needsReview] {
            let current = try report(held, read: now)
            XCTAssertEqual(current.reading, .passed)
            XCTAssertFalse(current.canRetry)
        }
    }

    func testARepositorysHeaderSaysItsQueueByTheTablesRules() {
        let start = { (state: ProjectBoard.QueueState, proposed: Int) in BoardStagesView.sectionQueue(state, proposed: proposed) }
        var rest = queue(.none, selection: [12, 13])
        // At rest: as many as the Board shows a place for, merged ones counting for none.
        XCTAssertEqual(start(rest, 2), BoardStagesView.SectionQueue(
            status: "2 pull requests queued",
            start: BoardStagesView.QueueButton(
                title: "Start… · 2", tooltip: "Read the queued pull requests on GitHub, then confirm what the queue will do"
            )
        ))
        XCTAssertEqual(start(rest, 1).status, "1 pull request queued")
        XCTAssertEqual(start(rest, 5).start?.title, "Start… · 2", "never more than the list holds")
        XCTAssertEqual(start(rest, 5).status, "2 pull requests queued")
        let none = start(rest, 0)
        XCTAssertNil(none.status, "nothing queued: nothing to say")
        XCTAssertEqual(none.start, BoardStagesView.QueueButton(title: "Start…", isEnabled: false, tooltip: "Add pull requests to the queue first."),
                       "only merged ones left in the list: nothing to start")
        // What holds Start back, said as the table's queue line said it.
        rest.startProblems = ["board.json names no base branch."]
        XCTAssertEqual(start(rest, 2).start,
                       BoardStagesView.QueueButton(title: "Start… · 2", isEnabled: false, tooltip: "board.json names no base branch."))
        XCTAssertEqual(start(rest, 0).start?.tooltip, "board.json names no base branch.", "what holds it back is said first")
        rest.startProblems = []
        rest.isConfirming = true
        XCTAssertEqual(start(rest, 2).start?.isEnabled, false)
        XCTAssertEqual(start(rest, 0).start?.tooltip, "The confirmation sheet is open.", "the sheet open says why first")
        rest.selection = []
        XCTAssertEqual(start(rest, 0).start?.tooltip, "Add pull requests to the queue first.", "but an empty list before it")
        rest.selection = [12, 13]
        // A dry run: the badge, with why.
        var dry = queue(.none, selection: [12])
        dry.isDryRun = true
        dry.dryRunReason = "not the notarized release"
        XCTAssertEqual(start(dry, 1).start?.title, "Start Dry Run… · 1")
        XCTAssertEqual(start(dry, 1).dryRun, MergeQueue.dryRunTooltip(reason: "not the notarized release"))
        XCTAssertNil(start(rest, 1).dryRun)
        // Ended: what it did, then what is queued; red when a problem stopped it.
        var ended = queue(.ended, [entry(12, step: stopped(.checks))], selection: [13])
        ended.status = "Stopped: test failed on #12"
        ended.statusIsFailure = true
        XCTAssertEqual(start(ended, 1).status, "Stopped: test failed on #12", "a problem's words alone: what is queued is on Start")
        XCTAssertEqual(start(ended, 1).start?.title, "Start… · 1")
        XCTAssertEqual(start(ended, 1).start?.isEnabled, true, "a new Start opens a new sheet")
        XCTAssertEqual(start(ended, 1).tone, .failed)
        ended.statusIsFailure = false
        ended.status = "Merged 2 pull requests"
        XCTAssertEqual(start(ended, 1).status, "Merged 2 pull requests · 1 pull request queued")
        ended.status = nil
        ended.statusIsFailure = false
        XCTAssertEqual(start(ended, 0).status, "Ended")
        XCTAssertEqual(start(ended, 0).tone, .normal)
        // Running here: its step, green, Stop and no Start; stopping, Stop says so.
        var running = queue(.running(isStopping: false), [entry(12, step: .merging(head))])
        running.status = "#12 merging, 1 of 1"
        let busy = start(running, 0)
        XCTAssertEqual([busy.status, busy.start?.title], ["Auto · #12 merging, 1 of 1", nil])
        XCTAssertEqual(busy.tone, .working)
        XCTAssertEqual(busy.stop?.title, "Stop")
        XCTAssertEqual(busy.stop?.isEnabled, true)
        running.run = .running(isStopping: true)
        XCTAssertEqual(start(running, 0).stop, BoardStagesView.QueueButton(
            title: "Stopping…", isEnabled: false, tooltip: "Stop before the next command; a call already sent to GitHub finishes"
        ))
        // Run by another Nirux: said, Start disabled with why, no Stop.
        var other = queue(.elsewhere, [entry(12, step: .merging(head))])
        other.status = "#12 merging"
        let far = start(other, 0)
        XCTAssertEqual(far.status, "Running in another Nirux · #12 merging")
        XCTAssertNil(far.stop)
        XCTAssertEqual(far.start?.isEnabled, false)
        XCTAssertEqual(far.start?.tooltip, "Another Nirux runs this repository’s queue: Start once it ends there.")
        other.selection = [20, 21, 22]
        XCTAssertEqual(start(other, 3).start?.title, "Start… · 3", "Start keeps its width when the other's queue ends")

        // The Board's foot: a queue that runs, here with Stop, elsewhere without, green as its header; none at rest.
        // An orphan's says why under the pointer.
        let stopping = BoardStagesView.runningQueue(id: "widgets", title: "widgets", state: running)
        XCTAssertEqual(stopping?.stop?.title, "Stopping…")
        XCTAssertEqual([stopping?.tone, start(running, 0).tone], [.working, .working])
        running.run = .running(isStopping: false)
        XCTAssertEqual(BoardStagesView.runningQueue(id: "widgets", title: "widgets", state: running),
                       BoardStagesView.RunningQueue(id: "widgets", title: "widgets", status: "Auto · #12 merging, 1 of 1", stop: busy.stop))
        let orphan = "old isn’t one of this board’s repositories now"
        XCTAssertEqual(BoardStagesView.runningQueue(id: "old", title: "old", tooltip: orphan, state: other),
                       BoardStagesView.RunningQueue(id: "old", title: "old", tooltip: orphan, status: "Running in another Nirux · #12 merging"))
        XCTAssertEqual(far.tone, .working, "its header says it green too")
        XCTAssertEqual(BoardStagesView.runningQueue(id: "widgets", title: "widgets", tooltip: "t", state: running)?.tooltip, "t")
        XCTAssertNil(BoardStagesView.runningQueue(id: "widgets", title: "widgets", state: ended))
        XCTAssertNil(BoardStagesView.runningQueue(id: "widgets", title: "widgets", state: rest))
    }

    // MARK: - Merged today

    // MARK: - Other worktrees

    func testAWorktreeWithNoTaskAndNoOpenPullRequestIsListedWithOpenAndCleanUp() {
        let merged = pullRequest(41, "feat/left", state: .merged, title: "Old work")
        let open = pullRequest(42, "feat/open")
        let detached = ProjectBoard.Row(
            group: .otherWorktree, worktreePath: "/p/widgets.detached", branch: nil, detachedHead: String(repeating: "1a", count: 20),
            workspaces: [], pullRequest: nil, agent: ProjectBoard.Agent(), folder: nil, stack: nil
        )
        let section = facts([
            row("feat/x", workspaces: ["task"]),
            row("main", group: .main, path: "/p/widgets"),
            row("feat/open", pullRequest: open, path: "/p/widgets.open"),
            row("feat/left", pullRequest: merged, group: .otherWorktree, path: "/p/widgets.left"),
            detached,
            row("feat/cleaning", group: .otherWorktree, path: "/p/widgets.cleaning"),
            row("gone", group: .otherWorktree, path: nil),
        ], cleaningUp: ["/p/widgets.cleaning"])
        let entry = { (path: String, title: String, opened: String, pullRequest: String?, blocked: String?) in
            BoardStages.OtherWorktree(
                path: path, title: title, pullRequest: pullRequest, url: pullRequest.map { _ in "https://github.com/acme/widgets/pull/41" },
                menu: [.openWorktree(path: path, title: opened), .cleanUp(path: path, blocked: blocked)]
            )
        }
        XCTAssertEqual(section.otherWorktrees, [
            entry("/p/widgets.detached", "detached HEAD (1a1a1a1)", "widgets.detached", nil, nil),
            entry("/p/widgets.cleaning", "feat/cleaning", "feat/cleaning", nil, BoardStages.CleanUp.runningReason),
            entry("/p/widgets.left", "feat/left", "feat/left", "#41 merged", nil),
        ], """
        by title, as they show; opened under the table's name (the folder's on a detached HEAD); not the task's worktree, \
        the main checkout, nor one with an open pull request; one git no longer lists has no place
        """)
        XCTAssertEqual(BoardStages.section(section, order: .sidebar, now: 0, timeZone: TimeZone(identifier: "UTC")!).otherWorktrees,
                       section.otherWorktrees)
    }

    func testTheLeadsLinkedWorktreeIsListedFirstWithFocusAndCleanUp() {
        let column = UUID()
        let entry = { (path: String, title: String, focus: String, column: UUID?, blocked: String??) in
            BoardStages.OtherWorktree(
                path: path, title: "Lead · \(title)", pullRequest: nil,
                menu: [.focus(workspaceID: focus, columnID: column)] + (blocked.map { [.cleanUp(path: path, blocked: $0)] } ?? [])
            )
        }
        var notes = row("feat/lead-notes", workspaces: ["lead"], path: "/p/widgets.lead")
        notes.agent = ProjectBoard.Agent(state: .working(duration: nil), workspaceID: "lead", columnID: column)
        let rows = [notes, row("feat/aaa", group: .otherWorktree, path: "/p/widgets.aaa")]
        let section = facts(rows, tasks: [], lead: "lead")
        XCTAssertEqual(section.otherWorktrees.map(\.path), ["/p/widgets.lead", "/p/widgets.aaa"], "the Lead's first, whatever its title")
        XCTAssertEqual(section.otherWorktrees.first, entry("/p/widgets.lead", "feat/lead-notes", "lead", column, .some(nil)),
                       "Focus at its agent's column, Clean Up… as the table's row offered them")
        XCTAssertEqual(section.lines, [], "the Lead is no task")
        // An agent column with no agent in it: Focus on the workspace, as the table's.
        var idle = notes
        idle.agent.state = .none
        XCTAssertEqual(facts([idle], tasks: [], lead: "lead").otherWorktrees.first?.menu.first, .focus(workspaceID: "lead", columnID: nil))
        XCTAssertEqual(facts(rows, tasks: [], cleaningUp: ["/p/widgets.lead"], lead: "lead").otherWorktrees.first,
                       entry("/p/widgets.lead", "feat/lead-notes", "lead", column, BoardStages.CleanUp.runningReason))
        XCTAssertEqual(facts(rows, tasks: []).otherWorktrees.map(\.path), ["/p/widgets.aaa"], "a space without a Lead")
        // With an open pull request: its entry says it, and the pull request is a line without a task (the Lead is no task).
        let open = facts([row("feat/lead-fix", workspaces: ["lead"], pullRequest: pullRequest(61, "feat/lead-fix"), path: "/p/widgets.fix")],
                         tasks: [], lead: "lead")
        XCTAssertEqual(open.otherWorktrees.map(\.pullRequest), ["#61 open"], "as the table said it")
        XCTAssertEqual(open.otherWorktrees.map(\.url), [url(61)])
        XCTAssertEqual(open.lines.map(\.id), ["widgets#61"])

        // Sharing its worktree with a task: the task's line, and the Lead's entry, at its own column only.
        var shared = row("feat/shared", workspaces: ["task", "lead"], path: "/p/widgets.shared")
        shared.agent = ProjectBoard.Agent(state: .waiting(.question(nil)), workspaceID: "task", columnID: column)
        let both = facts([shared, row("feat/other", workspaces: ["other"], path: "/p/widgets.other")], tasks: ["task", "other"], lead: "lead")
        XCTAssertEqual(both.lines.map(\.id), ["task", "other"])
        XCTAssertEqual(both.otherWorktrees, [entry("/p/widgets.shared", "feat/shared", "lead", nil, .some(nil))])

        // The main checkout, the Lead's usual place: the space header shows it. A detached HEAD's title as the others'.
        XCTAssertEqual(facts([row("main", workspaces: ["lead"], group: .main, path: "/p/widgets")], tasks: [], lead: "lead").otherWorktrees, [])
        var detached = row(nil, workspaces: ["lead"], path: "/p/widgets.detached")
        detached = ProjectBoard.Row(
            group: .active, worktreePath: detached.worktreePath, branch: nil, detachedHead: String(repeating: "1a", count: 20),
            workspaces: detached.workspaces, pullRequest: nil, agent: ProjectBoard.Agent(), folder: nil, stack: nil
        )
        XCTAssertEqual(facts([detached], tasks: [], lead: "lead").otherWorktrees.map(\.title), ["Lead · detached HEAD (1a1a1a1)"])
        let elsewhere = row("feat/site", workspaces: ["lead"], group: .otherRepository, path: "/p/site")
        XCTAssertEqual(facts([elsewhere], tasks: [], lead: "lead").otherWorktrees, [], "another repository's worktree isn't this one's")
    }

    func testOtherWorkspacesAreTheWorktreesOfAnotherRepository() {
        let column = UUID()
        var other = row("feat/site", workspaces: ["site", "docs"], group: .otherRepository, path: "/p/site.feat")
        other.agent = ProjectBoard.Agent(state: .waiting(.question(nil)), workspaceID: "docs", columnID: column)
        var resting = row("main", workspaces: ["blog", "news"], group: .otherRepository, path: "/p/blog")
        // An agent column the table didn't focus: no agent in it.
        resting.agent = ProjectBoard.Agent(state: .none, workspaceID: "news", columnID: column)
        let outside = row(nil, workspaces: ["notes"], group: .otherRepository, path: nil, folder: "/p/notes")
        XCTAssertEqual(BoardStages.otherWorkspaces([row("feat/x", workspaces: ["task"]), other, resting, outside]), [
            BoardStages.OtherWorktree(path: "/p/site.feat", title: "Docs +1", pullRequest: nil,
                                      menu: [.focus(workspaceID: "docs", columnID: column)]),
            BoardStages.OtherWorktree(path: "/p/blog", title: "Blog +1", pullRequest: nil, menu: [.focus(workspaceID: "blog", columnID: nil)])
        ], "titled by the workspace Focus goes to, the most urgent agent there; a folder in no repository is none of them")
        // Each task in one place: one in another repository's worktree is no line; one in no repository is.
        XCTAssertEqual(facts([other, resting, outside], tasks: ["site", "docs", "blog", "news", "notes"]).lines.map(\.id), ["notes"])
    }

    func testTheMergedListGivesTheDaysMergesTheirTitleAndTime() {
        let noon = Date(timeIntervalSince1970: 1_794_398_400)
        let section = facts([], merged: [
            pullRequest(52, state: .merged, title: "Sign in with a passkey", mergedAt: noon),
            pullRequest(51, state: .merged, title: "No date read"),
            pullRequest(50, state: .closed, title: "Closed", mergedAt: noon),
            pullRequest(49, state: .merged, title: "A fork's", mergedAt: noon, fork: true)
        ])
        XCTAssertEqual(section.merged, [
            BoardStages.MergedFacts(number: 52, title: "Sign in with a passkey", mergedAt: 1_794_398_400),
            BoardStages.MergedFacts(number: 49, title: "A fork's", mergedAt: 1_794_398_400)
        ], "a fork's merge landed on the base branch as any; one whose merge date gh didn't give isn't in the day's merges")
    }
}
