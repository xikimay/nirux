import AppKit

struct SidebarPullWarnings {
    struct Row: Hashable {
        let reference: String
        let label: String
    }

    private var seen = Set<String>()

    static func rows(_ tasks: [SessionPullRequests.Task], infos: [WorkspaceInfo], at date: Date) -> [Row] {
        let summaries = infos.compactMap(\.pullSummary)
        let listed = Set(summaries.flatMap(\.references))
        var issues: [String: String] = [:]
        for issue in summaries.flatMap(\.taskIssues) {
            if let reference = issue.reference { issues[reference] = issue.label }
        }
        return tasks.compactMap { task in
            let reference = task.reference
            // No session left to provide a merged reading: keep the task's own evidence.
            if !listed.contains(reference), let pull = task.pulls.filter({ $0.status.needsAttention }).min(by: { $0.precedes($1) }) {
                issues[reference] = (pull.isCached(at: date) ? "Last known · " : "") + pull.status.label
            }
            return issues[reference].map { Row(reference: reference, label: "\(reference) · \($0)") }
        }
    }

    /// Without Product the first linked row left after folding carries the task's warning.
    mutating func markFirst(_ info: WorkspaceInfo) -> WorkspaceInfo {
        var row = info
        for issue in info.pullSummary?.taskIssues ?? [] {
            if let reference = issue.reference, seen.insert(reference).inserted { row.pullSummary?.otherIssue = issue }
        }
        return row
    }

    mutating func markFirst(_ row: SidebarView.PlanRow) -> SidebarView.PlanRow {
        guard case .workspace(let info) = row else { return row }
        return .workspace(markFirst(info))
    }
}

extension SidebarView {
    func pullWarningMenu(_ warnings: [SidebarPullWarnings.Row]) -> NSMenu {
        let menu = NSMenu()
        for warning in warnings {
            menu.addClosureItem(title: warning.label) { [weak self] in self?.onOpenProductPulls?(warning.reference) }
        }
        return menu
    }

    func pullWarningButton(_ warnings: [SidebarPullWarnings.Row]) -> SidebarButton? {
        guard let first = warnings.first else { return nil }
        let button = SidebarButton()
        let title = warnings.count == 1 ? first.reference : String(warnings.count)
        button.show(title + " !", color: Theme.SidebarColor.error,
                    label: "Product pull requests, " + warnings.map(\.label).joined(separator: ", "))
        button.press = { [weak self, weak button] in
            guard let self, let button else { return }
            if warnings.count == 1 {
                onOpenProductPulls?(first.reference)
            } else {
                pullWarningMenu(warnings).popUp(positioning: nil, at: .zero, in: button)
            }
        }
        return button
    }
}
