import XCTest
@testable import Nirux

/// The Train cadence against a GitHub that answers its calls as the probe
/// on a throwaway base saw it (#779–#784): no branch update, one merge,
/// each pull request reads merged by itself. git's side is scripted here;
/// MergeQueueComposerTests runs the real one.
final class MergeQueueTrainTests: XCTestCase {
    private let a = MQ.sha("a")
    private let b = MQ.sha("b")
    private let c = MQ.sha("c")
    private let d = MQ.sha("d")
    private let e = MQ.sha("e")
    private let branch = "nirux-train/queue"

    private func world() -> MQ.World {
        var world = MQ.World()
        world.pullRequests[12] = MQ.pullRequest(12, head: a)
        world.pullRequests[14] = MQ.pullRequest(14, head: b)
        world.pullRequests[16] = MQ.pullRequest(16, head: c)
        world.pullRequests[18] = MQ.pullRequest(18, head: d)
        world.defaultChecks = MQ.checks(MQ.checkRun(id: 1))
        return world
    }

    private func queue(_ numbers: [Int] = [12, 14], triagesFlakes: Bool = false) -> MQ.Harness {
        let heads = [12: a, 14: b, 16: c, 18: d]
        var queue = MQ.Harness(entries: [], cadence: .train)
        queue.engine = MergeQueue.Engine(settings: MQ.settings(), entries: numbers.map { MQ.entry($0, head: heads[$0] ?? a) },
                                         cadence: .train, triagesFlakes: triagesFlakes)
        queue.start()
        return queue
    }

    func testATrainLandsTheBatchInOneMergeAndEachPullRequestReadsMerged() throws {
        var github = TrainGitHub(world: world())
        var queue = queue()
        queue.drive(&github)

        XCTAssertEqual(queue.phase, .finished)
        let head = TrainGitHub.commit(2)
        XCTAssertEqual(queue.mutations.map(MergeQueue.Engine.describe), [
            "push of the new branch \(branch) at \(MergeQueue.Engine.short(head))",
            "pull request of \(branch) into main",
            "merge of #900 at \(MergeQueue.Engine.short(head))",
            "deletion of branch \(branch)",
        ])
        XCTAssertNil(github.world.branches[branch], "the train's branch goes once it landed")
        XCTAssertEqual(github.requests, [MergeQueue.CompositionRequest(
            base: MQ.sha("0"),
            riders: [.init(number: 12, head: a, message: "Merge pull request #12 from acme/feat/12"),
                     .init(number: 14, head: b, message: "Merge pull request #14 from acme/feat/14")],
            waited: 0, open: [12: a, 14: b, 16: c, 18: d], identity: github.world.viewer
        )], "git composes from the base's tip, every open head and gh's account")
        guard case .openPullRequest(_, _, let title, let body) = queue.mutations[1] else { return XCTFail("no pull request opened") }
        XCTAssertEqual(title, "Merge train: #12, #14")
        XCTAssertTrue(body.contains("- #14 at \(b)"))
        let train = try XCTUnwrap(queue.engine.train)
        XCTAssertEqual(train.parts, [.init(number: 12, commit: TrainGitHub.commit(1)), .init(number: 14, commit: head)])
        XCTAssertEqual(train.tree, "\(a)+\(b)")
        XCTAssertEqual(train.mergeCommit, github.world.mainTip)
        XCTAssertEqual(queue.engine.entries.map(\.step), [.done, .done])
        XCTAssertEqual(queue.engine.entries.map(\.mergeCommit), [TrainGitHub.commit(1), head])
        XCTAssertEqual(queue.notes.filter { $0.message.contains("succeeded") }.map(\.message), ["The nightly of train #900 succeeded"])
        XCTAssertTrue(queue.notes.contains { $0.number == 900 && $0.step == "train" && $0.message == "#12, #14 read merged" })
    }

    func testATrainStopsLoudlyWhenAPullRequestDoesNotReadMergedOnceItLands() throws {
        var github = TrainGitHub(world: world())
        github.marksMerged = false
        var queue = queue()
        queue.drive(&github)

        let reason = try XCTUnwrap(queue.stopReason)
        XCTAssertEqual(reason.kind, .merge)
        XCTAssertTrue(reason.message.contains("GitHub still shows #12, #14 open 3 minutes later"), reason.message)
        XCTAssertEqual(github.world.pullRequests[900]?.state, .merged)
        XCTAssertEqual(queue.engine.entries.map(\.step), [.stopped(reason), .stopped(reason)])
    }

    func testATrainOnlyTakesPullRequestsWhoseChecksAreGreen() throws {
        var world = world()
        world.checks[b] = MQ.checks(MQ.checkRun(id: 2, conclusion: "FAILURE"))
        var github = TrainGitHub(world: world)
        var queue = queue()
        queue.drive(&github)

        let reason = try XCTUnwrap(queue.stopReason)
        XCTAssertEqual(reason.kind, .checks)
        XCTAssertTrue(reason.message.hasPrefix("Tests / test failed on #14 at bbbbbbb"), reason.message)
        XCTAssertEqual(queue.mutations, [])
        XCTAssertEqual(queue.engine.entries.map(\.step), [.waiting, .stopped(reason)])
    }

    /// Its required checks aren't awaited: the train runs them on its code.
    func testATrainTakesAPullRequestWhoseRequiredChecksDidntRunOrStillRun() {
        var world = world()
        world.checks[a] = MQ.checks(MQ.checkRun(id: 2, name: "test (selected)"))
        world.checks[b] = MQ.checks(MQ.checkRun(id: 3, status: "IN_PROGRESS", conclusion: nil))
        var github = TrainGitHub(world: world)
        var queue = queue()
        queue.drive(&github)

        XCTAssertEqual(queue.phase, .finished)
        XCTAssertEqual(queue.engine.entries.map(\.step), [.done, .done])
    }

    func testAPullRequestThatConflictsLeavesTheTrainWhichLandsTheOthers() throws {
        var github = TrainGitHub(world: world())
        github.conflicts = [b]
        var queue = queue()
        queue.drive(&github)

        let reason = try XCTUnwrap(queue.stopReason)
        XCTAssertEqual(reason.kind, .conflict)
        XCTAssertEqual(reason.message, "#14 conflicts with main in Sources/App.swift. It left the train. Train #900 landed #12.")
        guard case .openPullRequest(_, _, let title, _) = queue.mutations[1] else { return XCTFail("no pull request opened") }
        XCTAssertEqual(title, "Merge train: #12")
        XCTAssertEqual(queue.engine.entries.map(\.step), [.done, .stopped(reason)])
        XCTAssertEqual(github.world.pullRequests[12]?.state, .merged)
        let saved = MergeQueue.SavedQueue(engine: queue.engine, dryRun: false, savedAt: Date())
        XCTAssertEqual(MergeQueue.Conflict(saved: saved, repository: MQ.widgets, dryRun: false)?.number, 14, "Ask Agent to Resolve")
        XCTAssertNil(saved.waited, "a conflict with main is its agent's to resolve: nothing to wait for")
        XCTAssertNil(github.world.branches[branch], "deleted once the train landed")

        // git says what conflicts, not GitHub's mergeable.
        var world = world()
        world.pullRequests[12] = MQ.pullRequest(12, head: a, mergeable: "CONFLICTING")
        var merging = TrainGitHub(world: world)
        var second = self.queue()
        second.drive(&merging)
        XCTAssertEqual(second.phase, .finished, String(describing: second.stopReason))

        var both = TrainGitHub(world: self.world())
        both.conflicts = [a, b]
        var none = self.queue()
        none.drive(&both)
        XCTAssertEqual(none.stopReason?.message, "#12 conflicts with main in Sources/App.swift. It left the train. #14 left the train too.")
        XCTAssertEqual(none.mutations, [], "nothing to publish: GitHub saw no call")
    }

    func testAConflictWithARiderIsNamedWaitsForTheNextTrainAndRidesAgainIfThatRiderDoesNotLand() throws {
        var github = TrainGitHub(world: world())
        github.clashes = [b: a]
        var queue = queue()
        queue.drive(&github)
        let reason = try XCTUnwrap(queue.stopReason)
        XCTAssertEqual(reason.kind, .conflict)
        XCTAssertEqual(reason.message, "#14 conflicts with #12, merged in this train in Sources/App.swift: it merges on main alone. "
            + "It left the train. Train #900 landed #12.")
        XCTAssertEqual(queue.engine.waited, [14])
        XCTAssertEqual(MergeQueue.SavedQueue(engine: queue.engine, dryRun: false, savedAt: Date()).waited, [14], "kept for the next Start")

        // #12 fails its checks and leaves: #14 conflicted with nothing that landed.
        var red = TrainGitHub(world: world())
        red.clashes = [b: a]
        red.failing = [a]
        var second = self.queue()
        second.drive(&red)
        XCTAssertEqual(second.stopReason?.message, "Required check Tests / test failed on train #900 at 0000001. It left the train. "
            + "Train #901 landed #14.")
        XCTAssertEqual(second.engine.entries.map(\.step.isActive), [false, false])
        XCTAssertEqual(red.world.pullRequests[14]?.state, .merged)
    }

    /// The pull requests a train left for a conflict with its riders come
    /// first in the next one they are queued for, this Start's or a later one's.
    func testAPullRequestThatWaitedComesFirstInTheNextTrain() throws {
        var github = TrainGitHub(world: world())
        github.clashes = [a: b]
        var queue = MQ.Harness(entries: [], cadence: .train)
        queue.engine = MergeQueue.Engine(settings: MQ.settings(), entries: [MQ.entry(12, head: a), MQ.entry(14, head: b), MQ.entry(16, head: c)],
                                         cadence: .train, waited: [99, 16, 14])
        queue.start()
        queue.drive(&github)
        let request = try XCTUnwrap(github.requests.first)
        XCTAssertEqual(request.riders.map(\.number), [16, 14, 12])
        XCTAssertEqual(request.waited, 2)
        XCTAssertEqual(queue.stopReason?.message, "#12 conflicts with #14, merged in this train in Sources/App.swift: it merges on main "
            + "alone. It left the train. Train #900 landed #16, #14.")
        XCTAssertEqual(queue.engine.waited, [16, 14, 12], "#99 is no longer open; #12 waits from now")
    }

    func testAPullRequestThatHoldsAnotherRidesOnlyWithIt() throws {
        var world = world()
        world.pullRequests[20] = MQ.pullRequest(20, head: MQ.sha("e"), isDraft: true)
        var github = TrainGitHub(world: world)
        github.holds = [b: MQ.sha("e")]
        var queue = queue()
        queue.drive(&github)
        let reason = try XCTUnwrap(queue.stopReason)
        XCTAssertEqual(reason.kind, .dependency)
        XCTAssertEqual(reason.message, "#14 holds the head of #20, which isn’t in this train: landing it would land #20 unchecked. "
            + "It rides with #20, or once #20 landed. It left the train. Train #900 landed #12.")
        XCTAssertEqual(github.world.pullRequests[20]?.state, .open)
        let saved = MergeQueue.SavedQueue(engine: queue.engine, dryRun: false, savedAt: Date())
        XCTAssertNil(MergeQueue.Conflict(saved: saved, repository: MQ.widgets, dryRun: false), "nothing for its agent to resolve")

        // Both queued: the one that is held merges first, whatever the confirmed order, and the train says so.
        var stacked = TrainGitHub(world: self.world())
        stacked.holds = [a: b]
        var second = self.queue()
        second.drive(&stacked)
        XCTAssertEqual(second.phase, .finished, String(describing: second.stopReason))
        guard case .openPullRequest(_, _, let title, let body)? = second.mutations.dropFirst().first else { return XCTFail("no pull request opened") }
        XCTAssertEqual(title, "Merge train: #14, #12")
        XCTAssertTrue(body.contains("- #14 at \(b)\n- #12 at \(a)"), body)
    }

    /// A rider's head, a merge the train made, or its tip under another number than its own pull request's.
    func testAnOpenPullRequestAtACommitOfTheTrainStopsItBeforeTheMerge() throws {
        for commit in [a, TrainGitHub.commit(1), TrainGitHub.commit(2)] {
            var github = TrainGitHub(world: world())
            github.opensAfterOpen = [20: commit]
            var queue = queue()
            queue.drive(&github)
            let reason = try XCTUnwrap(queue.stopReason)
            XCTAssertEqual(reason.kind, .train)
            XCTAssertTrue(reason.message.hasPrefix("#20 is open at a commit train #900 holds, and it isn’t one of its pull requests: "
                + "landing the train would mark #20 merged unchecked."), reason.message)
            XCTAssertEqual(queue.mutations.suffix(2), [.closePullRequest(number: 900), .deleteBranch(name: branch)])
            XCTAssertFalse(queue.mutations.contains { if case .merge = $0 { true } else { false } }, "no merge of the train")
            XCTAssertEqual(github.world.pullRequests[20]?.state, .open)
            XCTAssertEqual(github.world.pullRequests[12]?.state, .open)
        }
    }

    func testTheBaseMustHoldTheFilesTheTrainsChecksRanOn() throws {
        var github = TrainGitHub(world: world())
        github.landsOtherFiles = true
        var queue = queue()
        queue.drive(&github)
        let reason = try XCTUnwrap(queue.stopReason)
        XCTAssertEqual(reason.kind, .merge)
        XCTAssertTrue(reason.message.hasPrefix("train #900 landed as 0000003, whose files aren’t those its checks ran on"), reason.message)
        XCTAssertEqual(queue.engine.entries.map(\.step), [.done, .done], "their heads are in main all the same")
    }

    func testNoTrainIsComposedFromAListOfOpenPullRequestsThatMissesARiderOrWhenGitFails() throws {
        var world = world()
        world.openHeads = [12: a]
        var partial = TrainGitHub(world: world)
        var first = queue()
        first.drive(&partial)
        XCTAssertEqual(first.stopReason?.kind, .github)
        XCTAssertTrue(first.stopReason?.message.hasPrefix("GitHub’s list of open pull requests doesn’t show #14 at bbbbbbb") == true,
                      first.stopReason?.message ?? "")
        XCTAssertEqual(partial.requests, [])

        var failing = TrainGitHub(world: self.world())
        failing.gitFailure = "git couldn’t write the merge of #12: no space left on device."
        var second = queue()
        second.drive(&failing)
        XCTAssertEqual(second.stopReason?.kind, .train)
        XCTAssertEqual(second.stopReason?.message, "Nirux couldn’t compose the train: git couldn’t write the merge of #12: no space left on device. "
            + "Nothing was published.")
        XCTAssertEqual(second.mutations, [])
        XCTAssertEqual(second.engine.entries.map(\.step.isActive), [false, false])
    }

    func testAStopTheTrainFindsClosesItsPullRequestAndAStopOfTheUserDoesNot() throws {
        var world = world()
        world.checks[TrainGitHub.commit(1)] = MQ.checks(MQ.checkRun(id: 9, conclusion: "FAILURE"))
        var red = TrainGitHub(world: world)
        var first = queue([12])
        first.drive(&red)
        let reason = try XCTUnwrap(first.stopReason)
        XCTAssertEqual(reason.kind, .checks)
        XCTAssertTrue(reason.message.hasSuffix("failed on train #900 at 0000001. Nirux closed train #900. Nirux deleted the train’s branch \(branch)."), reason.message)
        XCTAssertEqual(first.mutations.suffix(2), [.closePullRequest(number: 900), .deleteBranch(name: branch)])
        XCTAssertEqual(red.world.pullRequests[900]?.state, .closed)

        var refusing = TrainGitHub(world: world)
        refusing.refusesClose = true
        var second = queue([12])
        second.drive(&refusing)
        XCTAssertTrue(second.stopReason?.message.hasSuffix("Nirux couldn’t close train #900: HTTP 403: Resource not accessible. "
            + "Train #900 stays open on GitHub: close it rather than merge it.") == true, second.stopReason?.message ?? "")

        var waiting = TrainGitHub(world: self.world())
        var third = queue()
        third.run(&waiting) { $0.pendingReads?.contains(.checks(TrainGitHub.commit(2))) == true }
        third.send(.stop)
        XCTAssertEqual(third.stopReason?.message, "Stopped by the user. Train #900 stays open on GitHub: close it rather than merge it.")
        XCTAssertFalse(third.mutations.contains(.closePullRequest(number: 900)))
    }

    /// A busy agent holds the train 10 minutes at most: then its rider
    /// leaves the train, which lands the others; the queue stops on it after.
    func testABusyAgentsRiderLeavesTheTrainAfterTenMinutes() throws {
        var world = world()
        world.locals["feat/14"] = MergeQueue.LocalState(busyAgents: ["claude working in “api”"])
        var github = TrainGitHub(world: world)
        var queue = queue()
        let start = queue.now
        queue.drive(&github)

        let reason = try XCTUnwrap(queue.stopReason)
        XCTAssertEqual(reason.kind, .agentBusy)
        XCTAssertTrue(reason.message.hasPrefix("An agent of #14 is still busy after 10 minutes: claude working in “api”. It left the train."),
                      reason.message)
        XCTAssertTrue(queue.notes.contains { $0.message.hasPrefix("#14 left the train") })
        XCTAssertGreaterThanOrEqual(queue.now - start, MergeQueue.Limits.agentWait)
        XCTAssertEqual(queue.notes.filter { $0.message.hasPrefix("Waiting up to 10 minutes") }.count, 1)
        XCTAssertFalse(queue.mutations.isEmpty, "the others went on")
    }

    /// Busy riders leave the train each with its own agents named.
    func testEachBusyRiderLeavesTheTrainWithItsOwnAgents() {
        var world = world()
        world.locals["feat/12"] = MergeQueue.LocalState(busyAgents: ["claude working in “web”"])
        world.locals["feat/14"] = MergeQueue.LocalState(busyAgents: ["codex working in “api”"])
        var github = TrainGitHub(world: world)
        var queue = queue()
        queue.drive(&github)
        let left = queue.notes.map(\.message).filter { $0.contains(" left the train: ") }
        XCTAssertEqual(left, [
            "#12 left the train: An agent of #12 is still busy after 10 minutes: claude working in “web”.",
            "#14 left the train: An agent of #14 is still busy after 10 minutes: codex working in “api”."
        ])
    }

    func testAPushAfterTheLastCheckStopsOnThatPullRequestOnceTheTrainLands() throws {
        var github = TrainGitHub(world: world())
        github.pushesAfterLanding = [14: c]
        var queue = queue()
        queue.drive(&github)

        let reason = try XCTUnwrap(queue.stopReason)
        XCTAssertEqual(reason.kind, .changed)
        XCTAssertEqual(reason.message, "#14 moved to ccccccc after train #900’s last check: the train landed bbbbbbb, and #14 stays "
            + "open with the commits after it. Train #900 landed #12, #14.")
        XCTAssertEqual(queue.engine.entries.map(\.step), [.done, .stopped(reason)])
        XCTAssertTrue(queue.notes.contains { $0.message == "#12 read merged" })
        XCTAssertTrue(queue.notes.contains { $0.message == "The nightly of train #900 succeeded" }, "the landed train's run is still read")
    }

    func testAStopWhileGitComposesLeavesNothingOnGitHub() throws {
        var github = TrainGitHub(world: world())
        var queue = queue()
        queue.run(&github) { $0.pendingReads?.contains { if case .composition = $0 { true } else { false } } == true }
        XCTAssertEqual(queue.engine.statusText, "composing a train of #12, #14")
        queue.send(.stop)
        let reason = try XCTUnwrap(queue.stopReason)
        XCTAssertEqual(reason.message, "Stopped by the user.")
        XCTAssertEqual(queue.mutations, [])
        XCTAssertEqual(queue.engine.entries.map(\.step), [.stopped(reason), .stopped(reason)])
    }

    func testAStopWhileTheTrainOpensWaitsForItOrNamesItsBranch() throws {
        var late = TrainGitHub(world: world())
        late.hidesTrainOnce = true
        var first = queue()
        first.run(&late) { if case .openPullRequest? = $0.pendingMutation { true } else { false } }
        first.send(.stop)
        first.mutated(late.apply(try XCTUnwrap(first.pendingMutation)))
        first.drive(&late)
        let named = try XCTUnwrap(first.stopReason?.message)
        XCTAssertTrue(named.hasPrefix("Stopped by the user.") && named.hasSuffix("Train #900 stays open on GitHub: close it rather than merge it."),
                      named)

        let maybe = "A pull request of the train may be open from \(branch): close it rather than merge it."
        var reading = TrainGitHub(world: world())
        var second = queue()
        second.run(&reading) { $0.pendingReads?.contains(.pullRequests(head: self.branch)) == true }
        second.send(.stop)
        let stopped = try XCTUnwrap(second.stopReason?.message)
        XCTAssertTrue(stopped.hasPrefix("Stopped by the user.") && stopped.hasSuffix(maybe), stopped)

        var refusing = TrainGitHub(world: world())
        var third = queue()
        third.run(&refusing) { if case .openPullRequest? = $0.pendingMutation { true } else { false } }
        third.send(.stop)
        third.mutated(refusing.apply(try XCTUnwrap(third.pendingMutation)))
        third.fail(.refused("HTTP 502: Bad Gateway"))
        XCTAssertEqual(third.stopReason?.kind, .user)
        XCTAssertTrue(third.stopReason?.message.hasSuffix(maybe) == true, third.stopReason?.message ?? "")
    }

    func testAConflictThatLeftTheTrainIsWhatTheQueueStopsOnAfterALandingWithALatePush() throws {
        let d = MQ.sha("d")
        var world = world()
        world.pullRequests[16] = MQ.pullRequest(16, head: c)
        var github = TrainGitHub(world: world)
        github.conflicts = [c]
        github.pushesAfterLanding = [14: d]
        var queue = MQ.Harness(entries: [], cadence: .train)
        queue.engine = MergeQueue.Engine(settings: MQ.settings(), entries: [MQ.entry(12, head: a), MQ.entry(14, head: b), MQ.entry(16, head: c)],
                                         cadence: .train)
        queue.start()
        queue.drive(&github)
        let reason = try XCTUnwrap(queue.stopReason)
        XCTAssertEqual(reason.message, "#16 conflicts with main in Sources/App.swift. It left the train. Train #900 landed #12, #14.")
        let saved = MergeQueue.SavedQueue(engine: queue.engine, dryRun: false, savedAt: Date())
        XCTAssertEqual(MergeQueue.Conflict(saved: saved, repository: MQ.widgets, dryRun: false)?.number, 16)
        guard case .stopped(let moved) = queue.engine.entries[1].step else { return XCTFail("#14 isn't stopped") }
        XCTAssertEqual(moved.kind, .changed)
    }

    func testAStopWhileTheTrainIsPushedDeletesTheBranchItCreatedOrSaysItWasSent() throws {
        let isPush = { (queue: MQ.Harness) in if case .publishTrain? = queue.pendingMutation { true } else { false } }
        let push = "push of the new branch \(branch) at 0000002"
        var sent = TrainGitHub(world: world())
        var first = queue()
        first.run(&sent, until: isPush)
        first.send(.stop)
        XCTAssertEqual(first.phase, .stopping, "the push is awaited")
        first.mutated(sent.apply(try XCTUnwrap(first.pendingMutation)))
        XCTAssertEqual(first.pendingMutation, .deleteBranch(name: branch))
        first.mutated(sent.apply(try XCTUnwrap(first.pendingMutation)))
        XCTAssertEqual(first.stopReason?.message, "Stopped by the user. The \(push), already sent, answered: done. Nirux deleted the "
            + "train’s branch \(branch).")
        XCTAssertNil(sent.world.branches[branch])
        XCTAssertEqual(first.engine.entries.map(\.step.isActive), [false, false])

        // No clear answer: nothing says the branch is this queue's, so it deletes none.
        var unclear = TrainGitHub(world: world())
        var second = queue()
        second.run(&unclear, until: isPush)
        second.send(.stop)
        second.mutated(.uncertain("git timed out"))
        XCTAssertEqual(second.stopReason?.message, "Stopped by the user. The \(push), already sent, answered: no clear answer: git timed "
            + "out. \(branch) may be on GitHub: Nirux deletes only a branch it saw created.")
        XCTAssertEqual(second.mutations.count, 1)

        // A Stop while the branch is looked for.
        var looking = TrainGitHub(world: world())
        var third = queue()
        third.run(&looking, until: isPush)
        third.mutated(.uncertain("git timed out"))
        XCTAssertEqual(third.pendingReads, [.branch(branch)])
        third.send(.stop)
        XCTAssertEqual(third.stopReason?.message, "Stopped by the user. The \(push) was sent and GitHub didn’t show its effect yet: "
            + "check it on GitHub.")
    }

    /// Only a push that git reports as a new branch makes it the train's:
    /// one already there is never opened, moved or deleted.
    func testABranchTheQueueDidNotCreateIsLeftAsItIs() throws {
        var taken = TrainGitHub(world: world())
        taken.world.branches[branch] = c
        var first = queue()
        first.drive(&taken)
        XCTAssertEqual(first.stopReason?.kind, .train)
        XCTAssertEqual(first.stopReason?.message, "git didn’t create the train’s branch \(branch): \(branch) is already there, at "
            + "another commit.")
        XCTAssertEqual(first.mutations.count, 1, "no pull request opened from it, no deletion")
        XCTAssertEqual(taken.world.branches[branch], c)

        // The push's answer is lost: wherever the branch then is, nothing says who created it.
        let answer = "its push at 0000002 answered: no clear answer: git timed out"
        let isPush = { (queue: MQ.Harness) in if case .publishTrain? = queue.pendingMutation { true } else { false } }
        var foreign = TrainGitHub(world: world())
        var second = queue()
        second.run(&foreign, until: isPush)
        foreign.world.branches[branch] = c
        second.mutated(.uncertain("git timed out"))
        second.drive(&foreign)
        XCTAssertEqual(second.stopReason?.message, "The train’s branch \(branch) is at ccccccc, which this queue didn’t push (\(answer)). "
            + "It is left as it is.")
        XCTAssertEqual(foreign.world.branches[branch], c)
        XCTAssertEqual(second.mutations.count, 1)

        // At the train's commit: this push, or a branch already there that git would have answered "=" for.
        for isOwn in [true, false] {
            var same = TrainGitHub(world: world())
            var third = queue()
            third.run(&same, until: isPush)
            if isOwn {
                _ = same.apply(try XCTUnwrap(third.pendingMutation))
            } else {
                same.world.branches[branch] = TrainGitHub.commit(2)
            }
            third.mutated(.uncertain("git timed out"))
            third.drive(&same)
            XCTAssertEqual(third.stopReason?.kind, .train)
            XCTAssertEqual(third.stopReason?.message, "The train’s branch \(branch) is on GitHub at that commit, but \(answer). Nothing "
                + "says this queue created it, so it is left as it is: delete it if nothing else uses it.")
            XCTAssertEqual(third.mutations.count, 1, "no pull request opened from it, no merge, no deletion")
            XCTAssertNil(same.world.pullRequests[900])
            XCTAssertEqual(same.world.branches[branch], TrainGitHub.commit(2))
        }

        var never = TrainGitHub(world: world())
        var fourth = queue()
        fourth.run(&never, until: isPush)
        fourth.mutated(.uncertain("git timed out"))
        fourth.drive(&never)
        XCTAssertEqual(fourth.stopReason?.message, "GitHub doesn’t show the train’s branch \(branch): \(answer). If it appears there, "
            + "nothing uses it: delete it.")
    }

    func testAStopAfterGitHubRefusedToOpenTheTrainDeletesItsBranchAtOnce() throws {
        var github = TrainGitHub(world: world())
        var queue = queue()
        queue.run(&github) { if case .openPullRequest? = $0.pendingMutation { true } else { false } }
        queue.send(.stop)
        queue.mutated(.refused(status: 422, message: "Validation Failed"))
        XCTAssertEqual(queue.pendingMutation, .deleteBranch(name: branch), "no minute spent looking for a pull request")
        queue.mutated(github.apply(try XCTUnwrap(queue.pendingMutation)))
        let message = try XCTUnwrap(queue.stopReason?.message)
        XCTAssertTrue(message.hasSuffix("answered: HTTP 422: Validation Failed. Nirux deleted the train’s branch \(branch)."), message)
        XCTAssertFalse(message.contains("may be open"))
    }

    func testAPushSentIsNamedOnAStopOrAQuit() throws {
        var github = TrainGitHub(world: world())
        var queue = queue()
        queue.run(&github) { if case .publishTrain? = $0.pendingMutation { true } else { false } }
        let saved = MergeQueue.SavedQueue(engine: queue.engine, dryRun: false, savedAt: Date()).interrupted()
        XCTAssertTrue(saved.stopReason?.message.hasSuffix("Its push of the new branch \(branch) at 0000002 was sent but not answered: "
            + "check it on GitHub.") == true, saved.stopReason?.message ?? "")
        queue.mutated(.uncertain("git timed out"))
        queue.fail(.refused("HTTP 500"))
        XCTAssertTrue(queue.stopReason?.message.contains("The push of the new branch \(branch) at 0000002 was sent and GitHub didn’t "
            + "show its effect yet: check it on GitHub.") == true, queue.stopReason?.message ?? "")
    }

    func testATrainLandsOnlyOnTheTipItWasTestedOnWithEveryHeadAsConfirmed() throws {
        var moved = TrainGitHub(world: world())
        moved.world.behind[TrainGitHub.commit(2)] = 1
        var first = queue()
        first.drive(&moved)
        XCTAssertEqual(first.stopReason?.kind, .train)
        XCTAssertTrue(first.stopReason?.message.hasSuffix(" Nirux closed train #900. Nirux deleted the train’s branch \(branch).") == true, first.stopReason?.message ?? "")
        XCTAssertEqual(first.mutations.suffix(2), [.closePullRequest(number: 900), .deleteBranch(name: branch)], "no merge of the train")

        var pushed = TrainGitHub(world: world())
        pushed.pushesAfterOpen = [14: c]
        // The train's run still going: the push stops it all the same.
        pushed.world.checks[TrainGitHub.commit(2)] = MQ.checks(MQ.checkRun(id: 9, status: "IN_PROGRESS", conclusion: nil))
        var second = queue()
        second.drive(&pushed)
        let reason = try XCTUnwrap(second.stopReason)
        XCTAssertEqual(reason.kind, .changed)
        XCTAssertTrue(reason.message.hasPrefix("#14 changed since you confirmed it"), reason.message)
        XCTAssertEqual(second.mutations.suffix(2), [.closePullRequest(number: 900), .deleteBranch(name: branch)], "no merge of the train")
        XCTAssertEqual(second.engine.entries.map(\.step), [.waiting, .stopped(reason)])
        XCTAssertFalse(second.notes.contains { $0.message.hasPrefix("Merging") }, "seen while the train's checks ran")
    }

    func testATrainWaitsAMomentForItsNewPullRequestToShow() {
        var github = TrainGitHub(world: world())
        github.hidesTrainOnce = true
        var queue = queue()
        queue.drive(&github)
        XCTAssertEqual(queue.phase, .finished)
        XCTAssertFalse(github.hidesTrainOnce, "the first read missed it")
    }

    func testAnotherWriterOnTheTrainsBranchStopsIt() throws {
        var pushed = TrainGitHub(world: world())
        pushed.pushToTrainAfterOpen = c
        var second = queue()
        second.drive(&pushed)
        XCTAssertEqual(second.stopReason?.kind, .changed)
        XCTAssertTrue(second.stopReason?.message.hasPrefix("Someone pushed to train #900") == true, second.stopReason?.message ?? "")
        XCTAssertEqual(second.mutations.last, .closePullRequest(number: 900), "no merge of the train, nor a deletion of a branch someone pushed to")
    }

    func testAStopWhileClosingTheTrainKeepsItsReasonAndATrainMergedOutsideAtAnotherHeadIsLeftAlone() throws {
        var world = world()
        world.checks[TrainGitHub.commit(1)] = MQ.checks(MQ.checkRun(id: 9, conclusion: "FAILURE"))
        var red = TrainGitHub(world: world)
        var queue = queue([12])
        queue.run(&red) { $0.pendingMutation == .closePullRequest(number: 900) }
        XCTAssertTrue(queue.engine.statusText.hasPrefix("closing train #900: Required check Tests / test failed"),
                      queue.engine.statusText)
        let saved = MergeQueue.SavedQueue(engine: queue.engine, dryRun: false, savedAt: Date()).interrupted()
        XCTAssertTrue(saved.stopReason?.message.hasPrefix("Interrupted while closing train #900: Required check") == true)
        queue.send(.stop)
        queue.mutated(red.apply(.closePullRequest(number: 900)))
        queue.mutated(red.apply(try XCTUnwrap(queue.pendingMutation)))
        let reason = try XCTUnwrap(queue.stopReason)
        XCTAssertEqual(reason.kind, .checks)
        XCTAssertTrue(reason.message.hasSuffix("Nirux closed train #900. Nirux deleted the train’s branch \(branch)."), reason.message)

        var outside = TrainGitHub(world: self.world())
        var second = self.queue()
        second.run(&outside) { $0.pendingReads?.contains(.checks(TrainGitHub.commit(2))) == true }
        outside.world.pullRequests[900] = MQ.pullRequest(900, head: c, branch: branch, state: .merged, mergeCommit: TrainGitHub.commit(9))
        second.drive(&outside)
        XCTAssertEqual(second.stopReason?.message, "#900 is merged, no longer open. Nirux deleted the train’s branch \(branch).")
        XCTAssertFalse(second.mutations.contains(.closePullRequest(number: 900)))
    }

    func testATrainMergedOnGitHubLandsOnlyAsAMergeOfItsHeadOnTheTipItWasTestedOn() throws {
        let head = TrainGitHub.commit(2)
        func merged(_ change: (inout TrainGitHub) -> Void) -> MQ.Harness {
            var github = TrainGitHub(world: world())
            var queue = queue()
            queue.run(&github) { $0.pendingReads?.contains(.checks(head)) == true }
            change(&github)
            queue.drive(&github)
            return queue
        }
        // Auto-merge landed it after main moved: main holds a tree no check ran on.
        let moved = merged { github in
            github.world.mainTip = MQ.sha("9")
            _ = github.apply(.merge(number: 900, head: head, method: .merge))
        }
        XCTAssertTrue(moved.stopReason?.message.hasPrefix("#900 merged onto an untested base: its merge commit 0000003 sits on "
            + "9999999, not on 0000000") == true, moved.stopReason?.message ?? "")
        XCTAssertEqual(moved.engine.entries.map(\.step), [.done, .done], "their heads are in main all the same")

        let squashed = merged { github in
            github.world.pullRequests[900] = MQ.pullRequest(900, head: head, branch: self.branch, state: .merged,
                                                            mergeCommit: TrainGitHub.commit(9), parents: [MQ.sha("0")])
        }
        let reason = try XCTUnwrap(squashed.stopReason)
        XCTAssertEqual(reason.message, "#900 was merged as 0000009, which isn’t a merge commit of its head: a squash or a rebase left "
            + "the heads of its pull requests out of main. Nirux deleted the train’s branch \(branch).")
        XCTAssertFalse(squashed.mutations.contains(.closePullRequest(number: 900)), "it is merged")
        XCTAssertEqual(squashed.engine.entries.map(\.step), [.stopped(reason), .stopped(reason)])

        // GitHub shows it merged before it gives the merge commit; a person's auto-merge, not fired, doesn't stop it.
        var late = TrainGitHub(world: world())
        var third = queue()
        third.run(&late) { $0.pendingReads?.contains(.checks(head)) == true }
        late.world.pullRequests[900] = MQ.pullRequest(900, head: head, branch: branch, state: .merged)
        third.answer(late.world)
        _ = late.apply(.merge(number: 900, head: head, method: .merge))
        third.drive(&late)
        XCTAssertEqual(third.phase, .finished, String(describing: third.stopReason))

        let armed = merged { github in
            github.world.pullRequests[900] = MQ.pullRequest(900, head: head, branch: self.branch, autoMerge: true)
        }
        XCTAssertEqual(armed.phase, .finished, String(describing: armed.stopReason))
        XCTAssertTrue(armed.mutations.contains(.merge(number: 900, head: head, method: .merge)), "the queue merged it itself")
    }

    func testATrainMergedOnGitHubAtItsOwnHeadHasLanded() throws {
        let head = TrainGitHub.commit(2)
        // Seen while the checks run, or at the last look before the merge.
        for moment in [MergeQueue.Read.checks(head), .compare(base: "main", head: head)] {
            var github = TrainGitHub(world: world())
            var queue = queue()
            queue.run(&github) { $0.pendingReads?.contains(moment) == true }
            // GitHub's auto-merge, armed by a person, merges it before the queue does.
            _ = github.apply(.merge(number: 900, head: head, method: .merge))
            queue.drive(&github)
            XCTAssertEqual(queue.phase, .finished, String(describing: queue.stopReason))
            XCTAssertTrue(queue.noted("train #900 was merged on GitHub at its head"))
            XCTAssertTrue(queue.noted("Merged as 0000003"))
            XCTAssertFalse(queue.mutations.contains { if case .merge = $0 { true } else { false } }, "the queue merged nothing itself")
            XCTAssertEqual(queue.engine.entries.map(\.step), [.done, .done])
            XCTAssertNil(github.world.branches[branch])
        }
    }

    func testEveryPullRequestThatLeftTheTrainIsNamed() throws {
        var world = world()
        world.pullRequests[16] = MQ.pullRequest(16, head: c)
        var github = TrainGitHub(world: world)
        github.conflicts = [b, c]
        var queue = MQ.Harness(entries: [MQ.entry(12, head: a), MQ.entry(14, head: b), MQ.entry(16, head: c)], cadence: .train)
        queue.start()
        queue.drive(&github)
        XCTAssertEqual(queue.stopReason?.message, "#14 conflicts with main in Sources/App.swift. It left the train. #16 left the train "
            + "too. Train #900 landed #12.")
    }

    // MARK: Pull requests confirmed while a train runs

    func testPullRequestsAddedWhileATrainRunsRideTheNextOneOnTheBasesNewTip() throws {
        var github = TrainGitHub(world: world())
        var queue = queue()
        queue.run(&github) { $0.pendingReads?.contains(.checks(TrainGitHub.commit(2))) == true }
        let running = try XCTUnwrap(queue.engine.train)
        XCTAssertNil(queue.engine.forecastRequest, "no batch after the train")

        queue.send(.add([MQ.entry(16, head: c), MQ.entry(18, head: d)]))
        XCTAssertEqual(queue.engine.forecastRequest, MergeQueue.CompositionRequest(
            base: TrainGitHub.commit(2),
            riders: [.init(number: 16, head: c, message: "Merge pull request #16 from acme/feat/16"),
                     .init(number: 18, head: d, message: "Merge pull request #18 from acme/feat/18")],
            waited: 0, open: [16: c, 18: d], identity: .init(name: "Nirux forecast", email: "forecast@nirux.invalid"), isForecast: true
        ), "a trial on the commit of the train that runs, in a repository of its own")
        XCTAssertEqual(queue.engine.train?.parts, running.parts, "the train running stays as it is")
        XCTAssertEqual(queue.engine.train?.branch, running.branch)
        XCTAssertEqual(queue.engine.riders.map { queue.engine.entries[$0].number }, [12, 14])
        XCTAssertTrue(queue.noted("Added #16, #18 for the train after this one"))
        XCTAssertEqual(queue.mutations.count, 2, "nothing sent for them: the train's push and its pull request")
        // A Stop leaves them in the saved queue, for the next Start's list.
        XCTAssertEqual(MergeQueue.SavedQueue(engine: queue.engine, dryRun: false, savedAt: Date()).entries.map(\.number), [12, 14, 16, 18])

        queue.send(.add([MQ.entry(18, head: d)]))
        XCTAssertEqual(queue.engine.entries.count, 4, "none twice")
        // Pushed to while it waits, then confirmed again: it rides at its new head.
        github.world.push(18, head: e)
        XCTAssertFalse(queue.engine.addedByLead, "the user's additions")
        queue.send(.add([MQ.entry(18, head: e)], byLead: true))
        XCTAssertTrue(queue.noted("Confirmed #18 again at its new head, by Lead"))
        XCTAssertTrue(queue.engine.addedByLead)
        XCTAssertEqual(queue.engine.entries.count, 4)
        XCTAssertEqual(queue.engine.startCount, 2, "the Start's own, whatever was added")

        queue.drive(&github)
        XCTAssertEqual(queue.phase, .finished, String(describing: queue.stopReason))
        XCTAssertEqual(github.requests.map { $0.riders.map(\.number) }, [[12, 14], [16, 18]])
        XCTAssertEqual(github.requests.last?.riders.map(\.head), [c, e])
        XCTAssertEqual(github.requests.last?.base, queue.engine.pastTrains.first?.mergeCommit, "composed on the base's tip once the train landed")
        XCTAssertEqual(queue.engine.entries.map(\.step), [.done, .done, .done, .done])
    }

    func testAForecastTriesTheBatchInTheOrderItsTrainIsComposedIn() throws {
        var github = TrainGitHub(world: world())
        // #14 clashes with #12; once fixed at e, the two added before it clash with it.
        github.clashes = [b: a, c: e, d: e]
        var queue = queue()
        queue.run(&github) { $0.pendingReads?.contains(.checks(TrainGitHub.commit(1))) == true }
        XCTAssertEqual(queue.engine.waited, [14])
        queue.send(.add([MQ.entry(16, head: c), MQ.entry(18, head: d)]))
        github.world.push(14, head: e)
        queue.send(.add([MQ.entry(14, head: e)]))

        let trial = try XCTUnwrap(queue.engine.forecastRequest)
        XCTAssertEqual(trial.riders.map(\.number), [14, 16, 18], "the one that waited comes first, as in its train")
        XCTAssertEqual(trial.waited, 1)
        let answer = try XCTUnwrap(github.world(for: [.composition(trial)]).compositions[trial])
        XCTAssertEqual(MergeQueue.Forecast(answer).left, [16, 18])
        XCTAssertEqual(queue.engine.waited, [14], "a trial changes nothing")

        queue.drive(&github)
        let composed = try XCTUnwrap(github.requests.last)
        XCTAssertEqual(composed.riders, trial.riders)
        XCTAssertEqual(composed.waited, trial.waited)
        XCTAssertEqual(queue.engine.entries.filter { $0.step == .done }.map(\.number), [12, 14], "as the trial said")
    }

    /// git's word on a batch since confirmed again, or since become the
    /// train, reaches no one.
    @MainActor
    func testAForecastThatEndsAfterItsBatchChangedSaysNothing() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("nirux-train-forecast-\(UUID().uuidString)")
        defer {
            MergeQueueController.waitForFiles()
            try? FileManager.default.removeItem(at: root)
        }
        let pending = MQ.checks(MQ.checkRun(id: 9, status: "IN_PROGRESS", conclusion: nil))
        var github = TrainGitHub(world: world())
        github.conflicts = [c]
        github.world.checks[TrainGitHub.commit(1)] = pending
        let client = TrainClient(github)
        let queue = MergeQueueController(
            projectID: "project", repository: MQ.widgets, client: client,
            local: MergeQueueLocalAccess(folders: { [] }, busyAgents: { _, _ in [] }, reviewTasks: { [] }),
            stateDirectory: root.appendingPathComponent("state"), lockFolder: root.appendingPathComponent("locks")
        )
        queue.beginActivity = { NSObject() }
        queue.endActivity = { _ in }
        let time = MergeQueueFlowTests.VirtualClock()
        let waits = HeldWaits()
        queue.clock.now = { time.now }
        queue.clock.after = { delay, work in
            time.advance(delay)
            waits.hold(work)
        }
        func advance(to state: String, _ isThere: () -> Bool) {
            waitUntil(state) {
                if isThere() { return true }
                waits.end()
                return false
            }
        }
        let files = try XCTUnwrap(MergeQueue.Files(projectID: "project", repository: MQ.widgets,
                                                    stateDirectory: root.appendingPathComponent("state"), dryRun: false))
        func forecasts() -> [String] {
            MergeQueueController.waitForFiles()
            return files.recentEntries().filter { $0.step == "forecast" }.map(\.result)
        }
        let heard = Asked()
        func forecast(_ name: String) {
            queue.forecast { heard.add(name + ($0.map { " tells of \($0.left)" } ?? " says nothing")) }
        }

        XCTAssertNil(queue.start(settings: MQ.settings(), entries: [MQ.entry(12, head: a)], cadence: .train))
        advance(to: "train #900 open") { queue.engine?.train?.number == 900 }
        XCTAssertNil(queue.add(settings: MQ.settings(), entries: [MQ.entry(16, head: c)]))
        let first = try XCTUnwrap(queue.engine?.forecastRequest)
        client.hold(first)
        forecast("first")

        // Its agent pushes a fix, confirmed while git still tries the old head.
        client.update { $0.world.push(16, head: e) }
        XCTAssertNil(queue.add(settings: MQ.settings(), entries: [MQ.entry(16, head: e)]))
        forecast("second")
        waitUntil("the second trial to end") { heard.all.count == 1 }
        client.release(first)
        waitUntil("the first trial to end") { heard.all.count == 2 }
        XCTAssertEqual(heard.all, ["second says nothing", "first says nothing"], "the first would tell of #16 at its old head")
        let merges = "Forecast on the running train: git merges #16. Their train is composed anew once those before it have landed."
        XCTAssertEqual(forecasts(), [merges])

        // The train lands and the batch becomes the next one while git tries it again.
        let third = try XCTUnwrap(queue.engine?.forecastRequest)
        client.hold(third)
        forecast("third")
        client.update {
            $0.world.checks[TrainGitHub.commit(1)] = MQ.checks(MQ.checkRun(id: 1))
            $0.world.defaultChecks = pending
        }
        advance(to: "train #901 open") { queue.engine?.train?.number == 901 }
        XCTAssertEqual(queue.engine?.nextBatch, [])
        client.update { $0.conflicts.insert(e) }
        client.release(third)
        waitUntil("the third trial to end") { heard.all.count == 3 }
        XCTAssertEqual(heard.all.last, "third says nothing", "it would tell of #16 on a train that landed")
        XCTAssertEqual(forecasts(), [merges])

        queue.stop()
        advance(to: "the queue to stop") { !queue.isRunning }
    }

    func testAForecastNamesWhatWontMergeOnTheRunningTrain() {
        let merged = MergeQueue.Composition(base: a, head: b, tree: "t", parts: [.init(number: 16, commit: b)], leftOut: [], commits: [])
        XCTAssertEqual(MergeQueue.Forecast(.composed(merged)).left, [])
        XCTAssertEqual(MergeQueue.Forecast(.composed(merged)).text, "Forecast on the running train: git merges #16. Their train is "
            + "composed anew once those before it have landed.")
        let left = MergeQueue.Composition(base: a, head: b, tree: "t", parts: [.init(number: 16, commit: b)], leftOut: [
            .init(number: 18, reason: .conflictsWithBase(paths: ["Sources/App.swift"])),
            .init(number: 20, reason: .conflicts(with: [16], paths: [])),
        ], commits: [])
        XCTAssertEqual(MergeQueue.Forecast(.composed(left)).left, [18, 20])
        XCTAssertEqual(MergeQueue.Forecast(.composed(left)).text, "Forecast on the running train: #18 conflicts with what the running "
            + "train lands in Sources/App.swift; #20 conflicts with #16; git merges #16. Their train is composed anew once those before "
            + "it have landed.")
        let unread = MergeQueue.Forecast(.notFetched("git couldn’t fetch the commits: no route to host."))
        XCTAssertEqual(unread.left, [])
        XCTAssertEqual(unread.text, "No forecast on the running train: git couldn’t fetch the commits: no route to host.")

        // The Lead hears Nirux's own words: no file name, no message of GitHub's reaches its prompt.
        XCTAssertNil(MergeQueue.leadForecastNotice(repository: "acme/widgets", left: []))
        XCTAssertEqual(MergeQueue.leadForecastNotice(repository: "acme/widgets", left: [18, 20]), "Forecast for acme/widgets: on the "
            + "running train, git doesn’t merge #18, #20 with the rest of the next one (merge_queue_status has the files). Unless that "
            + "changes, they leave the next train: once the running one has landed, their agents merge the base, then queue_merge them "
            + "again with cadence train.")
        let conflict = MergeQueue.StopReason(kind: .conflict, message: "#14 conflicts with main in Sources/App.swift. It left the train.")
        XCTAssertNil(MergeQueue.leadLeftNotice(repository: "acme/widgets", left: []))
        XCTAssertEqual(MergeQueue.leadLeftNotice(repository: "acme/widgets", left: [(number: 14, reason: conflict)]), "The merge queue of "
            + "acme/widgets goes on without #14 (conflict): merge_queue_status has why. Queue it again with queue_merge, cadence train, "
            + "once it can ride (a conflict: its agent merged the base after the train landed; a red check: a fix is pushed; a busy "
            + "agent: it is back at its prompt): it rides this queue's next train.")
        // A stop: it hears which ones never rode.
        let stopped = MergeQueue.Phase.stopped(MergeQueue.StopReason(kind: .checks, message: "Red."))
        XCTAssertEqual(MergeQueue.leadEndNotice(repository: "acme/widgets", phase: stopped, isLeads: true, merged: [12], waiting: [16, 18],
                                                current: 14)?.hasSuffix(" #16, #18 waited for the next train: queue them again."), true)
    }

    func testOnlyARunningTrainTakesPullRequestsAndAHeadThatMovedLeavesItsTrain() throws {
        var github = TrainGitHub(world: world())
        var queue = queue()
        XCTAssertEqual(queue.engine.problem(adding: []), "No pull request to add.")
        XCTAssertEqual(queue.engine.problem(adding: [MQ.entry(14, head: b), MQ.entry(16, head: c)]), "#14 is already in this queue.")
        XCTAssertEqual(queue.engine.problem(adding: [MQ.entry(16, head: "")]), "#16 has no confirmed head commit.")
        XCTAssertEqual(queue.engine.problem(adding: [MQ.entry(900, head: c, branch: branch)]), "#900 is a train’s own pull request.")
        var standard = MQ.Harness(entries: [MQ.entry(12, head: a)])
        standard.start()
        XCTAssertEqual(standard.engine.problem(adding: [MQ.entry(16, head: c)]), "Only a train takes pull requests while it runs.")

        queue.run(&github) { $0.pendingReads?.contains(.checks(TrainGitHub.commit(2))) == true }
        queue.send(.add([MQ.entry(16, head: c), MQ.entry(18, head: d)]))
        XCTAssertEqual(queue.engine.notRidden, [16, 18])
        github.world.push(16, head: e)
        queue.drive(&github)
        let reason = try XCTUnwrap(queue.stopReason)
        XCTAssertEqual(reason.kind, .changed)
        XCTAssertEqual(reason.message, "#16 changed since you confirmed it: its head is eeeeeee, not ccccccc. It left the train. "
            + "Train #900 landed #12, #14. Train #901 landed #18.")
        XCTAssertEqual(github.requests.map { $0.riders.map(\.number) }, [[12, 14], [18]], "no train from a head nobody confirmed")
        XCTAssertEqual(queue.engine.entries.map(\.step), [.done, .done, .stopped(reason), .done])
        XCTAssertEqual(queue.engine.notRidden, [])
        XCTAssertEqual(queue.engine.problem(adding: [MQ.entry(20, head: d)]), "The train ended before these were added: Cancel, then start a queue with them.")

        // A Start still stops on a head that moved before its first train.
        var moved = TrainGitHub(world: world())
        moved.world.push(12, head: e)
        var first = self.queue()
        first.drive(&moved)
        XCTAssertEqual(first.stopReason?.kind, .changed)
        XCTAssertEqual(first.engine.entries.map(\.step.isActive), [false, false])
        XCTAssertTrue(moved.requests.isEmpty)
    }

    func testWhenTheStartsBatchLeftWithoutATrainOnePullRequestsProblemStillLeavesTheOthersToRide() throws {
        var github = TrainGitHub(world: world())
        github.conflicts = [a]
        var queue = queue([12])
        queue.run(&github) { $0.pendingReads?.contains { if case .composition = $0 { true } else { false } } == true }
        queue.send(.add([MQ.entry(16, head: c), MQ.entry(18, head: d)]))
        github.world.push(16, head: e)
        queue.drive(&github)

        XCTAssertEqual(github.requests.map { $0.riders.map(\.number) }, [[12], [18]])
        XCTAssertEqual(queue.stopReason?.kind, .conflict, "what Ask Agent to Resolve offers first")
        XCTAssertEqual(queue.stopReason?.message.hasSuffix(" #16 left the train too. Train #900 landed #18."), true,
                       queue.stopReason?.message ?? "")
        XCTAssertEqual(queue.engine.entries.filter { $0.step == .done }.map(\.number), [18])
    }

    func testAPullRequestThatLeftATrainRidesAgainOnceConfirmedAtItsNewHead() throws {
        var github = TrainGitHub(world: world())
        github.conflicts = [b]
        var queue = queue()
        queue.run(&github) { $0.pendingReads?.contains(.checks(TrainGitHub.commit(1))) == true }
        let running = try XCTUnwrap(queue.engine.train)
        XCTAssertTrue(queue.engine.holds(12))
        XCTAssertFalse(queue.engine.holds(14))
        XCTAssertEqual(queue.engine.problem(adding: [MQ.entry(14, head: b)]),
                       "#14 left a train at this head: push a fix, then queue it again.")
        var busy = queue
        busy.engine.entries[1].step = .stopped(MergeQueue.StopReason(kind: .agentBusy, message: "An agent of #14 is still busy."))
        XCTAssertNil(busy.engine.problem(adding: [MQ.entry(14, head: b)]), "its agent back at its prompt, the same head rides")
        busy.send(.add([MQ.entry(14, head: b)]))
        XCTAssertEqual(busy.engine.notRidden, [14])

        github.world.push(14, head: e)
        queue.send(.add([MQ.entry(14, head: e)]))
        XCTAssertEqual(queue.engine.train?.parts, running.parts, "the train it left stays as it is")
        XCTAssertEqual(queue.engine.riders.map { queue.engine.entries[$0].number }, [12])
        XCTAssertEqual(queue.engine.entries.map(\.number), [12, 14], "not twice")
        XCTAssertEqual(queue.engine.notRidden, [14])
        XCTAssertEqual(queue.mutations.count, 2, "nothing sent for it")

        queue.drive(&github)
        XCTAssertEqual(queue.phase, .finished, String(describing: queue.stopReason))
        XCTAssertEqual(github.requests.map { $0.riders.map(\.head) }, [[a, b], [e]])
        XCTAssertEqual(github.requests.last?.base, queue.engine.pastTrains.first?.mergeCommit)
    }

    func testARedTrainOfOnePullRequestStillRidesWhatWasAdded() throws {
        var github = TrainGitHub(world: world())
        github.failing = [a]
        var queue = queue([12])
        queue.run(&github) { $0.pendingReads?.contains(.checks(TrainGitHub.commit(1))) == true }
        queue.send(.add([MQ.entry(16, head: c)]))
        queue.drive(&github)

        let reason = try XCTUnwrap(queue.stopReason)
        XCTAssertEqual(reason.kind, .checks)
        XCTAssertTrue(reason.message.hasSuffix(" It left the train. Train #901 landed #16."), reason.message)
        XCTAssertEqual(queue.engine.entries.map(\.step), [.stopped(reason), .done])
    }

    func testPullRequestsAddedNeverRideWithARedHalf() throws {
        var github = TrainGitHub(world: world())
        github.world.pullRequests[20] = MQ.pullRequest(20, head: e)
        github.failing = [d]
        var queue = queue([12, 14, 16, 18])
        queue.run(&github) { $0.pendingReads?.contains(.checks(TrainGitHub.commit(4))) == true }
        queue.send(.add([MQ.entry(20, head: e)]))
        queue.drive(&github)

        XCTAssertEqual(github.requests.filter { $0.riders.contains { $0.number == 20 } }.map { $0.riders.map(\.number) }, [[20]],
                       "a train of its own, once the halves rode")
        XCTAssertEqual(github.requests.last?.riders.map(\.number), [20])
        XCTAssertEqual(queue.engine.entries.filter { $0.step == .done }.map(\.number), [12, 14, 16, 20])
        XCTAssertEqual(queue.stopReason?.kind, .checks, "#18 alone")
    }

    func testARedBatchRidesAgainInTwoHalvesAndAPullRequestAloneGetsARunOfItsOwn() throws {
        var github = TrainGitHub(world: world())
        github.failing = [c]
        var queue = queue([12, 14, 16])
        queue.drive(&github)

        let reason = try XCTUnwrap(queue.stopReason)
        XCTAssertEqual(reason.kind, .checks)
        XCTAssertEqual(reason.message, "Required check Tests / test failed on train #902 at 0000007. It left the train. "
            + "Train #901 landed #12, #14.")
        XCTAssertEqual(queue.mutations.map(MergeQueue.Engine.describe), [
            "push of the new branch \(branch) at 0000003",
            "pull request of \(branch) into main",
            "close of #900",
            "deletion of branch \(branch)",
            "push of the new branch \(branch)-2 at 0000005",
            "pull request of \(branch)-2 into main",
            "merge of #901 at 0000005",
            "deletion of branch \(branch)-2",
            "push of the new branch \(branch)-3 at 0000007",
            "pull request of \(branch)-3 into main",
            "close of #902",
            "deletion of branch \(branch)-3",
        ])
        XCTAssertEqual(github.trainNumber, 902, "#16 had #900’s files, but leaves only on a run of its own")
        XCTAssertTrue(queue.noted("Splitting the batch: #12, #14 first, then #16"))
        XCTAssertEqual(queue.engine.entries.map(\.step), [.done, .done, .stopped(reason)])
        XCTAssertEqual(github.world.branches, [:])
    }

    func testAPullRequestAloneOnARedTrainLeavesItAndTheNextBatchStillRides() throws {
        var github = TrainGitHub(world: world())
        github.failing = [a]
        var queue = queue()
        queue.drive(&github)

        let reason = try XCTUnwrap(queue.stopReason)
        XCTAssertEqual(reason.message, "Required check Tests / test failed on train #901 at 0000003. It left the train. "
            + "Train #902 landed #14.")
        XCTAssertEqual(queue.engine.entries.map(\.step), [.stopped(reason), .done])
        XCTAssertEqual([900, 901, 902].map { github.world.pullRequests[$0]?.state }, [.closed, .closed, .merged])
        XCTAssertEqual(github.world.pullRequests[12]?.state, .open)
        XCTAssertEqual(github.world.branches, [:])

        // A conflict is still what the queue stops on, for Ask Agent to Resolve.
        var conflicting = TrainGitHub(world: world())
        conflicting.failing = [a]
        conflicting.conflicts = [c]
        var second = self.queue([12, 14, 16])
        second.drive(&conflicting)
        XCTAssertEqual(second.stopReason?.message, "#16 conflicts with main in Sources/App.swift. It left the train. #12 left the train "
            + "too. Train #902 landed #14.")
        let saved = MergeQueue.SavedQueue(engine: second.engine, dryRun: false, savedAt: Date())
        XCTAssertEqual(MergeQueue.Conflict(saved: saved, repository: MQ.widgets, dryRun: false)?.number, 16)

        // The Start's batch was two: the red one leaves, the conflict is tried again and offered.
        var both = TrainGitHub(world: world())
        both.failing = [a]
        both.conflicts = [b]
        var third = self.queue()
        third.drive(&both)
        XCTAssertEqual(third.stopReason?.message, "#14 conflicts with main in Sources/App.swift. It left the train. #12 left the train too.")
        let stopped = MergeQueue.SavedQueue(engine: third.engine, dryRun: false, savedAt: Date())
        XCTAssertEqual(MergeQueue.Conflict(saved: stopped, repository: MQ.widgets, dryRun: false)?.number, 14)
    }

    func testABatchWhosePullRequestsAllLeftLetsTheNextOneRide() throws {
        var github = TrainGitHub(world: world())
        github.conflicts = [c, d]
        github.failing = [b]
        var queue = queue([16, 18, 12, 14])
        queue.drive(&github)

        let reason = try XCTUnwrap(queue.stopReason)
        XCTAssertEqual(reason.message, "#16 conflicts with main in Sources/App.swift. It left the train. #18, #14 left the train too. "
            + "Train #901 landed #12.")
        XCTAssertTrue(queue.noted("Splitting the batch: #12, #14 first, then #16, #18"), "the conflicts ride again, after those git merged")
        XCTAssertTrue(queue.noted("Splitting the batch: #12 first, then #14"), "#12, #14 gave #900’s files: split without a run")
        XCTAssertEqual(github.trainNumber, 902, "three runs for four pull requests")
        XCTAssertEqual(github.world.pullRequests[12]?.state, .merged)
        XCTAssertEqual(github.world.branches, [:])
    }

    func testARedCommitStatusSplitsTooAndAllFailingAloneNamesTheBase() throws {
        var world = world()
        world.checks[TrainGitHub.commit(2)] = MergeQueue.CommitChecks(runs: [], statuses: [.init(context: "test", state: "FAILURE")])
        var status = TrainGitHub(world: world)
        var first = queue()
        first.drive(&status)
        XCTAssertEqual(first.phase, .finished, String(describing: first.stopReason))
        XCTAssertTrue(first.noted("Splitting the batch: #12 first, then #14"))

        var red = TrainGitHub(world: self.world())
        red.failing = [a, b]
        var second = queue()
        second.drive(&red)
        XCTAssertEqual(second.stopReason?.message, "Required check Tests / test failed on train #901 at 0000003. It left the train. "
            + "#14 left the train too. Each failed alone on main: each may have its own failure, or main itself may fail the checks.")
    }

    func testAStopOrARefusedCloseWhileARedTrainSplitsStopsTheQueue() throws {
        var github = TrainGitHub(world: world())
        github.failing = [b]
        var queue = queue()
        queue.run(&github) { $0.pendingMutation == .closePullRequest(number: 900) }
        queue.send(.stop)
        queue.mutated(github.apply(.closePullRequest(number: 900)))
        XCTAssertEqual(queue.pendingMutation, .deleteBranch(name: branch), "its branch goes once it is closed")
        queue.mutated(github.apply(.deleteBranch(name: branch)))
        let reason = try XCTUnwrap(queue.stopReason)
        XCTAssertEqual(reason.message, "Stopped by the user.")
        XCTAssertEqual(queue.engine.entries.map(\.step), [.stopped(reason), .stopped(reason)])
        XCTAssertEqual(github.trainNumber, 900, "no train after it")

        var refusing = TrainGitHub(world: world())
        refusing.failing = [b]
        refusing.refusesClose = true
        var second = self.queue()
        second.drive(&refusing)
        XCTAssertEqual(second.stopReason?.message, "Required check Tests / test failed on train #900 at 0000002. Nirux couldn’t close "
            + "train #900: HTTP 403: Resource not accessible. Train #900 stays open on GitHub: close it rather than merge it.")
        XCTAssertEqual(refusing.trainNumber, 900)
    }

    func testARedTrainTheTriageCallsFlakyIsRerunOnceAndOnlyThen() throws {
        let head = TrainGitHub.commit(2)
        var world = world()
        world.checks[head] = MQ.checks(MQ.checkRun(id: 9, conclusion: "FAILURE"))
        world.triage = .verdict(.flaky(reason: "a runner lost its connection"))
        var flaky = TrainGitHub(world: world)
        flaky.rerunsGreen = [head]
        flaky.rerunAnswer = .uncertain("gh timed out")
        var first = queue(triagesFlakes: true)
        first.drive(&flaky)
        XCTAssertEqual(first.phase, .finished)
        XCTAssertEqual(first.mutations.filter { if case .rerun = $0 { true } else { false } }, [.rerun(runID: 900)])
        XCTAssertTrue(first.noted("Required check is likely flaky (a runner lost its connection): rerunning the failed jobs of run 900, once"))
        XCTAssertTrue(first.noted("The rerun started despite the error"))

        var stillRed = TrainGitHub(world: world)
        var second = queue(triagesFlakes: true)
        second.drive(&stillRed)
        XCTAssertTrue(second.noted("Closing train #900: Required check Tests / test failed on train #900 at 0000002 again after "
            + "its rerun."))
        XCTAssertEqual(second.mutations.filter { if case .rerun = $0 { true } else { false } }.count, 1)

        world.triage = .verdict(.real)
        var real = TrainGitHub(world: world)
        var third = queue(triagesFlakes: true)
        third.drive(&real)
        XCTAssertTrue(third.noted("failed on train #900 at 0000002. The CI triage found a real failure."))
        XCTAssertFalse(third.mutations.contains { if case .rerun = $0 { true } else { false } })

        // Triage off: no wait for the run's other jobs, no rerun.
        world.checks[head] = MQ.checks(MQ.checkRun(id: 9, conclusion: "FAILURE"),
                                       MQ.checkRun(id: 11, name: "lint", status: "IN_PROGRESS", conclusion: nil))
        var off = TrainGitHub(world: world)
        var fourth = queue()
        let start = fourth.now
        fourth.run(&off) { $0.pendingMutation == .closePullRequest(number: 900) }
        XCTAssertLessThan(fourth.now - start, MergeQueue.Limits.pollInterval * 3, "it gave up at the first red look")
    }

    @MainActor
    func testTheDriverAsksTheAppsCITriageAboutARedTrain() {
        let head = TrainGitHub.commit(2)
        var world = world()
        world.checks[head] = MQ.checks(MQ.checkRun(id: 9, conclusion: "FAILURE"))
        var github = TrainGitHub(world: world)
        github.rerunsGreen = [head]
        let client = TrainClient(github)
        let asked = Asked()
        var local = MergeQueueLocalAccess(folders: { ["/projects/widgets"] }, busyAgents: { _, _ in [] }, reviewTasks: { [] })
        local.triage = { run, pullRequest, checks in
            asked.add("\(run.repository) \(run.id) #\(pullRequest) \(checks.sorted())")
            return .verdict(.flaky(reason: "a runner went away"))
        }
        let driver = MergeQueueDriver(
            engine: MergeQueue.Engine(settings: MQ.settings(), entries: [MQ.entry(12, head: a), MQ.entry(14, head: b)], cadence: .train,
                                      triagesFlakes: true),
            client: client, local: local, clock: MergeQueueFlowTests.VirtualClock().queueClock
        )
        driver.start()
        waitUntil("the train ends") { !driver.engine.phase.isActive }
        XCTAssertEqual(driver.engine.phase, .finished)
        XCTAssertEqual(asked.all, ["github.com/acme/widgets 900 #900 [\"test\"]"])
        XCTAssertEqual(client.composedWith, [["/projects/widgets"]], "git borrows the objects of the project's clones")
        XCTAssertEqual(client.mutations.first, .publishTrain(branch: "nirux-train/queue", commit: head))
        XCTAssertEqual(client.mutations.filter { if case .rerun = $0 { true } else { false } }, [.rerun(runID: 900)])
    }

    func testTheTriageSaysWhatItDidAndARedTrainDoesntWaitForever() throws {
        let head = TrainGitHub.commit(2)
        func stopped(_ answer: MergeQueue.TriageAnswer, checks: MergeQueue.CommitChecks? = nil) -> MQ.Harness {
            var world = self.world()
            world.checks[head] = checks ?? MQ.checks(MQ.checkRun(id: 9, conclusion: "FAILURE"))
            world.triage = answer
            var github = TrainGitHub(world: world)
            var queue = self.queue(triagesFlakes: true)
            queue.drive(&github)
            return queue
        }
        let unsure = stopped(.verdict(.unsure))
        XCTAssertTrue(unsure.noted("The CI triage read the run and couldn’t tell it from a flake."))

        let unread = stopped(.unread("gh couldn’t read it"))
        XCTAssertTrue(unread.noted("The CI triage didn’t read run 900 (gh couldn’t read it): asking once more"))
        XCTAssertTrue(unread.noted("The CI triage didn’t read run 900 (gh couldn’t read it), so it wasn’t rerun."))
        XCTAssertFalse(unread.mutations.contains { if case .rerun = $0 { true } else { false } })

        let off = stopped(.off)
        XCTAssertTrue(off.noted("The CI triage is off, so it wasn’t rerun."))

        // A failure whose run's other jobs keep going: 10 minutes at most, not the checks' 30.
        let running = MQ.checks(MQ.checkRun(id: 9, conclusion: "FAILURE"), MQ.checkRun(id: 11, name: "lint", status: "IN_PROGRESS", conclusion: nil))
        var world = self.world()
        world.checks[head] = running
        world.triage = .verdict(.flaky(reason: "x"))
        var github = TrainGitHub(world: world)
        var queue = self.queue(triagesFlakes: true)
        let start = queue.now
        queue.drive(&github)
        XCTAssertTrue(queue.noted("Its run’s other jobs still ran 10 minutes later, so it wasn’t rerun."))
        XCTAssertLessThan(queue.now - start, 20 * 60)
    }

    @MainActor
    func testATriageThatDoesntAnswerInTimeIsLate() async {
        let late = await MergeQueue.answer(within: 0.05, or: MergeQueue.TriageAnswer.unread("late")) {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            return .off
        }
        XCTAssertEqual(late, .unread("late"))
        let quick = await MergeQueue.answer(within: 5, or: MergeQueue.TriageAnswer.unread("late")) { .verdict(.real) }
        XCTAssertEqual(quick, .verdict(.real))
        XCTAssertEqual(MergeQueue.TriageAnswer(CITriageInvestigation.Outcome()), .unread("gh couldn’t read it"), "gh failed: not unsure")
        XCTAssertEqual(MergeQueue.TriageAnswer(CITriageInvestigation.Outcome(verdict: .real, wasRead: true)), .verdict(.real))
    }

    func testARefusedMergeOfTheTrainClosesIt() throws {
        var github = TrainGitHub(world: world())
        github.refusesMerge = true
        var queue = queue()
        queue.drive(&github)
        let reason = try XCTUnwrap(queue.stopReason)
        XCTAssertEqual(reason.kind, .merge)
        XCTAssertTrue(reason.message.hasSuffix("required. Nirux closed train #900. Nirux deleted the train’s branch \(branch)."), reason.message)
        XCTAssertEqual(github.world.pullRequests[900]?.state, .closed)
    }

    func testTheTrainsOwnChecksMustBeGreen() throws {
        let head = TrainGitHub.commit(1)
        let cases: [(MergeQueue.CommitChecks, String)] = [
            (MQ.checks(MQ.checkRun(id: 9, conclusion: "FAILURE")), "Required check Tests / test failed on train #900 at 0000001."),
            (MQ.checks(MQ.checkRun(id: 9, conclusion: "SKIPPED")), "Required check test (skipped) isn’t green on train #900"),
            (MQ.checks(MQ.checkRun(id: 9, status: "IN_PROGRESS", conclusion: nil)), "The checks of train #900 timed out after 30 minutes"),
            (MergeQueue.CommitChecks(), "The checks of train #900 timed out after 30 minutes: test (not started)"),
        ]
        for (checks, message) in cases {
            var world = world()
            world.checks[head] = checks
            var github = TrainGitHub(world: world)
            var queue = queue([12])
            queue.drive(&github)
            XCTAssertEqual(queue.stopReason?.kind, .checks, message)
            XCTAssertTrue(queue.stopReason?.message.hasPrefix(message) == true, queue.stopReason?.message ?? message)
            XCTAssertFalse(queue.mutations.contains { if case .merge(900, _, _) = $0 { true } else { false } }, message)
        }

        // Green when waited for, running again at the merge's look: it waits again.
        var github = TrainGitHub(world: world())
        github.trainChecks = [MQ.checks(MQ.checkRun(id: 9)), MQ.checks(MQ.checkRun(id: 10, status: "IN_PROGRESS", conclusion: nil)),
                              MQ.checks(MQ.checkRun(id: 10))]
        var queue = queue()
        queue.drive(&github)
        XCTAssertEqual(queue.phase, .finished)
        XCTAssertTrue(queue.noted("A required check runs again: waiting for it"))
    }

    func testOnceTheTrainLandedItsPullRequestsAreMergedWhateverStopsTheQueue() throws {
        var github = TrainGitHub(world: world())
        var queue = queue()
        while !(queue.pendingReads ?? []).contains(.pullRequest(12)) || github.world.pullRequests[900]?.state != .merged {
            queue.step(&github)
        }
        let saved = MergeQueue.SavedQueue(engine: queue.engine, dryRun: false, savedAt: Date()).interrupted()
        XCTAssertEqual(saved.entries.map(\.step), [.done, .done])
        XCTAssertEqual(saved.entries.map(\.mergeCommit), [TrainGitHub.commit(1), TrainGitHub.commit(2)])
        queue.send(.stop)
        XCTAssertEqual(queue.stopReason?.kind, .user)
        XCTAssertEqual(queue.engine.entries.map(\.step), [.done, .done])
    }

    func testAStopWhileTheTrainOpensOrIsRefusedNamesItsPullRequest() throws {
        for refused in [false, true] {
            var github = TrainGitHub(world: world())
            github.refusesMerge = refused
            var queue = queue()
            queue.run(&github) {
                switch $0.pendingMutation {
                case .merge?: refused
                case .openPullRequest?: !refused
                default: false
                }
            }
            queue.send(.stop)
            queue.mutated(github.apply(try XCTUnwrap(queue.pendingMutation)))
            if !refused { queue.answer(github.world) }
            XCTAssertTrue(queue.stopReason?.message.hasSuffix("Train #900 stays open on GitHub: close it rather than merge it.") == true,
                          queue.stopReason?.message ?? "")
            XCTAssertFalse(queue.mutations.contains(.deleteBranch(name: branch)), "a Stop leaves the train as it is")
        }
    }

    func testACancelledRequiredCheckOnTheTrainRunsAgainOnce() throws {
        let head = TrainGitHub.commit(2)
        var world = world()
        world.checks[head] = MQ.checks(MQ.checkRun(id: 9, conclusion: "CANCELLED"))
        var cancelled = TrainGitHub(world: world)
        cancelled.rerunsGreen = [head]
        // Another job of the run still going: the rerun waits for it.
        cancelled.trainChecks = [MQ.checks(MQ.checkRun(id: 9, conclusion: "CANCELLED"),
                                           MQ.checkRun(id: 11, name: "lint", status: "IN_PROGRESS", conclusion: nil))]
        var first = queue()
        first.drive(&cancelled)
        XCTAssertEqual(first.phase, .finished)
        XCTAssertEqual(first.mutations.filter { if case .rerun = $0 { true } else { false } }, [.rerun(runID: 900)])
        XCTAssertTrue(first.noted("Required check was cancelled: rerunning the failed jobs of run 900, once"))

        var again = TrainGitHub(world: world)
        var second = queue()
        second.drive(&again)
        XCTAssertTrue(second.noted("Closing train #900: Required check Tests / test failed on train #900 at 0000002 again after "
            + "its rerun."))
        XCTAssertEqual(second.mutations.filter { if case .rerun = $0 { true } else { false } }.count, 1)

        // Cancelled again: no runner, so no split either.
        var noRunner = TrainGitHub(world: world)
        noRunner.rerunConclusion = "CANCELLED"
        var stuck = queue()
        stuck.drive(&noRunner)
        XCTAssertTrue(stuck.stopReason?.message.hasSuffix("again after its rerun. Nirux closed train #900. Nirux deleted the train’s "
            + "branch \(branch).") == true, stuck.stopReason?.message ?? "")
        XCTAssertEqual(noRunner.trainNumber, 900)

        world.checks[head] = MQ.checks(MQ.checkRun(id: 9, conclusion: "FAILURE"))
        var failed = TrainGitHub(world: world)
        var third = queue()
        third.drive(&failed)
        XCTAssertTrue(third.noted("Closing train #900: Required check Tests / test failed"))
        XCTAssertFalse(third.mutations.contains { if case .rerun = $0 { true } else { false } }, "a failure isn't rerun here")
    }

    /// A dry run composes the train for real, and stops before the push.
    func testADryRunStopsBeforePushingTheTrain() {
        var github = TrainGitHub(world: world())
        var queue = queue()
        queue.run(&github) { $0.pendingMutation != nil }
        XCTAssertEqual(queue.pendingMutation, .publishTrain(branch: branch, commit: TrainGitHub.commit(2)))
        XCTAssertTrue(queue.noted("Composed #12, #14 on main at 0000000 as 0000002"))
        queue.mutated(.dryRun(command: "git push", reason: "a test"))
        XCTAssertEqual(queue.stopReason?.kind, .dryRun)
        XCTAssertNil(queue.engine.train)
    }

    func testAQueueInterruptedMidTrainNamesTheTrainAndStopsEachPullRequest() throws {
        var github = TrainGitHub(world: world())
        var queue = queue()
        queue.run(&github) { if case .merge? = $0.pendingMutation { true } else { false } }
        let saved = MergeQueue.SavedQueue(engine: queue.engine, dryRun: false, savedAt: Date()).interrupted()
        let message = try XCTUnwrap(saved.stopReason?.message)
        XCTAssertTrue(message.hasPrefix("Interrupted while merging train #900: Nirux quit."), message)
        XCTAssertTrue(message.hasSuffix("was sent but not answered: check train #900 on GitHub."), message)
        XCTAssertEqual(saved.entries.map(\.step), [.stopped(try XCTUnwrap(saved.stopReason)), .stopped(try XCTUnwrap(saved.stopReason))])

        var waiting = self.queue()
        var github2 = TrainGitHub(world: world())
        waiting.run(&github2) { $0.pendingReads?.contains(.checks(TrainGitHub.commit(2))) == true }
        let waitingSaved = MergeQueue.SavedQueue(engine: waiting.engine, dryRun: false, savedAt: Date()).interrupted()
        XCTAssertEqual(waitingSaved.stopReason?.message, "Interrupted while waiting for the checks of train #900: Nirux quit. "
            + "Train #900 stays open on GitHub: close it rather than merge it.")

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("train-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        saved.save(to: url)
        var kept = try XCTUnwrap(saved.train)
        XCTAssertEqual(kept.commits, [a, b, TrainGitHub.commit(1), TrainGitHub.commit(2)])
        kept.commits = []
        XCTAssertEqual(MergeQueue.SavedQueue.load(from: url)?.train, kept, "its commits guard a merge, which no saved queue makes")
    }

    func testATrainNeedsTheMergeMethodMerge() {
        let squash = MergeQueue.confirmation(MergeQueue.ConfirmationReading(settings: MQ.settings(mergeMethod: .squash), isDryRun: false))
        XCTAssertFalse(squash.offeredCadences.contains(.train))
        XCTAssertEqual(squash.refusal(for: .train), "A train needs the merge method “merge”: it lands each pull request’s own "
            + "commits, which a squash would replace.")
        XCTAssertEqual(squash.unavailableNotes.last, "Train unavailable. A train needs the merge method “merge”: it lands each "
            + "pull request’s own commits, which a squash would replace.")
        let merge = MergeQueue.confirmation(MergeQueue.ConfirmationReading(settings: MQ.settings(), isDryRun: false))
        XCTAssertNil(merge.refusal(for: .train))

        var red = MergeQueue.ConfirmationReading.Candidate(number: 14)
        red.checks = MQ.checks(MQ.checkRun(id: 2, conclusion: "FAILURE"))
        XCTAssertEqual(MergeQueue.trainCandidateRefusal(for: [red], settings: MQ.settings()),
                       "A train only takes pull requests whose checks are green: Tests / test isn’t green on #14.")
        red.checks = MQ.checks(MQ.checkRun(id: 2, status: "IN_PROGRESS", conclusion: nil))
        XCTAssertNil(MergeQueue.trainCandidateRefusal(for: [red], settings: MQ.settings()), "the train runs it")
        red.checks = MQ.checks(MQ.checkRun(id: 2, conclusion: "CANCELLED"))
        XCTAssertNil(MergeQueue.trainCandidateRefusal(for: [red], settings: MQ.settings()), "the train runs it")
        red.checks = MQ.checks(MQ.checkRun(id: 2, conclusion: "SKIPPED"))
        XCTAssertNil(MergeQueue.trainCandidateRefusal(for: [red], settings: MQ.settings()), "the train runs it")
    }

    func testTheTrainsCallsAndReadsSpeakGitHubsAPI() {
        func arguments(_ mutation: MergeQueue.Mutation) -> [String] {
            GitHubCLIQueueClient.mutationArguments(mutation, repository: "acme/widgets")
        }
        let post = ["api", "--hostname", "github.com", "--method", "POST"]
        // The only call that is git's: a push that creates the branch or fails.
        XCTAssertEqual(arguments(.publishTrain(branch: branch, commit: a)),
                       ["push", "--porcelain", "--force-with-lease=refs/heads/\(branch):", "https://github.com/acme/widgets.git",
                        "\(a):refs/heads/\(branch)"])
        let client = GitHubCLIQueueClient(gh: { _ in XCTFail("a push isn’t gh’s"); return .failure(.ghMissing) })
        // Without a git of its own, as in a test: nothing runs.
        XCTAssertEqual(client.mutate(.publishTrain(branch: branch, commit: a), settings: MQ.settings()),
                       .refused(status: nil, message: GitHubCLIQueueClient.noGit))
        let request = MergeQueue.CompositionRequest(base: MQ.sha("0"), riders: [], waited: 0, open: [:], identity: world().viewer)
        XCTAssertEqual(client.compose(request, folders: [], settings: MQ.settings()), .failed(GitHubCLIQueueClient.noGit))
        // A dry run composes for real and sends no push.
        let composed = MergeQueue.Composition(base: MQ.sha("0"), head: a, tree: "tree", parts: [], leftOut: [], commits: [])
        let git = GitHubCLIQueueClient.Git(compose: { _, folders, _ in folders == ["/clone"] ? .composed(composed) : .failed("no clone") },
                                           publish: { _, _, _ in XCTFail("a dry run pushed"); return .sent })
        let dryRun = DryRunQueueClient(wrapped: GitHubCLIQueueClient(gh: client.gh, git: git), reason: "a test")
        XCTAssertEqual(dryRun.compose(request, folders: ["/clone"], settings: MQ.settings()), .composed(composed))
        guard case .dryRun(let command, _) = dryRun.mutate(.publishTrain(branch: branch, commit: a), settings: MQ.settings()) else {
            return XCTFail("a dry run sent the push")
        }
        XCTAssertTrue(command.hasPrefix("git push --porcelain --force-with-lease=refs/heads/\(branch): "), command)
        XCTAssertEqual(client.commandLine(.publishTrain(branch: branch, commit: a), settings: MQ.settings()),
                       "git push --porcelain --force-with-lease=refs/heads/\(branch): https://github.com/acme/widgets.git \(a):refs/heads/\(branch)")
        XCTAssertTrue(client.commandLine(.closePullRequest(number: 900), settings: MQ.settings()).hasPrefix("gh api "))
        XCTAssertEqual(GitHubCLIQueueClient.openHeadsArguments(repository: "acme/widgets"),
                       ["api", "--hostname", "github.com", "--paginate", "repos/acme/widgets/pulls?state=open&per_page=100",
                        "--jq", #".[] | "\(.number) \(.head.sha)""#])
        XCTAssertEqual(arguments(.openPullRequest(base: "main", head: branch, title: "T", body: "@B")),
                       post + ["repos/acme/widgets/pulls", "-f", "base=main", "-f", "head=\(branch)", "-f", "title=T", "-f", "body=@B"])
        XCTAssertEqual(arguments(.closePullRequest(number: 900)),
                       ["api", "--hostname", "github.com", "--method", "PATCH", "repos/acme/widgets/pulls/900", "-f", "state=closed"])

        func data(_ json: String) -> Data { Data(json.utf8) }
        XCTAssertEqual(MergeQueue.parseOpenHeads(data("12 \(a)\n14 \(b)\n")), [12: a, 14: b])
        XCTAssertEqual(MergeQueue.parseOpenHeads(data("")), [:])
        XCTAssertNil(MergeQueue.parseOpenHeads(data("12 \(a)\n{\"message\":\"Server Error\"}\n")), "a page that isn’t the list: no list")
        XCTAssertEqual(MergeQueue.parseViewer(data(#"{"id":7,"login":"octo","name":"Octo Cat"}"#)),
                       MergeQueue.Identity(name: "Octo Cat", email: "7+octo@users.noreply.github.com"))
        XCTAssertEqual(MergeQueue.parseViewer(data(#"{"id":7,"login":"octo","name":null}"#))?.name, "octo")
        XCTAssertNil(MergeQueue.parseViewer(data(#"{"login":"octo"}"#)))
        XCTAssertEqual(MergeQueue.parseBranchTip(data(#"{"data":{"repository":{"ref":null}}}"#)), .some(nil))
        XCTAssertEqual(MergeQueue.parseBranchTip(data(#"{"data":{"repository":{"ref":{"target":{"oid":"\#(a)"}}}}}"#)), .some(a))
        XCTAssertNil(MergeQueue.parseBranchTip(data(#"{"data":{"repository":{}}}"#)))

        let node = #"{"number":900,"state":"OPEN","isDraft":false,"url":"https://github.com/acme/widgets/pull/900","#
            + #""headRefName":"nirux-train/queue","headRefOid":"\#(c)","baseRefName":"main","#
            + #""headRepository":{"name":"widgets","owner":{"login":"acme"}},"mergeable":"MERGEABLE","isInMergeQueue":false,"#
            + #""autoMergeRequest":null,"mergeCommit":null}"#
        let found = MergeQueue.parsePullRequests(data(#"{"data":{"repository":{"pullRequests":{"nodes":["# + node + "]}}}}"))
        XCTAssertEqual(found?.map(\.number), [900])
        XCTAssertEqual(found?.first?.headOid, c)
        XCTAssertNil(MergeQueue.parsePullRequests(data(#"{"data":{"repository":{"pullRequests":{"nodes":[{"number":1}]}}}}"#)))
    }
}

/// GitHub's side of a train's calls and git's on this Mac: the train
/// composed and pushed, the trains' pull requests (#900, #901…), and pull
/// requests marked merged once their heads land.
private struct TrainGitHub {
    var world: MQ.World
    /// Heads that conflict with the base.
    var conflicts: Set<String> = []
    /// Heads that conflict with another once that one is merged.
    var clashes: [String: String] = [:]
    /// Heads built on another commit: it lands with them.
    var holds: [String: String] = [:]
    /// What git fails with instead of composing.
    var gitFailure: String?
    /// What each train was composed from.
    private(set) var requests: [MergeQueue.CompositionRequest] = []
    /// Heads that turn red any train holding them.
    var failing: Set<String> = []
    /// The last train's pull request.
    private(set) var trainNumber = 899
    /// The heads merged into each commit made: its files.
    private var contents: [String: Set<String>] = [:]
    var marksMerged = true
    /// Agents' pushes once the train's pull request is open.
    var pushesAfterOpen: [Int: String] = [:]
    var pushToTrainAfterOpen: String?
    /// Pull requests someone opens once the train's is open.
    var opensAfterOpen: [Int: String] = [:]
    /// Branch protection refuses the train's merge.
    var refusesMerge = false
    /// The train's merge holds other files than its head.
    var landsOtherFiles = false
    /// Heads whose rerun of failed jobs passes; any other's ends so again.
    var rerunsGreen: Set<String> = []
    var rerunConclusion = "FAILURE"
    /// What gh answers a rerun it sent.
    var rerunAnswer = MergeQueue.MutationResult.sent
    var refusesClose = false
    /// Agents' pushes between the last check and the train's merge.
    var pushesAfterLanding: [Int: String] = [:]
    /// The first read of the train's pull request misses it.
    var hidesTrainOnce = false
    /// Reads of a train's branch that don't show it yet.
    /// The train head's checks at each read of them, then the world's.
    var trainChecks: [MergeQueue.CommitChecks] = []
    /// Each head's merge commit in the train.
    private(set) var partCommits: [String: String] = [:]
    private var lastMerge: String?
    private var made = 0

    init(world: MQ.World) {
        self.world = world
    }

    /// The `n`th commit made, by git or by GitHub: "0000001eee…".
    static func commit(_ number: Int) -> String {
        String(format: "%07x", number) + String(repeating: "e", count: 33)
    }

    private mutating func newCommit() -> String {
        made += 1
        return Self.commit(made)
    }

    private func tree(of commit: String) -> String {
        contents[commit, default: []].sorted().joined(separator: "+")
    }

    /// The world a read sees, with the train git composes for it and what GitHub shows late.
    mutating func world(for reads: [MergeQueue.Read]) -> MQ.World {
        for case .composition(let request) in reads { world.compositions[request] = compose(request) }
        var shown = world
        if hidesTrainOnce, reads.contains(where: { if case .pullRequests = $0 { true } else { false } }) {
            hidesTrainOnce = false
            shown.pullRequests[trainNumber] = nil
        }
        if let head = world.pullRequests[trainNumber]?.headOid, reads.contains(.checks(head)), !trainChecks.isEmpty {
            shown.checks[head] = trainChecks.removeFirst()
        }
        return shown
    }

    /// git as scripted: the riders merged in their order, those built on
    /// another after it; a head in `conflicts`, or one that clashes with a
    /// rider merged before it, stays out.
    private mutating func compose(_ request: MergeQueue.CompositionRequest) -> MergeQueue.CompositionAnswer {
        requests.append(request)
        if let gitFailure { return .failed(gitFailure) }
        let paths = ["Sources/App.swift"]
        var tip = request.base
        var parts: [MergeQueue.Train.Part] = []
        var leftOut: [MergeQueue.Composition.LeftOut] = []
        var commits: Set<String> = []
        var merged: [String: Int] = [:]
        for rider in request.riders.filter({ holds[$0.head] == nil }) + request.riders.filter({ holds[$0.head] != nil }) {
            if let held = holds[rider.head], merged[held] == nil {
                leftOut.append(.init(number: rider.number, reason: .needs(request.open.first { $0.value == held }?.key ?? 0)))
            } else if conflicts.contains(rider.head) {
                leftOut.append(.init(number: rider.number, reason: .conflictsWithBase(paths: paths)))
            } else if let other = clashes[rider.head].flatMap({ merged[$0] }) {
                leftOut.append(.init(number: rider.number, reason: .conflicts(with: [other], paths: paths)))
            } else {
                let commit = newCommit()
                contents[commit] = contents[tip, default: []].union([rider.head])
                world.commits[commit] = MergeQueue.CommitInfo(sha: commit, committerLogin: nil, parents: [tip, rider.head], tree: tree(of: commit))
                partCommits[rider.head] = commit
                lastMerge = commit
                parts.append(.init(number: rider.number, commit: commit))
                commits.formUnion([rider.head, commit] + (holds[rider.head].map { [$0] } ?? []))
                merged[rider.head] = rider.number
                tip = commit
            }
        }
        return .composed(MergeQueue.Composition(base: request.base, head: tip, tree: tree(of: tip), parts: parts, leftOut: leftOut,
                                                commits: commits))
    }

    mutating func apply(_ mutation: MergeQueue.Mutation) -> MergeQueue.MutationResult {
        switch mutation {
        case .publishTrain(let branch, let commit):
            guard world.branches[branch] == nil else {
                return .refused(status: nil, message: "\(branch) is already there, at another commit")
            }
            world.branches[branch] = commit
        case .openPullRequest(_, let head, _, _):
            guard let tip = world.branches[head] else { return .refused(status: 422, message: "No commits between main and \(head)") }
            trainNumber += 1
            world.pullRequests[trainNumber] = MQ.pullRequest(trainNumber, head: pushToTrainAfterOpen ?? tip, branch: head)
            if !failing.isDisjoint(with: contents[tip, default: []]) {
                world.checks[tip] = MQ.checks(MQ.checkRun(id: 9, runID: trainNumber, conclusion: "FAILURE"))
            }
            for (number, pushed) in pushesAfterOpen { world.pullRequests[number] = MQ.pullRequest(number, head: pushed) }
            for (number, head) in opensAfterOpen { world.pullRequests[number] = MQ.pullRequest(number, head: head) }
        case .merge(let number, _, _):
            if refusesMerge { return .refused(status: 405, message: "At least 1 approving review is required") }
            let base = world.mainTip
            let merged = newCommit()
            let head = world.pullRequests[number]?.headOid
            let landed = head.flatMap { contents[$0] } ?? []
            contents[merged] = landed
            world.commits[merged] = MergeQueue.CommitInfo(sha: merged, committerLogin: "web-flow", parents: [base] + [head].compactMap { $0 },
                                                          tree: landsOtherFiles ? "other" : tree(of: merged))
            world.merge(number, as: merged)
            world.pushRuns[merged] = [MQ.run(77, head: merged)]
            for (number, pushed) in pushesAfterLanding { world.pullRequests[number] = MQ.pullRequest(number, head: pushed) }
            guard marksMerged else { break }
            for (part, pullRequest) in world.pullRequests where pullRequest.isOpen && landed.contains(pullRequest.headOid) {
                guard let commit = partCommits[pullRequest.headOid] else { continue }
                world.pullRequests[part] = MQ.pullRequest(part, head: pullRequest.headOid, state: .merged, mergeCommit: commit,
                                                          parents: [base, pullRequest.headOid])
            }
        case .disarmAutoMerge:
            break
        case .closePullRequest(let number):
            if refusesClose { return .refused(status: 403, message: "Resource not accessible") }
            guard let open = world.pullRequests[number] else { return .refused(status: 404, message: "Not Found") }
            world.pullRequests[number] = MQ.pullRequest(number, head: open.headOid, branch: open.headRefName, state: .closed)
        case .deleteBranch(let name):
            guard world.branches.removeValue(forKey: name) != nil else { return .refused(status: 422, message: "Reference does not exist") }
        case .rerun:
            guard let head = lastMerge else { return .refused(status: 404, message: "Not Found") }
            world.checks[head] = rerunsGreen.contains(head) ? MQ.checks(MQ.checkRun(id: 10))
                : MQ.checks(MQ.checkRun(id: 9, conclusion: rerunConclusion), MQ.checkRun(id: 10, conclusion: rerunConclusion))
            return rerunAnswer
        case .updateBranch, .addLabel:
            return .refused(status: 422, message: "not a train's call")
        }
        return .sent
    }
}

/// The same GitHub behind the driver, as the queue's client.
private final class TrainClient: MergeQueueGitHub, @unchecked Sendable {
    let isDryRun = false
    private let lock = NSLock()
    private var github: TrainGitHub
    private var made: [MergeQueue.Mutation] = []
    private var clones: [[String]] = []

    /// Compositions git doesn't answer before `release`.
    private var held: [MergeQueue.CompositionRequest: DispatchSemaphore] = [:]

    init(_ github: TrainGitHub) { self.github = github }

    func update(_ change: (inout TrainGitHub) -> Void) { lock.withLock { change(&github) } }
    func hold(_ request: MergeQueue.CompositionRequest) { lock.withLock { held[request] = DispatchSemaphore(value: 0) } }
    func release(_ request: MergeQueue.CompositionRequest) { lock.withLock { held.removeValue(forKey: request) }?.signal() }

    var mutations: [MergeQueue.Mutation] { lock.withLock { made } }
    /// The folders each train was composed with.
    var composedWith: [[String]] { lock.withLock { clones } }

    func read(_ read: MergeQueue.Read, settings: BoardConfig.QueueSettings) -> Result<MergeQueue.ReadResult, GitHub.CLI.Failure> {
        lock.withLock {
            if case .triage = read { return .failure(.unreadable("the CI triage isn’t a GitHub read")) }
            return github.world.answer(read).map { .success($0) } ?? .failure(.noAnswer("unscripted \(read)"))
        }
    }

    func compose(
        _ request: MergeQueue.CompositionRequest, folders: [String], settings: BoardConfig.QueueSettings
    ) -> MergeQueue.CompositionAnswer {
        lock.withLock { held[request] }?.wait()
        return lock.withLock {
            clones.append(folders)
            return github.world(for: [.composition(request)]).compositions[request] ?? .failed("unscripted")
        }
    }

    func mutate(_ mutation: MergeQueue.Mutation, settings: BoardConfig.QueueSettings) -> MergeQueue.MutationResult {
        lock.withLock {
            made.append(mutation)
            return github.apply(mutation)
        }
    }

    func commandLine(_ mutation: MergeQueue.Mutation, settings: BoardConfig.QueueSettings) -> String { "gh \(mutation)" }
}

/// The queue's waits between two looks, each over when the test says.
private final class HeldWaits: @unchecked Sendable {
    private let lock = NSLock()
    private var held: [@MainActor @Sendable () -> Void] = []

    func hold(_ work: @escaping @MainActor @Sendable () -> Void) { lock.withLock { held.append(work) } }

    @MainActor
    func end() {
        let due = lock.withLock {
            defer { held = [] }
            return held
        }
        due.forEach { $0() }
    }
}

private final class Asked: @unchecked Sendable {
    private let lock = NSLock()
    private var asked: [String] = []
    var all: [String] { lock.withLock { asked } }
    func add(_ question: String) { lock.withLock { asked.append(question) } }
}

extension MQ.Harness {
    /// Answers reads and makes calls on GitHub until `isDue`.
    fileprivate mutating func run(_ github: inout TrainGitHub, until isDue: (MQ.Harness) -> Bool) {
        for _ in 0..<500 {
            if isDue(self) { return }
            guard engine.request != nil else { return XCTFail("the queue ended first") }
            step(&github)
        }
        XCTFail("never got there")
    }

    /// Answers reads from GitHub's world and makes each call there, until
    /// the queue ends.
    fileprivate mutating func drive(_ github: inout TrainGitHub, limit: Int = 500) {
        for _ in 0..<limit {
            guard engine.request != nil else { return }
            step(&github)
        }
        XCTFail("the queue never ended")
    }

    /// The pending call made on GitHub, or the pending reads answered from it.
    fileprivate mutating func step(_ github: inout TrainGitHub) {
        if let mutation = pendingMutation {
            mutated(github.apply(mutation))
        } else if let reads = pendingReads {
            answer(github.world(for: reads))
        }
    }
}
