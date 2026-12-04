import AppKit

// MARK: - The day plan (docs/design/plan.md)

/// While the space's day plan is on, Tasks lists the tasks the plan doesn't hold, then the plan in its own order (each
/// feature with its lines and its tasks' rows nested under it, the to-dos, planned sessions and tasks outside any
/// feature); the Lead's own lines go under its row. The user writes in it (SidebarView+PlanWriting).
extension SidebarView {
    enum PlanRow: Equatable {
        case workspace(WorkspaceInfo)
        case plan(SidebarPlanRowRenderer.Row)
        /// The field a line is written in, at the end of its feature or of the plan.
        case composer(PlanComposer, inFeature: Bool)
    }

    /// `activeInfos` as the plan's rows and the tasks it doesn't hold, the Lead's lines for under its row
    /// (`leadRow`, else they keep their place in the plan), and the tasks the plan holds; without a plan, the rows as
    /// they always were.
    func planRows(_ activeInfos: [WorkspaceInfo], leadRow: Bool) -> (plan: [PlanRow], tasks: [PlanRow], lead: [PlanRow], inPlan: Set<String>) {
        guard let plan else { return ([], activeInfos.map(PlanRow.workspace), [], []) }
        let (listing, families) = planListing(plan, activeInfos, leadLinesApart: leadRow)
        let tasks = Dictionary(lastInfos.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func entryRows(_ entry: Plan.Listing.Entry) -> [PlanRow] {
            switch entry {
            case .feature(let feature, let isFolded):
                let lines = feature.descendants.filter { $0.kind != .step }
                let dots = isFolded ? lines.flatMap { Self.dots(of: $0, families: families, tasks: tasks) } : []
                let (done, total) = Self.featureProgress(feature, tasks: tasks)
                return [.plan(.feature(feature, isFolded: isFolded, dots: dots, done: done, total: total))]
            case .task(let id, let inFeature):
                return (families[id] ?? []).map { info in
                    var info = info
                    info.inFeature = inFeature
                    info.inDayPlan = true
                    return .workspace(info)
                }
            case .line(let line, let inFeature) where line.isPlanned:
                let after = line.after.flatMap { plan.line($0) }.flatMap { $0.isChecked ? nil : $0.title }
                return [.plan(.planned(line, isNested: inFeature, after: after))]
            case .line(let line, let inFeature):
                return [.plan(.line(line, isNested: inFeature))]
            }
        }
        var rows: [PlanRow] = []
        // Where each feature's rows end: a field written in it goes there.
        var featureEnds: [String: Int] = [:]
        var feature: String?
        for entry in listing.entries {
            switch entry {
            case .feature(let line, _): feature = line.id
            case .task(_, let inFeature), .line(_, let inFeature): if !inFeature { feature = nil }
            }
            rows += entryRows(entry)
            if let feature { featureEnds[feature] = rows.count }
        }
        if let composer = shownComposer {
            let end = composer.featureID.flatMap { featureEnds[$0] }
            rows.insert(.composer(composer, inFeature: end != nil), at: end ?? rows.endIndex)
        }
        // The island lists the open ones; a checked line stays until the morning.
        let leadLines = listing.leadLines.filter { !leadLinesInIsland || $0.isChecked }.map { PlanRow.plan(.leadLine($0)) }
        let others = listing.otherTasks.flatMap { families[$0] ?? [] }.map { info in
            var info = info
            info.inDayPlan = true
            return PlanRow.workspace(info)
        }
        return (rows, others, leadLines, Set(families.keys).subtracting(listing.otherTasks))
    }

    /// How the plan lists `activeInfos`, and each listed task's rows: its own, then its sub-tasks'.
    func planListing(_ plan: Plan, _ activeInfos: [WorkspaceInfo], leadLinesApart: Bool) -> (listing: Plan.Listing, families: [String: [WorkspaceInfo]]) {
        var families: [String: [WorkspaceInfo]] = [:]
        var order: [String] = []
        for info in activeInfos {
            if info.isNested, let parent = order.last {
                families[parent, default: []].append(info)
            } else {
                order.append(info.id)
                families[info.id] = [info]
            }
        }
        // A fold keeps a task asking the user or on screen, with its sub-tasks, as the Archived fold does.
        let shown = Set(order.filter { families[$0]?.contains { $0.asksUser || $0.isActive } == true })
        return (plan.listing(tasks: order, folded: foldedFeatures, shown: shown, leadLinesApart: leadLinesApart), families)
    }

    /// What a folded feature's dots say of one of its lines: done once checked, as the ring counts it, else its task's and
    /// sub-tasks' marks (a sub-task's own line adds none), or a ring. A task no longer open is done once merged or closed.
    static func dots(of line: Plan.Line, families: [String: [WorkspaceInfo]], tasks: [String: WorkspaceInfo]) -> [SidebarFeatureDot] {
        guard !line.isChecked, let id = line.workspaceID else { return [line.isChecked ? .done : .open] }
        if let family = families[id] { return family.map { SidebarFeatureDot($0.rowSummary.mark) } }
        if tasks[id]?.isNested == true { return [] }
        return [tasks[id].map { $0.prInfo?.state == .merged } ?? true ? .done : .resting]
    }

    /// The task on screen (a sub-task's parent for it), whose feature opens.
    var onScreenTaskID: String? {
        var root: String?
        for info in activeTaskInfos {
            if !info.isNested { root = info.id }
            if info.isActive { return root }
        }
        return nil
    }

    /// The one feature open: the one the user opened or folded last while this task was on screen, else the on-screen
    /// task's.
    var openFeatureID: String? {
        let onScreen = onScreenTaskID
        if let featureFold, featureFold.onScreen == onScreen { return featureFold.open }
        guard let plan, let line = onScreen.flatMap(plan.line(ofWorkspace:)) else { return nil }
        return plan.lineage(of: line.id)?.first { $0.kind == .feature }?.id
    }

    /// Every feature but the open one.
    var foldedFeatures: Set<String> {
        let open = openFeatureID
        return Set((plan?.lines ?? []).filter { $0.kind == .feature && $0.id != open }.map(\.id))
    }

    /// A feature's lines done over all of them: a checked line, or a task's once its pull request merged or the task
    /// closed. `tasks`: the space's open ones, archived included: an archived task that didn't merge isn't done.
    static func featureProgress(_ feature: Plan.Line, tasks: [String: WorkspaceInfo]) -> (done: Int, total: Int) {
        let done = feature.children.count { line in
            line.isChecked || line.workspaceID.map { id in tasks[id].map { $0.prInfo?.state == .merged } ?? true } == true
        }
        return (done, feature.children.count)
    }

    /// Each task's steps, from one walk of the plan.
    static func steps(in plan: Plan) -> [String: [SidebarPlanStep]] {
        let tasks = plan.lines.flatMap { [$0] + $0.descendants }.compactMap { line in
            line.workspaceID.map { id in
                (id, line.children.filter { $0.kind == .step }.map { SidebarPlanStep(title: $0.title, isDone: $0.isChecked, isForUser: $0.isForUser, id: $0.id) })
            }
        }
        return Dictionary(tasks, uniquingKeysWith: { first, _ in first })
    }

    func planRowsHeight(_ rows: [PlanRow], width: CGFloat) -> CGFloat {
        rows.reduce(CGFloat(0)) { total, row in
            switch row {
            case .workspace(let info): total + SidebarExpandedMetrics.workspaceHeight(for: info, sidebarWidth: width) + SidebarExpandedMetrics.workspaceGap
            case .plan(let plan): total + SidebarPlanRowRenderer.height(of: plan) + SidebarExpandedMetrics.workspaceGap
            case .composer: total + SidebarPlanRowRenderer.lineHeight + SidebarExpandedMetrics.workspaceGap
            }
        }
    }

    /// The rows built from `yOffset` down: where they end, and each one's frame.
    func buildPlanRows(_ rows: [PlanRow], yOffset: CGFloat) -> (bottomY: CGFloat, frames: [NSRect]) {
        var currentY = yOffset
        var frames: [NSRect] = []
        for row in rows {
            let top = currentY
            switch row {
            case .workspace(let info):
                currentY = buildWorkspaceSection(workspace: info, yOffset: currentY)
            case .plan(let plan):
                var renderer = SidebarPlanRowRenderer(row: plan, sidebarWidth: listWidth, top: currentY)
                if case .feature(let feature, _, _, _, _) = plan {
                    renderer.onFold = { [weak self] in self?.toggleFeature(feature.id) }
                    renderer.onCompose = { [weak self] in self?.compose(PlanComposer(kind: .toDo, featureID: feature.id)) }
                }
                if case .planned(let line, _, _) = plan { renderer.onStart = { [weak self] in self?.onStartTaskFromLine?(line.id) } }
                renderer.onCheck = { [weak self] in self?.onCheckPlanLine?($0) }
                let built = renderer.render()
                built.views.forEach(addExpandedView)
                hitAreas += built.hitAreas
                if let plus = built.plus, case .feature(let feature, _, _, _, _) = plan { featurePlusViews[feature.id] = plus }
                currentY = built.bottomY
            case .composer(let composer, let inFeature):
                currentY = placePlanField(composer, inFeature: inFeature, top: currentY)
            }
            let inset = SidebarExpandedMetrics.workspaceInsetX
            frames.append(NSRect(x: inset, y: currentY, width: listWidth - inset * 2, height: top - currentY))
            currentY -= SidebarExpandedMetrics.workspaceGap
        }
        return (currentY, frames)
    }
}
