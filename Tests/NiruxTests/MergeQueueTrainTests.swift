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
        var without = self.queue()
        var taken = stacked
        without.run(&taken) { $0.engine.train?.step == .waitingForChecks }
        without.send(.takeBack([14]))
        without.drive(&taken)
        XCTAssertEqual(without.stopReason?.isOnTakenBack, true, String(describing: without.stopReason))
        XCTAssertEqual(taken.world.pullRequests[12]?.state, .open)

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
        queue.send(.add([MQ.entry(18, head: e)], by: .lead))
        XCTAssertTrue(queue.noted("Confirmed #18 again at its new head, by Lead"))
        XCTAssertTrue(queue.engine.addedByLead)
        XCTAssertEqual(queue.engine.entries.count, 4)
        XCTAssertEqual(queue.engine.startCount, 2, "the Start's own, whatever was added")

        queue.drive(&github)
        XCTAssertEqual(queue.phase, .finished, String(describing: queue.stopReason))
        XCTAssertEqual(github.requests.map { $0.riders.map(\.number) }, [[12, 14], [16, 18]])
        XCTAssertEqual(github.requests.last?.riders.map(\.head), [c, e])
        XCTAssertEqual(github.requests.last?.base, queue.engine.pastTrains.first?.mergeCommit, "composed on the base's tip once the train landed")
        XCTAssertEqual(queue.engine.pastTrains.map(\.commits), [[]], "a train that is over keeps no commit to guard")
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
            stateDirectory: root.appendingPathComponent("state"), lockFolder: root.appendingPathComponent("locks"),
            gate: { _ in nil }
        )
        queue.beginActivity = { NSObject() }
        queue.endActivity = { _ in }
        let time = MergeQueueFlowTests.VirtualClock()
        let waits = HeldWaits()
        queue.clock = waits.clock(time)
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

        XCTAssertNil(queue.start(settings: MQ.settings(), entries: [MQ.entry(12, head: a)], cadence: .train, pass: .yes))
        advance(to: "train #900 open") { queue.engine?.train?.number == 900 }
        XCTAssertNil(queue.add(settings: MQ.settings(), entries: [MQ.entry(16, head: c)], pass: .yes))
        let first = try XCTUnwrap(queue.engine?.forecastRequest)
        client.hold(first)
        forecast("first")

        // Its agent pushes a fix, confirmed while git still tries the old head.
        client.update { $0.world.push(16, head: e) }
        XCTAssertNil(queue.add(settings: MQ.settings(), entries: [MQ.entry(16, head: e)], pass: .yes))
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
        XCTAssertEqual(MergeQueue.leadEndNotice(repository: "acme/widgets", phase: stopped, isLeads: true, merged: [12], waiting: [16, 18],
                                                listIsLeads: false, current: 14)?.hasSuffix(" #16, #18 waited for the next train: queue "
            + "them again. The Board's list is the user's now, so queue_merge would be refused: suggest yours to them in this "
            + "conversation."), true)
        // A stop that leaves its train to resume: the train stays, and those behind it with it.
        let resume = " its train stays open. Once that is over, queue_merge its pull requests again with cadence train: that resumes it."
        let notice = { (kind: MergeQueue.StopReason.Kind, resumes: Int?) in
            MergeQueue.leadEndNotice(repository: "acme/widgets", phase: .stopped(MergeQueue.StopReason(kind: kind, message: "Stopped.")),
                                     isLeads: true, merged: [], waiting: [16], current: nil,
                                     resumable: resumes.map { MergeQueue.Train(branch: "train", base: "0", head: "1", resumes: $0) })
        }
        XCTAssertEqual(notice(.runner, 0), "The merge queue of acme/widgets stopped (runner). GitHub gave its jobs no runner and nothing "
            + "failed:" + resume)
        XCTAssertEqual(notice(.github, 2), "The merge queue of acme/widgets stopped (github). GitHub didn't answer:" + resume)
        let late = "The merge queue of acme/widgets stopped (checksUnfinished). Its checks weren't done at the checks timeout and nothing "
            + "failed: its train stays open"
        XCTAssertEqual(notice(.checksUnfinished, 0), late + ". Now, or once they are done, queue_merge its pull requests again with "
            + "cadence train: that resumes it.")
        XCTAssertEqual(notice(.checksUnfinished, MergeQueue.Limits.leadResumes), late + ", resumed 3 times already: tell the user, who "
            + "presses Resume on the Board.", "the Lead's call would be refused")
        // One that leaves none: the Lead queues again, those that waited too.
        XCTAssertEqual(notice(.runner, nil), "The merge queue of acme/widgets stopped (runner). GitHub gave its jobs no runner and nothing "
            + "failed: queue_merge its pull requests again once runners are back. #16 waited for the next train: queue it again.")
        XCTAssertNil(notice(.interrupted, 0), "a quit is the user's own, like a Stop")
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

    /// At every moment of a train, a call to GitHub under way or not: out as long as the queue says it can leave, landed after.
    func testAPullRequestTakenBackAtAnyMomentLeavesAndTheOthersLandWithoutIt() {
        var moments = (out: 0, landed: 0)
        for moment in 0... {
            var github = TrainGitHub(world: world())
            var queue = queue([12, 14, 16])
            for _ in 0..<moment where queue.engine.request != nil { queue.step(&github) }
            guard queue.engine.request != nil else { break }
            let leaves = queue.engine.canLeave(14)
            queue.send(.takeBack([14]))
            queue.drive(&github)

            XCTAssertEqual(queue.phase, .finished, "moment \(moment): \(queue.phase)")
            XCTAssertEqual(github.world.pullRequests[14]?.state, leaves ? .open : .merged, "moment \(moment)")
            XCTAssertEqual([12, 16].map { github.world.pullRequests[$0]?.state }, [.merged, .merged], "moment \(moment)")
            XCTAssertEqual(queue.engine.isTakenBack(14), leaves, "moment \(moment)")
            XCTAssertEqual(github.world.pullRequests.values.filter { $0.number >= 900 && $0.isOpen }.map(\.number), [], "moment \(moment)")
            XCTAssertEqual(github.world.branches.keys.filter { $0.hasPrefix(branch) }, [], "moment \(moment)")
            XCTAssertTrue(queue.noted("Finished: \(leaves ? 2 : 3) merged"), "moment \(moment)")
            if leaves { moments.out += 1 } else { moments.landed += 1 }
        }
        XCTAssertGreaterThan(moments.out, 8, "from the start to the merge")
        XCTAssertGreaterThan(moments.landed, 2, "from the merge on")
    }

    func testARedTrainsOtherPullRequestIsntBlamedForTheOneTakenBackWhileItCloses() {
        var github = TrainGitHub(world: world())
        github.failing = [b]
        var queue = queue()
        queue.run(&github) { $0.pendingMutation == .closePullRequest(number: 900) }
        queue.send(.takeBack([14]))
        queue.drive(&github)
        XCTAssertEqual(queue.phase, .finished)
        XCTAssertEqual(queue.engine.entries.map(\.step), [.done, .stopped(.takenBack)])
        XCTAssertEqual(github.requests.map { $0.riders.map(\.number) }, [[12, 14], [12]])
    }

    func testOneTakenBackLeavesTheNextTrainAndRidesAgainOnceConfirmed() throws {
        var github = TrainGitHub(world: world())
        var queue = queue()
        queue.run(&github) { $0.engine.train?.step == .waitingForChecks }
        queue.send(.add([MQ.entry(16, head: c), MQ.entry(18, head: d)]))
        queue.send(.takeBack([16]))
        XCTAssertEqual(queue.engine.forecastRequest?.riders.map(\.number), [18])
        XCTAssertEqual(queue.engine.train?.number, 900, "the train that runs doesn't hold it")
        queue.send(.add([MQ.entry(16, head: c)]))
        queue.send(.takeBack([14]))
        XCTAssertNil(queue.engine.problem(adding: [MQ.entry(14, head: b)]), "its train closes")
        queue.send(.add([MQ.entry(14, head: b)]))
        queue.drive(&github)
        XCTAssertEqual(queue.phase, .finished)
        XCTAssertEqual(github.requests.map { $0.riders.map(\.number) }, [[12, 14], [12], [18, 16, 14]])
    }

    /// The train's rerun was sent: until GitHub answers, nothing closes it.
    func testOneThatStillLeavesItsTrainIsAddedAgainOnceTheTrainCloses() {
        let head = TrainGitHub.commit(2)
        var world = world()
        world.checks[head] = MQ.checks(MQ.checkRun(id: 9, conclusion: "FAILURE"))
        world.triage = .verdict(.flaky(reason: "a runner lost its connection"))
        var github = TrainGitHub(world: world)
        github.refusesRerun = true
        var queue = queue(triagesFlakes: true)
        queue.run(&github) { if case .rerun? = $0.pendingMutation { true } else { false } }
        queue.send(.takeBack([14]))
        XCTAssertEqual(queue.engine.problem(adding: [MQ.entry(14, head: b)]), "#14 is still leaving its train: add it again in a moment.")
        queue.step(&github)
        XCTAssertEqual(queue.pendingMutation, .closePullRequest(number: 900), "whatever GitHub answered")
        queue.drive(&github)
        XCTAssertEqual(queue.engine.entries.map(\.step), [.done, .stopped(.takenBack)])
    }

    /// Left out of a train for its conflict, it rides again with the next one.
    func testOneTakenBackAfterItsConflictRidesNoTrain() {
        var github = TrainGitHub(world: world())
        github.conflicts = [b]
        var queue = queue([12, 14, 16])
        queue.run(&github) { $0.engine.train?.step == .waitingForChecks }
        XCTAssertTrue(queue.engine.canLeave(14))
        queue.send(.takeBack([14]))
        github.conflicts = []
        queue.drive(&github)
        XCTAssertEqual(queue.phase, .finished)
        XCTAssertEqual(queue.engine.entries.map(\.step), [.done, .stopped(.takenBack), .done])
        XCTAssertEqual(github.requests.map { $0.riders.map(\.number) }, [[12, 14, 16]])
    }

    /// Its branch is being pushed: no train of its own says yet what holds it.
    func testAYesTakenBackWhileTheTrainIsPushed() {
        func pushing() -> (MQ.Harness, TrainGitHub) {
            var github = TrainGitHub(world: world()), queue = queue()
            queue.run(&github) { if case .publishTrain? = $0.pendingMutation { true } else { false } }
            queue.send(.takeBack([14]))
            return (queue, github)
        }
        var (again, github) = pushing()
        XCTAssertEqual(again.engine.problem(adding: [MQ.entry(14, head: b)]), "#14 is still leaving its train: add it again in a moment.")
        again.drive(&github)
        XCTAssertEqual(again.engine.entries.map(\.step), [.done, .stopped(.takenBack)])

        var (stopped, left) = pushing()
        stopped.send(.stop)
        stopped.drive(&left)
        XCTAssertTrue(stopped.stopReason?.message.hasPrefix("Stopped by the user.") == true, String(describing: stopped.phase))
        XCTAssertEqual(left.world.pullRequests[14]?.state, .open)
    }

    /// All of its merge or nothing: without one of them it is made again, and a stop leaves it to resume.
    func testATrainTheGateKeepsBack() throws {
        func atItsMerge() -> (MQ.Harness, TrainGitHub) {
            var github = TrainGitHub(world: world()), queue = queue()
            queue.run(&github) { if case .merge? = $0.pendingMutation { true } else { false } }
            return (queue, github)
        }
        var (refused, github) = atItsMerge()
        refused.mutated(.withheld(.init(refused: [14])))
        XCTAssertEqual(refused.pendingMutation, .closePullRequest(number: 900))
        refused.drive(&github)
        XCTAssertEqual(refused.phase, .finished)
        XCTAssertEqual(refused.engine.entries.map(\.step), [.done, .stopped(.takenBack)])
        XCTAssertEqual(github.requests.map { $0.riders.map(\.number) }, [[12, 14], [12]])

        var (both, closed) = atItsMerge()
        both.mutated(.withheld(.init(refused: [12, 14])))
        both.drive(&closed)
        XCTAssertEqual(both.phase, .finished)
        XCTAssertEqual(closed.world.pullRequests[900]?.state, .closed)

        for (leaving, riding) in [(Set<Int>(), [12, 14]), ([14], [12])] {
            var (stopped, left) = atItsMerge()
            stopped.mutated(.withheld(.init(refused: leaving, stop: .withheld("A setting is off."))))
            stopped.drive(&left)
            XCTAssertEqual(stopped.stopReason?.isWithheld, true)
            XCTAssertEqual(left.world.pullRequests[900]?.state, .open)
            let saved = MergeQueue.SavedQueue(engine: stopped.engine, dryRun: false, savedAt: Date())
            XCTAssertEqual(saved.resumableTrain?.number, 900)
            XCTAssertEqual(saved.riding, riding)
            XCTAssertEqual(saved.train?.step, leaving.isEmpty ? .waitingForChecks : .closing(.takenBack), "an older Nirux resumes no other step")
        }
    }

    func testATrainThatCantBeClosedAfterAYesTakenBackStopsTheQueueAndNamesIt() {
        var github = TrainGitHub(world: world())
        github.refusesClose = true
        var queue = queue()
        queue.run(&github) { $0.engine.train?.step == .waitingForChecks }
        queue.send(.takeBack([14]))
        queue.drive(&github)
        XCTAssertEqual(queue.stopReason?.message, "The user said no to a pull request train #900 holds. Nirux couldn’t close "
            + "train #900: HTTP 403: Resource not accessible. Train #900 stays open on GitHub: close it rather than merge it.")
        XCTAssertEqual(queue.stopReason?.isProblem, true)
        XCTAssertEqual(github.world.pullRequests[12]?.state, .open)
    }

    func testAPausedTrainResumesWithoutOneTakenBackMeanwhile() throws {
        var (queue, github) = waitingForARunner()
        queue.send(.quit)
        var saved = MergeQueue.SavedQueue(engine: queue.engine, dryRun: false, savedAt: Date())
        XCTAssertTrue(saved.resumes(14))
        XCTAssertTrue(saved.takeBack([14]))
        XCTAssertFalse(saved.resumes(14))
        XCTAssertEqual(MergeQueue.NextList(leftBy: saved).numbers, [12])
        XCTAssertEqual(saved.riding, [12])

        var resumed = try resume(JSONDecoder().decode(MergeQueue.SavedQueue.self, from: JSONEncoder().encode(saved)), selection: [12])
        XCTAssertEqual(resumed.pendingMutation, .closePullRequest(number: 900))
        resumed.drive(&github)
        XCTAssertEqual(resumed.phase, .finished)
        XCTAssertEqual([12, 14].map { github.world.pullRequests[$0]?.state }, [.merged, .open])

        XCTAssertTrue(try XCTUnwrap(saved.stopReason).message.hasSuffix(Self.resumeHint))
        XCTAssertTrue(saved.takeBack([12]))
        XCTAssertNil(saved.resumableTrain, "nobody left to land")
        let left = try XCTUnwrap(saved.stopReason)
        XCTAssertFalse(left.message.contains("Resume takes it up"), left.message)
        XCTAssertTrue(left.message.hasSuffix(" Train #900 stays open on GitHub: close it rather than merge it."), left.message)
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
            client: client, local: local, clock: MergeQueueFlowTests.VirtualClock().queueClock, gate: { _ in nil }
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
        let lintRuns = MQ.checks(MQ.checkRun(id: 9, conclusion: "CANCELLED"),
                                 MQ.checkRun(id: 11, name: "lint", status: "IN_PROGRESS", conclusion: nil))
        cancelled.trainChecks = [lintRuns, lintRuns]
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

        // Cancelled again, and GitHub doesn't say for want of a runner: no split mends it.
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

    // MARK: No runner (runs 49345545630 and 49360612773: cancelled after 15 minutes, no step, no runner)

    /// A job as GitHub showed those it cancelled for want of a macOS runner.
    private static let starved = MergeQueue.Job(conclusion: "cancelled", steps: 0, hasRunner: false, failures: [
        "The job was not acquired by Runner of type hosted even after multiple attempts",
    ])

    private func cancelled(_ id: Int) -> MergeQueue.CommitChecks { MQ.checks(MQ.checkRun(id: id, conclusion: "CANCELLED")) }

    /// What a stop that leaves train #900 to be resumed says of it.
    private static let resumeHint = " Train #900 stays open on GitHub, with its branch: Resume takes it up where it is. Close it if you "
        + "start another queue instead."

    /// `saved`'s train, resumed.
    private func resume(_ saved: MergeQueue.SavedQueue, selection: [Int] = [12, 14], byLead: Bool = false) throws -> MQ.Harness {
        var queue = MQ.Harness(entries: [], cadence: .train)
        queue.engine = try XCTUnwrap(MergeQueue.Engine(resuming: saved, settings: MQ.settings(), selection: selection, byLead: byLead,
                                                       triagesFlakes: false))
        queue.send(.resume)
        return queue
    }

    private func reruns(_ queue: MQ.Harness) -> Int { queue.mutations.filter { if case .rerun = $0 { true } else { false } }.count }

    /// A train whose first rerun got no runner either, waiting before its second.
    private func waitingForARunner() -> (queue: MQ.Harness, github: TrainGitHub) {
        var world = world()
        world.checks[TrainGitHub.commit(2)] = cancelled(9)
        world.jobs = [9: Self.starved, 19: Self.starved]
        var github = TrainGitHub(world: world)
        github.reruns = [cancelled(19)]
        var queue = queue()
        queue.run(&github) { $0.engine.train?.step == .waitingForRunner(retry: 2, minutes: 2) }
        return (queue, github)
    }

    func testJobsGitHubGaveNoRunnerRunAgainOnTheSameTrainUntilOneComes() throws {
        var (queue, github) = waitingForARunner()
        XCTAssertEqual(queue.pendingDelay, 120, "the second rerun waits two minutes")
        XCTAssertEqual(queue.engine.statusText, "waiting 2 minutes to run again the jobs of train #900, which GitHub gave no runner, "
            + "try 2 of 5 (#12, #14)")
        github.world.jobs[29] = Self.starved
        github.reruns = [cancelled(29), MQ.checks(MQ.checkRun(id: 39))]
        queue.drive(&github)

        XCTAssertEqual(queue.phase, .finished)
        XCTAssertEqual(queue.engine.entries.map(\.step), [.done, .done])
        let head = MergeQueue.Engine.short(TrainGitHub.commit(2))
        XCTAssertEqual(queue.mutations.map(MergeQueue.Engine.describe), [
            "push of the new branch \(branch) at \(head)", "pull request of \(branch) into main",
            "rerun of run 900", "rerun of run 900", "rerun of run 900",
            "merge of #900 at \(head)", "deletion of branch \(branch)",
        ], "one train, one pull request, the same commit all along")
        XCTAssertEqual(queue.notes.map(\.message).filter { $0.hasPrefix("GitHub gave no runner") }, [
            "GitHub gave no runner to Tests / test (run 900): running them again now, try 1 of 5",
            "GitHub gave no runner to Tests / test (run 900): running them again in 2 minutes, try 2 of 5",
            "GitHub gave no runner to Tests / test (run 900): running them again in 5 minutes, try 3 of 5",
        ])
    }

    /// The queue as a launch of Nirux finds it in `root`.
    @MainActor
    private func launch(
        _ client: TrainClient, root: URL, time: MergeQueueFlowTests.VirtualClock, waits: HeldWaits
    ) -> MergeQueueController {
        let queue = MergeQueueController(
            projectID: "project", repository: MQ.widgets, client: client,
            local: MergeQueueLocalAccess(folders: { [] }, busyAgents: { _, _ in [] }, reviewTasks: { [] }),
            stateDirectory: root.appendingPathComponent("state"), lockFolder: root.appendingPathComponent("locks"),
            gate: { _ in nil }
        )
        queue.beginActivity = { NSObject() }
        queue.endActivity = { _ in }
        queue.clock = waits.clock(time)
        return queue
    }

    @MainActor
    private func advance(_ waits: HeldWaits, to state: String, _ isThere: () -> Bool) {
        waitUntil(state) {
            if isThere() { return true }
            waits.end()
            return false
        }
    }

    /// The pause outlives Nirux: the next launch finds the train where it was.
    @MainActor
    func testAPausedTrainIsResumedAfterARestartWithTheSameSettingsAndList() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("nirux-train-resume-\(UUID().uuidString)")
        defer {
            MergeQueueController.waitForFiles()
            try? FileManager.default.removeItem(at: root)
        }
        let head = TrainGitHub.commit(2)
        var world = world()
        world.checks[head] = cancelled(9)
        world.jobs = Dictionary(uniqueKeysWithValues: stride(from: 9, through: 59, by: 10).map { ($0, Self.starved) })
        var github = TrainGitHub(world: world)
        github.reruns = stride(from: 19, through: 59, by: 10).map(cancelled)
        let client = TrainClient(github)
        let time = MergeQueueFlowTests.VirtualClock()
        let waits = HeldWaits()
        func launch() -> MergeQueueController { self.launch(client, root: root, time: time, waits: waits) }
        func advance(to state: String, _ isThere: () -> Bool) { self.advance(waits, to: state, isThere) }
        func count(_ isOne: (MergeQueue.Mutation) -> Bool) -> Int { client.mutations.filter(isOne).count }

        let first = launch()
        XCTAssertNil(first.start(settings: MQ.settings(), entries: [MQ.entry(12, head: a), MQ.entry(14, head: b)], cadence: .train, pass: .yes))
        advance(to: "the pause") { !first.isRunning }
        XCTAssertEqual(first.saved?.stopReason?.kind, .runner)
        XCTAssertEqual(first.resumableTrain?.number, 900, "Resume is offered without a restart too")
        let paused = try XCTUnwrap(first.saved)
        XCTAssertEqual(client.mutations.count, 7, "the train, its pull request and five reruns: nothing closed")
        let branch = try XCTUnwrap(first.saved?.train?.branch)

        MergeQueueController.waitForFiles()
        let second = launch()
        XCTAssertEqual(second.resumableTrain?.number, 900)
        XCTAssertEqual(second.resumableTrain(with: MQ.settings())?.number, 900)
        XCTAssertNil(second.resumableTrain(with: MQ.settings(requiredChecks: ["test", "lint"])), "the Lead starts a queue then, as any other")
        if case .invalidSettings? = second.resume(settings: MQ.settings(requiredChecks: ["test", "lint"]), pass: .yes) {} else {
            XCTFail("other Board Settings are confirmed again")
        }
        second.removeFromSelection(14)
        XCTAssertNil(second.resumableTrain, "a list without one of its pull requests is another queue")
        XCTAssertNotNil(second.resume(settings: MQ.settings(), pass: .yes))
        XCTAssertFalse(second.isRunning)
        XCTAssertEqual(client.mutations.count, 7, "a refused Resume calls nothing")
        second.addToSelection(14, repository: MQ.widgets)

        client.update {
            $0.reruns = [MQ.checks(MQ.checkRun(id: 69, conclusion: "CANCELLED")), MQ.checks(MQ.checkRun(id: 79))]
            $0.world.jobs[69] = Self.starved
        }
        XCTAssertNil(second.resume(settings: MQ.settings(), pass: .yes))
        XCTAssertEqual(second.resume(settings: MQ.settings(), pass: .yes), .alreadyRunning)

        // Nirux quits while the train waits for a runner once more: it is left as it is, and the launch after takes it up.
        advance(to: "the wait for a runner") { if case .waitingForRunner? = second.engine?.train?.step { true } else { false } }
        second.stop(quitting: true)
        waitUntil("the queue stopped by the quit") { !second.isRunning }
        XCTAssertEqual(second.saved?.stopReason?.kind, .interrupted)
        XCTAssertEqual(client.world.pullRequests[900]?.state, .open)
        MergeQueueController.waitForFiles()
        let third = launch()
        XCTAssertEqual(third.resumableTrain?.resumes, 1)
        XCTAssertNil(third.resume(settings: MQ.settings(), pass: .yes))
        advance(to: "the train on the base") { !third.isRunning }
        XCTAssertEqual(third.engine?.phase, .finished)
        XCTAssertEqual(third.engine?.entries.map(\.step), [.done, .done])
        XCTAssertEqual(count { if case .publishTrain = $0 { true } else { false } }, 1, "the train composed at Start")
        XCTAssertEqual(count { if case .openPullRequest = $0 { true } else { false } }, 1)
        XCTAssertEqual(count { if case .rerun = $0 { true } else { false } }, 7, "one more rerun of the same run at each Resume")
        XCTAssertEqual(client.mutations.suffix(2).map(MergeQueue.Engine.describe),
                       ["merge of #900 at \(MergeQueue.Engine.short(head))", "deletion of branch \(branch)"])
        MergeQueueController.waitForFiles()
        let fourth = launch()
        XCTAssertNil(fourth.resumableTrain, "a train that landed is over")

        // A Start in place of a train left to resume closes nothing: the journal says that train stays open.
        let files = try XCTUnwrap(fourth.files)
        paused.save(to: files.state)
        fourth.reloadSaved()
        XCTAssertEqual(fourth.resumableTrain?.number, 900)
        XCTAssertNil(fourth.start(settings: MQ.settings(), entries: [MQ.entry(16, head: c)], cadence: .train, pass: .yes))
        MergeQueueController.waitForFiles()
        let journal = try String(contentsOf: files.journal, encoding: .utf8)
        XCTAssertTrue(journal.contains("Started in place of train #900 left to resume. Train #900 stays open on GitHub: close it rather "
                + "than merge it."), journal)
        fourth.stop()
        advance(to: "that queue's end") { !fourth.isRunning }
    }

    func testATrainThatNeverGetsARunnerPausesAsItIsAndResumesWithoutASecondStart() throws {
        let head = TrainGitHub.commit(2)
        var world = world()
        world.checks[head] = cancelled(9)
        world.jobs = Dictionary(uniqueKeysWithValues: stride(from: 9, through: 59, by: 10).map { ($0, Self.starved) })
        var github = TrainGitHub(world: world)
        github.reruns = stride(from: 19, through: 59, by: 10).map(cancelled)
        var queue = queue()
        queue.drive(&github)

        XCTAssertEqual(queue.stopReason?.kind, .runner)
        XCTAssertEqual(queue.stopReason?.message, "GitHub gave no runner to Tests / test of train #900 (run 900) at 0000002: 5 reruns got "
            + "none either. Nothing failed." + Self.resumeHint)
        XCTAssertEqual(reruns(queue), 5)
        XCTAssertEqual(github.world.pullRequests[900]?.state, .open)
        XCTAssertEqual(github.world.branches[branch], head)
        XCTAssertEqual(queue.mutations.count, 7, "nothing closed, nothing deleted")

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("train-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        MergeQueue.SavedQueue(engine: queue.engine, dryRun: false, savedAt: Date()).save(to: url)
        let saved = try XCTUnwrap(MergeQueue.SavedQueue.load(from: url))
        XCTAssertEqual(saved.resumableTrain?.number, 900)
        XCTAssertTrue(saved.ran(with: MQ.settings()))
        XCTAssertFalse(saved.ran(with: MQ.settings(requiredChecks: ["test", "lint"])), "other settings are confirmed again")

        var resumed = try resume(saved)
        github.reruns = [MQ.checks(MQ.checkRun(id: 69))]
        resumed.drive(&github)
        XCTAssertEqual(resumed.phase, .finished)
        XCTAssertTrue(resumed.noted("Resumed at 0000002 with #12, #14"))
        XCTAssertEqual(resumed.mutations.map(MergeQueue.Engine.describe), [
            "rerun of run 900", "merge of #900 at 0000002", "deletion of branch \(branch)",
        ])
        XCTAssertEqual(resumed.engine.entries.map(\.step), [.done, .done])
    }

    /// A train with more commits than the saved queue keeps can't be resumed: left without a runner, it closes as before.
    func testATrainTooLargeToResumeClosesWhenItNeverGetsARunner() {
        var world = world()
        world.checks[TrainGitHub.commit(2)] = cancelled(9)
        world.jobs = Dictionary(uniqueKeysWithValues: stride(from: 9, through: 59, by: 10).map { ($0, Self.starved) })
        var github = TrainGitHub(world: world)
        github.reruns = stride(from: 19, through: 59, by: 10).map(cancelled)
        var queue = queue()
        queue.run(&github) { $0.engine.train?.number == 900 }
        queue.engine.train?.commits.formUnion((0...MergeQueue.Train.maxSavedCommits).map(String.init))
        queue.drive(&github)
        XCTAssertEqual(queue.stopReason?.kind, .runner)
        XCTAssertEqual(reruns(queue), 5)
        XCTAssertEqual(github.world.pullRequests[900]?.state, .closed)
        XCTAssertNil(github.world.branches[branch])
        XCTAssertNil(MergeQueue.SavedQueue(engine: queue.engine, dryRun: false, savedAt: Date()).resumableTrain)
    }

    func testOnlyAJobGitHubSaysItGaveNoRunnerIsOne() throws {
        let notice = try XCTUnwrap(Self.starved.failures.first)
        XCTAssertTrue(Self.starved.gotNoRunner)
        // #1165's job 151499317345: twelve steps on a runner, cancelled by its own time limit, under the same capacity notice.
        let timedOut = MergeQueue.Job(conclusion: "cancelled", steps: 12, hasRunner: true,
                                      failures: ["The job has exceeded the maximum execution time of 30m0s", "The operation was canceled."])
        let others = [
            "cancelled by hand while queued": MergeQueue.Job(conclusion: "cancelled", steps: 0, hasRunner: false, failures: []),
            "the capacity notice alone": MergeQueue.Job(conclusion: "cancelled", steps: 0, hasRunner: false, failures: [
                "Due to capacity constraints, jobs targeting macOS arm64 runners may experience longer queue times.",
            ]),
            "timed out on a runner": timedOut,
            "a runner took it": MergeQueue.Job(conclusion: "cancelled", steps: 0, hasRunner: true, failures: [notice]),
            "a step ran": MergeQueue.Job(conclusion: "cancelled", steps: 1, hasRunner: false, failures: [notice]),
            "failed": MergeQueue.Job(conclusion: "failure", steps: 0, hasRunner: false, failures: [notice]),
        ]
        for (name, job) in others { XCTAssertFalse(job.gotNoRunner, name) }

        // Such a cancellation keeps the one rerun every cancellation had: cancelled again, its train closes.
        var world = world()
        world.checks[TrainGitHub.commit(2)] = cancelled(9)
        world.jobs = [9: timedOut, 10: timedOut]
        var github = TrainGitHub(world: world)
        github.rerunConclusion = "CANCELLED"
        var queue = queue()
        queue.drive(&github)
        XCTAssertEqual(queue.stopReason?.kind, .checks)
        XCTAssertEqual(reruns(queue), 1)
        XCTAssertEqual(github.world.pullRequests[900]?.state, .closed)
    }

    /// Jobs of two workflows: no one run holds them all to be run again, and nothing failed.
    /// #1174's train (run 49372096544): GitHub gave `test` no runner while `core`, of the same run, still ran and then
    /// passed; `package`, of another run, got none either, and neither did the second `test`.
    func testAJobWithoutARunnerRunsAgainOnceItsRunEndedAndNothingElseDoes() {
        let head = TrainGitHub.commit(2)
        let package = MQ.checkRun(id: 7, name: "package", workflow: "Package", runID: 901, conclusion: "CANCELLED")
        func checks(test: Int, _ conclusion: String, core: Int, running: Bool = false) -> MergeQueue.CommitChecks {
            MQ.checks(MQ.checkRun(id: test, conclusion: conclusion),
                      MQ.checkRun(id: core, name: "core", status: running ? "IN_PROGRESS" : "COMPLETED", conclusion: running ? nil : "SUCCESS"),
                      package)
        }
        for required in [["test"], ["test", "core"]] {
            var world = world()
            world.checks[head] = checks(test: 9, "CANCELLED", core: 8, running: true)
            world.jobs = [7: Self.starved, 9: Self.starved, 19: Self.starved]
            var github = TrainGitHub(world: world)
            // GitHub's second attempt gives the jobs it keeps a new id, their result unchanged.
            github.reruns = [checks(test: 19, "CANCELLED", core: 18), checks(test: 29, "SUCCESS", core: 28)]
            var queue = MQ.Harness(entries: [], cadence: .train)
            queue.engine = MergeQueue.Engine(settings: MQ.settings(requiredChecks: required),
                                             entries: [MQ.entry(12, head: a), MQ.entry(14, head: b)], cadence: .train, triagesFlakes: false)
            queue.start()
            var asked: [[Int]] = []
            func advance(to state: String, _ isThere: () -> Bool) {
                for _ in 0..<500 {
                    if isThere() { return }
                    guard queue.engine.request != nil else { return XCTFail("the queue ended before \(state)") }
                    asked += (queue.pendingReads ?? []).compactMap { if case .jobs(let ids) = $0 { ids } else { nil } }
                    queue.step(&github)
                }
                XCTFail("never got to \(state)")
            }

            advance(to: "the wait for core") { queue.engine.train?.step == .waitingForRunner(retry: 1, minutes: 0) }
            var polls = 0
            advance(to: "three more looks") {
                polls += 1
                return polls > 3
            }
            XCTAssertEqual(reruns(queue), 0, "GitHub runs nothing again of a run still running")
            XCTAssertEqual(queue.engine.train?.step, .waitingForRunner(retry: 1, minutes: 0))

            let ended = checks(test: 9, "CANCELLED", core: 8)
            github.world.checks[head] = ended
            XCTAssertEqual(MergeQueue.runsReplaced(byRerunOf: 900, in: ended, required: required), [9], "core's success stays")
            advance(to: "the wait before the second rerun") { queue.engine.train?.step == .waitingForRunner(retry: 2, minutes: 2) }
            XCTAssertEqual(reruns(queue), 1)
            advance(to: "the end") { queue.engine.request == nil }

            XCTAssertEqual(queue.phase, .finished, "\(required): \(String(describing: queue.stopReason))")
            XCTAssertEqual(queue.mutations.compactMap { if case .rerun(let runID) = $0 { runID } else { nil } }, [900, 900],
                           "the run of the required check, never the other one")
            XCTAssertEqual(asked, [[9], [19]], "only the required check's job is asked about, once each")
            XCTAssertEqual(github.world.pullRequests[900]?.state, .merged)
        }
    }

    func testJobsWithoutARunnerInSeveralRunsPauseTheTrainWithoutARerun() {
        var world = world()
        world.checks[TrainGitHub.commit(2)] = MQ.checks(
            MQ.checkRun(id: 9, conclusion: "CANCELLED"),
            MQ.checkRun(id: 10, name: "lint", workflow: "Lint", runID: 901, conclusion: "CANCELLED")
        )
        world.jobs = [9: Self.starved, 10: Self.starved]
        var github = TrainGitHub(world: world)
        var queue = MQ.Harness(entries: [], cadence: .train)
        queue.engine = MergeQueue.Engine(settings: MQ.settings(requiredChecks: ["test", "lint"]),
                                         entries: [MQ.entry(12, head: a), MQ.entry(14, head: b)], cadence: .train, triagesFlakes: false)
        queue.start()
        queue.drive(&github)

        XCTAssertEqual(queue.stopReason?.kind, .runner)
        XCTAssertEqual(queue.stopReason?.message, "GitHub gave no runner to Tests / test, Lint / lint of train #900 at 0000002: they come "
            + "from several workflow runs, which Nirux doesn’t run again by itself. Run them again on GitHub. Nothing failed."
            + Self.resumeHint)
        XCTAssertEqual(reruns(queue), 0)
        XCTAssertEqual(github.world.pullRequests[900]?.state, .open)
        XCTAssertEqual(github.world.branches[branch], TrainGitHub.commit(2))
    }

    func testAWaitForARunnerEndsOnAPushOrAStopAndNeverRerunsTwice() throws {
        let head = TrainGitHub.commit(2)
        // A push to a pull request of the batch: its train is moot, and closes.
        var (pushed, github) = waitingForARunner()
        github.world.push(14, head: e)
        pushed.drive(&github)
        XCTAssertEqual(pushed.stopReason?.kind, .changed)
        XCTAssertEqual(github.world.pullRequests[900]?.state, .closed)
        XCTAssertEqual(reruns(pushed), 1)

        // Stop: nothing more is sent, and the stop is the user's, not one to resume.
        var (stopped, _) = waitingForARunner()
        stopped.send(.stop)
        XCTAssertEqual(stopped.stopReason?.kind, .user)
        XCTAssertNil(stopped.engine.request)
        XCTAssertNil(MergeQueue.SavedQueue(engine: stopped.engine, dryRun: false, savedAt: Date()).resumableTrain)
        XCTAssertEqual(reruns(stopped), 1)

        // Someone ran the jobs again on GitHub during the wait: the queue waits for that run, and sends none.
        var (outside, hub) = waitingForARunner()
        hub.world.checks[head] = MQ.checks(MQ.checkRun(id: 29, status: "QUEUED", conclusion: nil))
        outside.step(&hub)
        XCTAssertEqual(outside.engine.train?.step, .waitingForChecks)
        XCTAssertEqual(outside.pendingDelay, MergeQueue.Limits.pollInterval)
        hub.world.checks[head] = MQ.checks(MQ.checkRun(id: 29))
        outside.drive(&hub)
        XCTAssertEqual(outside.phase, .finished)
        XCTAssertEqual(reruns(outside), 1)

        // A rerun whose answer was lost shows in the checks: it isn't sent again.
        var world = world()
        world.checks[head] = cancelled(9)
        world.jobs = [9: Self.starved]
        var lost = TrainGitHub(world: world)
        lost.rerunsGreen = [head]
        lost.rerunAnswer = .uncertain("timed out")
        var unsure = queue()
        unsure.drive(&lost)
        XCTAssertEqual(unsure.phase, .finished)
        XCTAssertTrue(unsure.noted("The rerun started despite the error"))
        XCTAssertEqual(reruns(unsure), 1)

        // A rerun GitHub refuses pauses the train too: its jobs never failed.
        var refusing = TrainGitHub(world: world)
        refusing.refusesRerun = true
        var refused = queue()
        refused.drive(&refusing)
        XCTAssertEqual(refused.stopReason?.kind, .runner)
        XCTAssertEqual(refusing.world.pullRequests[900]?.state, .open)

        // Refused while another job was cancelled some other way: that one may have failed, and the train closes.
        world.checks[head] = MQ.checks(MQ.checkRun(id: 9, conclusion: "CANCELLED"), MQ.checkRun(id: 10, name: "lint", conclusion: "CANCELLED"))
        world.jobs[10] = MergeQueue.Job(conclusion: "cancelled", steps: 0, hasRunner: false, failures: [])
        var denying = TrainGitHub(world: world)
        denying.refusesRerun = true
        var mixed = MQ.Harness(entries: [], cadence: .train)
        mixed.engine = MergeQueue.Engine(settings: MQ.settings(requiredChecks: ["test", "lint"]),
                                         entries: [MQ.entry(12, head: a), MQ.entry(14, head: b)], cadence: .train, triagesFlakes: false)
        mixed.start()
        mixed.drive(&denying)
        XCTAssertEqual(mixed.stopReason?.kind, .checks)
        XCTAssertEqual(denying.world.pullRequests[900]?.state, .closed)
    }

    // MARK: Checks not done at the timeout

    private func running(_ id: Int, name: String = "test", status: String = "IN_PROGRESS") -> MergeQueue.CommitChecks.CheckRun {
        MQ.checkRun(id: id, name: name, status: status, conclusion: nil)
    }

    func testATrainWhoseChecksAreNotDoneAtTheTimeoutPausesAsItIsAndResumes() throws {
        let head = TrainGitHub.commit(2)
        // PENDING: behind a concurrency group.
        for (status, named) in [("IN_PROGRESS", "test"), ("QUEUED", "test (queued)"), ("PENDING", "test (queued)")] {
            var world = world()
            world.checks[head] = MQ.checks(running(9, status: status))
            var github = TrainGitHub(world: world)
            var queue = queue()
            queue.run(&github) { $0.engine.train?.step == .waitingForChecks }
            let start = queue.now
            queue.drive(&github)

            XCTAssertEqual(queue.now - start, 30 * 60, accuracy: MergeQueue.Limits.pollInterval, "the timeout of the Board Settings")
            XCTAssertEqual(queue.stopReason, MergeQueue.StopReason(
                kind: .checksUnfinished, message: "The checks of train #900 weren’t done after 30 minutes: \(named) on 0000002. Nothing failed. "
                    + "Resume needs the same Board Settings: raise the checks timeout once the train landed." + Self.resumeHint,
                url: "https://github.com/acme/widgets/actions/runs/900"
            ))
            XCTAssertEqual(queue.mutations.map(MergeQueue.Engine.describe),
                           ["push of the new branch \(branch) at 0000002", "pull request of \(branch) into main"],
                           "nothing closed, deleted or run again")
            XCTAssertEqual(github.world.pullRequests[900]?.state, .open)

            // Still running the next time: the same wait again, then the same pause.
            let saved = MergeQueue.SavedQueue(engine: queue.engine, dryRun: false, savedAt: Date())
            var again = try resume(saved)
            let resumedAt = again.now
            again.drive(&github)
            XCTAssertEqual(again.stopReason?.kind, .checksUnfinished)
            XCTAssertEqual(again.now - resumedAt, 30 * 60, accuracy: MergeQueue.Limits.pollInterval)

            github.world.checks[head] = MQ.checks(MQ.checkRun(id: 9))
            var landed = try resume(MergeQueue.SavedQueue(engine: again.engine, dryRun: false, savedAt: Date()))
            XCTAssertEqual(landed.engine.train?.resumes, 2, "what the Lead’s own resumes are counted by")
            landed.drive(&github)
            XCTAssertEqual(landed.phase, .finished)
            XCTAssertEqual(again.mutations + landed.mutations, [
                .merge(number: 900, head: head, method: .merge), .deleteBranch(name: branch),
            ])
        }
    }

    /// What changed while it was paused stops a resumed train as it would have stopped it mid-train.
    func testATrainResumedAfterTheTimeoutIsCheckedAgainBeforeItsMerge() throws {
        let head = TrainGitHub.commit(2)
        var world = world()
        world.checks[head] = MQ.checks(running(9))
        var github = TrainGitHub(world: world)
        var queue = queue()
        queue.drive(&github)
        let saved = MergeQueue.SavedQueue(engine: queue.engine, dryRun: false, savedAt: Date())

        let green = MQ.checks(MQ.checkRun(id: 9))
        let changes: [(String, MergeQueue.StopReason.Kind?, (inout MQ.World) -> Void)] = [
            ("the base moved", .train, { $0.behind[head] = 1 }),
            ("a pull request was pushed to", .changed, { $0.checks[head] = green; $0.push(14, head: MQ.sha("e")) }),
            ("the train was pushed to", .changed, { $0.checks[head] = green; $0.push(900, head: MQ.sha("e")) }),
            // A red train's halves ride on their own, and land here.
            ("its check failed", nil, { $0.checks[head] = MQ.checks(MQ.checkRun(id: 9, conclusion: "FAILURE")) }),
            ("its check was skipped", .checks, { $0.checks[head] = MQ.checks(MQ.checkRun(id: 9, conclusion: "SKIPPED")) }),
        ]
        for (name, kind, change) in changes {
            var changed = github
            change(&changed.world)
            var resumed = try resume(saved)
            let start = resumed.now
            resumed.drive(&changed)
            if kind != nil { XCTAssertEqual(resumed.now, start, "\(name): at the first look, not a timeout later") }
            XCTAssertEqual(resumed.stopReason?.kind, kind, name)
            XCTAssertEqual(changed.world.pullRequests[900]?.state, .closed, name)
            XCTAssertFalse(resumed.mutations.contains { if case .merge(900, _, _) = $0 { true } else { false } }, name)
        }
    }

    /// Anything but time in the way at the timeout: the train closes, as it did before.
    func testATrainThatTimesOutForAnotherReasonThanAnUnfinishedCheckCloses() {
        let head = TrainGitHub.commit(2)
        let lint = MQ.checkRun(id: 10, name: "lint")
        let twin = { (conclusion: String) in MQ.checkRun(id: 11, workflow: "Other", conclusion: conclusion) }
        var pendingStatus = MQ.checks(running(9), lint)
        pendingStatus.statuses = [.init(context: "test", state: "PENDING")]
        let cases: [(String, MergeQueue.CommitChecks)] = [
            ("no check at all", MergeQueue.CommitChecks()),
            ("a required check never started", MQ.checks(running(9))),
            ("it waits for an approval", MQ.checks(running(9, status: "WAITING"), lint)),
            ("another workflow's check of that name was skipped", MQ.checks(running(9), lint, twin("SKIPPED"))),
            ("another workflow's check of that name is neutral", MQ.checks(running(9), lint, twin("NEUTRAL"))),
            ("a commit status of that name is pending", pendingStatus),
            ("a check that isn't required failed", MQ.checks(running(9), lint, MQ.checkRun(id: 12, name: "audit", conclusion: "FAILURE"))),
        ]
        func timesOut(_ name: String, _ world: MQ.World, reruns: [MergeQueue.CommitChecks] = [], grown: Bool = false) {
            var github = TrainGitHub(world: world)
            github.reruns = reruns
            var queue = MQ.Harness(entries: [], cadence: .train)
            queue.engine = MergeQueue.Engine(settings: MQ.settings(requiredChecks: ["test", "lint"]),
                                             entries: [MQ.entry(12, head: a), MQ.entry(14, head: b)], cadence: .train, triagesFlakes: false)
            queue.start()
            queue.run(&github) { $0.engine.train?.number == 900 }
            if grown { queue.engine.train?.commits.formUnion((0...MergeQueue.Train.maxSavedCommits).map(String.init)) }
            queue.drive(&github)
            XCTAssertEqual(queue.stopReason?.isChecksTimeout, true, "\(name): \(queue.stopReason?.message ?? "")")
            XCTAssertEqual(github.world.pullRequests[900]?.state, .closed, name)
            XCTAssertNil(MergeQueue.SavedQueue(engine: queue.engine, dryRun: false, savedAt: Date()).resumableTrain, name)
        }
        for (name, checks) in cases {
            var world = world()
            world.checks[head] = checks
            timesOut(name, world)
        }
        // Both were sent to run again, and only the required one shows.
        let audit = MQ.checkRun(id: 12, name: "audit", conclusion: "CANCELLED")
        var world = world()
        world.checks[head] = MQ.checks(MQ.checkRun(id: 9, conclusion: "CANCELLED"), lint, audit)
        timesOut("a rerun didn't show", world, reruns: [MQ.checks(running(19), lint, audit)])
        // A train with more commits than the saved queue keeps has no Resume to wait for.
        world.checks[head] = MQ.checks(running(9), lint)
        timesOut("too large to resume", world, grown: true)
    }

    @MainActor
    func testATrainPausedAtTheTimeoutLandsAfterARestartOnTheSameCommitWithoutARerun() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("nirux-train-timeout-\(UUID().uuidString)")
        defer {
            MergeQueueController.waitForFiles()
            try? FileManager.default.removeItem(at: root)
        }
        let head = TrainGitHub.commit(2)
        var world = world()
        world.checks[head] = MQ.checks(running(9))
        let client = TrainClient(TrainGitHub(world: world))
        let time = MergeQueueFlowTests.VirtualClock()
        let waits = HeldWaits()

        let first = launch(client, root: root, time: time, waits: waits)
        XCTAssertNil(first.start(settings: MQ.settings(), entries: [MQ.entry(12, head: a), MQ.entry(14, head: b)], cadence: .train, pass: .yes))
        advance(waits, to: "the pause") { !first.isRunning }
        XCTAssertEqual(first.saved?.stopReason?.kind, .checksUnfinished)
        let sent = client.mutations
        XCTAssertEqual(sent.count, 2, "the train and its pull request: \(sent)")

        MergeQueueController.waitForFiles()
        let second = launch(client, root: root, time: time, waits: waits)
        XCTAssertFalse(second.isRunning, "never by itself")
        XCTAssertEqual(second.resumableTrain(with: MQ.settings())?.number, 900)
        client.update { $0.world.checks[head] = MQ.checks(MQ.checkRun(id: 9)) }
        XCTAssertNil(second.resume(settings: MQ.settings(), pass: .rights([.leadStartsQueue])))
        advance(waits, to: "the train on the base") { !second.isRunning }
        XCTAssertEqual(second.engine?.phase, .finished)
        XCTAssertEqual(client.mutations.dropFirst(2).map(MergeQueue.Engine.describe).first, "merge of #900 at 0000002")
        XCTAssertFalse(client.mutations.contains { if case .rerun = $0 { true } else { false } })
        XCTAssertEqual(client.mutations.filter { if case .publishTrain = $0 { true } else { false } }.count, 1, "nothing composed anew")
    }

    /// A resumed queue is the one that stopped: what its Start saw of the base, whose it is, who waits behind its train.
    func testAResumedQueueKeepsWhatItKnewAndThoseBehindItsTrainTheListStillHolds() throws {
        let head = TrainGitHub.commit(2)
        var world = world()
        // A nightly that had failed before Start: the sheet warned of it, and it stops no merge of this queue.
        world.baseRuns = [MQ.run(7, head: MQ.sha("0"), conclusion: "failure")]
        world.checks[head] = cancelled(9)
        world.jobs = Dictionary(uniqueKeysWithValues: stride(from: 9, through: 59, by: 10).map { ($0, Self.starved) })
        var github = TrainGitHub(world: world)
        github.reruns = stride(from: 19, through: 59, by: 10).map(cancelled)
        var queue = queue()
        queue.run(&github) { $0.engine.train?.number == 900 }
        queue.send(.add([MQ.entry(16, head: c), MQ.entry(18, head: d)], by: .lead))
        queue.drive(&github)
        XCTAssertEqual(queue.stopReason?.kind, .runner)
        let saved = MergeQueue.SavedQueue(engine: queue.engine, dryRun: false, savedAt: Date())
        XCTAssertEqual(saved.entries.map(\.step).suffix(2), [.waiting, .waiting])

        // Nothing the engine knew is lost on the way.
        let memory = try XCTUnwrap(saved.memory)
        var full = saved
        full.memory = MergeQueue.Engine.Memory(
            startCount: memory.startCount, firstTrainBranch: memory.firstTrainBranch, pastTrains: [try XCTUnwrap(saved.train)],
            groups: memory.groups, nextBatch: memory.nextBatch, addedByLead: true,
            redTrees: ["tree": MergeQueue.StopReason(kind: .checks, message: "Red.")], baseRunsFailedAtStart: memory.baseRunsFailedAtStart,
            replacedChecks: [7]
        )
        XCTAssertEqual(memory.nextBatch, [2, 3])
        XCTAssertEqual(try resume(full, selection: [12, 14, 16, 18]).engine.memory, full.memory)

        // #18 was taken off the list meanwhile: it leaves the queue, as a Start would leave it out.
        var resumed = try resume(saved, selection: [12, 14, 16])
        XCTAssertEqual(resumed.engine.entries.map(\.number), [12, 14, 16])
        XCTAssertEqual(resumed.engine.startCount, 2)
        XCTAssertTrue(resumed.engine.addedByLead, "the Lead that added to it still hears of its end")
        XCTAssertEqual(resumed.engine.train?.resumes, 1)
        github.reruns = [MQ.checks(MQ.checkRun(id: 69))]
        resumed.drive(&github)
        XCTAssertEqual(resumed.phase, .finished, String(describing: resumed.stopReason))
        XCTAssertEqual(resumed.engine.entries.map(\.step), [.done, .done, .done])
        XCTAssertEqual(github.requests.last?.riders.map(\.number), [16], "the train after takes who waited behind")

        // The user's own Resume of a queue the Lead had no part in stays the user's.
        var own = self.queue()
        var hub = TrainGitHub(world: world)
        hub.reruns = stride(from: 19, through: 59, by: 10).map(cancelled)
        own.drive(&hub)
        let alone = MergeQueue.SavedQueue(engine: own.engine, dryRun: false, savedAt: Date())
        XCTAssertFalse(try resume(alone).engine.addedByLead)
        XCTAssertTrue(try resume(alone, byLead: true).engine.addedByLead, "a Lead that resumes it hears of its end")
    }

    /// Nirux quits while a train waits: the train is left as it is, and the next launch offers to resume it.
    func testAQuitLeavesAWaitingTrainToResumeAndAStopNever() throws {
        var (queue, github) = waitingForARunner()
        queue.send(.quit)
        XCTAssertEqual(queue.stopReason?.kind, .interrupted)
        XCTAssertEqual(queue.stopReason?.message, "Nirux quit while waiting 2 minutes to run again the jobs of train #900, which GitHub gave "
            + "no runner, try 2 of 5." + Self.resumeHint)
        XCTAssertEqual(reruns(queue), 1)
        XCTAssertEqual(github.world.pullRequests[900]?.state, .open)
        let saved = MergeQueue.SavedQueue(engine: queue.engine, dryRun: false, savedAt: Date())
        XCTAssertEqual(saved.resumableTrain?.number, 900)
        var resumed = try resume(saved)
        github.reruns = [MQ.checks(MQ.checkRun(id: 29))]
        resumed.drive(&github)
        XCTAssertEqual(resumed.phase, .finished)

        // Only a stop that closes nothing leaves a train to resume: never the user's, never a red train's.
        let kinds: [(MergeQueue.StopReason.Kind, Bool)] = [(.runner, true), (.checksUnfinished, true), (.interrupted, true), (.github, true),
                                                           (.user, false), (.checks, false), (.changed, false), (.train, false)]
        for (kind, resumes) in kinds {
            var stopped = saved
            stopped.stopReason = MergeQueue.StopReason(kind: kind, message: "Stopped.")
            XCTAssertEqual(stopped.resumableTrain != nil, resumes, kind.rawValue)
        }

        // A quit just after a rerun went out, its new checks not listed yet: the resumed train still waits for them,
        // and doesn't take the run they replace for a second failure.
        let head = TrainGitHub.commit(2)
        var rerun = world()
        rerun.checks[head] = cancelled(9)
        rerun.jobs = [9: MergeQueue.Job(conclusion: "cancelled", steps: 0, hasRunner: false, failures: [])]
        var slow = TrainGitHub(world: rerun)
        slow.reruns = [cancelled(9)]
        var early = self.queue()
        early.run(&slow) { $0.engine.train?.rerunOf != nil && $0.pendingDelay == MergeQueue.Limits.pollInterval }
        early.send(.quit)
        XCTAssertEqual(early.stopReason?.kind, .interrupted)
        var later = try resume(MergeQueue.SavedQueue(engine: early.engine, dryRun: false, savedAt: Date()))
        later.run(&slow) { $0.pendingDelay == MergeQueue.Limits.pollInterval }
        XCTAssertEqual(later.phase, .running, String(describing: later.stopReason))
        slow.world.checks[head] = MQ.checks(MQ.checkRun(id: 19))
        later.drive(&slow)
        XCTAssertEqual(later.phase, .finished)
        XCTAssertEqual(reruns(early) + reruns(later), 1)

        // A quit while a call is on its way waits for its answer, as a Stop does: that stop is the user's, even if
        // Nirux dies before the answer comes.
        var world = world()
        world.checks[TrainGitHub.commit(2)] = cancelled(9)
        world.jobs = [9: Self.starved]
        var hub = TrainGitHub(world: world)
        var busy = self.queue()
        busy.run(&hub) { if case .rerun? = $0.pendingMutation { true } else { false } }
        busy.send(.quit)
        XCTAssertEqual(busy.phase, .stopping)
        XCTAssertNil(MergeQueue.SavedQueue(engine: busy.engine, dryRun: false, savedAt: Date()).interrupted().resumableTrain)
    }

    func testATrainCutByAQuitWhileItWaitedGoesOnWithoutASecondStart() throws {
        var (queue, github) = waitingForARunner()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("train-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let interrupted = MergeQueue.SavedQueue(engine: queue.engine, dryRun: false, savedAt: Date()).interrupted()
        XCTAssertEqual(interrupted.stopReason?.message, "Interrupted while waiting 2 minutes to run again the jobs of train #900, which "
            + "GitHub gave no runner, try 2 of 5: Nirux quit." + Self.resumeHint)
        interrupted.save(to: url)
        let saved = try XCTUnwrap(MergeQueue.SavedQueue.load(from: url))
        XCTAssertTrue(saved.isSame(as: interrupted))

        // A queue saved before trains kept their commits: nothing guards its merge, so it isn't taken up.
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var train = try XCTUnwrap(json["train"] as? [String: Any])
        train["commits"] = nil
        train["runnerReruns"] = nil
        json["train"] = train
        try JSONSerialization.data(withJSONObject: json).write(to: url)
        let older = try XCTUnwrap(MergeQueue.SavedQueue.load(from: url))
        XCTAssertEqual(older.train?.number, 900)
        XCTAssertNil(older.resumableTrain)
        XCTAssertNil(MergeQueue.Engine(resuming: older, settings: MQ.settings(), selection: [12, 14], byLead: false, triagesFlakes: false))
        // Nor one saved before a queue kept what its engine knew.
        var bare = saved
        bare.memory = nil
        XCTAssertNil(bare.resumableTrain)

        var resumed = try resume(saved)
        github.reruns = [MQ.checks(MQ.checkRun(id: 29))]
        resumed.drive(&github)
        XCTAssertEqual(resumed.phase, .finished)
        XCTAssertEqual(resumed.mutations.map(MergeQueue.Engine.describe), [
            "rerun of run 900", "merge of #900 at 0000002", "deletion of branch \(branch)",
        ])

        // A head that moved while Nirux was away: the train it was confirmed for closes.
        var (other, hub) = waitingForARunner()
        let cut = MergeQueue.SavedQueue(engine: other.engine, dryRun: false, savedAt: Date()).interrupted()
        hub.world.push(12, head: e)
        other = try resume(cut)
        other.drive(&hub)
        XCTAssertEqual(other.stopReason?.kind, .changed)
        XCTAssertEqual(hub.world.pullRequests[900]?.state, .closed)
    }

    // MARK: A post-merge run that never started (run 50947113012: "failure", its one job cancelled without a step)

    /// A train whose post-merge run failed, no runner having taken its job, nor that of any attempt that fails after it.
    private func landingWithoutANightly(reruns: [String] = []) -> TrainGitHub {
        var github = TrainGitHub(world: world())
        github.nightlyConclusion = "failure"
        github.nightlyReruns = reruns
        for attempt in 1...10 { github.world.neverRan["77#\(attempt)"] = "No runner took the job: no step ran." }
        return github
    }

    /// The journal's lines on a run that never started, without what they all say.
    private func retries(_ queue: MQ.Harness) -> [String] {
        let start = "The nightly of train #900 never started (run 77). No runner took the job: no step ran. Running its failed jobs again "
        return queue.notes.map(\.message).filter { $0.hasPrefix(start) }.map { String($0.dropFirst(start.count)) }
    }

    func testAPostMergeRunThatNeverStartedRunsAgainAndItsNewAttemptIsJudged() throws {
        var github = landingWithoutANightly(reruns: ["success"])
        var queue = queue()
        queue.run(&github) { if case .waitingForPostMergeRerun? = $0.engine.train?.step { $0.pendingReads != nil } else { false } }
        XCTAssertEqual(retries(queue), ["now, try 1 of 5"])
        XCTAssertEqual(queue.engine.statusText, "waiting for the rerun of the nightly of train #900, which never started, try 1 of 5 "
            + "(#12, #14)")

        // GitHub still lists the attempt the rerun replaces, before the new one shows and once after.
        let landed = github.world.mainTip
        let second = github.world.pushRuns[landed]
        let replaced = [MQ.run(77, head: landed, conclusion: "failure")]
        for shown in [replaced, second, replaced] {
            github.world.pushRuns[landed] = shown
            queue.step(&github)
            XCTAssertEqual(queue.phase, .running)
            XCTAssertEqual(queue.pendingReads, [.pushRuns(commit: landed)])
        }
        github.world.pushRuns[landed] = second
        queue.drive(&github)

        XCTAssertEqual(queue.phase, .finished)
        XCTAssertEqual(reruns(queue), 1)
        XCTAssertTrue(queue.noted("The nightly of train #900 succeeded"))
    }

    /// Run 51316532261: its second attempt got no runner either.
    func testAPostMergeRunRunsAgainAfterTheChecksWaitsUntilOneStartsOrTheyAreUsedUp() {
        var github = landingWithoutANightly(reruns: ["failure", "success"])
        var queue = queue()
        queue.run(&github) { $0.engine.train?.step == .waitingForPostMergeRerun(retry: 2, minutes: 2) }
        XCTAssertEqual(queue.pendingDelay, 120)
        XCTAssertEqual(queue.pendingReads?.last, .compare(base: github.world.mainTip, head: "main"), "the base is read again before the rerun")
        XCTAssertEqual(queue.engine.statusText, "waiting 2 minutes to rerun the nightly of train #900, which never started, try 2 of 5 "
            + "(#12, #14)")
        queue.drive(&github)
        XCTAssertEqual(queue.phase, .finished)
        XCTAssertEqual(reruns(queue), 2)
        XCTAssertEqual(retries(queue), ["now, try 1 of 5", "in 2 minutes, try 2 of 5"])

        var starved = landingWithoutANightly(reruns: Array(repeating: "failure", count: 5) + ["success"])
        var stopped = self.queue()
        stopped.drive(&starved)
        XCTAssertEqual(stopped.stopReason?.kind, .postMerge)
        XCTAssertEqual(stopped.stopReason?.message, "The nightly of train #900 never started, and neither did its 5 reruns. No runner took "
            + "the job: no step ran.")
        XCTAssertEqual(reruns(stopped), MergeQueue.Limits.runnerWaits.count)
        XCTAssertEqual(retries(stopped), ["now, try 1 of 5", "in 2 minutes, try 2 of 5", "in 5 minutes, try 3 of 5",
                                          "in 10 minutes, try 4 of 5", "in 15 minutes, try 5 of 5"])
    }

    func testARerunByHandIsFollowedAndCountsAsATry() {
        var github = landingWithoutANightly(reruns: ["failure", "failure", "success"])
        var queue = queue()
        queue.run(&github) { $0.engine.train?.step == .waitingForPostMergeRerun(retry: 2, minutes: 2) }
        XCTAssertEqual(github.apply(.rerun(runID: 77)), .sent)
        let landed = github.world.mainTip
        let ended = github.world.pushRuns[landed]
        var going = MQ.run(77, head: landed, status: "in_progress", conclusion: nil)
        going.attempt = 3
        github.world.pushRuns[landed] = [going]
        queue.step(&github)
        XCTAssertTrue(queue.noted("Attempt 3 of run 77 was started on GitHub: waiting for it"))
        let followed = queue.now
        queue.run(&github) { $0.now - followed >= 29 * 60 }
        XCTAssertEqual(queue.phase, .running, "it has its whole time")
        github.world.pushRuns[landed] = ended
        queue.drive(&github)

        XCTAssertEqual(queue.phase, .finished)
        XCTAssertEqual(retries(queue), ["now, try 1 of 5", "in 2 minutes, try 2 of 5", "in 5 minutes, try 3 of 5"])
        XCTAssertEqual(reruns(queue), 2, "the second try was sent by hand")
    }

    func testAPostMergeRunThatRanStopsTheQueueAtAnyAttempt() {
        func end(_ github: TrainGitHub, _ change: (inout TrainGitHub) -> Void = { _ in }) -> MQ.Harness {
            var github = github
            var queue = queue()
            queue.run(&github) { if case .waitingForPostMerge? = $0.engine.train?.step { true } else { false } }
            change(&github)
            queue.drive(&github)
            XCTAssertEqual(queue.stopReason?.kind, .postMerge)
            XCTAssertEqual(queue.engine.entries.map(\.step), [.done, .done])
            return queue
        }
        /// main moves while the second attempt waits to run again.
        func endMoved(_ github: TrainGitHub) -> MQ.Harness {
            var github = github
            var queue = queue()
            queue.run(&github) { $0.engine.train?.step == .waitingForPostMergeRerun(retry: 2, minutes: 2) }
            github.world.compares[.compare(base: github.world.mainTip, head: "main")] =
                MergeQueue.Comparison(status: "ahead", aheadBy: 1, behindBy: 0, baseCommit: github.world.mainTip)
            queue.drive(&github)
            return queue
        }
        let failed = "The nightly of train #900 failed (failure)."

        let ran = end(landingWithoutANightly(reruns: ["success"])) { $0.world.neverRan = [:] }
        XCTAssertEqual(ran.stopReason?.message, failed)
        XCTAssertEqual(reruns(ran), 0)

        let ranOnce = end(landingWithoutANightly(reruns: ["failure", "success"])) { $0.world.neverRan["77#2"] = nil }
        XCTAssertEqual(ranOnce.stopReason?.message, failed)
        XCTAssertEqual(reruns(ranOnce), 1)

        let movedLater = endMoved(landingWithoutANightly(reruns: ["failure", "success"]))
        XCTAssertTrue(movedLater.stopReason?.message.contains("but main moved to another commit after the merge") == true)
        XCTAssertEqual(reruns(movedLater), 1)

        let moved = end(landingWithoutANightly(reruns: ["success"])) { github in
            github.world.compares[.compare(base: github.world.mainTip, head: "main")] =
                MergeQueue.Comparison(status: "ahead", aheadBy: 1, behindBy: 0, baseCommit: github.world.mainTip)
        }
        XCTAssertTrue(moved.stopReason?.message.contains("but main moved to another commit after the merge") == true)
        XCTAssertEqual(reruns(moved), 0)

        let dispatched = end(landingWithoutANightly(reruns: ["success"])) { github in
            github.world.baseRuns = [MQ.run(78, head: github.world.mainTip, status: "in_progress", conclusion: nil, event: "workflow_dispatch")]
        }
        XCTAssertEqual(dispatched.stopReason?.message, failed)
        XCTAssertEqual(reruns(dispatched), 0, "the rerun would cancel the run in progress")
    }

    func testAReasonGitHubDoesntGiveInTimeLeavesTheRunFailed() {
        var github = landingWithoutANightly(reruns: ["success"])
        var queue = queue()
        let asksWhy = { (queue: MQ.Harness) in queue.pendingReads?.first == .neverRan(run: 77, attempt: 1) }
        queue.run(&github, until: asksWhy)
        XCTAssertEqual(queue.pendingReads?.count, 3, "the base is read after the reason, just before the rerun")
        var silent = queue
        queue.fail(.transient("HTTP 502"))
        queue.drive(&github)
        XCTAssertEqual(queue.phase, .finished)
        XCTAssertEqual(reruns(queue), 1)

        for _ in 0..<50 where asksWhy(silent) { silent.fail(.transient("HTTP 502")) }
        var down = silent
        silent.drive(&github)
        XCTAssertEqual(silent.stopReason?.message, "The nightly of train #900 failed (failure).")
        XCTAssertEqual(reruns(silent), 0)
        down.fail(.transient("HTTP 502"))
        XCTAssertEqual(down.stopReason?.kind, .github)

        // After a wait, the run is known not to have started: the stop is GitHub's silence.
        var second = landingWithoutANightly(reruns: ["failure", "success"])
        var waiting = self.queue()
        waiting.run(&second) { $0.engine.train?.step == .waitingForPostMergeRerun(retry: 2, minutes: 2) }
        for _ in 0..<50 where waiting.pendingReads?.first == .neverRan(run: 77, attempt: 2) { waiting.fail(.transient("HTTP 502")) }
        XCTAssertNil(waiting.pendingReads, "it isn't judged as failed without its reason")
        XCTAssertEqual(waiting.stopReason?.message, "GitHub didn’t answer for 5 minutes: HTTP 502")
    }

    func testAPostMergeRerunWithoutAClearAnswerGoesOnOnlyIfItStarted() {
        var lost = landingWithoutANightly(reruns: ["success"])
        lost.rerunAnswer = .uncertain("timed out")
        var started = queue()
        started.drive(&lost)
        XCTAssertEqual(started.phase, .finished)
        XCTAssertTrue(started.noted("The rerun started despite the error"))
        XCTAssertEqual(reruns(started), 1)

        // Sent, or perhaps: the new attempt has five minutes to show.
        for (answer, why) in [(MergeQueue.MutationResult.sent, "GitHub shows no new attempt after 5 minutes."),
                              (.uncertain("timed out"), "no clear answer: timed out")] {
            var silent = landingWithoutANightly()
            silent.rerunAnswer = answer
            var unseen = queue()
            unseen.run(&silent) { if case .rerun? = $0.pendingMutation { true } else { false } }
            let sent = unseen.now
            unseen.step(&silent)
            var stopped = unseen
            stopped.send(.stop)
            XCTAssertEqual(stopped.stopReason?.message, "Stopped by the user. The rerun of run 77 was sent and GitHub didn’t show its "
                + "effect yet: check train #900 on GitHub.")
            unseen.drive(&silent)
            XCTAssertEqual(unseen.stopReason?.message, "The nightly of train #900 never started, and Nirux couldn’t rerun it: \(why)")
            XCTAssertEqual(unseen.now - sent, MergeQueue.Limits.postMergeRunAppears)
            XCTAssertEqual(reruns(unseen), 1)
        }

        var refusal = landingWithoutANightly()
        refusal.refusesRerun = true
        var refused = queue()
        refused.drive(&refusal)
        XCTAssertEqual(refused.stopReason?.message, "The nightly of train #900 never started, and Nirux couldn’t rerun it: HTTP 403: "
            + "Resource not accessible")
        XCTAssertEqual(reruns(refused), 1)
    }

    func testARelaunchDuringAPostMergeRerunSaysSoAndTakesNothingUpAgain() throws {
        var github = landingWithoutANightly(reruns: ["success"])
        var queue = queue()
        queue.run(&github) { if case .waitingForPostMergeRerun? = $0.engine.train?.step { true } else { false } }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rerun-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        MergeQueue.SavedQueue(engine: queue.engine, dryRun: false, savedAt: Date()).save(to: url)
        let saved = try XCTUnwrap(MergeQueue.SavedQueue.load(from: url)).interrupted()
        XCTAssertTrue(saved.stopReason?.message.hasPrefix("Interrupted while waiting for the rerun of the nightly of train #900, which "
            + "never started, try 1 of 5: Nirux quit.") == true, saved.stopReason?.message ?? "")
        XCTAssertNil(saved.resumableTrain, "it landed: no launch judges its run again")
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
        XCTAssertEqual(waitingSaved.stopReason?.message, "Interrupted while waiting for the checks of train #900: Nirux quit."
            + Self.resumeHint)
        XCTAssertEqual(waitingSaved.resumableTrain?.number, 900)
        XCTAssertNil(saved.resumableTrain, "its merge may have landed")

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("train-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        saved.save(to: url)
        let kept = try XCTUnwrap(saved.train)
        XCTAssertEqual(kept.commits, [a, b, TrainGitHub.commit(1), TrainGitHub.commit(2)])
        XCTAssertEqual(MergeQueue.SavedQueue.load(from: url)?.train, kept, "its commits guard a merge, a resumed train's too")

        // More commits than the saved queue keeps would outgrow its file: none is saved, and that train isn't resumed.
        var grown = waiting.engine
        grown.train?.commits = Set((0...MergeQueue.Train.maxSavedCommits).map(String.init))
        XCTAssertEqual(MergeQueue.SavedQueue(engine: grown, dryRun: false, savedAt: Date()).train?.commits, [])
        XCTAssertEqual(grown.train?.canResume, false, "its stop doesn't promise a Resume")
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
struct TrainGitHub {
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
    /// How the post-merge run of a train that landed ends. Nil: it goes on.
    var nightlyConclusion: String? = "success"
    /// Heads whose rerun of failed jobs passes; any other's ends so again.
    var rerunsGreen: Set<String> = []
    var rerunConclusion = "FAILURE"
    /// The train head's checks after each rerun, in turn; then as `rerunsGreen` says.
    var reruns: [MergeQueue.CommitChecks] = []
    /// GitHub reruns nothing.
    var refusesRerun = false
    /// What gh answers a rerun it sent.
    var rerunAnswer = MergeQueue.MutationResult.sent
    /// How each new attempt of that run ends; none left: the rerun starts nothing.
    var nightlyReruns: [String] = []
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
            world.pushRuns[merged] = [MQ.run(77, head: merged, status: nightlyConclusion == nil ? "in_progress" : "completed",
                                             conclusion: nightlyConclusion)]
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
        case .rerun(runID: 77):
            guard !refusesRerun else { return .refused(status: 403, message: "Resource not accessible") }
            if !nightlyReruns.isEmpty, var run = world.pushRuns[world.mainTip]?.first {
                let attempt = run.attempt + 1
                run = MQ.run(77, head: run.headSha, conclusion: nightlyReruns.removeFirst())
                run.attempt = attempt
                world.pushRuns[world.mainTip] = [run]
            }
            return rerunAnswer
        case .rerun:
            guard let head = lastMerge, !refusesRerun else { return .refused(status: 403, message: "Resource not accessible") }
            world.checks[head] = !reruns.isEmpty ? reruns.removeFirst() : rerunsGreen.contains(head) ? MQ.checks(MQ.checkRun(id: 10))
                : MQ.checks(MQ.checkRun(id: 9, conclusion: rerunConclusion), MQ.checkRun(id: 10, conclusion: rerunConclusion))
            return rerunAnswer
        case .updateBranch, .addLabel:
            return .refused(status: 422, message: "not a train's call")
        }
        return .sent
    }
}

/// The same GitHub behind the driver, as the queue's client.
final class TrainClient: MergeQueueGitHub, @unchecked Sendable {
    let isDryRun = false
    let allowsLeadStart = true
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
    var world: MQ.World { lock.withLock { github.world } }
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
final class HeldWaits: @unchecked Sendable {
    private let lock = NSLock()
    private var held: [@MainActor @Sendable () -> Void] = []

    /// The clock of a queue whose waits these are.
    func clock(_ time: MergeQueueFlowTests.VirtualClock) -> MergeQueueClock {
        var clock = MergeQueueClock()
        clock.now = { time.now }
        clock.after = { [self] delay, work in
            time.advance(delay)
            lock.withLock { held.append(work) }
        }
        return clock
    }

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
