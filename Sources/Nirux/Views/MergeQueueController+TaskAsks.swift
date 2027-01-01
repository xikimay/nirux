import Foundation

// MARK: - The pull requests tasks asked to queue (docs/design/project-board.md, section 3.12)

extension MergeQueueController {
    var taskAsks: [MergeQueue.TaskAsk] { asks?.value ?? [] }

    /// Asked again at the same head while it waits, it keeps its place; by
    /// another agent of the task, its queue keeps who gave it.
    func ask(_ asked: MergeQueue.TaskAsk) {
        let last = taskAsks.first { $0.number == asked.number }
        guard last?.agentUUID != asked.agentUUID || last?.stage != asked.stage || last?.head != asked.head else { return }
        var ask = asked
        if ask.stage == .queued { ask.queuedBy = last?.queuedBy ?? asked.queuedBy }
        asks?.update { $0 = $0.filter { $0.number != ask.number } + [ask] }
    }

    /// Those that wait show in the next Start's list, unless it is the user's.
    func listTaskAsks() {
        guard nextList.isLeads else { return }
        for ask in taskAsks where ask.stage != .queued { addToSelection(ask.number, repository: queueRepository, by: .task) }
    }

    /// A queue starts or goes on with these; nil: it resumes, whoever gave them.
    func queueTaskAsks(_ numbers: [Int], by author: MergeQueue.NextList.Author?) {
        moveTaskAsks(to: .queued, by: author) { numbers.contains($0.number) }
    }

    private func moveTaskAsks(
        to stage: MergeQueue.TaskAsk.Stage, by author: MergeQueue.NextList.Author? = nil, where isMoved: (MergeQueue.TaskAsk) -> Bool
    ) {
        asks?.update { asks in
            for index in asks.indices where isMoved(asks[index]) {
                asks[index].stage = stage
                asks[index].queuedBy = author ?? asks[index].queuedBy
            }
        }
    }

    /// Nothing queues these by itself any more: they are asked about.
    func proposeTaskAsks(_ numbers: Set<Int>) {
        moveTaskAsks(to: .proposed) { $0.stage == .due && numbers.contains($0.number) }
    }

    /// The tasks' right covers these since: they leave by themselves.
    func queueProposals(_ numbers: Set<Int>) {
        moveTaskAsks(to: .due) { $0.stage == .proposed && numbers.contains($0.number) }
    }

    /// Those a word on these heads is about: one the queue has, whatever it
    /// updated since, but none asked again at another head.
    func taskAsks(about numbers: Set<Int>, at heads: Set<String>) -> [MergeQueue.TaskAsk] {
        taskAsks.filter { numbers.contains($0.number) && ($0.stage == .queued || $0.head.map(heads.contains) != false) }
    }

    func endTaskAsks(_ numbers: Set<Int>, _ outcome: MergeQueue.TaskAsk.Outcome) {
        let ended = taskAsks.filter { numbers.contains($0.number) }
        dropTaskAsks { numbers.contains($0.number) }
        ended.forEach { onTaskOutcome?($0, outcome) }
    }

    /// The user's no to these on their card, at `heads`: what tasks asked for
    /// of them leaves the list too, unless that is the user's.
    func decline(_ numbers: Set<Int>, at heads: Set<String>) {
        let declined = Set(taskAsks(about: numbers, at: heads).filter { $0.stage != .queued }.map(\.number))
        endTaskAsks(declined, .declined)
        if nextList.isLeads { pruneSelection(closed: declined) }
    }

    /// It can't ride: it leaves the list too, unless that is the user's.
    func refuseTaskAsk(_ number: Int, isOpen: Bool, why: String? = nil) {
        endTaskAsks([number], isOpen ? .refused(why) : .closed)
        if nextList.isLeads { pruneSelection(closed: [number]) }
    }

    /// Their agent is gone: nobody hears of them.
    func dropTaskAsks(where isDropped: (MergeQueue.TaskAsk) -> Bool) {
        asks?.update { $0.removeAll(where: isDropped) }
    }

    /// Tells what became of those the queue here had, running or ended. What
    /// a stop left waits for the next train (`SavedQueue.needsAPerson`).
    func settleTaskAsks() {
        guard !runsElsewhere else { return }
        for ask in taskAsks where ask.stage == .queued {
            guard let outcome = saved.map({ $0.outcome(of: ask.number) }) ?? .stopped(.interrupted) else { continue }
            switch outcome {
            case .stopped, .withheld:
                moveTaskAsks(to: .due) { $0.number == ask.number }
                onTaskOutcome?(ask, outcome)
            default: endTaskAsks([ask.number], outcome)
            }
        }
    }
}
