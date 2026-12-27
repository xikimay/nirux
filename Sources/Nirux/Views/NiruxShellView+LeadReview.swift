import AppKit
import NiruxCore

// MARK: - The Lead row's Review

extension NiruxShellView {
    func leadReview(inSpace spaceID: String) -> LeadReview {
        let bricks = waitingBricks(inSpace: spaceID)
        return LeadReview(brokenProofs: bricks.broken.count, bricks: bricks.proposed.count, rules: pendingRuleProposals(inSpace: spaceID).count)
    }

    /// Broken proofs and proposals: the count on the Knowledge row.
    func waitingBrickCount(inSpace spaceID: String) -> Int {
        let bricks = waitingBricks(inSpace: spaceID)
        return bricks.broken.count + bricks.proposed.count
    }

    func holdsBricks(inSpace spaceID: String) -> Bool {
        let bricks = waitingBricks(inSpace: spaceID)
        return bricks.standing + bricks.proposed.count > 0
    }

    private func waitingBricks(inSpace spaceID: String) -> KnowledgeStore.Loaded.Waiting {
        if let known = waitingBricks[spaceID] { return known }
        let read = readWaitingBricks(inSpace: spaceID) ?? .init()
        waitingBricks[spaceID] = read
        return read
    }

    private func readWaitingBricks(inSpace spaceID: String) -> KnowledgeStore.Loaded.Waiting? {
        SpaceKnowledge.waiting(spaceID: spaceID, serves: SpaceDefaultsStore.defaults(forSpace: spaceID).servesKnowledge)
    }

    /// Says it on the row at once: its timed refresh stops while another
    /// app is active. Nil, unreadable for now, changes nothing.
    func showWaitingBricks(_ waiting: KnowledgeStore.Loaded.Waiting?, inSpace spaceID: String) {
        guard let waiting, waitingBricks[spaceID] != waiting else { return }
        waitingBricks[spaceID] = waiting
        updateSidebar()
    }

    /// An item per kind that waits, each opening its oldest; nil when none does.
    func leadReviewMenu(inSpace spaceID: String) -> NSMenu? {
        let review = leadReview(inSpace: spaceID)
        guard !review.kinds.isEmpty else { return nil }
        let menu = NSMenu()
        for kind in review.kinds {
            menu.addClosureItem(title: review.menuTitle(of: kind)) { [weak self] in
                guard let self else { return }
                switch kind {
                case .brokenProofs: showFirstBrick(\.broken, inSpace: spaceID)
                case .bricks: showFirstBrick(\.proposed, inSpace: spaceID)
                case .rules: showRuleProposal(spaceID: spaceID)
                }
            }
        }
        return menu
    }

    /// Knowledge on the oldest of the `bricks` that wait.
    private func showFirstBrick(_ bricks: KeyPath<KnowledgeStore.Loaded.Waiting, [String]>, inSpace spaceID: String) {
        // Decided meanwhile from another window: read the files again.
        showWaitingBricks(readWaitingBricks(inSpace: spaceID), inSpace: spaceID)
        guard spaceID == activeProfileID, let id = waitingBricks(inSpace: spaceID)[keyPath: bricks].first else { return }
        showKnowledge(selecting: id)
    }
}
