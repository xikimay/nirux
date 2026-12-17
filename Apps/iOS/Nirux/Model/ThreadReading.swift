import Foundation
import NiruxCore
import Observation

struct ThreadMark: Equatable {
    let line: ThreadHistory.Line.ID
    let offset: CGFloat
    let through: Int
}

@MainActor @Observable
final class ThreadReadings {
    private struct Destination: Equatable {
        let agent: String?
        let owner: NiruxCloud.Side
        let role: NiruxCloud.Role.Kind?
        let space: String?
        let target: UUID?
        let binding: String?
        let leadVisit: UUID?
    }

    private var destinations: [String: Destination] = [:]
    private var visits: [String: UUID] = [:]
    @ObservationIgnored private var marks: [String: ThreadMark] = [:]

    func reconcile(tasks: [NiruxCloud.TaskSummary], identities: [String: String], leads: [String: TaskList.LeadVisit] = [:]) {
        let current = tasks.reduce(into: [String: Destination]()) { result, task in
            let lead = leads[task.id]
            guard !task.requiresLeadAccess || lead != nil else { return }
            result[task.id] = Destination(
                agent: task.agent, owner: task.owner, role: task.role?.kind, space: task.space?.id,
                target: lead?.scope.access.target ?? task.directMessagesV1?.target, binding: identities[task.id],
                leadVisit: lead?.id
            )
        }
        guard current != destinations else { return }
        for id in destinations.keys where current[id] != destinations[id] {
            withdraw(id)
        }
        destinations = current
        for (id, destination) in current where visits[id] == nil { visits[id] = destination.leadVisit ?? UUID() }
    }

    func withdraw(_ id: String) {
        destinations[id] = nil
        visits[id] = nil
        marks[id] = nil
    }

    func visit(_ task: String) -> UUID? { visits[task] }

    func mark(_ task: String) -> ThreadMark? { marks[task] }

    func remember(_ mark: ThreadMark?, in task: String, visit: UUID?) {
        guard let visit, visit == visits[task] else { return }
        marks[task] = mark
    }
}

extension TaskList {
    func readableTask(_ task: NiruxCloud.TaskSummary, visit: UUID?) -> NiruxCloud.TaskSummary? {
        guard let visit, visit == notes.readings.visit(task.id),
              let row = tasks.first(where: { $0.id == task.id }) else { return nil }
        if row.requiresLeadAccess {
            guard visits[task.id]?.id == visit, currentLead(task) else { return nil }
        }
        return row
    }
}
