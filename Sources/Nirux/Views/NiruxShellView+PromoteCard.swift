import AppKit
import NiruxCore

/// Promote to Agent…'s card (PromoteCard). Kept, its face flies from the
/// card to its row, landing as the row takes its place; the row's own
/// shows from then (`SidebarView.characterLands`).
extension NiruxShellView {
    static let promotionFlightID = NSUserInterfaceItemIdentifier("nirux.promotion.flight")
    static let flightKey = "flight"
    static let flightDuration: CFTimeInterval = 0.62
    /// Past its row, then back onto it.
    private static let flightTiming = CAMediaTimingFunction(controlPoints: 0.3, 1.25, 0.45, 1)

    func requestResidentPromotion(of task: WorkspaceState) {
        guard residentOffer(task) == .promote, let window else { return }
        guard window.attachedSheet == nil, promoteCard?.isOpen != true else {
            return showToast("Close the open sheet first.", tone: .error)
        }
        let space = profiles.first { $0.id == task.profileID }?.name ?? task.profileID
        let landing: PromoteCard.Landing? = task.isFolderTask ? nil
            : workspaces.firstIndex(where: { $0 === task }).flatMap(localMergeGitDirectory) != nil ? .keepInProject : .pullRequest
        let card = PromoteCard(
            name: task.title, purpose: task.purpose, space: space, wakes: !claudeTerminals(of: task, snapshot: ProcessSnapshot()).isEmpty,
            landing: landing, character: workspaceStore.drawnCharacter(of: task),
            mayMove: { [weak self] in self?.agentLightsMayMove == true }
        )
        card.another = { [weak self, weak task] shown in
            guard let self, let task else { return shown }
            return AgentCharacter.another(than: shown, from: task.title, apartFrom: self.workspaceStore.charactersTaken(beside: task))
        }
        let name = task.title
        card.onPromote = { [weak self, weak task] character, shown in
            guard let self else { return }
            guard let task, !task.isClosing, self.workspaces.contains(where: { $0 === task }) else {
                return self.showToast("“\(name)” was closed meanwhile. Nothing was promoted.")
            }
            self.promote(task, as: character, from: shown)
        }
        promoteCard = card
        card.begin(on: window)
    }

    /// Keeps it with the face picked, `shown` on screen on the card.
    func promote(_ task: WorkspaceState, as character: AgentCharacter, from shown: NSRect?) {
        // Read again: the task may have closed or moved under the card.
        guard residentOffer(task) == .promote else { return showToast("“\(task.title)” changed meanwhile. Nothing was promoted.") }
        setResident(task, true, as: character)
        guard let shown, let window, let face = task.character else { return }
        fly(face, of: task, from: convert(window.convertFromScreen(shown), from: nil))
    }

    /// From `card` to its row's place, while the row rises there. Only to a
    /// row in sight, while the sidebar's rows move.
    private func fly(_ character: AgentCharacter, of task: WorkspaceState, from card: NSRect) {
        guard agentLightsMayMove else { return }
        let list = sidebar.contentScrollView.contentView
        guard let target = sidebar.characterViews[task.id], list.bounds.contains(target.convert(target.bounds, to: list)) else { return }
        let start = sidebar.clock()
        guard sidebar.characterLands(task.id, at: start + Self.flightDuration) else { return }
        let row = target.convert(target.bounds, to: self)
        let flier = AgentCharacterView(.agent(character), state: target.state, side: card.width)
        flier.identifier = Self.promotionFlightID
        flier.frame = card
        addSubview(flier)
        let scale = row.width / card.width
        let landed = CATransform3DScale(CATransform3DMakeTranslation(row.midX - card.midX, row.midY - card.midY, 0), scale, scale, 1)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        flier.body.transform = landed
        CATransaction.commit()
        let flight = CABasicAnimation(keyPath: "transform")
        flight.fromValue = NSValue(caTransform3D: CATransform3DIdentity)
        flight.toValue = NSValue(caTransform3D: landed)
        flight.beginTime = start
        flight.duration = Self.flightDuration
        flight.timingFunction = Self.flightTiming
        flight.fillMode = .backwards
        flier.body.add(flight, forKey: Self.flightKey)
        sideEffects.afterCommit(Self.flightDuration) { [weak flier] in flier?.removeFromSuperview() }
    }

    /// Movement turned off, or its row gone (another space, the rail): a
    /// face on its way goes at once.
    func stillPromotionFlight() {
        subviews.filter { $0.identifier == Self.promotionFlightID }.forEach { $0.removeFromSuperview() }
    }
}
