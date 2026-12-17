import NiruxCore

struct TaskRequest: Identifiable {
    let task: NiruxCloud.TaskSummary
    let wait: NiruxCloud.Wait
    var id: Asked { Asked(task, wait) }
}

struct RequestPage {
    let request: TaskRequest
    let number: Int
    let total: Int
    let next: TaskRequest?

    init?(_ visible: [TaskRequest], selected: Asked?) {
        guard !visible.isEmpty else { return nil }
        let index = visible.firstIndex { $0.id == selected } ?? 0
        request = visible[index]
        number = index + 1
        total = visible.count
        next = total > 1 ? visible[number % total] : nil
    }
}

extension TaskList {
    func suggests(_ wait: NiruxCloud.Wait, in task: NiruxCloud.TaskSummary) -> Bool {
        guard Self.status(task) != .stopped, !isAnswered(wait, in: task), !task.requiresLeadAccess || destination(task.id) != nil else { return false }
        switch wait.ask {
        case .permission: return true
        case .reply:
            return !unread.contains(task.id) && wait == digests[task.id]?.question && !isHidden(wait, in: task)
        }
    }

    func requests(_ task: NiruxCloud.TaskSummary) -> [TaskRequest] {
        waits(task).compactMap { suggests($0, in: task) ? TaskRequest(task: task, wait: $0) : nil }
    }

    func page(in home: Home, selected: Asked?) -> RequestPage? {
        let requests = home.ordered.flatMap { self.requests($0) }
        return RequestPage(requests, selected: selected)
    }
}

/// The request may close before the user sees which decision won.
struct PermissionConflict: Identifiable {
    let id: Asked
    let title: String
    let tool: String
    let summary: String
    let chosen: Bool
    let recorded: Bool

    static func decision(in error: Error) -> Bool? {
        switch error {
        case NiruxCloudClient.Failure.answered(409, "Allow was already recorded"): true
        case NiruxCloudClient.Failure.answered(409, "Deny was already recorded"): false
        default: nil
        }
    }
}
