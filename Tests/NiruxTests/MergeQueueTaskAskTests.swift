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
        _ steps: [MergeQueue.Step], status: MergeQueue.SavedQueue.Status, stop: MergeQueue.StopReason.Kind? = nil
    ) -> MergeQueue.SavedQueue {
        let entries = steps.indices.map { MQ.entry(12 + $0, head: MQ.sha("a")) }
        var saved = MergeQueue.SavedQueue(engine: MergeQueue.Engine(settings: MQ.settings(), entries: entries, cadence: .train),
                                          dryRun: false, savedAt: Date())
        for (index, step) in steps.enumerated() { saved.entries[index].step = step }
        saved.status = status
        saved.stopReason = stop.map { MergeQueue.StopReason(kind: $0, message: "why") }
        return saved
    }

    private func stopped(_ kind: MergeQueue.StopReason.Kind) -> MergeQueue.Step { .stopped(.init(kind: kind, message: "why")) }

    func testWhatBecameOfAPullRequest() {
        let running = saved([.inTrain, .waiting, stopped(.train), .done], status: .running)
        XCTAssertNil(running.outcome(of: 12))
        XCTAssertNil(running.outcome(of: 13))
        XCTAssertEqual(running.outcome(of: 14), .left(.train), "the train goes on without it")
        XCTAssertEqual(running.outcome(of: 15), .merged)
        XCTAssertEqual(running.outcome(of: 90), .removed)

        let ended = saved([stopped(.github), .waiting, stopped(.agentBusy)], status: .stopped, stop: .github)
        XCTAssertEqual(ended.outcome(of: 12), .stopped(.github))
        XCTAssertEqual(ended.outcome(of: 13), .stopped(.github))
        XCTAssertEqual(ended.outcome(of: 14), .left(.agentBusy), "its own reason, whatever ended the queue")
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
