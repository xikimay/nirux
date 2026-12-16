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
    }

    private var destinations: [String: Destination] = [:]
    private var visits: [String: UUID] = [:]
    @ObservationIgnored private var marks: [String: ThreadMark] = [:]

    func reconcile(tasks: [NiruxCloud.TaskSummary], identities: [String: String]) {
        let current = tasks.reduce(into: [String: Destination]()) { result, task in
            result[task.id] = Destination(
                agent: task.agent, owner: task.owner, role: task.role?.kind, space: task.space?.id,
                target: task.directMessagesV1?.target, binding: identities[task.id]
            )
        }
        guard current != destinations else { return }
        for id in destinations.keys where current[id] != destinations[id] {
            visits[id] = nil
            marks[id] = nil
        }
        destinations = current
        for id in current.keys where visits[id] == nil { visits[id] = UUID() }
    }

    func visit(_ task: String) -> UUID? { visits[task] }

    func mark(_ task: String) -> ThreadMark? { marks[task] }

    func remember(_ mark: ThreadMark?, in task: String, visit: UUID?) {
        guard let visit, visit == visits[task] else { return }
        marks[task] = mark
    }
}
