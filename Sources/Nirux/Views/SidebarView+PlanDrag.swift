import AppKit

// MARK: - Moving lines and tasks in the day plan (docs/design/plan.md)

/// A line or a task dragged to another place of the day plan, with the places it can go, measured on the rows as
/// built: rebuilds wait while it is dragged.
struct SidebarPlanDrag {
    enum Item: Equatable {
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

/// Where a dragged line or task goes: after a block of its new place (a line with what is listed under it, a task with
/// its sub-tasks), or first there.
struct SidebarPlanDrop: Equatable {
    enum Place: Equatable {
        case feature(String)
        /// The loose lines, outside any feature.
        case top
        /// The tasks in no feature, in their own order.
        case tasks
    }

    var place: Place
    /// The block it goes after: a line's id, or among the tasks a task's workspace id; nil: first.
    var after: String?
    /// Where its line shows: its height, and how far in.
    var y: CGFloat
    var x: CGFloat

    /// The drop nearest the pointer; between two at the same height (a feature's end, the place after it), the
    /// pointer's side of the feature's indent. Nil over the dragged row and its own slots: it stays.
    static func nearest(_ drops: [SidebarPlanDrop], to point: NSPoint, staying frame: NSRect) -> SidebarPlanDrop? {
        let gap = SidebarExpandedMetrics.workspaceGap
        guard point.y < frame.minY - gap || point.y > frame.maxY + gap else { return nil }
        return drops.min { a, b in
            let (da, db) = (abs(a.y - point.y), abs(b.y - point.y))
            guard abs(da - db) < 1 else { return da < db }
            return (point.x < a.x ? 1 : 0) < (point.x < b.x ? 1 : 0)
        }
    }

    /// The places `item` can go among `rows` (Tasks as built, top down), its own left out, and the frame of what drags
    /// with it.
    static func drops(
        for item: SidebarPlanDrag.Item, among rows: [(row: SidebarView.PlanRow, frame: NSRect)], plan: Plan,
        underLead leadLines: [(id: String, frame: NSRect)]
    ) -> (drops: [SidebarPlanDrop], frame: NSRect?) {
        struct Block { var place: Place; var id: String; var frame: NSRect }
        var blocks: [Block] = []
        // Where each place's first drop goes, in the order the places come.
        var firsts: [(place: Place, y: CGFloat)] = []
        var feature: Plan.Line?
        var itemFrame: NSRect?
        let gap = SidebarExpandedMetrics.workspaceGap / 2
        func add(_ place: Place, head: String?, frame: NSRect) {
            if !firsts.contains(where: { $0.place == place }) { firsts.append((place, frame.maxY + gap)) }
            if let head, blocks.last?.place != place || blocks.last?.id != head {
                blocks.append(Block(place: place, id: head, frame: frame))
            } else if blocks.last?.place == place {
                blocks[blocks.count - 1].frame = blocks[blocks.count - 1].frame.union(frame)
            }
        }
        for (row, frame) in rows {
            switch row {
            case .plan(.feature(let line, _, _, _)):
                feature = line
                firsts.append((.feature(line.id), frame.minY - gap))
            case .workspace(let info):
                if info.parentTitle == nil, item == .task(workspaceID: info.id) { itemFrame = frame }
                if let feature, info.inFeature {
                    let line = plan.line(ofWorkspace: info.id)
                    add(.feature(feature.id), head: line.flatMap { line in feature.children.contains { $0.id == line.id } ? line.id : nil }, frame: frame)
                } else {
                    feature = nil
                    add(.tasks, head: info.parentTitle == nil ? info.id : nil, frame: frame)
                }
            case .plan(.line(let line, let isNested)), .plan(.planned(let line, let isNested, _)):
                if item == .line(line.id) { itemFrame = frame }
                if let feature, isNested {
                    add(.feature(feature.id), head: feature.children.contains { $0.id == line.id } ? line.id : nil, frame: frame)
                } else {
                    feature = nil
                    add(.top, head: plan.lines.contains { $0.id == line.id } ? line.id : nil, frame: frame)
                }
            case .plan(.completed), .composer:
                continue
            }
        }
        var drops: [SidebarPlanDrop] = []
        if case .line(let id) = item, let first = leadLines.first, plan.line(id)?.kind == .lead,
           let firstIndex = plan.lines.firstIndex(where: { $0.id == first.id }) {
            // Other root lines can precede or separate the visible Lead lines.
            let ownIndex = plan.lines.firstIndex { $0.id == id }
            let previous = ownIndex.flatMap { plan.lines[..<$0].last?.id }
            func offer(after: String?, y: CGFloat) {
                guard after != id, ownIndex == nil || after != previous else { return }
                drops.append(SidebarPlanDrop(place: .top, after: after, y: y, x: SidebarExpandedMetrics.workspaceInsetX))
            }
            offer(after: plan.lines[..<firstIndex].last?.id, y: first.frame.maxY + gap)
            for line in leadLines {
                if line.id == id { itemFrame = line.frame }
                offer(after: line.id, y: line.frame.minY - gap)
            }
        }
        // A place with nothing in it yet takes its lines where it would start.
        let end = (rows.last?.frame.minY ?? 0) - gap
        if !firsts.contains(where: { $0.place == .tasks }) {
            firsts.append((.tasks, firsts.first { $0.place == .top }?.y ?? end))
        }
        if !firsts.contains(where: { $0.place == .top }) { firsts.append((.top, end)) }

        let own = blocks.firstIndex { block in
            switch item {
            case .line(let id): block.id == id
            case .task(let id): block.id == id || block.id == plan.line(ofWorkspace: id)?.id
            }
        }
        let offered: (Place) -> Bool = { place in
            switch (item, place) {
            case (_, .feature): true
            case (.line, .top), (.task, .tasks): true
            case (.line, .tasks), (.task, .top): false
            }
        }
        for (place, y) in firsts where offered(place) {
            let x = SidebarExpandedMetrics.workspaceInsetX + (place == .tasks || place == .top ? 0 : SidebarExpandedMetrics.nestIndent)
            let placed = blocks.filter { $0.place == place }
            for (index, after) in ([nil] + placed.map(Optional.some)).enumerated() {
                // Where it already is: right after the block before its own, or after its own.
                if let own, blocks[own].place == place {
                    let ownIndex = placed.firstIndex { $0.id == blocks[own].id }.map { $0 + 1 }
                    if index == ownIndex || index == ownIndex.map({ $0 - 1 }) { continue }
                }
                drops.append(SidebarPlanDrop(place: place, after: after?.id, y: after.map { $0.frame.minY - gap } ?? y, x: x))
            }
        }
        return (drops, own.map { blocks[$0].frame } ?? itemFrame)
    }
}

extension SidebarView {
    /// What a press on a row drags in the day plan: a to-do, a Lead line or a planned session, or a task's row (not a
    /// sub-task's, nor the Lead's). Nil for the rest, a step.
    func planDragItem(at region: SidebarHitRegion) -> (item: SidebarPlanDrag.Item, title: String)? {
        guard let plan else { return nil }
        switch region {
        case .planLine(let id):
            guard let line = plan.line(id), line.kind != .step else { return nil }
            return (.line(id), line.title)
        case .workspace(let index):
            // An archived task keeps its own reorder.
            guard let info = lastInfos.first(where: { $0.index == index }), !info.isLead, !info.isNested, !info.isInactive else { return nil }
            return (.task(workspaceID: info.id), info.title)
        default:
            return nil
        }
    }

    /// Follows a press on a row of the day plan to its mouse-up (`HeldPress`): past the threshold it drags the line
    /// or the task to the place the line shows; a press that doesn't drag clicks the task's row.
    func trackPlanDrag(_ item: SidebarPlanDrag.Item, title: String, area: SidebarHitArea, startPoint: NSPoint) {
        guard let window, let plan else { return deliverPlanDrop(SidebarPlanDrag(item: item, title: title, frame: area.frame, drops: [], startPoint: startPoint)) }
        let measured = SidebarPlanDrop.drops(for: item, among: builtTaskRows, plan: plan, underLead: builtLeadLines)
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

    /// A drop moves the line, or the task's line, and a task dropped among the tasks takes its place in their order;
    /// a press that didn't drag clicks the task's row.
    private func deliverPlanDrop(_ drag: SidebarPlanDrag) {
        guard drag.isDragging else {
            if case .task(let id) = drag.item, let index = lastInfos.first(where: { $0.id == id })?.index { clickRow(index) }
            return
        }
        // A move is no first click of a double-click.
        lastRowPress = nil
        guard let drop = drag.drop else { return }
        switch (drag.item, drop.place) {
        case (_, .feature(let feature)):
            onMovePlanItem?(drag.item, .under(feature), drop.after)
        case (.line, .top):
            onMovePlanItem?(drag.item, .top, drop.after)
        case (.task(let id), .tasks):
            // Out of its feature first: refused, it keeps its place in the tasks' order too.
            if inFeatureIDs.contains(id), onMovePlanItem?(drag.item, .top, nil) != true { break }
            if let index = lastInfos.first(where: { $0.id == id })?.index { onWorkspaceReordered?(index, taskPosition(id, after: drop.after)) }
        case (.line, .tasks), (.task, .top):
            return
        }
        renderNow()
    }

    /// Where a task dropped among the tasks in no feature, after `after` (first for nil), goes in their store's order,
    /// which counts the features' tasks too.
    func taskPosition(_ id: String, after: String?) -> Int {
        let others = activeTaskInfos.filter { !$0.isNested && $0.id != id }.map(\.id)
        if let after, let index = others.firstIndex(of: after) { return index + 1 }
        return others.firstIndex { !inFeatureIDs.contains($0) } ?? others.count
    }
}
