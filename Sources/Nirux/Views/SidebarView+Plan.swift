import AppKit

// MARK: - The day plan (docs/design/plan.md)

/// While the space's day plan is on, Tasks lists the tasks in no feature, then the plan in its own order (each feature
/// with its lines and its tasks' rows nested under it, the to-dos and planned sessions outside any feature); the Lead's
/// own lines go under its row. The user writes in it (SidebarView+PlanWriting).
extension SidebarView {
    enum PlanRow: Equatable {
        case workspace(WorkspaceInfo)
        case plan(SidebarPlanRowRenderer.Row)
        /// The field a line is written in, at the end of its feature or of the plan.
        case composer(PlanComposer, inFeature: Bool)
    }

    /// `activeInfos` as the plan's rows and the tasks in no feature, the Lead's lines for under its row (`leadRow`, else
    /// they keep their place in the plan), and the tasks listed in a feature; without a plan, the rows as they always
    /// were.
    func planRows(_ activeInfos: [WorkspaceInfo], leadRow: Bool) -> (plan: [PlanRow], tasks: [PlanRow], lead: [PlanRow], inFeature: Set<String>) {
        guard let plan else { return ([], activeInfos.map(PlanRow.workspace), [], []) }
        // Each row's summary, read once: its dot, its fold, its line.
        let summaries = Dictionary(activeInfos.map { ($0.id, $0.rowSummary) }, uniquingKeysWith: { first, _ in first })
        let dots = Dictionary(
            activeInfos.compactMap { info in summaries[info.id].map { (info.id, info.featureDot($0)) } }, uniquingKeysWith: { first, _ in first }
        )
        let (listing, families) = planListing(plan, activeInfos, dots: dots, leadLinesApart: leadRow)
        let tasks = Dictionary(lastInfos.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let hasFeatures = plan.lines.contains { $0.kind == .feature }
        func listed(_ info: WorkspaceInfo, inFeature: Bool) -> PlanRow {
            var info = info
            info.inFeature = inFeature
            info.offersFeatures = hasFeatures && !inFeature && !info.isNested
            info.showsPlanLine = summaries[info.id].map(info.fitsOnOneLine) ?? false
            return .workspace(info)
        }
        func entryRows(_ entry: Plan.Listing.Entry) -> [PlanRow] {
            switch entry {
            case .feature(let feature, let isFolded):
                let lines = feature.descendants.filter { $0.kind != .step }
                return [.plan(.feature(feature, isFolded: isFolded, dots: lines.flatMap { Self.dots(of: $0, families: families, tasks: tasks, dots: dots) }))]
            case .task(_, false):
                return []
            case .task(let id, let inFeature):
                return (families[id] ?? []).map { listed($0, inFeature: inFeature) }
            case .line(let line, let inFeature) where line.isPlanned:
                let after = line.after.flatMap { plan.line($0) }.flatMap { $0.isChecked ? nil : $0.title }
                return [.plan(.planned(line, isNested: inFeature, after: after))]
            case .line(let line, let inFeature):
                return [.plan(.line(line, isNested: inFeature))]
            }
        }
        // The tasks in no feature: the plan doesn't hold them, or holds them outside any feature.
        let loose = listing.entries.compactMap { entry -> String? in if case .task(let id, false) = entry { id } else { nil } }
        let unsorted = Set(listing.otherTasks + loose)
        // A line under one of their lines lists under its row, with it: each line's task, from one walk of the plan.
        var holders: [String: String] = [:]
        func walk(_ lines: [Plan.Line], holder: String?) {
            for line in lines {
                if let holder { holders[line.id] = holder }
                walk(line.children, holder: line.workspaceID.flatMap { unsorted.contains($0) ? $0 : nil } ?? holder)
            }
        }
        // A feature's lines list in it.
        walk(plan.lines.filter { $0.kind != .feature }, holder: nil)
        var linesUnder: [String: [PlanRow]] = [:]
        var rows: [PlanRow] = []
        // Where each feature's rows end: a field written in it goes there.
        var featureEnds: [String: Int] = [:]
        var feature: String?
        for entry in listing.entries {
            if case .line(let line, false) = entry, let holder = holders[line.id] {
                linesUnder[holder, default: []] += entryRows(entry)
                continue
            }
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
        let others = activeInfos.filter { !$0.isNested && unsorted.contains($0.id) }.flatMap { info in
            (families[info.id] ?? []).map { listed($0, inFeature: false) } + (linesUnder[info.id] ?? [])
        }
        return (rows, others, leadLines, Set(families.keys).subtracting(unsorted))
    }

    /// How the plan lists `activeInfos`, and each listed task's rows: its own, then its sub-tasks'.
    func planListing(
        _ plan: Plan, _ activeInfos: [WorkspaceInfo], dots: [String: SidebarFeatureDot], leadLinesApart: Bool
    ) -> (listing: Plan.Listing, families: [String: [WorkspaceInfo]]) {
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
        // A fold keeps a task on screen or whose dot is amber or red, with its sub-tasks.
        let shown = Set(order.filter { families[$0]?.contains { $0.isActive || dots[$0.id]?.wantsAttention == true } == true })
        return (plan.listing(tasks: order, folded: foldedFeatures, shown: shown, leadLinesApart: leadLinesApart), families)
    }

    /// What a feature's dots, and so its ring, say of one of its lines: done once checked, else its task's and sub-tasks'
    /// `dots` (a sub-task's own line adds none), or a ring. A task no longer open is done once merged or closed.
    static func dots(
        of line: Plan.Line, families: [String: [WorkspaceInfo]], tasks: [String: WorkspaceInfo], dots: [String: SidebarFeatureDot]
    ) -> [SidebarFeatureDot] {
        guard !line.isChecked, let id = line.workspaceID else { return [line.isChecked ? .done : .open] }
        if let family = families[id] { return family.map { dots[$0.id] ?? .resting } }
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

    /// The feature holding the task on screen: it opens, and a task started meanwhile goes in it.
    var onScreenFeatureID: String? { featureID(holding: onScreenTaskID) }

    /// The feature holding `workspaceID`'s line, at any depth.
    func featureID(holding workspaceID: String?) -> String? {
        guard let plan, let line = workspaceID.flatMap(plan.line(ofWorkspace:)) else { return nil }
        return plan.lineage(of: line.id)?.first { $0.kind == .feature }?.id
    }

    /// The one feature open: the one the user opened or folded last while this task was on screen, else the on-screen
    /// task's.
    var openFeatureID: String? {
        let onScreen = onScreenTaskID
        // A feature deleted since: the on-screen task's opens.
        if let featureFold, featureFold.onScreen == onScreen, featureFold.open.map({ plan?.line($0) != nil }) ?? true {
            return featureFold.open
        }
        return onScreenFeatureID
    }

    /// The day plan's features, for a task in none (its card's Move to…): the one picked takes it at its end, and opens.
    func featureMenu(moving workspaceID: String) -> NSMenu {
        let menu = NSMenu()
        for feature in plan?.lines ?? [] where feature.kind == .feature {
            let item = NSMenuItem(title: feature.title, action: #selector(moveToFeature(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = [workspaceID, feature.id]
            menu.addItem(item)
        }
        return menu
    }

    @objc private func moveToFeature(_ item: NSMenuItem) {
        guard let ids = item.representedObject as? [String], ids.count == 2 else { return }
        guard onMovePlanItem?(.task(workspaceID: ids[0]), .under(ids[1]), .last) == true else { return }
        featureFold = FeatureFold(open: ids[1], onScreen: onScreenTaskID)
        renderNow()
    }

    /// Every feature but the open one.
    var foldedFeatures: Set<String> {
        let open = openFeatureID
        return Set((plan?.lines ?? []).filter { $0.kind == .feature && $0.id != open }.map(\.id))
    }

    var finishedTaskIDsForClose: Set<String> {
        let planned = planRows(activeTaskInfos, leadRow: !leadInfos.isEmpty)
        let split = Self.finishedSplit(planned.tasks, isUnfolded: showsFinished)
        return Self.workspaceIDs(in: split.finished)
    }

    static func workspaceIDs(in rows: [PlanRow]) -> Set<String> {
        Set(rows.compactMap { row in if case .workspace(let info) = row { info.id } else { nil } })
    }

    /// `rows`, the tasks in no feature, by family (a task, its sub-tasks and the lines under it): those listed under
    /// Finished are families whose tasks are all over, none asking the user, working, running a program or marked
    /// unread, nor on screen while folded, with no line under them left to do.
    static func finishedSplit(_ rows: [PlanRow], isUnfolded: Bool) -> (kept: [PlanRow], finished: [PlanRow]) {
        var families: [[PlanRow]] = []
        for row in rows {
            let startsFamily = if case .workspace(let info) = row { info.parentTitle == nil } else { false }
            if startsFamily || families.isEmpty { families.append([row]) } else { families[families.count - 1].append(row) }
        }
        func isOver(_ row: PlanRow) -> Bool {
            switch row {
            case .workspace(let info):
                info.finish != nil && (isUnfolded || !info.isActive) && !info.asksUser && info.cardState != .working && !info.runsAProgram
                    && info.notification == nil
            case .plan(.line(let line, _)): line.isChecked
            case .plan(.planned): false
            case .plan, .composer: true
            }
        }
        func isOver(_ family: [PlanRow]) -> Bool {
            family.contains { if case .workspace = $0 { true } else { false } } && family.allSatisfy(isOver)
        }
        return (families.filter { !isOver($0) }.flatMap { $0 }, families.filter(isOver).flatMap { $0 })
    }

    /// A task's row hidden under a folded Finished, or under a folded feature of the day plan, as last built.
    func isHiddenUnderFold(_ row: WorkspaceInfo) -> Bool {
        if finishedIDs.contains(row.id) { return !showsFinished }
        guard plan != nil, !row.isInactive, !row.isPinned else { return false }
        return !(builtPlanRows + builtTaskRows).contains { if case .workspace(let info) = $0.row { info.id == row.id } else { false } }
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
        let now = clock(), date = wallClock()
        return rows.reduce(CGFloat(0)) { total, row in
            switch row {
            case .workspace(let info):
                total + (cardToTakeBack(info, key: cardKey(info, width: width, now: now, date: date)).map { $0.top - $0.result.bottomY }
                    ?? SidebarExpandedMetrics.workspaceHeight(for: info, sidebarWidth: width, now: date)) + SidebarExpandedMetrics.workspaceGap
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
                if case .feature(let feature, _, _) = plan {
                    renderer.onFold = { [weak self] in self?.toggleFeature(feature.id) }
                    renderer.onCompose = { [weak self] in self?.compose(PlanComposer(kind: .toDo, featureID: feature.id)) }
                }
                if case .planned(let line, _, _) = plan { renderer.onStart = { [weak self] in self?.onStartTaskFromLine?(line.id) } }
                renderer.onCheck = { [weak self] in self?.onCheckPlanLine?($0) }
                let built = renderer.render()
                built.views.forEach(addExpandedView)
                hitAreas += built.hitAreas
                if let plus = built.plus, case .feature(let feature, _, _) = plan { featurePlusViews[feature.id] = plus }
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
