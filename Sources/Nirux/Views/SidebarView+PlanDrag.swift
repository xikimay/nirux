import AppKit

// MARK: - Moving lines and tasks in the day plan (docs/design/plan.md)

/// A line or a task dragged to another place of the day plan, with the places it can go, measured on the rows as
/// built: rebuilds wait while it is dragged.
struct SidebarPlanDrag {
    enum Item: Equatable {
        /// A feature, a to-do, a Lead line or a planned session.
        case line(String)
        case task(workspaceID: String)
    }

    let item: Item
    let title: String
    /// The dragged row, with what is listed under it.
    let frame: NSRect
    let drops: [SidebarPlanDrop]
    let startPoint: NSPoint
    var isDragging = false
    var drop: SidebarPlanDrop?
}

/// Where a moved line goes among its place's lines: first, right after one, or last as the plan stands when it moves.
enum SidebarPlanSlot: Hashable {
    case first, after(String), last
}

extension Plan {
    mutating func move(_ id: String, to place: Place, in slot: SidebarPlanSlot, by author: Author, at time: TimeInterval) throws {
        switch slot {
        case .first: try move(id, to: place, index: 0, by: author, at: time)
        case .after(let line): try move(id, to: place, after: line, by: author, at: time)
        case .last: try move(id, to: place, index: nil, by: author, at: time)
        }
    }
}

/// Where a dragged line or task goes: after a block of its new place (a line with what is listed under it, a feature
/// with its lines, a task with its sub-tasks), first there, or at a folded feature's end.
struct SidebarPlanDrop: Equatable {
    enum Place: Equatable {
        case feature(String)
        /// The plan's own lines, features among them.
        case top
        /// The tasks in no feature, in their own order.
        case tasks
    }

    var place: Place
    /// The block it goes after (a line's id, or among the tasks a task's workspace id), first, or a folded feature's end.
    var slot: SidebarPlanSlot
    var after: String? { if case .after(let id) = slot { id } else { nil } }
    /// Where its line shows: its height, and how far in.
    var y: CGFloat
    var x: CGFloat

    /// The drop nearest the pointer; between two at the same height (a feature's end, the place after it), the
    /// pointer's side of the feature's indent. Nil over the dragged row and its own slots: it stays, unless the pointer
    /// is just above it on the indent's side of the end of the feature right above it.
    static func nearest(_ drops: [SidebarPlanDrop], to point: NSPoint, staying frame: NSRect) -> SidebarPlanDrop? {
        let gap = SidebarExpandedMetrics.workspaceGap
        let nearest = drops.min { a, b in
            let (da, db) = (abs(a.y - point.y), abs(b.y - point.y))
            guard abs(da - db) < 1 else { return da < db }
            return (point.x < a.x ? 1 : 0) < (point.x < b.x ? 1 : 0)
        }
        guard point.y >= frame.minY - gap, point.y <= frame.maxY + gap else { return nearest }
        guard point.y > frame.maxY, let nearest, case .feature = nearest.place, abs(nearest.y - point.y) <= gap, point.x >= nearest.x else {
            return nil
        }
        return nearest
    }

    /// One block of a place: what drags, or is dropped after, as one.
    private struct Block {
        var place: Place
        var id: String
        var frame: NSRect
    }

    /// The places `item` can go among the plan's rows and the tasks in no feature as built, top down, its own left
    /// out, and the frame of what drags with it. `planTop` and `tasksTop`: where each starts; `leadRow`: the Lead's
    /// lines outside any feature list under its row, so a Lead line goes there or into a feature. A folded feature
    /// takes it at its end.
    static func drops(
        for item: SidebarPlanDrag.Item, plan planRows: [(row: SidebarView.PlanRow, frame: NSRect)], planTop: CGFloat,
        tasks taskRows: [(row: SidebarView.PlanRow, frame: NSRect)], tasksTop: CGFloat, in plan: Plan,
        leadRow: Bool, underLead leadLines: [(id: String, frame: NSRect)]
    ) -> (drops: [SidebarPlanDrop], frame: NSRect?) {
        let gap = SidebarExpandedMetrics.workspaceGap / 2
        var blocks: [Block] = []
        // A row joins its place's last block when it's the same: a feature's rows are blocks of two places at once.
        func add(_ place: Place, _ id: String, _ frame: NSRect) {
            if let last = blocks.lastIndex(where: { $0.place == place }), blocks[last].id == id {
                blocks[last].frame = blocks[last].frame.union(frame)
            } else {
                blocks.append(Block(place: place, id: id, frame: frame))
            }
        }
        // Where a feature's first line goes: under its row.
        var featureTops: [(id: String, y: CGFloat, isFolded: Bool)] = []
        // A sub-task's row (or a row whose line isn't found) goes with the row above it.
        var above: (top: String, child: (feature: String, id: String)?)?
        for (row, frame) in planRows {
            let lineID: String?
            switch row {
            case .workspace(let info) where info.parentTitle != nil: lineID = nil
            case .workspace(let info): lineID = plan.line(ofWorkspace: info.id)?.id
            case .plan(.feature(let line, let isFolded, _)):
                featureTops.append((line.id, frame.minY - gap, isFolded))
                lineID = line.id
            case .plan(.line(let line, _)), .plan(.planned(let line, _, _)): lineID = line.id
            case .plan(.leadLine), .plan(.completed), .composer: continue
            }
            if let lineID, let lineage = plan.lineage(of: lineID), let top = lineage.first {
                above = (top.id, top.kind == .feature && lineage.count > 1 ? (top.id, lineage[1].id) : nil)
            }
            guard let above else { continue }
            add(.top, above.top, frame)
            if let child = above.child { add(.feature(child.feature), child.id, frame) }
        }
        var root: String?
        // A task's sub-tasks and the lines under its line go with its row.
        for (row, frame) in taskRows {
            if case .workspace(let info) = row, info.parentTitle == nil { root = info.id }
            if let root { add(.tasks, root, frame) }
        }

        var drops: [SidebarPlanDrop] = []
        if case .line(let id) = item, let first = leadLines.first, plan.line(id)?.kind == .lead,
           let firstIndex = plan.lines.firstIndex(where: { $0.id == first.id }) {
            // Other root lines can precede or separate the visible Lead lines.
            let ownIndex = plan.lines.firstIndex { $0.id == id }
            let previous = ownIndex.flatMap { plan.lines[..<$0].last?.id }
            func offer(after: String?, y: CGFloat) {
                guard after != id, ownIndex == nil || after != previous else { return }
                drops.append(SidebarPlanDrop(place: .top, slot: after.map(SidebarPlanSlot.after) ?? .first, y: y, x: SidebarExpandedMetrics.workspaceInsetX))
            }
            offer(after: plan.lines[..<firstIndex].last?.id, y: first.frame.maxY + gap)
            for line in leadLines {
                offer(after: line.id, y: line.frame.minY - gap)
            }
        }

        // The item's own block: its line's (a task's), or among the tasks its row's.
        let ownID: String? = switch item {
        case .line(let id): id
        case .task(let id): plan.line(ofWorkspace: id)?.id ?? id
        }
        // Among the tasks in no feature, a task's block is its row's.
        let own = blocks.first { block in
            if case .task(let id) = item, block.place == .tasks { block.id == id } else { block.id == ownID && block.place != .tasks }
        }
        let kind: Plan.Line.Kind? = if case .line(let id) = item { plan.line(id)?.kind } else { nil }
        let places: [(place: Place, first: CGFloat)] = [(.top, planTop - gap)] + featureTops.map { (.feature($0.id), $0.y) }
            + [(.tasks, tasksTop - gap)]
        let folded = Set(featureTops.filter(\.isFolded).map(\.id))
        for (place, first) in places {
            switch (item, place) {
            case (.line, .tasks), (.task, .top): continue
            case (.line, .feature) where kind == .feature: continue
            case (.line, .top) where kind == .lead && leadRow: continue
            default: break
            }
            let x = SidebarExpandedMetrics.workspaceInsetX + (place == .top || place == .tasks ? 0 : SidebarExpandedMetrics.nestIndent)
            // Folded, its lines don't show: one place, its end (under the rows it still lists), which it opens on.
            if case .feature(let id) = place, folded.contains(id) {
                let last = plan.line(id)?.children.last?.id
                let y = blocks.last { $0.place == place }.map { $0.frame.minY - gap } ?? first
                if last != ownID { drops.append(SidebarPlanDrop(place: place, slot: .last, y: y, x: x)) }
                continue
            }
            let placed = blocks.filter { $0.place == place }
            let ownIndex = own.flatMap { own in own.place == place ? placed.firstIndex { $0.id == own.id } : nil }
            for (index, after) in ([nil] + placed.map(Optional.some)).enumerated() {
                // Where it already is: right after the block before its own, or after its own.
                if let ownIndex, index == ownIndex || index == ownIndex + 1 { continue }
                drops.append(SidebarPlanDrop(place: place, slot: after.map { .after($0.id) } ?? .first, y: after.map { $0.frame.minY - gap } ?? first, x: x))
            }
        }
        // Top down: a feature's drops sit among the plan's own.
        drops.sort { $0.y > $1.y }
        let frame = own?.frame ?? leadLines.first { $0.id == ownID }?.frame
        return (drops, frame)
    }
}

extension SidebarView {
    /// What a press on a row drags in the day plan: a feature, a to-do, a Lead line or a planned session, or a task's
    /// row (not a sub-task's, nor the Lead's). Nil for the rest, a step.
    func planDragItem(at region: SidebarHitRegion) -> (item: SidebarPlanDrag.Item, title: String)? {
        guard let plan else { return nil }
        switch region {
        case .planLine(let id), .featureFold(let id):
            guard let line = plan.line(id), line.kind != .step else { return nil }
            return (.line(id), line.title)
        case .workspace(let index):
            // An archived task keeps its own reorder; one under Finished doesn't move.
            guard let info = lastInfos.first(where: { $0.index == index }), !info.isPinned, !info.isNested, !info.isInactive,
                  info.squad == nil, !finishedIDs.contains(info.id)
            else { return nil }
            return (.task(workspaceID: info.id), info.title)
        default:
            return nil
        }
    }

    /// Follows a press on a row of the day plan to its mouse-up (`HeldPress`): past the threshold it drags the line,
    /// the feature or the task to the place the line shows; a press that doesn't drag clicks the task's row, or opens
    /// or folds the feature.
    func trackPlanDrag(_ item: SidebarPlanDrag.Item, title: String, area: SidebarHitArea, startPoint: NSPoint) {
        guard let window, let plan else { return deliverPlanDrop(SidebarPlanDrag(item: item, title: title, frame: area.frame, drops: [], startPoint: startPoint)) }
        let measured = SidebarPlanDrop.drops(
            for: item, plan: builtPlanRows, planTop: planTop, tasks: builtTaskRows, tasksTop: tasksTop, in: plan,
            leadRow: !leadInfos.isEmpty, underLead: builtLeadLines
        )
        var drag = SidebarPlanDrag(item: item, title: title, frame: measured.frame ?? area.frame, drops: measured.drops, startPoint: startPoint)
        planDrag = drag
        HeldPress(window: window, holds: rowPressHolds).follow(
            isDragging: { drag.isDragging },
            moved: { event, _ in
                let (start, frame) = (drag.startPoint, drag.frame)
                guard let y = dragPointerY(event, start: start, isDragging: &drag.isDragging, frame: frame, title: title) else { return }
                let x = contentDocumentView.convert(event.locationInWindow, from: nil).x
                drag.drop = SidebarPlanDrop.nearest(drag.drops, to: NSPoint(x: x, y: y), staying: frame)
                showDropLine(drag.drop)
                planDrag = drag
            },
            ended: { end in
                finishWorkspaceDrag()
                if end == .released { deliverPlanDrop(drag) }
            }
        )
    }

    private func showDropLine(_ drop: SidebarPlanDrop?) {
        guard let indicator = dragInsertionView else { return }
        indicator.isHidden = drop == nil
        guard let drop else { return }
        indicator.frame = NSRect(x: drop.x, y: drop.y - 1, width: max(0, listWidth - drop.x - SidebarExpandedMetrics.workspaceInsetX), height: 2)
    }

    /// A drop moves the line, the feature, or the task's line (one made for a task the plan doesn't hold yet), and opens
    /// the folded feature it went in; a task dropped among the tasks in no feature leaves its feature and takes its place
    /// in their order. A press that didn't drag clicks the task's row, or opens or folds the feature.
    private func deliverPlanDrop(_ drag: SidebarPlanDrag) {
        guard drag.isDragging else {
            switch drag.item {
            case .task(let id): if let index = lastInfos.first(where: { $0.id == id })?.index { clickRow(index) }
            case .line(let id): if plan?.line(id)?.kind == .feature { toggleFeature(id) }
            }
            return
        }
        // A move is no first click of a double-click.
        lastRowPress = nil
        guard let drop = drag.drop else { return }
        switch (drag.item, drop.place) {
        case (_, .feature(let feature)):
            let wasFolded = foldedFeatures.contains(feature)
            if onMovePlanItem?(drag.item, .under(feature), drop.slot) == true, wasFolded {
                featureFold = FeatureFold(open: feature, onScreen: onScreenTaskID)
            }
        case (_, .top):
            onMovePlanItem?(drag.item, .top, drop.slot)
        case (.task(let id), .tasks):
            // Out of its feature first: refused, it keeps its place.
            if inFeatureIDs.contains(id), onTaskLeavesFeature?(id) != true { break }
            if let index = lastInfos.first(where: { $0.id == id })?.index { onWorkspaceReordered?(index, taskPosition(id, after: drop.after)) }
        case (.line, .tasks):
            return
        }
        renderNow()
    }

    /// Where a task dropped among the tasks in no feature, after `after` (first for nil), goes in their store's order,
    /// which counts the features' tasks too.
    func taskPosition(_ id: String, after: String?) -> Int {
        let others = displayedWorkspaceInfos.filter { !$0.isInactive && !$0.isPinned && !$0.isNested && $0.id != id }.map(\.id)
        if let after, let index = others.firstIndex(of: after) { return index + 1 }
        return others.firstIndex { !inFeatureIDs.contains($0) && !squads.owners.contains($0) } ?? others.count
    }
}
