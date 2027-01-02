import AppKit

/// Geometry captured when a drag starts, in the scroll document view's
/// coordinate space. Frames stay valid for the whole gesture because
/// sidebar rebuilds are suspended while a drag is in flight.
struct SidebarWorkspaceDrag {
    let workspaceID: String      // stable identity — store indices can shift mid-drag
    let title: String            // shown on the floating ghost card
    let rowFrame: NSRect         // dragged card's hit area
    let groupRowFrames: [NSRect] // rows in the same active/inactive group, top → bottom
    let position: Int            // dragged card's position within groupRowFrames
    let startPoint: NSPoint
    var proposesMembership = false
    var squadTarget: String?
    var isDragging = false       // movement exceeded the click threshold
    var currentSlot: Int?        // insertion slot (0...group count)
}

/// Pure drop-target math, kept off the view so tests can exercise it
/// without AppKit plumbing.
enum SidebarDragMath {
    /// Insertion slot for a cursor at `y` given the group rows' vertical
    /// midpoints ordered top → bottom (AppKit y grows upward, so the list
    /// is descending). Slot s means "insert above row s"; s == count means
    /// after the last row.
    static func insertionSlot(forY y: CGFloat, rowMidYs: [CGFloat]) -> Int {
        rowMidYs.filter { $0 > y }.count
    }

    /// Group position (after removal) that dropping at `slot` produces,
    /// or nil when the drop wouldn't move the row.
    static func targetPosition(slot: Int, draggedPosition: Int) -> Int? {
        if slot == draggedPosition || slot == draggedPosition + 1 { return nil }
        return slot > draggedPosition ? slot - 1 : slot
    }
}

// MARK: - Drag-to-reorder tracking (cards)

extension SidebarView {

    /// Called from mouseDown on a `.workspace` hit region. Follows the
    /// press until its mouse-up (`HeldPress`): a gesture that never leaves
    /// its original slot delivers the normal click, anything else becomes a
    /// reorder drag. Taking the events off the queue also keeps the
    /// window-move machinery from seeing them: the sidebar's subviews report
    /// `mouseDownCanMoveWindow == true`.
    func trackWorkspaceDrag(workspaceIndex: Int, rowFrame: NSRect, startPoint: NSPoint) {
        guard let window else {
            clickRow(workspaceIndex)
            return
        }
        guard var drag = makeWorkspaceDrag(workspaceIndex: workspaceIndex, rowFrame: rowFrame, startPoint: startPoint)
        else {
            deliverFallbackClick(workspaceIndex: workspaceIndex, window: window)
            return
        }
        workspaceDrag = drag
        HeldPress(window: window, holds: rowPressHolds).follow(
            isDragging: { drag.isDragging },
            moved: { event, _ in
                dragMoved(event, drag: &drag)
                workspaceDrag = drag
            },
            ended: { end in
                finishWorkspaceDrag()
                if end == .released { deliverDrop(drag) }
            }
        )
    }

    private func makeWorkspaceDrag(workspaceIndex: Int, rowFrame: NSRect, startPoint: NSPoint) -> SidebarWorkspaceDrag? {
        // The pinned rows stay on top, a Mission child under its parent, a
        // task under Finished at the end: a press on one is a click. A card
        // drags among the cards with no parent.
        if !squads.owners.isEmpty, let row = squads.residents.first(where: { $0.index == workspaceIndex }) {
            return SidebarWorkspaceDrag(workspaceID: row.id, title: row.title, rowFrame: rowFrame, groupRowFrames: [],
                                        position: 0, startPoint: startPoint, proposesMembership: true)
        }
        guard let dragged = lastInfos.first(where: { $0.index == workspaceIndex }), !dragged.isPinned, !dragged.isNested,
              !listedApart.contains(dragged.id)
        else { return nil }
        // A feature's tasks and their sub-tasks are listed in it and drag in the plan; Finished's don't drag.
        let section = displayedWorkspaceInfos.filter { $0.isInactive == dragged.isInactive && !$0.isPinned }
        var inPlan = false
        let listed = section.filter { info in
            if !info.isNested { inPlan = listedApart.contains(info.id) }
            return !inPlan
        }
        let group = listed.filter { !$0.isNested }
        let frameOf = { (info: WorkspaceInfo) in
            self.hitAreas.first { area in
                if case .workspace(let index) = area.region { return index == info.index }
                return false
            }?.frame
        }
        // A card and the children listed under it are one drop target: the
        // line between two cards falls below the first one's children.
        var frames: [NSRect] = []
        for info in listed {
            guard let frame = frameOf(info) else { continue }
            if info.isNested, let last = frames.popLast() {
                frames.append(last.union(frame))
            } else if !info.isNested {
                frames.append(frame)
            }
        }
        guard frames.count == group.count,
              let position = group.firstIndex(where: { $0.index == workspaceIndex })
        else { return nil }
        return SidebarWorkspaceDrag(
            workspaceID: dragged.id,
            title: dragged.title,
            rowFrame: rowFrame,
            groupRowFrames: frames,
            position: position,
            startPoint: startPoint
        )
    }

    private func dragMoved(_ event: NSEvent, drag: inout SidebarWorkspaceDrag) {
        let (start, frame, title) = (drag.startPoint, drag.rowFrame, drag.title)
        guard let y = dragPointerY(event, start: start, isDragging: &drag.isDragging, frame: frame, title: title) else { return }
        if drag.proposesMembership {
            let point = contentDocumentView.convert(event.locationInWindow, from: nil)
            drag.squadTarget = squadDropTarget(at: point)
            let frame = builtRows().first { $0.id == drag.squadTarget }?.frame
            dragInsertionView?.isHidden = frame == nil
            if let frame {
                dragInsertionView?.frame = frame
                dragInsertionView?.layer?.cornerRadius = Theme.Radius.card
                dragInsertionView?.layer?.backgroundColor = Self.accentColor.withAlphaComponent(0.18).cgColor
            }
            return
        }
        let slot = SidebarDragMath.insertionSlot(forY: y, rowMidYs: drag.groupRowFrames.map(\.midY))
        drag.currentSlot = slot
        updateInsertionIndicator(slot: slot, drag: drag)
    }

    /// The pointer's height in the list as a press drags, nil while it hasn't gone past the threshold. Past it, the row
    /// dims, its ghost follows, and the list scrolls at its edges.
    func dragPointerY(_ event: NSEvent, start: NSPoint, isDragging: inout Bool, frame: NSRect, title: String) -> CGFloat? {
        let point = contentDocumentView.convert(event.locationInWindow, from: nil)
        if !isDragging {
            guard hypot(point.x - start.x, point.y - start.y) > HeldPress.dragThreshold else { return nil }
            isDragging = true
            beginDragVisuals(frame: frame, title: title)
            NSEvent.startPeriodicEvents(afterDelay: 0.15, withPeriod: HeldPress.tickPeriod)
        }
        contentDocumentView.autoscroll(with: event)
        // Where the pointer is once the list has scrolled, kept to the part
        // of the list in view: past its edge, the row goes to the last slot
        // the user sees, its ghost and the line stay in view. (Autoscroll
        // reveals the pointer's place at once; this holds if it stops short.)
        let visible = visibleList
        let y = min(max(contentDocumentView.convert(event.locationInWindow, from: nil).y, visible.minY), visible.maxY)
        dragGhostView?.frame.origin.y = dragGhostOriginY + (y - start.y)
        return y
    }

    /// The tasks listed apart from those that drag among the cards: in a feature of the day plan, or under Finished.
    var listedApart: Set<String> { inFeatureIDs.union(finishedIDs).union(squads.owners) }

    /// A drop's place among the tasks that drag, as the store counts it: among all the tasks, those listed apart included.
    func storePosition(_ target: Int, draggedID: String) -> Int {
        let apart = listedApart
        guard !apart.isEmpty, let dragged = lastInfos.first(where: { $0.id == draggedID }) else { return target }
        let tasks = displayedWorkspaceInfos.filter { $0.isInactive == dragged.isInactive && !$0.isPinned && !$0.isNested }
        let dragging = tasks.filter { !apart.contains($0.id) }
        guard dragging.indices.contains(target) else { return target }
        return tasks.firstIndex { $0.id == dragging[target].id } ?? target
    }

    private func squadDropTarget(at point: NSPoint) -> String? {
        guard visibleList.contains(point), let id = builtRows().first(where: { $0.frame.contains(point) })?.id else { return nil }
        return squads.owners.contains(id) ? id : squads.parent[id]
    }

    /// mouseUp: resolve the workspace by ID against the freshest data
    /// (`finishWorkspaceDrag` just applied any deferred update) — store
    /// indices captured at mouseDown may have shifted. A gesture that
    /// ends where it started still counts as a click, matching the old
    /// press-to-switch behavior.
    private func deliverDrop(_ drag: SidebarWorkspaceDrag) {
        guard let currentIndex = lastInfos.first(where: { $0.id == drag.workspaceID })?.index else { return }
        // A reorder is no first click of a double-click.
        if drag.isDragging { lastRowPress = nil }
        if drag.isDragging && drag.proposesMembership {
            if let owner = drag.squadTarget, squads.owners.contains(owner), squads.residents.contains(where: { $0.id == drag.workspaceID }) {
                onProposeMember?(drag.workspaceID, owner)
            }
            return
        }
        if drag.isDragging,
           let slot = drag.currentSlot,
           let target = SidebarDragMath.targetPosition(slot: slot, draggedPosition: drag.position) {
            onWorkspaceReordered?(currentIndex, storePosition(target, draggedID: drag.workspaceID))
        } else {
            clickRow(currentIndex)
        }
    }

    /// Geometry capture failed — behave like a plain click, but still
    /// swallow the gesture so window-move can't grab it. Updates apply
    /// live during the wait, so re-resolve the workspace by id.
    private func deliverFallbackClick(workspaceIndex: Int, window: NSWindow) {
        let clickedID = lastInfos.first { $0.index == workspaceIndex }?.id
        // A press that lost its mouse-up clicks nothing.
        guard HeldPress(window: window, holds: rowPressHolds).swallowRest() else { return }
        if let clickedID {
            if let current = lastInfos.first(where: { $0.id == clickedID })?.index {
                clickRow(current)
            }
        } else {
            clickRow(workspaceIndex)
        }
    }

    /// A click on a row: the workspace, on its `clickedColumn` when another
    /// row was selected (its chips only show once it is).
    func clickRow(_ workspaceIndex: Int) {
        if let row = lastInfos.first(where: { $0.index == workspaceIndex }), openSquadRow(row.id) { return }
        clearSquadSelection()
        if let info = lastInfos.first(where: { $0.index == workspaceIndex }), !info.isActive,
           let column = info.clickedColumn {
            onColumnClicked?(workspaceIndex, column)
        } else {
            onWorkspaceClicked?(workspaceIndex)
        }
    }

    // MARK: - Visuals

    private func beginDragVisuals(frame: NSRect, title: String) {
        let ghost = cardDragGhost(frame: frame, title: title)
        contentDocumentView.addSubview(ghost)
        dragGhostView = ghost
        dragGhostOriginY = ghost.frame.origin.y

        let indicator = SidebarBackgroundView()
        indicator.wantsLayer = true
        indicator.layer?.backgroundColor = Self.accentColor.cgColor
        indicator.layer?.cornerRadius = 1
        indicator.isHidden = true
        contentDocumentView.addSubview(indicator)
        dragInsertionView = indicator
        followScroll()

        NSCursor.closedHand.set()
    }

    /// Dims the card and returns a ghost of it. Built from scratch rather
    /// than snapshotted: the card chrome lives in layer properties, which
    /// cacheDisplay does not reliably composite.
    private func cardDragGhost(frame: NSRect, title text: String) -> NSView {
        // Card-shaped veil dimming the original row.
        addDragDim(frame: frame)

        let ghost = SidebarBackgroundView(frame: frame)
        Self.addLiftedCard(to: ghost)

        let title = NSTextField(labelWithString: text)
        title.font = Theme.Font.title
        title.textColor = Theme.Color.textPrimary
        title.lineBreakMode = .byTruncatingTail
        // At the row's title, in the ghost's coordinates.
        let inset = SidebarExpandedMetrics.textX - SidebarExpandedMetrics.workspaceInsetX
        let height = min(SidebarExpandedMetrics.titleRowHeight + 1, frame.height)
        title.frame = NSRect(
            x: inset,
            // Centered on a one-line row.
            y: frame.height - min(SidebarExpandedMetrics.rowPaddingY, (frame.height - height) / 2) - height,
            width: frame.width - inset - SidebarExpandedMetrics.cardPaddingX,
            height: height
        )
        ghost.addSubview(title)
        return ghost
    }

    private func addDragDim(frame: NSRect) {
        let dim = SidebarBackgroundView(frame: frame)
        dim.wantsLayer = true
        dim.layer?.backgroundColor = Theme.Color.base.withAlphaComponent(0.6).cgColor
        dim.layer?.cornerRadius = 8
        contentDocumentView.addSubview(dim)
        dragDimView = dim
    }

    /// A card picked up off the list: raised, outlined, its shadow all
    /// around. A layer of its own, under what `view` holds: on the view's
    /// layer, AppKit clips at the corner radius and takes the shadow off.
    @discardableResult
    static func addLiftedCard(to view: NSView) -> CALayer? {
        view.wantsLayer = true
        guard let layer = view.layer else { return nil }
        let card = CALayer()
        card.frame = layer.bounds
        card.backgroundColor = Theme.Color.raised.withAlphaComponent(0.95).cgColor
        card.cornerRadius = 8
        card.borderWidth = 1
        card.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        card.shadowColor = NSColor.black.cgColor
        card.shadowOpacity = 0.5
        card.shadowRadius = 8
        card.shadowOffset = .zero
        layer.insertSublayer(card, at: 0)
        return card
    }

    private func updateInsertionIndicator(slot: Int, drag: SidebarWorkspaceDrag) {
        guard let indicator = dragInsertionView else { return }
        guard SidebarDragMath.targetPosition(slot: slot, draggedPosition: drag.position) != nil else {
            indicator.isHidden = true
            return
        }
        let rows = drag.groupRowFrames
        let gap = SidebarExpandedMetrics.workspaceGap
        let y: CGFloat
        if slot == 0 {
            y = rows[0].maxY + gap / 2
        } else if slot == rows.count {
            y = rows[rows.count - 1].minY - gap / 2
        } else {
            y = (rows[slot - 1].minY + rows[slot].maxY) / 2
        }
        let inset = SidebarExpandedMetrics.workspaceInsetX
        let width = listWidth - inset * 2
        indicator.frame = NSRect(x: inset, y: y - 1, width: width, height: 2)
        indicator.isHidden = false
    }

    /// Tear down drag state/visuals, then repair whatever was suppressed
    /// mid-drag: apply the deferred data update, and make the rebuild
    /// that was skipped if that update made none (the same data, under a
    /// signature already stored: `animates`, the catch-up card).
    func finishWorkspaceDrag() {
        let hadDragVisuals = dragDimView != nil
        workspaceDrag = nil
        planDrag = nil
        dragGhostView?.removeFromSuperview()
        dragGhostView = nil
        dragDimView?.removeFromSuperview()
        dragDimView = nil
        dragInsertionView?.removeFromSuperview()
        dragInsertionView = nil
        if hadDragVisuals {
            NSEvent.stopPeriodicEvents()
            NSCursor.arrow.set()
        }
        if let deferred = deferredDragUpdate {
            deferredDragUpdate = nil
            update(
                profiles: deferred.profiles, workspaces: deferred.workspaces
            )
        }
        if rebuildSkippedDuringDrag { rebuildContent() }
        followScroll()
    }
}
