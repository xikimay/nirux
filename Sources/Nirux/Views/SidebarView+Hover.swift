import AppKit

// MARK: - Card / column / "⋯" badge hover highlights

extension SidebarView {
    /// Swap the card/column/badge hover highlight to a new target. Hovering
    /// any sub-region of a card keeps the whole card tinted; the badge and
    /// column rows add their own accent on top.
    func setHoverTarget(_ target: SidebarHoverTarget?) {
        guard hoveredTarget != target else { return }
        applyHover(hoveredTarget, on: false)
        applyHover(target, on: true)
        hoveredTarget = target
    }

    private func applyHover(_ target: SidebarHoverTarget?, on: Bool) {
        guard let target else { return }
        if let workspaceIndex = target.workspaceIndex {
            // The open row is light already: more would cost its words their contrast.
            let lights = on && lastInfos.first { $0.index == workspaceIndex }?.isActive != true
            let fill = lights ? Theme.Color.fillHover.cgColor : NSColor.clear.cgColor
            let hover = cardHoverViews[workspaceIndex]
            // A glass line's band is a layer of its own.
            if let band = hover as? GlassBandView { band.fill = fill } else { hover?.layer?.backgroundColor = fill }
            menuBadgeViews[workspaceIndex]?.isCardHovered = on
            trailingLabels[workspaceIndex]?.isHidden = on
        }
        switch target {
        case .workspaceCard:
            break
        case .spacePicker:
            spacePickerHoverView?.layer?.backgroundColor =
                on ? Theme.Color.fillHover.cgColor : NSColor.clear.cgColor
        case .archivedToggle:
            archivedRowHoverView?.layer?.backgroundColor =
                on ? Theme.Color.fillHover.cgColor : NSColor.clear.cgColor
        case .finishedToggle:
            finishedRowHoverView?.layer?.backgroundColor =
                on ? Theme.Color.fillHover.cgColor : NSColor.clear.cgColor
        case .finishedClose:
            finishedCloseButton?.contentTintColor = on ? Theme.Color.textPrimary : Theme.SidebarColor.textSecondary
        case .product:
            productRowHoverView?.layer?.backgroundColor = on ? Theme.Color.fillHover.cgColor : NSColor.clear.cgColor
        case .board:
            boardRowHoverView?.layer?.backgroundColor =
                on ? Theme.Color.fillHover.cgColor : NSColor.clear.cgColor
        case .knowledge:
            knowledgeRowHoverView?.layer?.backgroundColor =
                on ? Theme.Color.fillHover.cgColor : NSColor.clear.cgColor
        case .history:
            historyRowHoverView?.layer?.backgroundColor =
                on ? Theme.Color.fillHover.cgColor : NSColor.clear.cgColor
        case .newTask:
            newTaskButton?.isHovered = on
        case .planAdd:
            planAddButton?.isHovered = on
        case .feature(let id, let onPlus):
            featurePlusViews[id]?.isCardHovered = on
            featurePlusViews[id]?.isHovered = on && onPlus
        case .menuBadge(let workspaceIndex):
            menuBadgeViews[workspaceIndex]?.isHovered = on
        case .columnRow(let workspaceIndex, let columnIndex):
            columnHoverViews[workspaceIndex]?[columnIndex]?.layer?.borderColor =
                on ? Theme.SidebarColor.textTertiary.withAlphaComponent(0.6).cgColor : NSColor.clear.cgColor
        case .approvalButton(_, let key):
            approvalButtonViews[key]?.isHovered = on
        }
    }

    /// The hover target of a region that lights as a whole.
    static func hoverTarget(of region: SidebarHitRegion) -> SidebarHoverTarget? {
        switch region {
        case .spacePicker: return .spacePicker
        case .newTask: return .newTask
        case .planAdd: return .planAdd
        case .featureFold(let id): return .feature(id, onPlus: false)
        case .planCompose(let id): return .feature(id, onPlus: true)
        case .archivedToggle: return .archivedToggle
        case .finishedToggle: return .finishedToggle
        case .finishedClose: return .finishedClose
        case .product: return .product
        case .board: return .board
        case .knowledge: return .knowledge
        case .history: return .history
        default: return nil
        }
    }

    /// The card under `point`, whatever region of it is on top.
    func cardIndex(at point: NSPoint) -> Int? {
        guard isShown(point) else { return nil }
        for area in hitAreas where area.frame.contains(point) {
            if case .workspace(let index) = area.region { return index }
        }
        return nil
    }

    func trackTaskPreview(at point: NSPoint) {
        guard isExpanded else { return }
        if let index = cardIndex(at: point), let id = builtRowIDs[index] { taskPreview.enter(id) }
        else if let id = taskPreview.workspaceID { taskPreview.leave(id) }
    }

    /// Re-derive the hover highlight from the live mouse position. Called
    /// after every rebuild — the registered backing views are new, and rows
    /// may have shifted under a stationary pointer.
    func refreshHoverTargetFromMouse() {
        guard let window else { return }
        let windowPoint = window.mouseLocationOutsideOfEventStream
        let point = contentDocumentView.convert(windowPoint, from: nil)
        if window.isKeyWindow, taskPreview.workspaceID != nil { trackTaskPreview(at: point) }
        let area = hitArea(at: point)
        // What the pointing hand was over went (a link, a row that can't be
        // pressed any more): the pointer is an arrow again. The checklist's
        // buttons keep their own.
        let overPressable: Bool = area.map { !$0.region.isInert } ?? false
        let pointing: Bool = NSCursor.current === NSCursor.pointingHand
        let overChecklistButton: Bool = onboardingCardView?.hasButton(at: point) ?? false
        if !overPressable, pointing, !overChecklistButton, bounds.contains(convert(windowPoint, from: nil)) {
            NSCursor.arrow.set()
        }
        guard let area else { return }
        switch area.region {
        case .spacePicker, .newTask, .planAdd, .archivedToggle, .product, .board, .knowledge, .history, .doneYesterday, .finishedToggle, .finishedClose, .featureFold,
             .planCompose:
            setHoverTarget(Self.hoverTarget(of: area.region))
        case .planCheck:
            setHoverTarget(cardIndex(at: point).map { .workspaceCard($0) })
        case .workspace(let workspaceIndex):
            setHoverTarget(.workspaceCard(workspaceIndex))
        case .workspaceMenu(let workspaceIndex):
            setHoverTarget(.menuBadge(workspaceIndex))
        case .column(let workspaceIndex, let columnIndex):
            setHoverTarget(.columnRow(workspaceIndex: workspaceIndex, columnIndex: columnIndex))
        case .permissionDecision(let workspaceIndex, _, _, _), .agentResume(let workspaceIndex, _, _),
             .agentInterrupt(let workspaceIndex, _, _), .missionTypeNow(let workspaceIndex, _, _),
             .deferredAgentResume(let workspaceIndex, _, _), .turnAnswer(let workspaceIndex, _, _, _),
             .missionAnswer(let workspaceIndex, _, _, _), .contextOffer(let workspaceIndex, _, _, _),
             .budgetChoice(let workspaceIndex, _, _), .cloudAction(let workspaceIndex, _),
             .wakeOffer(let workspaceIndex, _), .handoffOffer(let workspaceIndex, _), .talkChoice(let workspaceIndex, _, _):
            if let key = Self.armedButtonKey(for: area.region) {
                setHoverTarget(.approvalButton(workspaceIndex: workspaceIndex, key: key))
            }
        case .actionBlock(let workspaceIndex):
            setHoverTarget(.workspaceCard(workspaceIndex))
        case .link:
            if let card = cardIndex(at: point) { setHoverTarget(.workspaceCard(card)) }
        case .catchUp, .inert, .planStart, .planLine:
            setHoverTarget(nil)
        }
    }
}
