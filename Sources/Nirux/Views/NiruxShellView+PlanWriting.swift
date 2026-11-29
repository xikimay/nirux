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
