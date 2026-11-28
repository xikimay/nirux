import AppKit

// MARK: - The Lead island (docs/design/plan.md)

extension NiruxShellView {
    /// The island while the active space plans the day and has a Lead; the Lead's open lines leave the sidebar for it
    /// only while it is in view. Its open panel follows the plan, and goes with the island or the space.
    func refreshLeadIsland(plan: Plan?) {
        let island = leadWorkspace(inSpace: activeProfileID) == nil ? nil : plan?.island
        let inView = commandBarToolbar?.showIsland(island.map { LeadIslandView.Content(now: $0.now?.title, toDos: $0.toDos.count) }) == true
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
        guard let plan = dayPlans.plan(ofSpace: spaceID), let toolbar = commandBarToolbar else { return }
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
        panel.onDone = { [weak self, weak panel] id in
            // Once the pressed button's event is over: the panel's rows go as the plan changes.
            self?.runFromRunLoop {
                guard let refusal = self?.checkToDo(id, inSpace: spaceID), let panel else { return }
                panel.show(panel.plan, note: refusal)
            }
        }
        leadIslandPopover = popover
        popover.show(relativeTo: onScreen ? island.capsuleRect : anchor.bounds, of: anchor, preferredEdge: anchor.isFlipped ? .maxY : .minY)
    }

    /// The island's Done: the user checks a to-do of the space the panel opened in, which may start what waited for it.
    /// Why Nirux refused it, nil once checked.
    func checkToDo(_ id: String, inSpace spaceID: String) -> String? {
        guard let store = planStore(ofSpace: spaceID) else { return Self.dayPlanIsOff }
        defer { updateSidebar() }
        do {
            try updatePlan(store, inSpace: spaceID) { try $0.check(id, by: .user, at: Date().timeIntervalSince1970) }
            return nil
        } catch {
            NSLog("[Plan] Done on \(id) was refused: \(error)")
            return "“\(store.load().plan.line(id)?.title ?? id)” stays open: \(error)"
        }
    }
}
