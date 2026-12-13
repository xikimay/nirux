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

    init?(_ requests: [TaskRequest], selected: Asked?, answered: (TaskRequest) -> Bool) {
        let open = requests.filter { !answered($0) }
        let visible = open.isEmpty ? requests : open
        guard !visible.isEmpty else { return nil }
        let index = visible.firstIndex { $0.id == selected } ?? 0
        request = visible[index]
        number = index + 1
        total = visible.count
        next = total > 1 ? visible[number % total] : nil
    }
}

extension TaskList {
    func requests(_ task: NiruxCloud.TaskSummary) -> [TaskRequest] {
        waits(task).map { TaskRequest(task: task, wait: $0) }
    }

    func page(in groups: [Group], selected: Asked?) -> RequestPage? {
        let requests = groups.flatMap { $0.agents + $0.tasks }.flatMap { self.requests($0) }
        return RequestPage(requests, selected: selected) { isAnswered($0.wait, in: $0.task) }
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
