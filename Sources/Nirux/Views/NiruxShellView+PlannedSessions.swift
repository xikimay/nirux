import AppKit

// MARK: - Tasks started from the day plan's lines: planned sessions, Make It a Task (docs/design/plan.md)

/// A line of a space's day plan.
struct PlannedLine: Hashable {
    let spaceID: String
    let id: String
}

extension NiruxShellView {
    /// A planned session's Start, or Make It a Task on a to-do, a Lead line or a step: the New sheet in its space,
    /// with its title, detail and open steps; the task started there takes the line's place. A sheet already up takes
    /// it while it holds nothing. Why it can't, nil once the sheet shows it.
    @discardableResult
    func startTask(fromPlanLine lineID: String, inSpace spaceID: String) -> String? {
        guard let store = planStore(ofSpace: spaceID) else { return Self.dayPlanIsOff }
        let loaded = store.load()
        guard let line = loaded.plan.line(lineID), line.canBecomeTask else {
            return loaded.readOnlyReason ?? "That line has its task already, or left the day plan."
        }
        if line.isChecked { return "“\(line.title)” is checked: uncheck it to make it a task." }
        let product: ProductRegister.Delegation?
        do {
            product = try ProductRegister.Item.productID(forDayID: lineID).map {
                try productDelegation(for: $0, inSpace: spaceID, from: line)
            }
        } catch { return error.localizedDescription }
        let panel = newTaskPanel.flatMap { $0.isHidden ? nil : $0 }
        if let panel, panel.space.id == spaceID, panel.planLine == lineID {
            panel.focus()
            return nil
        }
        if heldPlanLines(inSpace: spaceID).contains(lineID) { return "“\(line.title)” is starting already." }
        if let panel {
            panel.focus()
            guard panel.space.id == spaceID, panel.planLine == nil, panel.product == nil, panel.taskText.isEmpty
            else { return "Start or close the New sheet first." }
        }
        let text: String
        if let product {
            guard let choice = chooseProductText(product) else { return nil }
            text = choice
        } else {
            text = line.taskDescription
        }
        guard let sheet = panel ?? showNewPanel(spaceID: spaceID) else { return "The New sheet can't open in this space." }
        sheet.prefill(text, planLine: lineID, product: product)
        return nil
    }

    func planLine(_ id: String, inSpace spaceID: String) -> Plan.Line? {
        planStore(ofSpace: spaceID)?.load().plan.line(id)
    }

    /// The lines a start holds: being made, in the New sheet, or in a queued proposal.
    func heldPlanLines(inSpace spaceID: String) -> Set<String> {
        let sheet = [newTaskPanel].compactMap { $0 }.filter { !$0.isHidden && $0.space.id == spaceID }.compactMap(\.planLine)
        let queued = pendingLeadProposals.filter { $0.spaceID == spaceID }.compactMap(\.planLine)
        return Set(startingPlanLines.filter { $0.spaceID == spaceID }.map(\.id) + sheet + queued)
    }

    /// Why start_task's plan_line can't take its task; nil when it can.
    func plannedSessionProblem(_ lineID: String, inSpace spaceID: String) -> String? {
        guard let store = planStore(ofSpace: spaceID) else { return Self.dayPlanIsOff }
        let loaded = store.load()
        guard loaded.plan.line(lineID)?.isPlanned == true else {
            return loaded.readOnlyReason ?? "\(lineID) isn't a planned session of the day plan: read_plan lists them."
        }
        return heldPlanLines(inSpace: spaceID).contains(lineID) ? "\(lineID) is starting already." : nil
    }

    /// A change, then the planned sessions it released start as the Lead's start_task starts them, in the space's
    /// default repository: at once while the space starts tasks without asking, else in the New sheet. Without a Lead
    /// they wait for Start.
    func updatePlan<Result>(_ store: Plan.Store, inSpace spaceID: String, _ change: (inout Plan) throws -> Result) throws -> Result {
        try updatePlanStarting(store, inSpace: spaceID, change).result
    }

    /// `updatePlan`, with the planned sessions the change set off.
    func updatePlanStarting<Result>(
        _ store: Plan.Store, inSpace spaceID: String, _ change: (inout Plan) throws -> Result
    ) throws -> (result: Result, starting: [Plan.Line]) {
        let held = heldPlanLines(inSpace: spaceID)
        var released: [Plan.Line] = []
        let result = try store.update { plan in
            let waiting = Set(plan.released.map(\.id))
            let result = try change(&plan)
            released = plan.released.filter { !waiting.contains($0.id) && !held.contains($0.id) }
            return result
        }
        // The sidebar shows it on the next turn, not at the next heartbeat.
        scheduleMetadataRefresh()
        guard let space = profiles.first(where: { $0.id == spaceID }), let lead = leadMissionParent(inSpace: spaceID) else { return (result, []) }
        for line in released {
            let arguments = ["description": line.taskDescription, "plan_line": line.id]
            let selection = TaskAgentSelection(agent: defaultTaskAgent(forSpace: spaceID), model: nil)
            // The user may have written the line, or checked the one before it.
            let call = Agreement.Call(at: line.origin.at, by: lead.workspaceID, since: nil)
            leadStartTask(arguments, selection: selection, in: space, parent: lead, call: call) { [weak self] text, _ in
                self?.tellProposer(lead, "“\(line.title)” (\(line.id)) waited for a checked line: \(text)")
            }
        }
        return (result, released)
    }

    /// The task started from a line takes its place; the user and the Lead hear when it can't.
    func linkPlanLine(_ lineID: String, toWorkspace workspaceID: String, title: String, inSpace spaceID: String) {
        guard let store = planStore(ofSpace: spaceID) else { return }
        do {
            try store.update { try $0.link(lineID, toWorkspace: workspaceID, by: .nirux) }
        } catch {
            NSLog("[Plan] \(lineID) didn't take its task: \(error)")
            showTransientHint("“\(title)” started, but its line in the day plan didn't take it: \(error)")
            guard let lead = leadMissionParent(inSpace: spaceID) else { return }
            tellProposer(lead, "“\(title)” started, but the day plan's \(lineID) didn't take it: \(error)")
        }
    }

    /// A waiting task closed before it started gives its line back, as a planned session.
    func unlinkPlanLine(of workspace: WorkspaceState) {
        guard let store = planStore(ofSpace: workspace.profileID) else { return }
        do {
            try store.update { plan in
                if plan.line(ofWorkspace: workspace.id) != nil { try plan.unlink(workspace.id, by: .nirux) }
            }
        } catch {
            NSLog("[Plan] the line of \(workspace.id) stays linked: \(error)")
        }
    }
}
