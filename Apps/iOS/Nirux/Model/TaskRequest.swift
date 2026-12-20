import Foundation
import NiruxCore

struct TaskRequest: Identifiable {
    let task: NiruxCloud.TaskSummary
    let wait: NiruxCloud.Wait
    let visit: UUID?
    var id: Asked { Asked(task, wait) }

    var permission: (tool: String, summary: String)? {
        guard case .permission(let tool, let summary) = wait.ask else { return nil }
        return (tool, summary)
    }

    @MainActor func current(in list: TaskList) -> NiruxCloud.TaskSummary? {
        list.readableTask(task, visit: visit)
    }

    @MainActor func permissionOpen(in list: TaskList) -> Bool {
        guard permission != nil, let row = current(in: list) else { return false }
        return list.asks(wait, in: row, among: list.waits(row))
    }

    @MainActor func canDecide(in list: TaskList) -> Bool {
        permissionOpen(in: list) && !list.isAnswering(wait, in: task)
    }

    @MainActor func decide(_ allow: Bool, in list: TaskList, completion: (@MainActor (Bool) -> Void)? = nil) {
        guard canDecide(in: list) else { return }
        Task {
            let accepted = await list.answer(self, allow: allow)
            if current(in: list) != nil { completion?(accepted) }
        }
    }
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
        let visit = notes.readings.visit(task.id)
        return waits(task).compactMap { suggests($0, in: task) ? TaskRequest(task: task, wait: $0, visit: visit) : nil }
    }

    /// Answered or not: the agent may not have read the answer yet.
    func asksPermission(_ task: NiruxCloud.TaskSummary) -> Bool {
        waits(task).contains { wait in
            guard case .permission = wait.ask else { return false }
            return suggests(wait, in: task) || isAnswered(wait, in: task)
        }
    }

    /// The sessions from the top of `home` to the first that asks something, or its first `limit`. Nil when none asks.
    func opening(of home: Home, limit: Int) -> [Group]? {
        guard let asking = home.groups.firstIndex(where: { $0.tasks.contains { !requests($0).isEmpty } }) else { return nil }
        var left = limit
        return home.groups[...asking].map { group in
            let last = group.tasks.firstIndex { !requests($0).isEmpty } ?? group.tasks.count - 1
            let tasks = Array(group.tasks[...last].prefix(left))
            left -= tasks.count
            return Group(space: group.space, tasks: tasks)
        }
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
