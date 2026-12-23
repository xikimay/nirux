import AppKit

// MARK: - Rendering

private final class FinishedCloseButton: NSButton {
    override var canBecomeKeyView: Bool { isEnabled && !isHiddenOrHasHiddenAncestor && window != nil }
}

extension SidebarView {

    /// Main entry point for rebuilding the sidebar's content: the rail or
    /// the cards.
    func rebuildContent() {
        // Never rebuild mid-drag: rows would shift under the captured drag
        // geometry. SidebarView+Drag defers updates until the drag ends.
        guard !isDraggingRow else {
            rebuildSkippedDuringDrag = true
            return
        }
        defer { updateShortcuts() }
        let disclosureHadFocus = finishedDisclosure != nil && window?.firstResponder === finishedDisclosure
        let closeHadFocus = finishedCloseButton != nil && window?.firstResponder === finishedCloseButton
        defer {
            if disclosureHadFocus, let disclosure = finishedDisclosure { window?.makeFirstResponder(disclosure) }
            if closeHadFocus, let button = finishedCloseButton { window?.makeFirstResponder(button) }
            taskPreview.refresh()
        }
        lastLayoutSize = bounds.size
        isRebuildAsked = false
        rebuildSkippedDuringDrag = false
        // Before the rows go: what the list hangs by.
        let anchor = scrollAnchor()
        builtRowIDs = Dictionary(lastInfos.map { ($0.index, $0.id) }, uniquingKeysWith: { first, _ in first })
        // The last build's cards: this one takes back each whose key holds
        // (`takeBackCard`); it drops those it won't before it builds
        // (`dropCardsNotTakenBack`), and any left as it ends (`dropUnusedCards`).
        reusableCards = builtCards
        builtCards = [:]
        resetRenderState()
        showIconRail()
        defer {
            turnCharactersToPointer()
            scheduleBlink()
        }
        guard isExpanded else {
            // The rail lists every task.
            finishedIDs = []
            dropUnusedCards()
            // Kept across rebuilds, put back by the next expanded one.
            onboardingCardView?.removeFromSuperview()
            approvalButtonArming.removeAll()
            guard !isRailHidden else { return }
            applyBirthMotion()
            applyRailResidentMotion()
            return
        }

        // The space's Lead, then its residents, go above the Tasks header
        // (docs/design/spaces.md).
        var leadInfos = self.leadInfos
        let sleepers = groupedSleepers
        groupedSleeperIDs = Set(sleepers.map(\.id))
        var residentInfos = self.residentInfos.filter { !groupedSleeperIDs.contains($0.id) }
        var planned = planRows(activeTaskInfos, leadRow: !leadInfos.isEmpty)
        let finished = Self.finishedSplit(planned.tasks, isUnfolded: showsFinished)
        planned.tasks = finished.kept
        finishedIDs = Self.workspaceIDs(in: finished.finished)
        let finishedCount = finishedIDs.count
        let holdingWork = finished.finished.count { row in if case .workspace(let info) = row { info.workLeft != nil } else { false } }
        if finishedCount == 0 { showsFinished = false }
        var shownFinished = showsFinished ? finished.finished : []
        inFeatureIDs = planned.inFeature
        let inactiveInfos = displayedWorkspaceInfos.filter { $0.isInactive }
        var listedInactiveInfos = inactiveInfos.filter(listsWorkspace)
        let activeProfile = lastProfiles.first(where: { $0.isActive })
        let hasProduct = onOpenProduct != nil && activeProfile != nil
        if !hasProduct {
            var fallback = SidebarPullWarnings()
            leadInfos = leadInfos.map { fallback.markFirst($0) }
            residentInfos = residentInfos.map { fallback.markFirst($0) }
            planned.tasks = planned.tasks.map { fallback.markFirst($0) }
            planned.plan = planned.plan.map { fallback.markFirst($0) }
            shownFinished = shownFinished.map { fallback.markFirst($0) }
            listedInactiveInfos = listedInactiveInfos.map { fallback.markFirst($0) }
        }
        let catchUpHeight = catchUp.map { SidebarCatchUpCardRenderer.height(of: $0) + SidebarCatchUpCardRenderer.Metrics.gapBelow } ?? 0
        // At the width the clip shows for the list's height.
        let fitted = contentScrollView.documentWidth(frameSize: listFrame.size) { width in
            let archived = archivedListHeight(listedInactiveInfos, width: width)
            let height = expandedContentHeight(
                hasPicker: activeProfile != nil,
                pinnedInfos: leadInfos + residentInfos,
                sleeperCount: sleepers.count,
                planned: planned,
                finished: finishedCount > 0 ? shownFinished : nil,
                archivedHeight: inactiveInfos.isEmpty ? nil : archived,
                onboardingHeight: onboardingCardHeight(listWidth: width),
                width: width
            ) + catchUpHeight
            return (height, (archived: archived, contentH: height))
        }
        listWidth = fitted.width
        let (archivedHeight, contentH) = fitted.measured
        let plannedInfos = (planned.lead + planned.tasks + planned.plan + shownFinished).compactMap { row in
            if case .workspace(let info) = row { info } else { nil }
        }
        // The lines with a character stand in one pane of glass, the sleepers' last.
        let inPane = (leadInfos + residentInfos).filter { $0.figure != nil }.map(\.id)
        let ends = GlassPaneEnds(first: inPane.first, last: sleepers.isEmpty ? inPane.last : nil)
        dropCardsNotTakenBack(by: leadInfos + residentInfos + plannedInfos + listedInactiveInfos, width: listWidth, pane: ends)
        let offered = reusableCards.count
        let onboardingCard = preparedOnboardingCard()

        let docHeight = max(listFrame.height, contentH)
        contentDocumentView.frame = NSRect(x: 0, y: 0, width: listWidth, height: docHeight)

        var yOffset = docHeight - SidebarExpandedMetrics.topPadding
        if let activeProfile {
            yOffset = buildSpacePicker(activeProfile, top: yOffset)
            yOffset -= SidebarExpandedMetrics.pickerBottomGap
        }
        if hasProduct {
            yOffset = buildProductRow(top: yOffset) - SidebarExpandedMetrics.pickerBottomGap
        }
        if navigation.hasBoard { yOffset = buildBoardRow(top: yOffset) - SidebarExpandedMetrics.pickerBottomGap }
        if navigation.hasKnowledge, onOpenKnowledge != nil, activeProfile != nil {
            yOffset = buildKnowledgeRow(top: yOffset) - SidebarExpandedMetrics.pickerBottomGap
        }
        if !leadInfos.isEmpty || !residentInfos.isEmpty || !sleepers.isEmpty {
            let viewsBefore = expandedViews.count
            let lead = buildPlanRows(planned.lead, yOffset: buildWorkspaceGroup(leadInfos, yOffset: yOffset, pane: ends))
            builtLeadLines = zip(planned.lead, lead.frames).compactMap { row, frame in
                guard case .plan(.leadLine(let line)) = row else { return nil }
                return (line.id, frame)
            }
            var bottom = buildWorkspaceGroup(residentInfos, yOffset: lead.bottomY, pane: ends) + SidebarExpandedMetrics.workspaceGap
            var inPaneY = builtRows().filter { inPane.contains($0.id) }.flatMap { [$0.frame.minY, $0.frame.maxY] }
            if !sleepers.isEmpty {
                let top = bottom - SidebarExpandedMetrics.workspaceGap
                bottom = buildSleepers(sleepers, top: top)
                inPaneY += [bottom, top]
            }
            if let paneTop = inPaneY.max(), let paneBottom = inPaneY.min() {
                let inset = SidebarExpandedMetrics.workspaceInsetX
                let pane = GlassPaneView(frame: NSRect(x: inset, y: paneBottom, width: listWidth - 2 * inset, height: paneTop - paneBottom))
                // Under its lines, in the order the views are kept (`restoreBuiltOrder`).
                contentDocumentView.addSubview(pane, positioned: .below, relativeTo: expandedViews[viewsBefore])
                expandedViews.insert(pane, at: viewsBefore)
            }
            yOffset = bottom - SidebarExpandedMetrics.leadGap
        }
        yOffset = buildSectionHeader(top: yOffset)
        if let catchUp { yOffset = buildCatchUpCard(catchUp, top: yOffset) }
        // With the day plan, the tasks in no feature come first, then the plan (docs/design/plan.md).
        tasksTop = yOffset
        let tasks = buildPlanRows(planned.tasks, yOffset: yOffset)
        yOffset = tasks.bottomY
        builtTaskRows = Array(zip(planned.tasks, tasks.frames))
        if plan != nil {
            planTop = yOffset
            let rows = buildPlanRows(planned.plan, yOffset: yOffset)
            builtPlanRows = Array(zip(planned.plan, rows.frames))
            yOffset = buildDoneYesterday(top: rows.bottomY)
        }
        yOffset = buildFinished(shownFinished, count: finishedCount, holdingWork: holdingWork, top: yOffset)
        if let onboardingCard {
            yOffset -= SidebarExpandedMetrics.onboardingCardGap
            onboardingCard.frame.origin = NSPoint(
                x: SidebarExpandedMetrics.workspaceInsetX,
                y: yOffset - onboardingCard.height
            )
        }
        if !inactiveInfos.isEmpty {
            buildArchivedBlock(count: inactiveInfos.count, listed: listedInactiveInfos, listHeight: archivedHeight)
        }
        // Last: VoiceOver reads the rows in their views' order.
        if navigation.hasHistory { buildHistoryRow() }
        // A card taken back sits where the last build left it; with none, the
        // views are in the order they were added, as a build drawing every card leaves them.
        let tookBack = reusableCards.count < offered
        dropUnusedCards()
        if tookBack { restoreBuiltOrder() }

        restoreScroll(to: anchor)
        refreshHoverTargetFromMouse()
        refreshApprovalArming()
        followActiveWorkspace(docHeight: docHeight)
        applyBirthMotion()
        applyMergeMotion()
        applyResidentMotion()
        applyAgentResizeMotion()
        if revealsOnboardingCardOnNextBuild, onboardingCard != nil {
            revealsOnboardingCardOnNextBuild = false
            revealOnboardingCard()
        }
        if revealsInactiveSectionOnNextBuild {
            revealsInactiveSectionOnNextBuild = false
            if let header = inactiveSectionHeaderFrame { contentDocumentView.scrollToVisible(header) }
        }
    }

    /// What the list hangs by while its rows are rebuilt. The document view
    /// isn't flipped: left alone, a document that grows keeps its distance
    /// to the bottom, and a row that takes one more line pushes all that
    /// is above it up and out of view. So a list at its top stays at its
    /// top, and a list scrolled down keeps its topmost row in view where
    /// it is, whichever row changes height above or below.
    struct ScrollAnchor {
        enum Hold {
            /// The list is at its top: the document's height then.
            case top(documentHeight: CGFloat)
            /// The topmost row in view (its workspace's id: an index names
            /// another row once one closes or moves), where its top was,
            /// how far under the visible top, and the rows above it among
            /// all there were.
            case row(id: String, top: CGFloat, offset: CGFloat, above: Set<String>, all: Set<String>)
        }

        /// Nil when nothing holds the list: no row in view.
        var hold: Hold?
    }

    /// Each row's workspace id and frame, as built. A sleeper on the shared
    /// line has none.
    func builtRows() -> [(id: String, frame: NSRect)] {
        hitAreas.compactMap { area in
            guard case .workspace(let index) = area.region, let id = builtRowIDs[index], !groupedSleeperIDs.contains(id) else { return nil }
            return (id, area.frame)
        }
    }

    func scrollAnchor() -> ScrollAnchor {
        let visible = contentScrollView.contentView.bounds
        let documentHeight = contentDocumentView.frame.height
        guard documentHeight - visible.maxY > 0.5 else { return ScrollAnchor(hold: .top(documentHeight: documentHeight)) }
        let rows = builtRows()
        guard let top = rows.filter({ $0.frame.intersects(visible) }).max(by: { $0.frame.maxY < $1.frame.maxY }) else {
            return ScrollAnchor()
        }
        let above = rows.filter { $0.frame.maxY > top.frame.maxY }.map(\.id)
        return ScrollAnchor(hold: .row(
            id: top.id, top: top.frame.maxY, offset: visible.maxY - top.frame.maxY, above: Set(above), all: Set(rows.map(\.id))
        ))
    }

    /// Follows what held the list before its rows were rebuilt, when the
    /// rebuild moved it. One that moved nothing never scrolls the clip:
    /// past an end of the list, mid-bounce, it is the scroll view's, and
    /// a scroll arms the row's buttons again. A row holds the list only
    /// where it kept its place among the others: one that left, or moved
    /// (archived, dragged, merged), would take the list with it, so the
    /// clip stays as it is.
    func restoreScroll(to anchor: ScrollAnchor) {
        let clip = contentScrollView.contentView
        let documentHeight = contentDocumentView.frame.height
        let moved: CGFloat
        let visibleTop: CGFloat
        switch anchor.hold {
        case .top(let before)?:
            moved = documentHeight - before
            visibleTop = documentHeight
        case .row(let id, let top, let offset, let above, let all)?:
            let rows = builtRows()
            guard let frame = rows.first(where: { $0.id == id })?.frame else { return }
            let nowAbove = Set(rows.filter { $0.frame.maxY > frame.maxY }.map(\.id))
            guard nowAbove.intersection(all) == above.intersection(Set(rows.map(\.id))) else { return }
            moved = frame.maxY - top
            visibleTop = frame.maxY + offset
        case nil:
            return
        }
        guard abs(moved) > 0.01 else { return }
        // (The clip may have moved by itself: a document that shrinks
        // under it pulls it back in.)
        let highest = max(0, documentHeight - clip.bounds.height)
        let origin = min(max(0, visibleTop - clip.bounds.height), highest)
        guard abs(origin - clip.bounds.origin.y) > 0.01 else { return }
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: origin))
        contentScrollView.reflectScrolledClipView(clip)
    }

    /// Scrolls the active workspace into view when it changed, or to the
    /// top on the first build.
    private func followActiveWorkspace(docHeight: CGFloat) {
        let clip = contentScrollView.contentView
        let activeIndex = activeWorkspaceIndex
        let activeChanged = activeIndex != lastFollowedActiveIndex
        let isFirstBuild = lastFollowedActiveIndex == Int.min

        if activeChanged, let activeFrame = workspaceFrame(for: activeIndex) {
            let pad: CGFloat = 12
            contentDocumentView.scrollToVisible(activeFrame.insetBy(dx: 0, dy: -pad))
            lastFollowedActiveIndex = activeIndex
        } else if isFirstBuild {
            let topOrigin = NSPoint(x: 0, y: docHeight - clip.bounds.height)
            clip.scroll(to: topOrigin)
            contentScrollView.reflectScrolledClipView(clip)
            lastFollowedActiveIndex = activeIndex
        }
    }

    /// Everything the expanded sidebar stacks, so the document view holds
    /// it all: the picker, the Tasks header and the cards (with the
    /// checklist) from the top, the archived block from the bottom.
    /// `archivedHeight`: the archived list's (`archivedListHeight`), nil
    /// without an Archived row.
    private func expandedContentHeight(
        hasPicker: Bool, pinnedInfos: [WorkspaceInfo], sleeperCount: Int,
        planned: (plan: [PlanRow], tasks: [PlanRow], lead: [PlanRow], inFeature: Set<String>), finished: [PlanRow]?,
        archivedHeight: CGFloat?, onboardingHeight: CGFloat?, width: CGFloat
    ) -> CGFloat {
        typealias Metrics = SidebarExpandedMetrics
        var height = Metrics.topPadding + Metrics.tasksHeaderHeight
            + planRowsHeight(planned.tasks, width: width)
        if plan != nil { height += planRowsHeight(planned.plan, width: width) }
        if !pinnedInfos.isEmpty || sleeperCount > 0 {
            height += Metrics.groupHeight(for: pinnedInfos, sidebarWidth: width, now: wallClock()) + planRowsHeight(planned.lead, width: width)
                - Metrics.workspaceGap + Metrics.leadGap
            if sleeperCount > 0 { height += Self.sleepersHeight(count: sleeperCount, width: width) + Metrics.workspaceGap }
        }
        if hasPicker { height += Metrics.pickerHeight + Metrics.pickerBottomGap }
        if onOpenProduct != nil, hasPicker { height += Metrics.navigatorRowHeight + Metrics.pickerBottomGap }
        if navigation.hasBoard { height += Metrics.navigatorRowHeight + Metrics.pickerBottomGap }
        if navigation.hasKnowledge, onOpenKnowledge != nil, hasPicker { height += Metrics.navigatorRowHeight + Metrics.pickerBottomGap }
        height += historyRowSpace
        if !doneYesterday.isEmpty {
            height += Metrics.navigatorRowHeight + Metrics.workspaceGap + planRowsHeight(completedRows, width: width)
        }
        if let finished { height += Metrics.navigatorRowHeight + Metrics.workspaceGap + planRowsHeight(finished, width: width) }
        if let onboardingHeight { height += Metrics.onboardingCardGap + onboardingHeight }
        if let archivedHeight { height += Metrics.archivedGap + archivedHeight + Metrics.archivedRowHeight }
        return height + Metrics.bottomPadding
    }

    /// The archived workspaces listed above the Archived row, with the line
    /// above them and the gap under them; 0 when none is listed.
    private func archivedListHeight(_ listed: [WorkspaceInfo], width: CGFloat) -> CGFloat {
        guard !listed.isEmpty else { return 0 }
        return 1 + SidebarExpandedMetrics.workspaceGap
            + SidebarExpandedMetrics.groupHeight(for: listed, sidebarWidth: width, now: wallClock())
            - SidebarExpandedMetrics.workspaceGap + SidebarExpandedMetrics.archivedListGap
    }

    /// Tear down every view and state snapshot from the previous render
    /// pass before rebuilding.
    private func resetRenderState() {
        lastRebuildAt = clock()
        // Unlit, no link underlined: a card taken back comes in as one drawn
        // again. The pointer lights its row after the build, its link once
        // it moves.
        setHoverTarget(nil)
        dropLinkUnderline()
        let kept = Set(reusableCards.values.flatMap(\.result.views).map(ObjectIdentifier.init))
        for view in expandedViews where !kept.contains(ObjectIdentifier(view)) { view.removeFromSuperview() }
        expandedViews.removeAll()
        builtLeadLines.removeAll()
        builtPlanRows.removeAll()
        featurePlusViews.removeAll()
        // The field stays while it shows: its keyboard with it.
        if shownComposer == nil { planField.removeFromSuperview() }
        hitAreas.removeAll()
        cardHoverViews.removeAll()
        menuBadgeViews.removeAll()
        trailingLabels.removeAll()
        characterViews.removeAll()
        columnHoverViews.removeAll()
        approvalButtonViews.removeAll()
        spacePickerHoverView = nil
        newTaskButton = nil
        planAddButton = nil
        archivedRowHoverView = nil
        finishedRowHoverView = nil
        finishedDisclosure = nil
        finishedCloseButton = nil
        productRowHoverView = nil
        boardRowHoverView = nil
        knowledgeRowHoverView = nil
        historyRowHoverView = nil
        // The new rows' Archived count, if they have one.
        archivedCountLabel = nil
    }

    /// Puts the views in the order a build that draws every card leaves them,
    /// which VoiceOver reads: what outlives builds, then this build's as built.
    /// Moves only the views out of that order: setting `subviews` makes every
    /// later removal from the list cost about half as much again.
    private func restoreBuiltOrder() {
        let built = Set(expandedViews.map(ObjectIdentifier.init))
        let subviews = contentDocumentView.subviews
        // What outlives builds stays where it is: the plan's field keeps the keyboard.
        let lastKept = subviews.lastIndex { !built.contains(ObjectIdentifier($0)) }
        let inPlace = subviews[(lastKept.map { $0 + 1 } ?? 0)...]
        guard !inPlace.elementsEqual(expandedViews, by: ===) else { return }
        let moved = Set(expandedViews.difference(from: inPlace, by: ===).insertions.compactMap { change in
            if case .insert(let offset, _, _) = change { offset } else { nil }
        })
        for (offset, view) in expandedViews.enumerated() where moved.contains(offset) {
            let previous = offset > 0 ? expandedViews[offset - 1] : lastKept.map { subviews[$0] }
            contentDocumentView.addSubview(view, positioned: previous == nil ? .below : .above, relativeTo: previous)
        }
    }

    /// The last build's cards none of `rows` takes back at `width`, removed
    /// before the build: a list built beside them pays for each of their views.
    private func dropCardsNotTakenBack(by rows: [WorkspaceInfo], width: CGFloat, pane: GlassPaneEnds) {
        let now = clock(), date = wallClock()
        let rows = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let unused = reusableCards.filter { id, _ in
            rows[id].flatMap { cardToTakeBack($0, key: cardKey($0, width: width, glassPlace: pane.place(of: id), now: now, date: date)) } == nil
        }
        for (id, card) in unused {
            card.result.views.forEach { $0.removeFromSuperview() }
            reusableCards[id] = nil
        }
    }

    /// The last build's cards this one didn't take back.
    private func dropUnusedCards() {
        for card in reusableCards.values { card.result.views.forEach { $0.removeFromSuperview() } }
        reusableCards = [:]
    }

    /// Rows move at `now` while a birth, a fold, a move among the pinned
    /// rows (a promotion's too) or a kept agent's moment plays: each one's
    /// views carry its motion, so no card is kept. Each is over when its
    /// motion is, whether or not it is still stored.
    private func rowsMove(at now: CFTimeInterval) -> Bool {
        rowOpensAt.values.contains { now - $0 < Self.birthDuration }
            || folds.contains { now - $0.startedAt < Self.foldMotionDuration }
            || residentMoves.contains { now - $0.startedAt < Self.residentMoveDuration }
            || agentMoments.values.contains { now - $0.at < AgentMoment.duration }
    }

    /// A moment plays on the row at `now`, timed as its card draws it: its
    /// turn's end, its checks passing, its merge, its character's change.
    private func playsMoment(_ workspaceID: String, at now: CFTimeInterval) -> Bool {
        typealias Card = SidebarWorkspaceCardRenderer
        let plays = { (start: CFTimeInterval?, duration: CFTimeInterval) in start.map { now - $0 < duration } ?? false }
        return plays(turnEndNotedAt[workspaceID], Card.checkDuration) || plays(readyAt[workspaceID], Card.readyCheckDuration)
            || plays(mergedAt[workspaceID], Card.mergeSweepDuration)
            || plays(characterChanges[workspaceID]?.at, AgentCharacterView.changeDuration)
    }

    /// What `workspace`'s card drawn at `now` and `date` is drawn from, a
    /// glass line's at `glassPlace` in its pane; nil while a moment plays
    /// on it or rows move.
    func cardKey(
        _ workspace: WorkspaceInfo, width: CGFloat, glassPlace: SidebarWorkspaceCardRenderer.GlassPlace? = nil, now: CFTimeInterval, date: Date
    ) -> BuiltCard.Key? {
        guard !rowsMove(at: now), !playsMoment(workspace.id, at: now) else { return nil }
        return BuiltCard.Key(
            workspace: workspace, clock: .init(workspace, at: date), width: width, animates: animates,
            glassPlace: workspace.figure == nil ? nil : glassPlace
        )
    }

    /// The last build's card for `workspace`, if its key is `key`: the one
    /// `takeBackCard` would take.
    func cardToTakeBack(_ workspace: WorkspaceInfo, key: BuiltCard.Key?) -> BuiltCard? {
        guard let key, let card = reusableCards[workspace.id], card.key == key else { return nil }
        return card
    }

    /// Takes the last build's card for `workspace` out of those to take back,
    /// if its key is `key`.
    private func takeBackCard(_ workspace: WorkspaceInfo, key: BuiltCard.Key?) -> BuiltCard? {
        let card = cardToTakeBack(workspace, key: key)
        if card != nil { reusableCards[workspace.id] = nil }
        return card
    }

    /// Index of the active workspace in `lastInfos`, or -1 if none. Used by
    /// `rebuildContent` to scroll the sidebar so the active section stays
    /// visible after `updateSidebar()` triggers a rebuild.
    private var activeWorkspaceIndex: Int {
        lastInfos.first(where: { $0.isActive })?.index ?? -1
    }

    func updateShortcuts() {
        guard isExpanded else { return }
        let active = lastInfos.first(where: { $0.isActive })
        let frame = active.flatMap { workspaceFrame(for: $0.index) }
        let visible = frame.map { visibleList.contains($0) } ?? false
        shortcuts.update(in: bounds, active: visible ? nil : active?.title)
    }

    func revealActiveRow() {
        guard let frame = workspaceFrame(for: activeWorkspaceIndex) else { return }
        scrollToRow(frame)
        updateShortcuts()
    }

    func scrollToRow(_ frame: NSRect) {
        let height = min(frame.height, visibleList.height)
        let target = NSRect(x: frame.minX, y: frame.maxY - height, width: frame.width, height: height)
        contentDocumentView.scrollToVisible(target)
    }

    private func workspaceFrame(for index: Int) -> NSRect? {
        hitAreas.first { area in
            if case .workspace(let workspaceIndex) = area.region {
                return workspaceIndex == index
            }
            return false
        }?.frame
    }

    // MARK: - Space picker

    /// The active space's color, its name and a chevron: a click lists the
    /// spaces (`spacePickerMenu`). A small amber dot before the chevron
    /// says an agent waits on the user in another space, which the
    /// sidebar doesn't show.
    private func buildSpacePicker(_ profile: ProfileInfo, top: CGFloat) -> CGFloat {
        typealias Metrics = SidebarExpandedMetrics
        let frame = spacePickerFrame(top: top)
        hitAreas.append(SidebarHitArea(frame: frame, region: .spacePicker))

        spacePickerHoverView = addRowHover(frame: frame)

        let dotSize = Metrics.pickerDotSize
        let dot = SidebarBackgroundView(frame: NSRect(
            x: Metrics.markCenterX - dotSize / 2, y: frame.midY - dotSize / 2, width: dotSize, height: dotSize
        ))
        dot.wantsLayer = true
        dot.layer?.backgroundColor = Self.profileColor(hex: profile.colorHex).cgColor
        dot.layer?.cornerRadius = dotSize / 2
        addExpandedView(dot)

        var maxX = frame.maxX - Metrics.cardPaddingX
        let chevron = SidebarImageView(image: SidebarRenderer.symbol(
            Theme.Symbol.spacePicker, color: Theme.SidebarColor.textSecondary, pointSize: 11
        ))
        chevron.frame = NSRect(x: maxX - 12, y: frame.midY - 7, width: 12, height: 14)
        chevron.setAccessibilityElement(false)
        addExpandedView(chevron)
        maxX = chevron.frame.minX - Theme.Space.sm

        let waitingElsewhere = spacesWaitingElsewhere
        if !waitingElsewhere.isEmpty {
            let amber = SidebarBackgroundView(frame: NSRect(x: maxX - 7, y: frame.midY - 3.5, width: 7, height: 7))
            amber.wantsLayer = true
            amber.layer?.backgroundColor = Theme.SidebarColor.waiting.cgColor
            amber.layer?.cornerRadius = 3.5
            addExpandedView(amber)
            maxX = amber.frame.minX - Theme.Space.sm
        }
        let spentNote = profile.weekTokens.flatMap { weekTokens in
            weekTokens > 0 ? "Spent over the last 7 days: \(UsageText.tokens(weekTokens)) tokens, \(UsageText.unitNote)" : nil
        }
        if let weekTokens = profile.weekTokens, spentNote != nil {
            let spent = textLabel(UsageText.tokens(weekTokens), font: Theme.Font.captionDigits, color: Theme.SidebarColor.textTertiary)
            spent.setAccessibilityElement(false)
            let size = spent.fittingSize
            spent.frame = NSRect(x: maxX - size.width, y: frame.midY - ceil(size.height) / 2, width: size.width, height: ceil(size.height))
            addExpandedView(spent)
            maxX = spent.frame.minX - Theme.Space.sm
        }

        let nameX = Metrics.textX
        let name = textLabel(profile.name, font: Theme.Font.display, color: Theme.Color.textPrimary)
        let nameHeight = ceil(name.fittingSize.height)
        name.frame = NSRect(x: nameX, y: frame.midY - nameHeight / 2, width: max(0, maxX - nameX), height: nameHeight)
        name.setAccessibilityElement(false)
        addExpandedView(name)

        // A pull-down: spaces and commands. VoiceOver reads "Space", the
        // space's name, and the wait elsewhere the amber dot shows.
        let button = SidebarSectionToggleView(frame: frame)
        button.acceptsFirstClick = false
        button.role = .menuButton
        button.setAccessibilityLabel("Space")
        var value = profile.name
        if !waitingElsewhere.isEmpty {
            let note = "An agent waits for you in \(ListFormatter.localizedString(byJoining: waitingElsewhere.map(\.name)))"
            value += ". \(note)"
            button.toolTip = note
        }
        if let spentNote {
            value += ". \(spentNote)"
            button.toolTip = [button.toolTip, spentNote].compactMap { $0 }.joined(separator: "\n")
        }
        button.setAccessibilityValue(value)
        button.onPress = { [weak self] in self?.showSpacePicker() }
        addExpandedView(button)
        return frame.minY
    }

    /// The other spaces where an agent waits on the user: the sidebar
    /// lists only the active space's, so the picker marks them.
    var spacesWaitingElsewhere: [ProfileInfo] {
        lastProfiles.filter { !$0.isActive && $0.attention == .waiting }
    }

    /// The picker's row, as wide as the cards.
    private func spacePickerFrame(top: CGFloat) -> NSRect {
        let inset = SidebarExpandedMetrics.workspaceInsetX
        return NSRect(
            x: inset, y: top - SidebarExpandedMetrics.pickerHeight,
            width: listWidth - inset * 2, height: SidebarExpandedMetrics.pickerHeight
        )
    }

    static func profileColor(hex: String) -> NSColor {
        NSColor.niruxColor(hex: hex) ?? Theme.SidebarColor.accent
    }

    // MARK: - Tasks

    /// "Tasks", under the Lead's row, with its "+": with the day plan a menu of New Task…, New To-Do and New Feature,
    /// else New Task.
    private func buildSectionHeader(top: CGFloat) -> CGFloat {
        typealias Metrics = SidebarExpandedMetrics
        let rowY = top - Metrics.tasksHeaderHeight
        let x = Metrics.workspaceInsetX + Metrics.cardPaddingX
        let label = textLabel("Tasks", font: Theme.Font.captionEmphasized, color: Theme.SidebarColor.textTertiary)
        let labelHeight = ceil(label.fittingSize.height)
        label.frame = NSRect(x: x, y: rowY + (Metrics.tasksHeaderHeight - labelHeight) / 2, width: 120, height: labelHeight)
        label.setAccessibilityRole(.staticText)
        addExpandedView(label)

        let size = Metrics.headerButtonSize
        let buttonFrame = NSRect(
            x: listWidth - Metrics.workspaceInsetX - Metrics.cardPaddingX + (Theme.Space.xs + 2) - size,
            y: rowY + (Metrics.tasksHeaderHeight - size) / 2, width: size, height: size
        )
        let button = SidebarBadgeView(text: "", textColor: Theme.SidebarColor.textSecondary, fillColor: .clear, font: Theme.Font.caption)
        button.symbolName = Theme.Symbol.add
        button.hoverTextColor = Theme.Color.textPrimary
        button.hoverFillColor = Theme.Color.fillPressed
        button.frame = buttonFrame
        button.setAccessibilityElement(true)
        button.setAccessibilityRole(.button)
        if plan != nil {
            button.toolTip = Self.addToPlanTitle
            button.setAccessibilityLabel(Self.addToPlanTitle)
            button.onPress = { [weak self] in
                self?.addToPlanPressed()
                return true
            }
            planAddButton = button
        } else {
            button.toolTip = "\(Self.newTaskTitle) (\(NiruxShortcuts.newWorkspaceDisplay))"
            button.setAccessibilityLabel(Self.newTaskTitle)
            button.onPress = { [weak self] in
                self?.newTaskPressed()
                return true
            }
            newTaskButton = button
        }
        addExpandedView(button)
        hitAreas.append(SidebarHitArea(frame: buttonFrame.insetBy(dx: -4, dy: -3), region: plan != nil ? .planAdd : .newTask))
        return rowY
    }

    /// What the Tasks header's "+" offers with the day plan.
    static let addToPlanTitle = "New Task, To-Do or Feature"

    /// The catch-up card under the Tasks header, in the flow: the rows start
    /// under it.
    private func buildCatchUpCard(_ catchUp: SidebarCatchUp, top: CGFloat) -> CGFloat {
        let card = SidebarCatchUpCardRenderer(
            catchUp: catchUp, sidebarWidth: listWidth, top: top,
            press: { [weak self] action in self?.onCatchUpAction?(action) }
        ).render()
        card.views.forEach(addExpandedView)
        hitAreas += card.hitAreas
        let height = SidebarCatchUpCardRenderer.height(of: catchUp)
        // A list scrolled down keeps its topmost row where it is: the card
        // would come in above the visible part.
        if revealsCatchUpOnNextBuild {
            revealsCatchUpOnNextBuild = false
            let frame = NSRect(x: 0, y: top - height, width: listWidth, height: height)
            DispatchQueue.main.async { [weak self] in
                self?.contentDocumentView.scrollToVisible(frame.insetBy(dx: 0, dy: -SidebarExpandedMetrics.tasksHeaderHeight))
            }
        }
        return top - height - SidebarCatchUpCardRenderer.Metrics.gapBelow
    }

    /// What the Tasks header's "+" and the rail's "+" open: ⌘N's sheet.
    static let newTaskTitle = "New…"

    /// The pane's first and last lines, by workspace: they touch its round corners.
    struct GlassPaneEnds {
        let first: String?
        let last: String?

        func place(of id: String) -> SidebarWorkspaceCardRenderer.GlassPlace { .init(isFirst: id == first, isLast: id == last) }
    }

    private func buildWorkspaceGroup(_ infos: [WorkspaceInfo], yOffset: CGFloat, pane: GlassPaneEnds? = nil) -> CGFloat {
        var currentY = yOffset
        for workspace in infos {
            currentY = buildWorkspaceSection(workspace: workspace, yOffset: currentY, glassPlace: pane?.place(of: workspace.id))
            currentY -= SidebarExpandedMetrics.workspaceGap
        }
        return currentY
    }

    // MARK: - Archived

    /// The Archived row at the bottom, and above it, after a line, the
    /// archived workspaces it lists: all of them unfolded; folded, the one
    /// on screen and those asking the user (`listsWorkspace`). The row
    /// keeps its place when the list opens, so the same click folds it.
    private func buildArchivedBlock(count: Int, listed: [WorkspaceInfo], listHeight: CGFloat) {
        typealias Metrics = SidebarExpandedMetrics
        let inset = Metrics.workspaceInsetX
        // Above the History row.
        let rowFrame = NSRect(
            x: inset, y: Metrics.bottomPadding + historyRowSpace,
            width: listWidth - inset * 2, height: Metrics.archivedRowHeight
        )
        buildArchivedRow(count: count, frame: rowFrame)
        guard !listed.isEmpty else { return }

        let listTop = rowFrame.maxY + listHeight - 1
        let line = SidebarBackgroundView(frame: NSRect(
            x: inset + Metrics.cardPaddingX, y: listTop, width: rowFrame.width - Metrics.cardPaddingX * 2, height: 1
        ))
        line.wantsLayer = true
        line.layer?.backgroundColor = Theme.Color.line.cgColor
        addExpandedView(line)
        _ = buildWorkspaceGroup(listed, yOffset: listTop - Metrics.workspaceGap)
    }

    private var completedRows: [PlanRow] {
        showsDoneYesterday ? doneYesterday.map { .plan(.completed($0)) } : []
    }

    private func buildDoneYesterday(top: CGFloat) -> CGFloat {
        guard !doneYesterday.isEmpty else { return top }
        typealias Metrics = SidebarExpandedMetrics
        let frame = NSRect(x: Metrics.workspaceInsetX, y: top - Metrics.navigatorRowHeight,
                           width: listWidth - 2 * Metrics.workspaceInsetX, height: Metrics.navigatorRowHeight)
        let title = "Done Yesterday · \(doneYesterday.count)"
        let row = buildNavigatorRow(title: title, symbol: showsDoneYesterday ? "chevron.down" : "chevron.right", frame: frame,
                                    region: .doneYesterday, color: Theme.SidebarColor.textSecondary, label: title,
                                    press: { [weak self] in self?.toggleDoneYesterday() })
        row.control.setAccessibilityExpanded(showsDoneYesterday)
        return buildPlanRows(completedRows, yOffset: frame.minY - Metrics.workspaceGap).bottomY
    }

    static let finishedTitle = "Finished"
    static let closeFinishedTitle = "Close…"

    @objc private func pressFinishedClose() { onCloseFinished?() }

    /// The Finished row, then while unfolded its tasks (`finishedSplit`).
    private func buildFinished(_ rows: [PlanRow], count: Int, holdingWork: Int, top: CGFloat) -> CGFloat {
        guard count > 0 else { return top }
        typealias Metrics = SidebarExpandedMetrics
        let frame = NSRect(x: Metrics.workspaceInsetX, y: top - Metrics.navigatorRowHeight,
                           width: listWidth - 2 * Metrics.workspaceInsetX, height: Metrics.navigatorRowHeight)
        let title = "\(Self.finishedTitle) · \(count)" + (holdingWork > 0 ? " · \(holdingWork) with work left" : "")
        let rowArea = hitAreas.count
        let row = buildNavigatorRow(
            title: title, symbol: showsFinished ? "chevron.down" : "chevron.right", frame: frame, region: .finishedToggle,
            color: Theme.SidebarColor.textSecondary, label: title,
            tip: "Merged, closed, or its result sent, and quiet for a day. Organize › \(Self.keepInTasksTitle) takes one back.",
            trailing: Self.closeFinishedTitle, press: { [weak self] in self?.toggleFinished() }
        )
        finishedDisclosure = row.control
        row.control.setAccessibilityExpanded(showsFinished)
        row.control.setAccessibilityCustomActions([NSAccessibilityCustomAction(name: Self.closeFinishedTitle) { [weak self] in
            self?.onCloseFinished?()
            return self?.onCloseFinished != nil
        }])
        if let close = row.trailing {
            let button = FinishedCloseButton(title: Self.closeFinishedTitle, target: self, action: #selector(pressFinishedClose))
            button.isBordered = false
            button.font = close.font
            button.contentTintColor = Theme.SidebarColor.textSecondary
            button.setAccessibilityLabel("Close finished tasks")
            button.frame = close.frame.insetBy(dx: -6, dy: -4)
            close.removeFromSuperview()
            addExpandedView(button)
            row.control.takesKeyboard = true
            row.control.nextKeyView = button
            finishedCloseButton = button
            hitAreas.insert(SidebarHitArea(frame: button.frame, region: .finishedClose), at: rowArea)
        }
        finishedRowHoverView = row.hover
        return buildPlanRows(rows, yOffset: frame.minY - Metrics.workspaceGap).bottomY
    }

    private func buildArchivedRow(count: Int, frame: NSRect) {
        let row = buildNavigatorRow(
            title: Self.archivedTitle, symbol: Theme.Symbol.inactiveWorkspaces, frame: frame, region: .archivedToggle,
            color: Theme.SidebarColor.textSecondary, label: "\(Self.archivedTitle), \(count)", trailing: "\(count)",
            press: { [weak self] in self?.toggleInactiveSection() }
        )
        row.control.setAccessibilityExpanded(!isInactiveSectionCollapsed)
        archivedRowHoverView = row.hover
        archivedCountLabel = row.trailing
    }

    static let archivedTitle = "Archived"

    // MARK: - Navigator rows

    private func buildProductRow(top: CGFloat) -> CGFloat {
        typealias Metrics = SidebarExpandedMetrics
        let inset = Metrics.workspaceInsetX
        var frame = NSRect(x: inset, y: top - Metrics.navigatorRowHeight, width: listWidth - inset * 2, height: Metrics.navigatorRowHeight)
        if let badge = pullWarningButton(productWarnings) {
            let width = min(max(0, frame.width / 2), ceil(badge.attributedTitle.size().width) + 18)
            badge.frame = NSRect(x: frame.maxX - width, y: frame.midY - 11, width: width, height: 22)
            addExpandedView(badge)
            frame.size.width -= width + Theme.Space.xs
        }
        productRowHoverView = buildNavigatorRow(
            title: "Product", symbol: "square.stack.3d.up", frame: frame, region: .product,
            color: navigation.productShown ? Theme.SidebarColor.accent : Theme.SidebarColor.textSecondary,
            label: navigation.productShown ? "Product, open" : "Product", tip: "Product (\(NiruxShortcuts.product.chord.display))",
            press: { [weak self] in self?.onOpenProduct?() }
        ).hover
        return frame.minY
    }

    /// Its count is what waits for the user there.
    private func buildKnowledgeRow(top: CGFloat) -> CGFloat {
        typealias Metrics = SidebarExpandedMetrics
        let inset = Metrics.workspaceInsetX
        let frame = NSRect(x: inset, y: top - Metrics.navigatorRowHeight, width: listWidth - inset * 2, height: Metrics.navigatorRowHeight)
        let waiting = navigation.waitingBricks
        let wait = waiting == 0 ? nil : waiting == 1 ? "a brick waits for you" : "\(waiting) bricks wait for you"
        knowledgeRowHoverView = buildNavigatorRow(
            title: Self.knowledgeTitle, symbol: Theme.Symbol.knowledge, frame: frame, region: .knowledge,
            color: navigation.knowledgeShown ? Theme.SidebarColor.accent : Theme.SidebarColor.textSecondary,
            label: [Self.knowledgeTitle, navigation.knowledgeShown ? "open" : nil, wait].compactMap(\.self).joined(separator: ", "),
            tip: "What this space’s agents know (\(NiruxShortcuts.knowledge.chord.display))", trailing: waiting == 0 ? nil : "\(waiting)",
            press: { [weak self] in self?.onOpenKnowledge?() }
        ).hover
        return frame.minY
    }

    /// The Board row, under the space's header: it opens the Board or brings
    /// it up, and can't be pressed while no task is open. While the space's
    /// Board column shows, it reads open (its symbol in the accent, its
    /// title bright), without the selection's glass: that stays the task's,
    /// whose workspace the main area shows. One selection, as in Mail.
    private func buildBoardRow(top: CGFloat) -> CGFloat {
        typealias Metrics = SidebarExpandedMetrics
        let inset = Metrics.workspaceInsetX
        let frame = NSRect(x: inset, y: top - Metrics.navigatorRowHeight, width: listWidth - inset * 2, height: Metrics.navigatorRowHeight)
        let shown = navigation.boardShown
        let available = navigation.boardAvailable
        boardRowHoverView = buildNavigatorRow(
            title: Self.boardTitle, symbol: Theme.Symbol.projectBoard, frame: frame, region: .board,
            color: available ? (shown ? Theme.Color.textPrimary : Theme.SidebarColor.textSecondary) : Theme.Color.textDisabled,
            iconColor: available && shown ? Theme.SidebarColor.accent : nil,
            label: shown ? "\(Self.boardTitle), open" : Self.boardTitle, tip: navigation.boardTip,
            press: available ? { [weak self] in self?.onOpenBoard?() } : nil
        ).hover
        return frame.minY
    }

    /// The History row's height and the gap above it, at the very bottom.
    private var historyRowSpace: CGFloat {
        navigation.hasHistory ? SidebarExpandedMetrics.navigatorRowHeight + SidebarExpandedMetrics.navigatorGap : 0
    }

    /// The History row, at the very bottom: Session History, a panel, so it
    /// never stays selected.
    private func buildHistoryRow() {
        typealias Metrics = SidebarExpandedMetrics
        let inset = Metrics.workspaceInsetX
        let frame = NSRect(x: inset, y: Metrics.bottomPadding, width: listWidth - inset * 2, height: Metrics.navigatorRowHeight)
        historyRowHoverView = buildNavigatorRow(
            title: Self.historyTitle, symbol: Theme.Symbol.sessionHistory, frame: frame, region: .history,
            color: Theme.SidebarColor.textSecondary, label: Self.historyTitle, tip: "Session History",
            press: { [weak self] in self?.onShowHistory?() }
        ).hover
    }

    /// A navigator row's views: its hover, the control VoiceOver presses,
    /// its trailing label.
    struct NavigatorRow {
        let hover: NSView
        let control: SidebarSectionToggleView
        let trailing: NSTextField?
    }

    /// A navigator row: its symbol in the marks' column, its title, an
    /// optional trailing count, its hover, and the control VoiceOver presses
    /// (which takes the first click on a window in the background). With
    /// `press` nil it is inert: no press, no hover.
    private func buildNavigatorRow(
        title: String, symbol: String, frame: NSRect, region: SidebarHitRegion, color: NSColor, iconColor: NSColor? = nil,
        label: String, tip: String? = nil, trailing: String? = nil, press: (() -> Void)?
    ) -> NavigatorRow {
        typealias Metrics = SidebarExpandedMetrics
        hitAreas.append(SidebarHitArea(frame: frame, region: press == nil ? .inert : region))
        let hover = addRowHover(frame: frame)
        let icon = SidebarImageView(image: SidebarRenderer.symbol(symbol, color: iconColor ?? color, pointSize: 12))
        icon.identifier = NSUserInterfaceItemIdentifier("nirux.sidebar.navigator.\(title)")
        icon.frame = NSRect(x: Metrics.markCenterX - 7, y: frame.midY - 7, width: 14, height: 14)
        icon.setAccessibilityElement(false)
        addExpandedView(icon)
        let trailingLabel = trailing.map { text in
            let label = textLabel(text, font: Theme.Font.caption, color: color)
            label.alignment = .right
            let size = label.fittingSize
            label.frame = NSRect(
                x: frame.maxX - Metrics.cardPaddingX - size.width, y: frame.midY - ceil(size.height) / 2,
                width: size.width, height: ceil(size.height)
            )
            label.setAccessibilityElement(false)
            addExpandedView(label)
            return label
        }
        let titleLabel = textLabel(title, font: Theme.Font.body, color: color)
        let titleHeight = ceil(titleLabel.fittingSize.height)
        let titleEnd = trailingLabel.map { $0.frame.minX - Theme.Space.sm } ?? frame.maxX - Metrics.cardPaddingX
        titleLabel.frame = NSRect(
            x: Metrics.textX, y: frame.midY - titleHeight / 2, width: max(0, titleEnd - Metrics.textX), height: titleHeight
        )
        titleLabel.setAccessibilityElement(false)
        addExpandedView(titleLabel)
        let control = SidebarSectionToggleView(frame: frame)
        control.setAccessibilityLabel(label)
        control.acceptsFirstClick = press != nil
        control.toolTip = tip
        control.onPress = press
        addExpandedView(control)
        return NavigatorRow(hover: hover, control: control, trailing: trailingLabel)
    }

    static let boardTitle = "Board"
    static let knowledgeTitle = "Knowledge"
    static let historyTitle = "History"

    // MARK: - Getting Started checklist

    /// The checklist card's width in a list `listWidth` wide; nil when it
    /// doesn't fit: mid-expansion the sidebar can still be collapsed-width.
    private func onboardingCardWidth(listWidth: CGFloat) -> CGFloat? {
        let width = listWidth - SidebarExpandedMetrics.workspaceInsetX * 2
        return width >= 160 ? width : nil
    }

    /// The checklist card's height in a list `listWidth` wide, measured
    /// without touching the card shown; nil when it isn't shown.
    private func onboardingCardHeight(listWidth: CGFloat) -> CGFloat? {
        guard let checklist = onboardingChecklist, let width = onboardingCardWidth(listWidth: listWidth) else { return nil }
        onboardingCardMeasure.update(checklist: checklist, width: width)
        return onboardingCardMeasure.height
    }

    /// The checklist card laid out for the list's width, added to the
    /// document view; nil (and the card dropped) when there is no checklist.
    private func preparedOnboardingCard() -> OnboardingChecklistView? {
        guard let checklist = onboardingChecklist else {
            onboardingCardView?.removeFromSuperview()
            onboardingCardView = nil
            return nil
        }
        guard let width = onboardingCardWidth(listWidth: listWidth) else {
            onboardingCardView?.removeFromSuperview()
            return nil
        }
        let card = onboardingCardView ?? OnboardingChecklistView()
        card.onAction = { [weak self] action in self?.onOnboardingAction?(action) }
        card.update(checklist: checklist, width: width)
        if card.superview !== contentDocumentView { addSubviewDoc(card) }
        onboardingCardView = card
        return card
    }

    /// Scrolls the checklist into view, below a long workspace list; waits
    /// for the next build when the card isn't laid out (sidebar opening).
    func revealOnboardingCard() {
        guard isExpanded, let card = onboardingCardView, card.superview === contentDocumentView else {
            revealsOnboardingCardOnNextBuild = true
            return
        }
        contentDocumentView.scrollToVisible(card.frame.insetBy(dx: 0, dy: -12))
    }

    /// A card's age: "now" in the first minute, then `relativeAge`. Seconds
    /// would rebuild the sidebar (and drop its tooltips) every heartbeat.
    nonisolated static func cardAge(since timestamp: TimeInterval, now: Date = Date()) -> String {
        now.timeIntervalSince1970 - timestamp < 60 ? "now" : relativeAge(since: timestamp, now: now)
    }

    /// Compact relative timestamp ("42s", "12m", "1h05", "3d"). Pure —
    /// nonisolated so tests (and any future non-view caller) can use it.
    nonisolated static func relativeAge(since timestamp: TimeInterval, now: Date = Date()) -> String {
        let seconds = max(0, Int(now.timeIntervalSince1970 - timestamp))
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3600 { return "\(seconds / 60)m" }
        if seconds < 86400 { return "\(seconds / 3600)h\(String(format: "%02d", (seconds % 3600) / 60))" }
        return "\(seconds / 86400)d"
    }

    // MARK: - Workspace section

    func buildWorkspaceSection(
        workspace: WorkspaceInfo, yOffset: CGFloat, glassPlace: SidebarWorkspaceCardRenderer.GlassPlace? = nil
    ) -> CGFloat {
        let now = clock(), date = wallClock()
        let key = cardKey(workspace, width: listWidth, glassPlace: glassPlace, now: now, date: date)
        var result: SidebarWorkspaceCardRenderResult
        if let card = takeBackCard(workspace, key: key) {
            result = card.result
            result.move(by: yOffset - card.top)
            // Left where it was until the build is over (`restoreBuiltOrder`).
            expandedViews += result.views
        } else {
            result = SidebarWorkspaceCardRenderer(
                workspace: workspace,
                sidebarWidth: listWidth,
                yOffset: yOffset,
                animates: animates,
                turnEndedAt: turnEndNotedAt[workspace.id],
                readyAt: readyAt[workspace.id],
                mergedAt: mergedAt[workspace.id],
                arrival: characterArrival(workspace.id),
                agentMoment: agentMoments[workspace.id],
                characterChange: characterChanges[workspace.id],
                glassPlace: glassPlace,
                now: now,
                date: date,
                onOpenPulls: { [weak self, id = workspace.id] in self?.openSessionPulls(id) },
                onToggleBlock: { [weak self, id = workspace.id] in self?.toggleBlock(id) },
                onOpenTask: { [weak self, id = workspace.id] in
                    guard let self, let index = lastInfos.first(where: { $0.id == id })?.index else { return }
                    onWorkspaceClicked?(index)
                },
                onCheckStep: { [weak self] in self?.onCheckPlanLine?($0) }
            ).render()
            result.views.forEach(addExpandedView)
        }
        if let key { builtCards[workspace.id] = BuiltCard(key: key, top: yOffset, result: result) }
        hitAreas.append(contentsOf: result.hitAreas)
        cardHoverViews[workspace.index] = result.cardHoverView
        trailingLabels[workspace.index] = result.trailingLabel
        characterViews[workspace.id] = result.character
        if let badge = result.menuBadge {
            menuBadgeViews[workspace.index] = badge
            // VoiceOver's press: the menu a click on it opens.
            let index = workspace.index
            badge.onPress = { [weak self, weak badge] in
                guard let self, let badge else { return false }
                workspaceActionMenu(workspaceIndex: index, columnIndex: nil)
                    .popUp(positioning: nil, at: NSPoint(x: badge.frame.minX, y: badge.frame.minY), in: contentDocumentView)
                return true
            }
        }
        columnHoverViews[workspace.index] = result.columnHoverViews
        approvalButtonViews.merge(result.approvalButtons) { _, new in new }
        // VoiceOver's press: a click on the button's region.
        for area in result.hitAreas {
            guard let key = Self.armedButtonKey(for: area.region), let button = result.approvalButtons[key] else { continue }
            let region = area.region
            button.onPress = { [weak self] in self?.pressApprovalButton(region) ?? false }
        }
        return result.bottomY
    }

    // MARK: - Small controls

    /// Clear until hovered (`applyHover` tints it), so a row that acts as
    /// one control reads as one: the picker, the Archived row.
    private func addRowHover(frame: NSRect) -> NSView {
        let hover = SidebarBackgroundView(frame: frame)
        hover.wantsLayer = true
        hover.layer?.cornerRadius = Theme.Radius.card
        addExpandedView(hover)
        return hover
    }

    /// A view of this render, in the document view; the next render tears
    /// it down.
    func addExpandedView(_ view: NSView) {
        addSubviewDoc(view)
        expandedViews.append(view)
    }

    private func textLabel(_ text: String, font: NSFont, color: NSColor) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = font
        label.textColor = color
        label.lineBreakMode = .byTruncatingTail
        return label
    }
}

extension SidebarView {
    /// A card as built, and what from: a later build takes it back while
    /// its key holds (`buildWorkspaceSection`).
    struct BuiltCard {
        struct Key: Equatable {
            let workspace: WorkspaceInfo
            let clock: SidebarWorkspaceCardRenderer.Clock
            let width: CGFloat
            let animates: Bool
            /// A glass line's place in its pane: its band and its hairline.
            let glassPlace: SidebarWorkspaceCardRenderer.GlassPlace?
        }

        let key: Key
        let top: CGFloat
        let result: SidebarWorkspaceCardRenderResult
    }
}

extension SidebarWorkspaceCardRenderResult {
    /// Moves the card `dy` up: its views, and its hit areas with them.
    @MainActor
    mutating func move(by dy: CGFloat) {
        guard dy != 0 else { return }
        for view in views { view.frame.origin.y += dy }
        self = Self(
            bottomY: bottomY + dy,
            views: views,
            hitAreas: hitAreas.map { SidebarHitArea(frame: $0.frame.offsetBy(dx: 0, dy: dy), region: $0.region) },
            cardHoverView: cardHoverView,
            menuBadge: menuBadge,
            trailingLabel: trailingLabel,
            character: character,
            columnHoverViews: columnHoverViews,
            approvalButtons: approvalButtons
        )
    }
}
