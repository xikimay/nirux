import AppKit

/// A view over the columns, one at a time: Product, Knowledge. It goes once
/// its space, or the task in front as it opened, is no longer in front.
@MainActor
protocol ShellPlace: NSView {
    var space: WorkspaceProfile { get }
    var origin: String? { get }
    func takeFocus()
}

extension NiruxShellView {
    var place: (any ShellPlace)? { productRegister as (any ShellPlace)? ?? knowledgeView }

    func dismissPlace(restoreFocus: Bool = true) {
        dismissProduct(restoreFocus: restoreFocus)
        dismissKnowledge(restoreFocus: restoreFocus)
    }

    func dismissPlaceIfStale() {
        guard let place, place.space.id != activeProfileID || place.origin != activeWorkspace?.id else { return }
        dismissPlace(restoreFocus: false)
    }

    func cover(with place: any ShellPlace) {
        syncPlaceShown()
        addSubview(place, positioned: .above, relativeTo: viewport)
        place.takeFocus()
    }

    func uncover(from place: any ShellPlace, restoreFocus: Bool) {
        syncPlaceShown()
        place.removeFromSuperview()
        if restoreFocus { focusActiveTerminal(in: window) }
    }

    /// The columns under a place stop drawing, their dots with them.
    private func syncPlaceShown() {
        columnIndicator.isHidden = place != nil
        syncTerminalOcclusion()
        refreshSidebarNavigation()
    }

    // MARK: Knowledge

    /// Only a Lead proposes bricks: a space without one has its Knowledge
    /// row while some still wait there.
    func showsKnowledge(inSpace spaceID: String) -> Bool {
        Self.spaceCanHaveLead(spaceID) && hasTeam(inSpace: spaceID) || waitingBrickCount(inSpace: spaceID) > 0
    }

    /// The bricks of the space in front; with `id`, that one.
    func showKnowledge(selecting id: String? = nil) {
        if knowledgeView == nil, let space = profiles.first(where: { $0.id == activeProfileID }) {
            dismissProduct(restoreFocus: false)
            closeSpacePlan(going: nil, animated: false)
            let view = KnowledgeView(shell: self, space: space, selection: knowledgeSelections[space.id] ?? .init())
            knowledgeView = view
            cover(with: view)
        }
        if let id { knowledgeView?.reveal(id) }
        knowledgeView?.takeFocus()
    }

    func dismissKnowledge(restoreFocus: Bool = true) {
        guard let view = knowledgeView else { return }
        if profiles.contains(where: { $0.id == view.space.id }) { knowledgeSelections[view.space.id] = view.selection }
        knowledgeView = nil
        uncover(from: view, restoreFocus: restoreFocus)
    }
}
