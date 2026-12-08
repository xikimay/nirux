import AppKit

// MARK: - The Lead island (docs/design/plan.md)

extension NiruxShellView {
    /// The island while the active space plans the day and has a Lead; the Lead's open lines leave the sidebar for it
    /// only while it is in view. Its open panel follows the plan, and goes with the island or the space.
    func refreshLeadIsland(plan: Plan?) {
        let island = leadWorkspace(inSpace: activeProfileID) == nil ? nil : plan?.island
        let content = island.map {
            LeadIslandView.Content(now: $0.now?.title, toDos: $0.toDos.count, proposed: $0.proposed.reduce(0) { $0 + $1.proposals.count })
        }
        let inView = commandBarToolbar?.showIsland(content) == true
        titleBarReadout?.fit()
        sidebar.leadLinesInIsland = inView
        guard let popover = leadIslandPopover, popover.isShown, let panel = popover.contentViewController as? LeadIslandPanel else { return }
        // Opened from the island, it goes once the island is out of view; from the » menu, it hangs from the bar.
        guard let plan, island != nil, panel.spaceID == activeProfileID, inView || panel.opener == nil else { return popover.close() }
        if plan != panel.plan { panel.show(plan) }
    }

    /// Under the island, or under the bar while the island sits in the » menu; a press while it shows closes it.
    func showLeadIslandPanel() {
        if let popover = leadIslandPopover, popover.isShown { return popover.performClose(nil) }
        let spaceID = activeProfileID
        guard let plan = dayPlans.reading(ofSpace: spaceID)?.saved, let toolbar = commandBarToolbar else { return }
        let island = toolbar.island
        let onScreen = island.window != nil && !island.isHiddenOrHasHiddenAncestor
        let anchor: NSView = onScreen ? island : toolbar.bar
        guard anchor.window != nil else { return }
        let panel = LeadIslandPanel(plan: plan, spaceID: spaceID)
        panel.opener = onScreen ? island.button : nil
        let popover = NSPopover()
        popover.behavior = .transient
        popover.appearance = Theme.appearance
        popover.contentViewController = panel
        popover.delegate = panel
        panel.onOpen = { [weak self] in self?.sideEffects.openURL($0) }
        panel.onAction = { [weak self, weak panel, weak popover] action in
            // Once the pressed button's event is over: the panel's rows go as the plan changes.
            self?.runFromRunLoop {
                switch self?.leadIsland(action, inSpace: spaceID) {
                case .starting?: popover?.close()
                case .refused(let reason)?: if let panel { panel.show(panel.plan, note: reason) }
                case .done?, nil: break
                }
            }
        }
        leadIslandPopover = popover
        popover.show(relativeTo: onScreen ? island.capsuleRect : anchor.bounds, of: anchor, preferredEdge: anchor.isFlipped ? .maxY : .minY)
    }

    /// The panel's buttons, as the user, in the space it opened in: Done checks a to-do, which may start what waited
    /// for it; a proposal is added at the end of its place, added then started in the New sheet (unless the take
    /// started it), or dropped; Add All adds them all, or none.
    func leadIsland(_ action: LeadIslandPanel.Action, inSpace spaceID: String) -> LeadIslandPanel.Answer {
        guard let store = planStore(ofSpace: spaceID) else { return .refused(Self.dayPlanIsOff) }
        defer { updateSidebar() }
        let now = Date().timeIntervalSince1970
        do {
            let starting = try updatePlanStarting(store, inSpace: spaceID) { plan in
                switch action {
                case .done(let id): try plan.check(id, by: .user, at: now)
                case .add(let id), .start(let id): try plan.take(id, by: .user)
                case .drop(let id): try plan.drop(id, by: .user)
                case .addAll:
                    let proposals = plan.proposals
                    for proposal in proposals {
                        do {
                            try plan.take(proposal.id, by: .user)
                        } catch {
                            throw Plan.Problem("“\(proposal.line.title)” can't be added, so none was: \(error)")
                        }
                    }
                }
            }.starting
            guard case .start(let id) = action else { return .done }
            if starting.contains(where: { $0.id == id }) { return .starting }
            guard let reason = startTask(fromPlanLine: id, inSpace: spaceID) else { return .starting }
            return .refused("“\(store.load().plan.line(id)?.title ?? id)” is in the plan, not started: \(reason)")
        } catch {
            NSLog("[Plan] \(action) was refused: \(error)")
            let plan = store.load().plan
            switch action {
            case .done(let id): return .refused("“\(plan.line(id)?.title ?? id)” stays open: \(error)")
            case .add(let id), .start(let id), .drop(let id):
                return .refused("“\(plan.proposals.first { $0.id == id }?.line.title ?? id)” stays proposed: \(error)")
            case .addAll: return .refused(String(describing: error))
            }
        }
    }
}
