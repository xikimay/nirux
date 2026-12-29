import Foundation

// MARK: - The pull requests tasks asked to queue (docs/design/project-board.md, section 3.12)

extension MergeQueueController {
    var taskAsks: [MergeQueue.TaskAsk] { asks?.value ?? [] }

    /// Asked again while it waits, it keeps its place.
    func ask(_ ask: MergeQueue.TaskAsk) {
        let isKnown = taskAsks.contains { $0.number == ask.number && $0.agentUUID == ask.agentUUID && $0.stage == ask.stage }
        guard !isKnown else { return }
        asks?.update { $0 = $0.filter { $0.number != ask.number } + [ask] }
    }

    /// Those that wait show in the next Start's list, unless it is the user's.
    func listTaskAsks() {
        guard nextList.isLeads else { return }
        for ask in taskAsks where ask.stage != .queued { addToSelection(ask.number, repository: queueRepository, by: .task) }
    }

    /// Nirux may not queue them by itself any more.
    func proposeTaskAsks() {
        moveTaskAsks(to: .proposed) { $0.stage == .due }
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

    func endTaskAsks(_ numbers: Set<Int>, _ outcome: MergeQueue.TaskAsk.Outcome) {
        let ended = taskAsks.filter { numbers.contains($0.number) }
        dropTaskAsks { numbers.contains($0.number) }
        ended.forEach { onTaskOutcome?($0, outcome) }
    }

    /// It can't ride: it leaves the list too, unless that is the user's.
    func refuseTaskAsk(_ number: Int, isOpen: Bool) {
        endTaskAsks([number], isOpen ? .refused : .closed)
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
            guard case .stopped = outcome else {
                endTaskAsks([ask.number], outcome)
                continue
            }
            moveTaskAsks(to: .due) { $0.number == ask.number }
            onTaskOutcome?(ask, outcome)
        }
    }
}
