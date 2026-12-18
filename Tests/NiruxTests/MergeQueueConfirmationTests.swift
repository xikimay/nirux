import XCTest
@testable import Nirux

/// The confirmation sheet's content (docs/design/project-board.md, section 4):
/// who joins, in which order, who is left out and why, the warnings, the
/// refusals, and what will happen.
final class MergeQueueConfirmationTests: XCTestCase {
    private let a = MQ.sha("a")
    private let b = MQ.sha("b")
    private let c = MQ.sha("c")

    private func candidate(
        _ number: Int,
        head: String,
        pullRequest: MergeQueue.PullRequestSnapshot? = nil,
        files: [String] = ["Sources/app.swift"],
        hasMoreFiles: Bool = false,
        checks: MergeQueue.CommitChecks? = MQ.checks(MQ.checkRun(id: 1)),
        behind: Int = 0,
        local: MergeQueue.LocalState = MergeQueue.LocalState()
    ) -> MergeQueue.ConfirmationReading.Candidate {
        var candidate = MergeQueue.ConfirmationReading.Candidate(number: number)
        candidate.pullRequest = pullRequest ?? MQ.pullRequest(number, head: head, diffBase: MQ.sha("0"), baseTip: MQ.sha("0"))
        candidate.details = MergeQueue.PullRequestDetails(title: "Change \(number)", files: files, hasMoreFiles: hasMoreFiles,
            head: head, baseBranch: "main", allPathsKnown: true, changedFiles: files.count, number: number,
            diffBase: MQ.sha("0"), baseTip: MQ.sha("0"))
        candidate.checks = checks
        candidate.comparison = .some(MergeQueue.Comparison(
            status: behind > 0 ? "diverged" : "ahead", aheadBy: 1, behindBy: behind, baseCommit: MQ.sha("0")
        ))
        candidate.local = local
        return candidate
    }

    private func reading(
        _ candidates: [MergeQueue.ConfirmationReading.Candidate],
        settings: BoardConfig.QueueSettings = MQ.settings(),
        isDryRun: Bool = false,
        baseRuns: [GitHub.WorkflowRun] = [],
        remaining: Int = 5000,
        baseMergeQueue: Bool = false
    ) -> MergeQueue.ConfirmationReading {
        var reading = MergeQueue.ConfirmationReading(settings: settings, isDryRun: isDryRun)
        reading.rateLimit = MergeQueue.RateLimit(
            coreRemaining: remaining, coreReset: Date(timeIntervalSince1970: 0),
            graphQLRemaining: 5000, graphQLReset: Date(timeIntervalSince1970: 0)
        )
        reading.baseMergeQueue = baseMergeQueue
        reading.baseRuns = baseRuns
        reading.candidates = candidates
        return reading
    }

    func testExpressRequiresCompleteDisjointFilesAndGreenChecksOnTheConfirmedHeads() {
        let first = candidate(12, head: a, files: ["Sources/Café.swift"])
        let second = candidate(14, head: b, files: ["Sources/Other.swift"])
        let eligible = MergeQueue.confirmation(reading([first, second], settings: MQ.settings(postMergeWorkflow: nil)))
        XCTAssertNil(eligible.expressRefusal)
        XCTAssertEqual(eligible.offeredCadences, [.standard, .expressDisjoint, .train])
        XCTAssertEqual(MergeQueue.confirmation(reading([first])).expressRefusal, "Express needs at least two pull requests.")

        let collision = candidate(14, head: b, files: ["Sources/Café.swift"])
        let folded = candidate(14, head: b, files: ["sources/CAFE\u{301}.SWIFT"])
        var unknown = second
        unknown.details = nil
        var changed = second
        changed.details?.head = c
        var renamed = second
        renamed.details?.allPathsKnown = false
        // A renamed file's old path is changed as much as its new one.
        var fromWorkflows = second
        fromWorkflows.details?.movedFrom = [".github/workflows/old.yml"]
        var fromShared = second
        fromShared.details?.movedFrom = ["Sources/Café.swift"]
        var moved = second
        moved.details?.movedFrom = ["Sources/Old.swift"]
        XCTAssertNil(MergeQueue.confirmation(reading([first, moved], settings: MQ.settings(postMergeWorkflow: nil))).expressRefusal)
        let cases: [(MergeQueue.ConfirmationReading.Candidate, String)] = [
            (collision, "PR #12 and #14 both touch Sources/Café.swift."),
            (folded, "PR #12 and #14 both touch sources/CAFE\u{301}.SWIFT."),
            (unknown, "The changed files for the confirmed head of #14 are unknown."),
            (changed, "The changed files for the confirmed head of #14 are unknown."),
            (renamed, "GitHub didn’t identify every changed path for #14."),
            (fromWorkflows, "#14 changes .github/workflows/old.yml."),
            (fromShared, "PR #12 and #14 both touch Sources/Café.swift."),
            (candidate(14, head: b, hasMoreFiles: true), "#14 changes more than 100 files."),
            (candidate(14, head: b, files: (1...101).map(String.init)), "#14 changes more than 100 files."),
            (candidate(14, head: b, files: [".GitHub/Workflows/test.yml"]), "#14 changes .GitHub/Workflows/test.yml."),
            (candidate(14, head: b, checks: nil), "The checks for #14 are unknown."),
            (candidate(14, head: b, checks: MQ.checks()), "Required checks for #14 aren’t all green."),
            (candidate(14, head: b, checks: MQ.checks(MQ.checkRun(id: 1), MQ.checkRun(id: 2, name: "lint", conclusion: "FAILURE"))),
             "Red checks for #14: Tests / lint."),
            (candidate(14, head: b, pullRequest: MQ.pullRequest(14, head: b, mergeable: "UNKNOWN")),
             "GitHub hasn’t confirmed that #14 is mergeable.")
        ]
        for (other, reason) in cases {
            var confirmation = MergeQueue.confirmation(reading([first, other]))
            XCTAssertEqual(confirmation.expressRefusal, reason)
            confirmation.select(.expressDisjoint)
            XCTAssertEqual(confirmation.cadence, .standard)
        }
    }

    func testLeadStartRequiresEveryRequestedPRAndEveryPreflightRead() {
        let first = candidate(12, head: a)
        let second = candidate(14, head: b)
        let good = reading([first, second], baseRuns: [MQ.run(1, head: c)])
        func refusal(_ read: MergeQueue.ConfirmationReading, _ cadence: MergeQueue.Cadence = .standard) -> String? {
            read.leadStartRefusal(confirmation: MergeQueue.confirmation(read), numbers: [12, 14], cadence: cadence)
        }
        XCTAssertNil(refusal(good))
        XCTAssertNil(refusal(good, .batchPostMerge))
        // What the queue waits for itself: an unattended Lead's hand-off would
        // be lost, nothing tries again.
        var waits = good
        waits.baseRuns = [MQ.run(2, head: c, status: "in_progress", conclusion: nil), MQ.run(1, head: c)]
        waits.candidates[1].local = MergeQueue.LocalState(busyAgents: ["claude working in “api”"])
        XCTAssertNil(refusal(waits), "a nightly running, an agent at work")
        XCTAssertEqual(MergeQueue.confirmation(waits).items.last?.notes, [
            "claude working in “api”: the queue waits up to 10 minutes for it to be back at its prompt before merging, "
                + "then leaves it for the next queue (a train goes on without it)."
        ])
        XCTAssertNotNil(refusal(good, .expressDisjoint), "both PRs change the same path")
        var distinct = good
        distinct.candidates[1] = candidate(14, head: b, files: ["Other.swift"])
        XCTAssertNil(refusal(distinct, .expressDisjoint))
        let blockers: [(inout MergeQueue.ConfirmationReading) -> Void] = [
            { $0.candidates.removeLast() },
            { $0.candidates.reverse() },
            { $0.candidates[1].pullRequest = MQ.pullRequest(14, head: self.b, isDraft: true) },
            { $0.candidates[1].pullRequest = MQ.pullRequest(14, head: self.b, mergeable: "UNKNOWN") },
            { $0.candidates[1].missingReviews = ["Code review"] },
            { $0.candidates[1].local = nil },
            { $0.candidates[1].checks = nil },
            { $0.candidates[1].checks = MQ.checks(MQ.checkRun(id: 1, status: "QUEUED", conclusion: nil)) },
            { $0.candidates[1].checks = MQ.checks(MQ.checkRun(id: 1), MQ.checkRun(id: 2, name: "lint", conclusion: "FAILURE")) },
            { $0.candidates[1].comparison = nil },
            { $0.candidates[1].details?.allPathsKnown = false },
            { $0.candidates[1].details?.head = self.c },
            { $0.candidates[1].details?.baseBranch = "other" },
            { $0.rateLimit = nil },
            { $0.rateLimit = .init(coreRemaining: 499, coreReset: Date(), graphQLRemaining: 500, graphQLReset: Date()) },
            { $0.baseMergeQueue = nil },
            { $0.baseMergeQueue = true },
            { $0.baseRuns = nil },
            { $0.baseRuns = [] },
            { $0.baseRuns = [MQ.run(1, head: self.c, conclusion: nil)] },
            { $0.baseRuns = [MQ.run(1, head: self.c, conclusion: "cancelled")] }
        ]
        for (index, block) in blockers.enumerated() {
            var blocked = good
            block(&blocked)
            XCTAssertNotNil(refusal(blocked), "blocker \(index)")
        }
        let noWorkflow = reading([first, second], settings: MQ.settings(postMergeWorkflow: nil))
        XCTAssertNil(refusal(noWorkflow))
        XCTAssertNotNil(refusal(noWorkflow, .batchPostMerge))
    }

    func testLeadStartCanOptOutOfLocalReviewWithoutWeakeningOtherChecks() {
        let first = candidate(12, head: a)
        var unreviewed = candidate(14, head: b)
        unreviewed.missingReviews = ["Code review"]
        let read = reading([first, unreviewed], baseRuns: [MQ.run(1, head: c)])
        let confirmation = MergeQueue.confirmation(read)
        XCTAssertEqual(confirmation.items[1].warnings(in: .standard), ["No code review yet: Nirux saw none run on its branch."])
        XCTAssertEqual(
            read.leadStartRefusal(confirmation: confirmation, numbers: [12, 14], cadence: .standard, allowWithoutLocalReview: false),
            "#14: No code review yet: Nirux saw none run on its branch."
        )
        XCTAssertNil(
            read.leadStartRefusal(confirmation: confirmation, numbers: [12, 14], cadence: .standard, allowWithoutLocalReview: true)
        )

        let stillBlocked: [(String, (inout MergeQueue.ConfirmationReading) -> Void)] = [
            ("workflow change", {
                $0.candidates[1].details = MergeQueue.PullRequestDetails(
                    title: "Change 14", files: [".github/workflows/ci.yml"], hasMoreFiles: false,
                    head: self.b, baseBranch: "main", allPathsKnown: true
                )
            }),
            ("incomplete file list", {
                $0.candidates[1].details = MergeQueue.PullRequestDetails(
                    title: "Change 14", files: ["Sources/app.swift"], hasMoreFiles: true,
                    head: self.b, baseBranch: "main", allPathsKnown: true
                )
            }),
            ("unreadable file list", { $0.candidates[1].details = nil; $0.candidates[1].detailsError = "HTTP 502" }),
            ("red non-required check", { $0.candidates[1].checks = MQ.checks(MQ.checkRun(id: 1), MQ.checkRun(id: 2, name: "lint", conclusion: "FAILURE")) }),
            ("skipped required check", { $0.candidates[1].checks = MQ.checks(MQ.checkRun(id: 1, conclusion: "SKIPPED")) }),
            ("unknown checks", { $0.candidates[1].checks = nil; $0.candidates[1].checksError = "HTTP 502" }),
            ("failed post-merge run", { $0.baseRuns = [MQ.run(1, head: self.c, conclusion: "failure")] }),
            ("missing post-merge run", { $0.baseRuns = [] }),
            ("conflicting PR", { $0.candidates[1].pullRequest = MQ.pullRequest(14, head: self.b, mergeable: "CONFLICTING") }),
            ("dirty worktree", {
                $0.candidates[1].local = MergeQueue.LocalState(worktrees: [
                    MergeQueue.LocalWorktree(path: "/tmp/x/app.feat-14", problem: .trackedChanges)
                ])
            })
        ]
        for (label, mutate) in stillBlocked {
            var blocked = read
            mutate(&blocked)
            XCTAssertNotNil(
                blocked.leadStartRefusal(confirmation: MergeQueue.confirmation(blocked), numbers: [12, 14], cadence: .standard, allowWithoutLocalReview: true),
                label
            )
        }
        let dryRun = reading([first, unreviewed], isDryRun: true, baseRuns: [MQ.run(1, head: c)])
        XCTAssertNotNil(
            dryRun.leadStartRefusal(confirmation: MergeQueue.confirmation(dryRun), numbers: [12, 14], cadence: .standard, allowWithoutLocalReview: true)
        )
    }

    /// A pull request's own run names its tests "test (selected)" (#818);
    /// a train runs "test" on its code, the other cadences need it green on
    /// the head (#817).
    func testLeadStartTakesARiderWhoseOnlyTestsRanAsSelectedInATrainOnly() {
        let selected = MQ.checks(MQ.checkRun(id: 1, name: "test (selected)"))
        let read = reading([
            candidate(12, head: a, files: ["Sources/A.swift"], checks: selected),
            candidate(14, head: b, files: ["Sources/B.swift"], checks: selected),
        ], baseRuns: [MQ.run(1, head: c)])
        func refusal(_ read: MergeQueue.ConfirmationReading, _ cadence: MergeQueue.Cadence) -> String? {
            read.leadStartRefusal(confirmation: MergeQueue.confirmation(read), numbers: [12, 14], cadence: cadence)
        }
        XCTAssertEqual(MergeQueue.confirmation(read).items.map(\.checks), ["test (selected) ✓", "test (selected) ✓"])
        XCTAssertNil(refusal(read, .train))
        for cadence in [MergeQueue.Cadence.standard, .batchPostMerge, .expressDisjoint] {
            XCTAssertEqual(refusal(read, cadence), "Required checks for #12 aren’t all green.", cadence.title)
        }

        let blockers: [(inout MergeQueue.ConfirmationReading) -> Void] = [
            { $0.candidates[1].checks = MQ.checks(MQ.checkRun(id: 1, name: "test (selected)", conclusion: "FAILURE")) },
            { $0.candidates[1].checks = MQ.checks(MQ.checkRun(id: 1, name: "test (selected)"), MQ.checkRun(id: 2, name: "lint", conclusion: "FAILURE")) },
            { $0.candidates[1].checks = nil },
            { $0.candidates[1].pullRequest = MQ.pullRequest(14, head: self.b, mergeable: "UNKNOWN") },
        ]
        for (index, block) in blockers.enumerated() {
            var blocked = read
            block(&blocked)
            XCTAssertNotNil(refusal(blocked, .train), "blocker \(index)")
        }
    }

    @MainActor
    func testATrainDoesNotHoldARiderOnARequiredCheckThatEndedNeitherGreenNorRed() {
        let skipped = MQ.checks(MQ.checkRun(id: 1, conclusion: "SKIPPED"))
        let read = reading([candidate(12, head: a), candidate(14, head: b, checks: skipped)], baseRuns: [MQ.run(1, head: c)])
        let confirmation = MergeQueue.confirmation(read)
        let warning = "test (skipped): only a new run can turn it green, so the queue will stop on it."
        XCTAssertEqual(confirmation.items[1].warnings(in: .standard), [warning])
        XCTAssertEqual(confirmation.items[1].warnings(in: .train), [])
        XCTAssertEqual(read.leadStartRefusal(confirmation: confirmation, numbers: [12, 14], cadence: .standard), "#14: " + warning)
        XCTAssertNil(read.leadStartRefusal(confirmation: confirmation, numbers: [12, 14], cadence: .train))

        let sheet = MergeQueueConfirmationPanel(projectID: "space", repository: MQ.widgets, isDryRun: false, numbers: [12, 14])
        sheet.show(attachedTo: nil, repository: "acme/widgets", baseBranch: "main")
        defer { sheet.dismiss() }
        sheet.update(confirmation)
        XCTAssertTrue(sheet.lines.contains { $0.contains(warning) }, "\(sheet.lines)")
        var train = confirmation
        train.select(.train)
        sheet.update(train)
        XCTAssertFalse(sheet.lines.contains { $0.contains(warning) }, "\(sheet.lines)")
    }

    /// Only a train's cadence joins a train that runs, in its own words.
    @MainActor
    func testJoiningARunningTrainOffersItsCadenceAloneAndSaysWhenTheyRide() {
        let read = reading([candidate(12, head: a), candidate(14, head: b)], baseRuns: [MQ.run(1, head: c)])
        var joining = MergeQueue.confirmation(read)
        XCTAssertFalse(joining.joinsRunningTrain)
        joining.joinRunningTrain()
        XCTAssertEqual(joining.cadence, .train)
        XCTAssertEqual(joining.offeredCadences, [.train])
        XCTAssertTrue(joining.canStart)
        XCTAssertEqual(joining.summary, "The queue will land 2 pull requests into main in the train after the one running: one run of "
            + "the required checks, then nightly.yml once.")
        XCTAssertEqual(joining.plan.first, "In the train after the one running, on main’s tip once it has landed (the one running "
            + "isn’t changed):")

        let sheet = MergeQueueConfirmationPanel(projectID: "space", repository: MQ.widgets, isDryRun: false, numbers: [12, 14],
                                                joinsRunningTrain: true)
        sheet.show(attachedTo: nil, repository: "acme/widgets", baseBranch: "main")
        defer { sheet.dismiss() }
        sheet.update(joining)
        XCTAssertEqual(sheet.startButton?.title, "Add to Next Train")
        XCTAssertEqual(sheet.cadencePicker?.itemTitles, ["Train"])

        // A squash can't ride a train: nothing to confirm, where a Start would offer its other cadences.
        var squashed = MergeQueue.confirmation(reading([candidate(12, head: a)], settings: MQ.settings(mergeMethod: .squash),
                                                       baseRuns: [MQ.run(1, head: c)]))
        XCTAssertTrue(squashed.canStart)
        squashed.joinRunningTrain()
        XCTAssertFalse(squashed.canStart)
        XCTAssertEqual(squashed.unavailableNotes.count, 1)
    }

    // MARK: - Who joins

    func testEveryReadyPullRequestJoinsInTheProposedOrderWithItsHeadAndChecks() {
        let confirmation = MergeQueue.confirmation(reading([candidate(12, head: a), candidate(7, head: b)]))

        XCTAssertTrue(confirmation.canStart)
        XCTAssertEqual(confirmation.entries, [
            MergeQueue.ConfirmedEntry(number: 12, head: a, branch: "feat/12"),
            MergeQueue.ConfirmedEntry(number: 7, head: b, branch: "feat/7"),
        ], "the order proposed, never sorted by Nirux")
        XCTAssertEqual(confirmation.items.map(\.title), ["Change 12", "Change 7"])
        XCTAssertEqual(confirmation.items.map(\.checks), ["test ✓", "test ✓"])
        XCTAssertEqual(confirmation.items.flatMap(\.notes), [])
        XCTAssertEqual(confirmation.items.flatMap { $0.warnings(in: .standard) }, [])
        XCTAssertEqual(confirmation.excluded, [])
        XCTAssertEqual(confirmation.refusals, [])
        XCTAssertEqual(confirmation.warnings, [])
    }

    func testPullRequestsTheQueueWouldStopOnAreLeftOutWithTheirReason() {
        let fork = GitHubRepository(owner: "someone", name: "widgets")
        let candidates = [
            candidate(1, head: a, pullRequest: MQ.pullRequest(1, head: a, isDraft: true)),
            candidate(2, head: a, pullRequest: MQ.pullRequest(2, head: a, repository: fork)),
            candidate(3, head: a, pullRequest: MQ.pullRequest(3, head: a, mergeable: "CONFLICTING")),
            candidate(5, head: a, local: MergeQueue.LocalState(worktrees: [
                MergeQueue.LocalWorktree(path: "/tmp/x/app.feat-5", problem: .trackedChanges)
            ])),
            candidate(6, head: a, local: MergeQueue.LocalState(worktrees: [
                MergeQueue.LocalWorktree(path: "/tmp/x/app.feat-6", problem: .unpushed)
            ])),
            candidate(7, head: a, pullRequest: MQ.pullRequest(7, head: a, state: .merged)),
            candidate(8, head: a, pullRequest: MQ.pullRequest(8, head: a, base: "dev")),
            candidate(9, head: a, pullRequest: MQ.pullRequest(9, head: a, autoMerge: true)),
            candidate(10, head: a, pullRequest: MQ.pullRequest(10, head: a, inMergeQueue: true)),
            candidate(11, head: b),
        ]
        let confirmation = MergeQueue.confirmation(reading(candidates))

        XCTAssertEqual(confirmation.entries.map(\.number), [9, 11])
        let reasons = Dictionary(uniqueKeysWithValues: confirmation.excluded.map { ($0.number, $0.reason) })
        XCTAssertEqual(reasons[1], "It is a draft.")
        XCTAssertEqual(reasons[2], "It comes from a fork: the queue only merges branches of acme/widgets.")
        XCTAssertEqual(reasons[3], "It conflicts with main: resolve that first.")
        XCTAssertEqual(reasons[5], "Tracked files changed in /.../x/app.feat-5: commit or discard them first.")
        XCTAssertEqual(reasons[6], "Commits not on GitHub in /.../x/app.feat-6: push them first.")
        XCTAssertEqual(reasons[7], "It is merged.")
        XCTAssertEqual(reasons[8], "It targets dev, not main.")
        XCTAssertNil(reasons[9], "its auto-merge is called off by the queue")
        XCTAssertEqual(MergeQueue.trainCandidateRefusal(for: candidates.filter { $0.number == 9 }, settings: MQ.settings()),
                       "A train can’t take #9: GitHub’s auto-merge is on (gh pr merge 9 --disable-auto).")
        XCTAssertEqual(confirmation.items.first { $0.entry.number == 9 }?.notes,
                       ["GitHub’s auto-merge is on: the queue calls it off and merges the head it checks itself (a train can’t take it)."])
        XCTAssertEqual(reasons[10], "It is in GitHub’s merge queue: remove it from there first.")
        XCTAssertEqual(confirmation.excluded.first?.title, "Change 1", "listed with its title")
    }

    func testWhatCouldNotBeReadIsLeftOutRatherThanGuessed() {
        var unread = MergeQueue.ConfirmationReading.Candidate(number: 1)
        unread.error = "Not Found (HTTP 404)"
        var unknownHead = candidate(2, head: a)
        unknownHead.comparison = .some(nil)
        var noLocal = candidate(3, head: a)
        noLocal.local = nil
        var unreadableWorktree = candidate(4, head: a)
        unreadableWorktree.local = MergeQueue.LocalState(worktrees: [
            MergeQueue.LocalWorktree(path: "/tmp/x/app", problem: .unreadable("git status failed"))
        ])
        let confirmation = MergeQueue.confirmation(reading([unread, unknownHead, noLocal, unreadableWorktree]))

        XCTAssertFalse(confirmation.canStart)
        XCTAssertEqual(confirmation.excluded.map(\.reason), [
            "Couldn’t read it on GitHub: Not Found (HTTP 404)",
            "GitHub can’t compare its head aaaaaaa with main.",
            "Its worktrees on this Mac couldn’t be checked.",
            "/.../x/app can’t be checked: git status failed.",
        ])
        XCTAssertEqual(confirmation.refusals, ["No pull request can join the queue."])
    }

    // MARK: - What the sheet says of each

    func testNotesSayWhatTheQueueWillDoAndWarningsWhatMayStopIt() {
        let pending = MQ.checks(MQ.checkRun(id: 1, status: "IN_PROGRESS", conclusion: nil))
        let red = MQ.checks(MQ.checkRun(id: 1), MQ.checkRun(id: 2, name: "lint", conclusion: "FAILURE"))
        let failed = MQ.checks(MQ.checkRun(id: 1, conclusion: "FAILURE"))
        let skipped = MQ.checks(MQ.checkRun(id: 1, conclusion: "SKIPPED"))
        let candidates = [
            candidate(1, head: a, checks: pending, behind: 3),
            candidate(2, head: a, pullRequest: MQ.pullRequest(2, head: a, mergeable: "UNKNOWN"), checks: red),
            candidate(3, head: a, files: [".github/workflows/tests.yml"], checks: failed),
            candidate(4, head: a, hasMoreFiles: true, checks: skipped),
            candidate(5, head: a, checks: MergeQueue.CommitChecks()),
        ]
        let items = MergeQueue.confirmation(reading(candidates)).items

        XCTAssertEqual(items.map(\.checks), ["test ●", "test ✓", "test ✗", "test (skipped)", "test not started"])
        XCTAssertEqual(items[0].notes, ["Behind main by 3 commits."])
        XCTAssertEqual(items[1].notes, ["GitHub is still computing whether it merges cleanly: the queue waits up to 2 minutes for it."])
        XCTAssertEqual(items[1].warnings(in: .standard), ["Red, though not required: Tests / lint. The queue never merges with a check red."])
        XCTAssertEqual(items[2].notes, ["A required check failed on this head: the queue reruns it once if it can, and stops if it fails again."])
        XCTAssertEqual(items[2].warnings(in: .standard), ["It changes .github/workflows/: its checks ran its own version of the workflows."])
        XCTAssertEqual(items[3].warnings(in: .standard), [
            "test (skipped): only a new run can turn it green, so the queue will stop on it.",
            "It changes more than 100 files: Nirux didn’t check them all for .github/workflows/.",
        ])
    }

    func testAPullRequestWhoseTaskRanNoCodeReviewSaysSoFirst() {
        let missing = { (number: Int, passes: [String], files: [String]) in
            var made = self.candidate(number, head: self.a, files: files)
            made.missingReviews = passes
            return made
        }
        let items = MergeQueue.confirmation(reading([
            missing(1, ["Code review"], ["Sources/app.swift"]),
            missing(2, ["Code review", "Premortem"], [".github/workflows/tests.yml"]),
            missing(3, ["Adversarial review", "Premortem", "Code style review"], ["Sources/app.swift"]),
            candidate(4, head: a),
        ])).items
        XCTAssertEqual(items.map(\.entry.number), [1, 2, 3, 4], "it joins: the sheet says it, the user decides")
        XCTAssertEqual(items[0].warnings(in: .standard), ["No code review yet: Nirux saw none run on its branch."])
        XCTAssertEqual(items[1].warnings(in: .standard), [
            "No code review or premortem yet: Nirux saw none run on its branch.",
            "It changes .github/workflows/: its checks ran its own version of the workflows.",
        ])
        XCTAssertEqual(items[2].warnings(in: .standard), ["No adversarial review, premortem or code style review yet: Nirux saw none run on its branch."])
        XCTAssertEqual(items[3].warnings(in: .standard), [])
    }

    func testAReviewCountsWhenRecordedOnThePullRequestsBranchInWhateverTask() {
        let run = { (branch: String?) in ReviewRun(head: String(repeating: "a", count: 40), at: 10, branch: branch) }
        let task = { (branch: String?, runs: [ReviewPass: ReviewRun]) in MergeQueue.ReviewTask(branch: branch, runs: runs) }
        let missing = { (tasks: [MergeQueue.ReviewTask], required: Set<ReviewPass>) in
            MergeQueue.missingReviews(branch: "feat/x", tasks: tasks, required: required)
        }
        // No task on its branch here: nothing to say, as the Board's Reviews station.
        XCTAssertEqual(missing([task("main", [.codeReview: run("main")])], [.codeReview]), [])
        XCTAssertEqual(missing([task(nil, [:])], [.codeReview]), [], "a detached HEAD is on no branch")
        // On its branch, none recorded there: missing; one recorded on an earlier branch of the same workspace doesn't count,
        // nor one recorded before Nirux kept the branch.
        XCTAssertEqual(missing([task("feat/x", [:])], [.codeReview]), ["Code review"])
        XCTAssertEqual(missing([task("feat/x", [.codeReview: run("feat/earlier")])], [.codeReview]), ["Code review"])
        XCTAssertEqual(missing([task("feat/x", [.codeReview: run(nil)])], [.codeReview]), ["Code review"])
        // Recorded on it: it counts, whichever task ran it, even one on another branch now.
        XCTAssertEqual(missing([task("feat/x", [:]), task("main", [.codeReview: run("feat/x")])], [.codeReview]), [])
        XCTAssertEqual(missing([task("feat/x", [.premortem: run("feat/x")])], [.premortem, .codeReview]), ["Code review"])
        XCTAssertEqual(missing([task("feat/x", [:])], [.premortem, .codeReview]), ["Code review", "Premortem"], "in the badges' order")
        XCTAssertEqual(missing([task("feat/x", [:])], []), [], "a space that asks for none")
    }

    @MainActor
    func testTheTasksAreTheSpacesWithTheBranchTheyAreOnAndTheirRuns() {
        let run = ReviewRun(head: "c0ffee", at: 10, branch: "feat/x")
        let task = WorkspaceState(title: "fix", cwd: "/tmp/widgets-fix")
        task.reviewRuns = [.codeReview: run]
        _ = task.updateGitContext(GitContext(branch: "feat/x", identity: GitIdentity(repositoryRoot: "/tmp/widgets-fix", head: "c0ffee")))
        let detached = WorkspaceState(title: "detached", cwd: "/tmp/widgets-old")
        _ = detached.updateGitContext(GitContext(branch: "HEAD", identity: GitIdentity(repositoryRoot: "/tmp/widgets-old", head: "1ead")))
        let closing = WorkspaceState(title: "gone", cwd: "/tmp/widgets-gone")
        closing.isClosing = true
        XCTAssertEqual(NiruxShellView.reviewTasks(of: [task, detached, closing]), [
            MergeQueue.ReviewTask(branch: "feat/x", runs: [.codeReview: run]),
            MergeQueue.ReviewTask(branch: nil, runs: [:]),
        ], "a detached HEAD is on no branch; one closing isn't a task")
    }

    func testUnreadChecksFilesOrComparisonAreSaidButDoNotLeaveThePullRequestOut() {
        var unread = candidate(1, head: a)
        unread.checks = nil
        unread.checksError = "HTTP 502"
        unread.details = nil
        unread.detailsError = "not read"
        unread.comparison = nil
        unread.compareError = "HTTP 502"
        let item = try? XCTUnwrap(MergeQueue.confirmation(reading([unread])).items.first)

        XCTAssertEqual(item?.checks, "checks unknown: HTTP 502")
        XCTAssertEqual(item?.notes, ["Nirux couldn’t tell whether it is behind main (HTTP 502)."])
        XCTAssertEqual(item?.warnings(in: .standard), ["Nirux couldn’t read the files it changes (not read): check .github/workflows/ yourself."])
        XCTAssertNil(item?.title)
    }

    // MARK: - The queue as a whole

    func testAFailedLastPostMergeRunAndOneStillRunningAreWarnedOf() {
        let runs = [
            MQ.run(3, head: c, status: "in_progress", conclusion: nil),
            MQ.run(2, head: b, conclusion: "failure", title: "Merge pull request #9"),
            MQ.run(1, head: a),
        ]
        let confirmation = MergeQueue.confirmation(reading([candidate(1, head: a)], baseRuns: runs))

        XCTAssertEqual(confirmation.warnings, [
            "The last nightly on main failed (bbbbbbb, “Merge pull request #9”): the base may already be broken."
        ])
        XCTAssertEqual(confirmation.waits, [
            "A nightly is running on main: the first merge waits for it, and the queue stops if it fails."
        ])
        XCTAssertTrue(confirmation.canStart, "a warning, not a refusal: a pull request may fix the nightly")
        let succeeded = MergeQueue.confirmation(reading([candidate(1, head: a)], baseRuns: [MQ.run(2, head: b), runs[1]]))
        XCTAssertEqual(succeeded.warnings, [], "only the last completed run counts")
    }

    func testStartIsRefusedOnAMergeQueueBaseALowRateLimitOrGitHubUnread() {
        let mergeQueue = MergeQueue.confirmation(reading([candidate(1, head: a)], baseMergeQueue: true))
        XCTAssertFalse(mergeQueue.canStart)
        XCTAssertEqual(mergeQueue.refusals.first?.hasPrefix("main requires GitHub’s merge queue"), true)

        let limited = MergeQueue.confirmation(reading([candidate(1, head: a)], remaining: 499))
        XCTAssertFalse(limited.canStart)
        XCTAssertEqual(limited.refusals.count, 1)
        XCTAssertTrue(limited.refusals[0].hasPrefix("Only 499 GitHub requests are left"), limited.refusals[0])
        XCTAssertTrue(MergeQueue.confirmation(reading([candidate(1, head: a)], remaining: 500)).canStart)

        var signedOut = reading([candidate(1, head: a)])
        signedOut.setupError = MergeQueueController.setupMessage(.notSignedIn("not logged in"))
        let refused = MergeQueue.confirmation(signedOut)
        XCTAssertFalse(refused.canStart)
        XCTAssertEqual(refused.refusals, [
            "gh isn’t signed in to github.com (not logged in): run gh auth login in a terminal, then Start again."
        ])
        XCTAssertEqual(refused.items, [])
        XCTAssertEqual(refused.excluded, [], "nothing is judged on answers never read")
    }

    // MARK: - Order and plan

    func testOnlyTheUserReordersAndTheEndsStayPut() {
        var confirmation = MergeQueue.confirmation(reading([candidate(1, head: a), candidate(2, head: b), candidate(3, head: c)]))

        confirmation.move(2, by: -1)
        XCTAssertEqual(confirmation.entries.map(\.number), [1, 3, 2])
        confirmation.move(0, by: -1)
        confirmation.move(2, by: 1)
        XCTAssertEqual(confirmation.entries.map(\.number), [1, 3, 2], "nothing moves past an end")
        confirmation.move(0, by: 1)
        XCTAssertEqual(confirmation.entries.map(\.number), [3, 1, 2])
        XCTAssertEqual(confirmation.entries.map(\.head), [c, a, b], "each keeps its confirmed head")
    }

    func testThePlanSaysHowManyNightliesTheQueuePublishes() {
        let confirmation = MergeQueue.confirmation(reading([candidate(1, head: a), candidate(2, head: b)]))
        XCTAssertEqual(confirmation.summary, "This queue publishes 2 nightlies: nightly.yml runs after each of its 2 merges.")
        XCTAssertEqual(confirmation.plan, [
            "In this order, for each pull request:",
            "• If its branch is behind main, merge main into it on GitHub (never a rebase or a force push), at most 2 times.",
            "• Wait for the required checks on its head: test (up to 30 minutes). A failed one is rerun once; a second "
                + "failure stops the queue. One that ran only as “<name> (selected)” gets the label full-test, which asks for "
                + "its full run.",
            "• Merge it with a merge commit, pinned to the head shown here, or to the queue’s own updates of it "
                + "(gh pr merge --merge --match-head-commit).",
            "• Wait for nightly.yml on main (up to 30 minutes), then go on to the next one.",
            "It stops at the first problem. Stop is in the board and in the status bar; a call already sent to GitHub "
                + "finishes.",
        ])

        let dryRun = MergeQueue.confirmation(reading([candidate(1, head: a)], isDryRun: true))
        XCTAssertEqual(dryRun.summary, "A real queue would publish 1 nightly, one after each merge. This dry run publishes none.")

        let noWorkflow = MergeQueue.confirmation(reading(
            [candidate(1, head: a)], settings: MQ.settings(postMergeWorkflow: nil, mergeMethod: .squash)
        ))
        XCTAssertTrue(noWorkflow.plan.contains("• Go on to the next one right away: no post-merge workflow."))
        XCTAssertEqual(noWorkflow.summary, "This queue makes 1 merge into main, one right after the other.")
        XCTAssertTrue(noWorkflow.plan[3].hasPrefix("• Squash and merge it"))

        let deploy = MergeQueue.confirmation(reading(
            [candidate(1, head: a), candidate(2, head: b)], settings: MQ.settings(postMergeWorkflow: "deploy.yml")
        ))
        XCTAssertEqual(deploy.summary, "This queue runs deploy.yml 2 times: after each of its 2 merges.",
                      "only a nightly is said to publish")
    }

    func testTheRefusalNamesWhenEveryShortPoolHasReset() {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        var limited = reading([candidate(1, head: a)])
        limited.rateLimit = MergeQueue.RateLimit(
            coreRemaining: 100, coreReset: now.addingTimeInterval(600),
            graphQLRemaining: 400, graphQLReset: now.addingTimeInterval(3_000)
        )
        let refusal = MergeQueue.confirmation(limited, now: now).refusals[0]
        XCTAssertTrue(refusal.contains("until \(ProjectBoard.clockTime(now.addingTimeInterval(3_000), now: now)) "), refusal)

        limited.rateLimit = MergeQueue.RateLimit(
            coreRemaining: 100, coreReset: now.addingTimeInterval(2 * 86_400),
            graphQLRemaining: 5000, graphQLReset: now.addingTimeInterval(60)
        )
        let later = MergeQueue.confirmation(limited, now: now).refusals[0]
        let day = ProjectBoard.clockTime(now.addingTimeInterval(2 * 86_400), now: now)
        XCTAssertTrue(day.contains(" "), "another day names it: \(day)")
        XCTAssertTrue(later.contains("until \(day) "), later)
    }

    func testOneRequestLeftReadsInTheSingular() {
        let limited = MergeQueue.confirmation(reading([candidate(1, head: a)], remaining: 1))
        XCTAssertTrue(limited.refusals[0].hasPrefix("Only 1 GitHub request is left until"), limited.refusals[0])
    }
}
