import XCTest
@testable import Nirux

final class MergeQueueTaskAskTests: XCTestCase {
    private func ask(_ number: Int, at askedAt: TimeInterval) -> MergeQueue.TaskAsk {
        MergeQueue.TaskAsk(number: number, workspaceID: "task", agentUUID: "agent", askedAt: askedAt, stage: .due)
    }

    func testATrainWaitsForTheLastAskButNotForever() {
        let departure = { (times: [TimeInterval]) in MergeQueue.TaskAsk.departure(of: times.enumerated().map { self.ask($0, at: $1 * 60) }) }
        XCTAssertNil(departure([]))
        XCTAssertEqual(departure([0]), 10 * 60)
        XCTAssertEqual(departure([0, 8]), 18 * 60)
        XCTAssertEqual(departure([0, 9, 18, 27]), 30 * 60)
    }

    private func saved(
        _ steps: [MergeQueue.Step], status: MergeQueue.SavedQueue.Status, stop: MergeQueue.StopReason? = nil, on current: Int? = nil
    ) -> MergeQueue.SavedQueue {
        let entries = steps.indices.map { MQ.entry(12 + $0, head: MQ.sha("a")) }
        var saved = MergeQueue.SavedQueue(engine: MergeQueue.Engine(settings: MQ.settings(), entries: entries, cadence: .train),
                                          dryRun: false, savedAt: Date())
        for (index, step) in steps.enumerated() { saved.entries[index].step = step }
        saved.status = status
        saved.stopReason = stop
        saved.current = current
        return saved
    }

    private func reason(_ kind: MergeQueue.StopReason.Kind, _ message: String = "why") -> MergeQueue.StopReason { .init(kind: kind, message: message) }

    func testWhatBecameOfAPullRequest() {
        var running = saved([.inTrain, .waiting, .stopped(reason(.checks)), .stopped(reason(.conflict)), .done], status: .running)
        XCTAssertNil(running.outcome(of: 12))
        XCTAssertNil(running.outcome(of: 13))
        XCTAssertEqual(running.outcome(of: 14), .left(.checks), "the train goes on without it")
        XCTAssertNil(running.outcome(of: 15), "it rides again if the train turns red")
        XCTAssertEqual(running.outcome(of: 16), .merged)
        running.entries[0].step = .waitingForPostMerge(MQ.sha("b"))
        running.entries[0].mergeCommit = MQ.sha("b")
        XCTAssertEqual(running.outcome(of: 12), .merged, "whatever its nightly says")
    }

    /// The reason a stop gives each rider is the train's; one that left it has its own.
    func testAStopOfTheWholeTrainIsNoPullRequestsFault() {
        let red = reason(.checks), left = reason(.conflict, "with #12")
        let whole = saved([.stopped(red), .stopped(red), .stopped(left)], status: .stopped, stop: red)
        XCTAssertEqual([12, 13, 14].map(whole.outcome), [.stopped(.checks), .stopped(.checks), .left(.conflict)])
        XCTAssertTrue(whole.needsAPerson)

        for own in [saved([.stopped(red), .done], status: .stopped, stop: red), saved([.stopped(left), .waiting], status: .stopped, stop: left, on: 0)] {
            XCTAssertEqual(own.outcome(of: 12), own.stopReason.map { .left($0.kind) })
            XCTAssertFalse(own.needsAPerson, "the next train may leave")
        }
        let alone = saved([.stopped(red), .stopped(reason(.checks, "too"))], status: .stopped, stop: red, on: 0)
        XCTAssertTrue(alone.needsAPerson, "each failed alone: the base may be the one to blame")
        let slow = MergeQueue.StopReason(kind: .checks, message: "why", checksTimedOut: true)
        let timedOut = saved([.stopped(slow)], status: .stopped, stop: slow)
        XCTAssertEqual(timedOut.outcome(of: 12), .stopped(.checks), "nothing failed")
        XCTAssertTrue(timedOut.needsAPerson, "the next train would time out too")
        for kind in [MergeQueue.StopReason.Kind.user, .interrupted, .merge, .postMerge, .github] {
            XCTAssertTrue(saved([.stopped(reason(kind))], status: .stopped, stop: reason(kind)).needsAPerson, kind.rawValue)
        }
        XCTAssertFalse(saved([.done], status: .finished).needsAPerson)
        let withheld = saved([.stopped(.withheld("why")), .waiting], status: .stopped, stop: .withheld("why"))
        XCTAssertEqual([12, 13].map(withheld.outcome), [.withheld, .withheld])
        XCTAssertTrue(withheld.needsAPerson)
    }

    func testOnlyAFinishedCodeReviewOfTheHeadCounts() {
        let head = MQ.sha("b")
        let run = { (head: String, at: TimeInterval, isFinished: Bool, branch: String?) in
            ReviewRun(head: head, at: at, branch: branch, finishedHeads: isFinished ? [head] : nil)
        }
        let gap = { (runs: [ReviewRun]) in
            MergeQueue.reviewGap(branch: "feat/x", head: head, tasks: runs.map { .init(branch: nil, runs: [.codeReview: $0]) }) ?? "none"
        }
        let earlier = run(MQ.sha("a"), 1, true, "feat/x"), done = run(head, 3, true, "feat/x"), cut = run(head, 5, false, "feat/x")
        XCTAssertEqual(gap([earlier, done, cut]), "none", "whichever task ran it")
        XCTAssertEqual(gap([ReviewRun(head: MQ.sha("d"), at: 6, branch: "feat/x", finishedHeads: [head])]), "none", "another ran since, on a commit not pushed")
        XCTAssertEqual(gap([run(head, 3, true, nil)]), "none", "the commit alone says it")
        XCTAssertTrue(gap([]).hasPrefix("no code review ran on its branch: run /code-review on its head bbbbbbb."), gap([]))
        XCTAssertTrue(gap([run(MQ.sha("a"), 3, true, "feat/y")]).hasPrefix("no code review ran on its branch"))
        let stale = gap([run(MQ.sha("c"), 0, true, "feat/x"), earlier])
        XCTAssertTrue(stale.hasPrefix("its code review ran on aaaaaaa, and its head is now bbbbbbb: run /code-review again there."), stale)
        XCTAssertTrue(gap([earlier, cut]).hasPrefix("Nirux saw no end of the code review of its head bbbbbbb"), gap([earlier, cut]))
    }

    /// Its agent acts on every line but a stop: it must not queue again what a person stopped.
    func testWhatItsAgentReads() {
        let line = { (outcome: MergeQueue.TaskAsk.Outcome, isDryRun: Bool) in
            self.ask(12, at: 0).line(on: outcome, repository: "acme/widgets", isDryRun: isDryRun)
        }
        for kind in [MergeQueue.StopReason.Kind.user, .interrupted] { XCTAssertNil(line(.stopped(kind), false)) }
        XCTAssertEqual(line(.stopped(.runner), false)?.contains("queue nothing"), true)
        for kind in [MergeQueue.StopReason.Kind.conflict, .checks, .agentBusy, .changed, .dependency] {
            XCTAssertEqual(line(.left(kind), false)?.contains("call queue_pull_request again"), true, kind.rawValue)
        }
        XCTAssertEqual(line(.left(.notMergeable), false)?.contains("leave it closed"), true)
        XCTAssertEqual(line(.declined, false)?.contains("queue it again only if they ask"), true)
        XCTAssertEqual(line(.merged, false)?.contains("is merged"), true)
        XCTAssertEqual(line(.merged, true)?.contains("nothing was merged"), true)
    }

    /// A file from before tasks could queue says who started it.
    func testAnOlderSavedQueueStillSaysTheLeadStartedIt() throws {
        var older = saved([.waiting], status: .running)
        older.startedBy = nil
        for (startedByLead, starter) in [(true, MergeQueue.NextList.Author.lead), (false, .user)] {
            older.startedByLead = startedByLead
            XCTAssertEqual(older.starter, starter)
        }
    }
}
