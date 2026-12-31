import AppKit

// MARK: - What a row offers (`SidebarRowOffer`)

extension SidebarView {
    /// The button at the right of a row's sentence.
    func press(_ offer: SidebarOfferClick, under button: NSView?) {
        if let action = offer.action {
            perform(action, inWorkspace: offer.workspaceID, under: button)
        } else if let workspace = lastInfos.first(where: { $0.id == offer.workspaceID }) {
            pop(offersMenu(of: workspace), under: button)
        }
    }

    /// "Choose…": each choice under why it is offered.
    func offersMenu(of workspace: WorkspaceInfo) -> NSMenu {
        let menu = NSMenu()
        addChoices(of: workspace.offers(now: wallClock()), in: workspace.id, to: menu)
        return menu
    }

    func addChoices(of offers: [SidebarRowOffer], in workspaceID: String, to menu: NSMenu) {
        for offer in offers where !offer.choices.isEmpty {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            if let title = offer.heading ?? offer.reason?.capitalizedFirst { menu.addItem(.sectionHeader(title: title)) }
            for choice in offer.choices {
                let item = menu.addClosureItem(title: choice.title) { [weak self] in self?.perform(choice.action, inWorkspace: workspaceID) }
                item.toolTip = choice.toolTip
                if #available(macOS 14.4, *) { item.subtitle = choice.detail }
            }
        }
    }

    /// Nothing once the row offers something else: a menu stays open over what changes.
    func perform(_ action: SidebarRowAction, inWorkspace id: String, under button: NSView? = nil) {
        guard let workspace = lastInfos.first(where: { $0.id == id }), let index = currentIndex(ofWorkspace: id),
              workspace.offers(now: wallClock()).contains(where: { $0.choices.contains { $0.action == action } }) else { return }
        switch action {
        case let .resumeTurn(columnIndex, failedAt): onAgentResume?(index, columnIndex, failedAt)
        case let .interrupt(columnIndex, since): onAgentInterrupt?(index, columnIndex, since)
        case let .startAgain(columnIndex): onStartAgain?(index, columnIndex)
        case let .showStartup(columnIndex): onShowStartup?(index, columnIndex)
        case let .typeNow(columnIndex, since): onMissionTypeNow?(index, columnIndex, since)
        case let .resumeAgent(columnIndex, columnID): onDeferredAgentResume?(index, columnIndex, columnID)
        case let .context(columnIndex, _, choice): onContextOffer?(index, columnIndex, choice)
        case let .budget(choice): onBudgetChoice?(id, choice)
        case .handoff: workspace.handoff.map { onWorkspaceAction?(.continueWithOtherAgent($0), index) }
        case .cloud: onWorkspaceAction?(.resumeHere, index)
        case .wake: onWorkspaceAction?(.wakeNow, index)
        case let .recoverLead(issue): onWorkspaceAction?(.recoverLead(.launchIssue(issue)), index)
        case let .undoKept(brick): onUndoKept?(id, brick)
        case let .undoMerge(answer): onUndoMerge?(answer)
        case let .undoSetup(change): onUndoSetup?(id, change)
        case .always: onAlways?(id)
        case .cleanUp: onWorkspaceAction?(.cleanUpWorktree, index)
        case .seeChanges: onWorkspaceAction?(.seeChanges, index)
        case let .seeCheck(url):
            if case .web = TerminalLinkTarget.parse(url) { onWorkspaceURLClicked?(index, url) }
        case .reviewProposals:
            guard let menu = leadReviewMenu?(workspace.profileID) else { return }
            if menu.items.count == 1 { menu.performActionForItem(at: 0) } else { pop(menu, under: button) }
        }
    }

    private func pop(_ menu: NSMenu, under button: NSView?) {
        guard let frame = button?.frame ?? anchorAtPointer()?.rect else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: frame.minX, y: frame.minY - Theme.Space.xs), in: contentDocumentView)
    }
}
