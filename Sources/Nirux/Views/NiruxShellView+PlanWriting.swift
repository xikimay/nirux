import AppKit

// MARK: - Writing in the day plan (docs/design/plan.md)

extension NiruxShellView {
    /// A line the user wrote in the sidebar: a to-do at the end of the plan or of a feature, a step (the user's under a
    /// to-do), or a feature. Its id; nil when Nirux refused it, which it says.
    func addPlanLine(_ draft: SidebarView.PlanComposer, title: String, inSpace spaceID: String) -> String? {
        guard let store = planStore(ofSpace: spaceID) else {
            showTransientHint(Self.dayPlanIsOff)
            return nil
        }
        let now = Date().timeIntervalSince1970
        do {
            return try updatePlanShown(store, inSpace: spaceID) { plan in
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
                return id
            }
        } catch {
            showTransientHint(String(describing: error))
            return nil
        }
    }

    /// `updatePlan` for what the user does in the sidebar, which shows it at once, not at the next refresh: the field
    /// goes on under a new line or into a new feature, a dropped row stays where it was dropped.
    func updatePlanShown<Result>(_ store: Plan.Store, inSpace spaceID: String, _ change: (inout Plan) throws -> Result) throws -> Result {
        let result = try updatePlan(store, inSpace: spaceID, change)
        if spaceID == activeProfileID { sidebar.showPlan(dayPlans.reading(ofSpace: spaceID), inSpace: spaceID) }
        return result
    }

    /// The user drags a line, or a task's row, to another place of the plan: right after `after` there, or first. A
    /// task with no line gets one there. Whether it moved; refused, it says why.
    @discardableResult
    func movePlanItem(_ item: SidebarPlanDrag.Item, to place: Plan.Place, after: String?, inSpace spaceID: String) -> Bool {
        guard let store = planStore(ofSpace: spaceID) else {
            showTransientHint(Self.dayPlanIsOff)
            return false
        }
        let now = Date().timeIntervalSince1970
        do {
            try updatePlanShown(store, inSpace: spaceID) { plan in
                let id: String
                switch item {
                case .line(let line):
                    id = line
                case .task(let workspaceID):
                    if let line = plan.line(ofWorkspace: workspaceID) {
                        id = line.id
                    } else {
                        guard let task = workspaces.first(where: { $0.id == workspaceID }) else { throw Plan.Problem("That task closed meanwhile.") }
                        id = plan.freshID(Self.newPlanID)
                        try plan.add(Plan.Line(id: id, kind: .session, title: task.title, by: .user, at: now, workspaceID: workspaceID), to: place)
                    }
                }
                try plan.move(id, to: place, after: after, by: .user, at: now)
            }
            return true
        } catch {
            showTransientHint(String(describing: error))
            return false
        }
    }

    /// The user drags a task's row among the tasks the plan doesn't hold: its line leaves the plan, unless it holds
    /// more than itself (its steps, lines under it, lines waiting for it), which a Delete names first. Whether it left;
    /// refused, it says why.
    func takeTaskOutOfPlan(_ workspaceID: String, inSpace spaceID: String) -> Bool {
        guard let store = planStore(ofSpace: spaceID) else {
            showTransientHint(Self.dayPlanIsOff)
            return false
        }
        do {
            try updatePlanShown(store, inSpace: spaceID) { plan in
                guard let line = plan.line(ofWorkspace: workspaceID) else { return }
                guard let taken = plan.removal(of: line.id) else { return }
                if let why = Self.keepsLine(taken) { throw Plan.Problem("“\(line.title)” stays in the plan: \(why).") }
                try plan.remove(line.id, by: .user)
            }
            return true
        } catch {
            showTransientHint(String(describing: error))
            return false
        }
    }

    /// Why a task's line can't leave the plan with a drag: what would go with it, which only a Delete takes.
    static func keepsLine(_ taken: (under: [Plan.Line], proposals: [Plan.Proposal], waiting: [Plan.Line])) -> String? {
        if !taken.under.isEmpty {
            let steps = taken.under.allSatisfy { $0.kind == .step }
            return taken.under.count == 1 ? (steps ? "it has a step" : "a line sits under it") : "it holds \(taken.under.count) \(steps ? "steps" : "lines")"
        }
        if !taken.proposals.isEmpty { return "the Lead proposed lines under it" }
        guard let first = taken.waiting.first else { return nil }
        return taken.waiting.count == 1 ? "“\(first.title)” waits for it" : "\(taken.waiting.count) lines wait for it"
    }

    /// The user deletes a line with what is under it. When it takes more than the line (the lines under it, the
    /// Lead's proposals placed under them, the lines waiting for them), it asks first and names them; tasks keep
    /// their rows, only their lines leave the plan.
    func deletePlanLine(_ id: String, inSpace spaceID: String) {
        guard let store = planStore(ofSpace: spaceID) else { return showTransientHint(Self.dayPlanIsOff) }
        let plan = store.load().plan
        guard let line = plan.line(id), let taken = plan.removal(of: id) else { return }
        if let held = heldLine(in: line, inSpace: spaceID) { return showTransientHint(held) }
        guard !taken.under.isEmpty || !taken.proposals.isEmpty || !taken.waiting.isEmpty else { return removePlanLine(id, inSpace: spaceID) }
        guard let window, window.attachedSheet == nil else {
            return showTransientHint("Close the sheet first: deleting “\(line.title)” asks before it takes more than the line.")
        }
        let alert = NSAlert()
        alert.messageText = taken.under.isEmpty
            ? "Delete “\(line.title)”?"
            : "Delete “\(line.title)” and \(taken.under.count == 1 ? "the line" : "the \(taken.under.count) lines") under it?"
        alert.informativeText = Self.removalText(taken)
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.removePlanLine(id, inSpace: spaceID)
        }
    }

    /// What goes with a deleted line, as its confirmation says it.
    static func removalText(_ taken: (under: [Plan.Line], proposals: [Plan.Proposal], waiting: [Plan.Line])) -> String {
        let tasks = taken.under.count { $0.workspaceID != nil }
        var parts: [String] = []
        if !taken.under.isEmpty {
            let under = switch tasks {
            case 0: "They leave the day plan."
            case 1: "They leave the day plan; the task keeps its row."
            default: "They leave the day plan; the tasks keep their rows."
            }
            parts.append(under)
        }
        if !taken.proposals.isEmpty {
            parts.append(taken.proposals.count == 1 ? "The Lead's proposal under it goes too." : "The Lead's \(taken.proposals.count) proposals under it go too.")
        }
        if !taken.waiting.isEmpty {
            let titles = taken.waiting.map { "“\($0.title)”" }
            let named = titles.count <= 2 ? titles.joined(separator: " and ") : titles.prefix(2).joined(separator: ", ") + " and \(titles.count - 2) more"
            parts.append("\(named) \(titles.count == 1 ? "waits" : "wait") for it: then for your Start instead.")
        }
        return parts.joined(separator: " ")
    }

    private func removePlanLine(_ id: String, inSpace spaceID: String) {
        guard let store = planStore(ofSpace: spaceID) else { return showTransientHint(Self.dayPlanIsOff) }
        do {
            try updatePlan(store, inSpace: spaceID) { plan in
                // A task may have started from it while its confirmation was up.
                if let line = plan.line(id), let held = heldLine(in: line, inSpace: spaceID) { throw Plan.Problem(held) }
                try plan.remove(id, by: .user)
            }
        } catch {
            showTransientHint(String(describing: error))
        }
    }

    /// Why a line can't go now: a task is being started from it or from a line under it (being made, in the New
    /// sheet, or proposed), and would find no line to take.
    private func heldLine(in line: Plan.Line, inSpace spaceID: String) -> String? {
        let held = heldPlanLines(inSpace: spaceID)
        guard let busy = ([line] + line.descendants).first(where: { held.contains($0.id) }) else { return nil }
        return "A task is being started from “\(busy.title)”: delete it once the task is open, or the New sheet closed."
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
