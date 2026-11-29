import AppKit

// MARK: - Writing in the day plan (docs/design/plan.md)

extension NiruxShellView {
    /// A line the user wrote in the sidebar: a to-do at the end of Tasks or of a feature, a step (the user's under a
    /// to-do), or a feature. Its id; nil when Nirux refused it, which it says.
    func addPlanLine(_ draft: SidebarView.PlanComposer, title: String, inSpace spaceID: String) -> String? {
        guard let store = planStore(ofSpace: spaceID) else {
            showTransientHint(Self.dayPlanIsOff)
            return nil
        }
        let now = Date().timeIntervalSince1970
        do {
            let (plan, id) = try updatePlan(store, inSpace: spaceID) { plan in
                let id = plan.freshID(Self.newPlanID)
                switch draft.kind {
                case .feature:
                    try plan.add(Plan.Line(id: id, kind: .feature, title: title, by: .user, at: now), to: .top)
                case .toDo:
                    if let above = draft.under {
                        guard let line = plan.line(above) else { throw Plan.Refusal.noLine(above) }
                        try plan.add(Plan.Line(id: id, kind: .step, title: title, by: .user, at: now, isForUser: line.kind == .todo), to: .under(above))
                    } else {
                        try plan.add(Plan.Line(id: id, kind: .todo, title: title, by: .user, at: now), to: draft.featureID.map(Plan.Place.under) ?? .top)
                    }
                }
                return (plan, id)
            }
            // Shown at once, not at the next refresh: the field goes on under the new line, or into the new feature.
            if spaceID == activeProfileID { sidebar.plan = plan }
            return id
        } catch {
            showTransientHint(String(describing: error))
            return nil
        }
    }

    /// The user deletes a line with what is under it, asking first when something is: tasks keep their rows, only
    /// their lines leave the plan.
    func deletePlanLine(_ id: String, inSpace spaceID: String) {
        guard let store = planStore(ofSpace: spaceID) else { return showTransientHint(Self.dayPlanIsOff) }
        guard let line = store.load().plan.line(id) else { return }
        let under = line.descendants
        // A task being made from it would find no line to take.
        let held = heldPlanLines(inSpace: spaceID)
        if let starting = ([line] + under).first(where: { held.contains($0.id) }) {
            return showTransientHint("“\(starting.title)” is starting a task: delete it once the task is open.")
        }
        guard !under.isEmpty else { return removePlanLine(id, inSpace: spaceID) }
        guard let window, window.attachedSheet == nil else { return }
        let tasks = under.count { $0.workspaceID != nil }
        let alert = NSAlert()
        alert.messageText = "Delete “\(line.title)” and \(under.count == 1 ? "the line" : "the \(under.count) lines") under it?"
        alert.informativeText = switch tasks {
        case 0: "They leave the day plan."
        case 1: "They leave the day plan; the task keeps its row."
        default: "They leave the day plan; the tasks keep their rows."
        }
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.removePlanLine(id, inSpace: spaceID)
        }
    }

    private func removePlanLine(_ id: String, inSpace spaceID: String) {
        guard let store = planStore(ofSpace: spaceID) else { return showTransientHint(Self.dayPlanIsOff) }
        do {
            try updatePlan(store, inSpace: spaceID) { try $0.remove(id, by: .user) }
        } catch {
            showTransientHint(String(describing: error))
        }
    }

    /// The user checks a to-do or a step, or unchecks it; a check may start what waited for it.
    func checkPlanLine(_ id: String, inSpace spaceID: String) {
        guard let store = planStore(ofSpace: spaceID) else { return }
        do {
            try updatePlan(store, inSpace: spaceID) { plan in
                guard let line = plan.line(id) else { throw Plan.Refusal.noLine(id) }
                try plan.check(id, !line.isChecked, by: .user, at: Date().timeIntervalSince1970)
            }
        } catch {
            showTransientHint(String(describing: error))
        }
    }
}
