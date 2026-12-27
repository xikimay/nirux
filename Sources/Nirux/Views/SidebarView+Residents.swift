import AppKit

// MARK: - A row kept as an agent rises

/// Promote to Agent… lifts the task's row out of the tasks to its place
/// under the Lead's, on a birth's spring (SidebarView+Birth), the rows in
/// between making room, while its character lands from the card
/// (`AgentCharacterView.land`) or comes in on its row
/// (`AgentCharacterView.arrive`); Demote to Task puts it back the same
/// way. The sidebar rebuilds every row on each change, so the motion is
/// timed from the change: a rebuild in the middle carries on.
extension SidebarView {
    /// A row that just joined the pinned ones, or left them: when, and where
    /// every row was.
    struct ResidentMove {
        let workspaceID: String
        let startedAt: CFTimeInterval
        let promoted: Bool
        /// From the top of the list's document to each row's top, by
        /// workspace id.
        let tops: [String: CGFloat]
        /// Each row's height: an agent's line and a task's row differ.
        let heights: [String: CGFloat]
        /// The list fitted the sidebar: rows were where the list put them,
        /// whatever the scroll.
        let fitted: Bool
        /// The agents' pane of glass, if one showed.
        let paneHeight: CGFloat?
        /// The folded rail's places (`IconRail.placeFrames`), while it shows.
        let railFrames: [String: NSRect]
        var playedOnRail = false
        /// Flown in from Promote to Agent's card: its character lands then.
        var landsAt: CFTimeInterval?
    }

    /// How a character kept a moment ago comes in on its row.
    enum CharacterArrival: Equatable {
        /// From small, since the keep (`AgentCharacterView.arrive`).
        case grows(since: CFTimeInterval)
        /// Unseen until the card's face lands (`AgentCharacterView.land`).
        case lands(at: CFTimeInterval)
    }

    static let residentMoveKey = "residentMove"
    static let residentAboveKey = "residentAbove"
    static let residentLiftKey = "residentLift"
    static let residentLiftID = NSUserInterfaceItemIdentifier("nirux.sidebar.residentLift")
    /// How long a move is replayed on a rebuilt list: the rows' springs.
    static let residentMoveDuration: CFTimeInterval = 1.2
    /// The moving row rides above the others, lifted, this long.
    static let residentRiseDuration: CFTimeInterval = 0.56
    /// Every view moves on the push's spring: on the livelier one, a row
    /// crossing the list overshoots into the rows around its place.
    static let residentDamping: CGFloat = 26

    /// How its character comes in, while the task's row joins the pinned ones.
    func characterArrival(_ workspaceID: String) -> CharacterArrival? {
        guard let move = residentMoves.last(where: { $0.workspaceID == workspaceID && $0.promoted }) else { return nil }
        return move.landsAt.map { .lands(at: $0) } ?? .grows(since: move.startedAt)
    }

    /// The card's face flies to the row: its own shows once it lands at
    /// `time`. False when the row isn't joining the pinned ones.
    func characterLands(_ workspaceID: String, at time: CFTimeInterval) -> Bool {
        guard let index = residentMoves.lastIndex(where: { $0.workspaceID == workspaceID && $0.promoted }) else { return false }
        residentMoves[index].landsAt = time
        characterViews[workspaceID]?.land(at: time)
        return true
    }

    /// Between two refreshes of the same space, before the rows are rebuilt:
    /// the rows that joined or left the pinned ones, and where every row was.
    func noteResidentMoves(from previous: [WorkspaceInfo], to infos: [WorkspaceInfo]) {
        let now = clock()
        residentMoves.removeAll { now - $0.startedAt >= Self.residentMoveDuration }
        guard animates else { return }
        let was = Dictionary(previous.map { ($0.id, $0.isResident) }, uniquingKeysWith: { first, _ in first })
        let moved = infos.filter { info in !info.isInactive && was[info.id].map { $0 != info.isResident } == true }
        guard !moved.isEmpty else { return }
        let height = contentDocumentView.bounds.height
        let built = isExpanded ? builtRows() : []
        let tops = Dictionary(built.map { ($0.id, height - $0.frame.maxY) }, uniquingKeysWith: { first, _ in first })
        let heights = Dictionary(built.map { ($0.id, $0.frame.height) }, uniquingKeysWith: { first, _ in first })
        let railFrames = isExpanded || isRailHidden ? [:] : iconRail.placeFrames
        let fitted = contentDocumentView.frame.height <= listFrame.height + 0.5
        let paneHeight = isExpanded ? glassPane?.frame.height : nil
        residentMoves += moved.map {
            ResidentMove(
                workspaceID: $0.id, startedAt: now, promoted: $0.isResident, tops: tops, heights: heights, fitted: fitted,
                paneHeight: paneHeight, railFrames: railFrames
            )
        }
    }

    /// After a rebuild: the row that moved carries on from where it was,
    /// lifted above the others; what it passed (rows, headers, plan lines)
    /// makes room as one block; below it, each view follows its row, or the
    /// nearest row under it. Above the move nothing changed. Not while rows
    /// may not move, nor in a list that scrolls (which rows kept their
    /// place on screen depends on the scroll).
    func applyResidentMotion() {
        guard animates, isExpanded, !residentMoves.isEmpty else { return }
        let now = clock()
        let fits = contentDocumentView.frame.height <= listFrame.height + 0.5
        guard fits, residentMoves.contains(where: { now - $0.startedAt < Self.residentMoveDuration && $0.fitted }) else { return }
        let height = contentDocumentView.bounds.height
        let rows = builtRows()
        // From the list's top, down.
        func top(_ frame: NSRect) -> CGFloat { height - frame.maxY }
        for move in residentMoves where now - move.startedAt < Self.residentMoveDuration && move.fitted && fits {
            guard let mover = rows.first(where: { $0.id == move.workspaceID })?.frame, let oldTop = move.tops[move.workspaceID]
            else { continue }
            let newTop = top(mover)
            let rises = newTop < oldTop
            // How far each other row went down the list.
            let shifts = rows.compactMap { row -> (frame: NSRect, down: CGFloat)? in
                guard row.id != move.workspaceID, let was = move.tops[row.id] else { return nil }
                return (row.frame, top(row.frame) - was)
            }
            func wasPassed(_ newTopOfView: CGFloat, down: CGFloat) -> Bool {
                let was = newTopOfView - down
                return rises ? newTopOfView > newTop && was < oldTop - 0.5 : newTopOfView < newTop && was > oldTop + 0.5
            }
            // What stands over the block it passed changed size with the
            // move: the Lead's row, in the agents' pane while there is one.
            let overEdge = rows.compactMap { row -> (was: CGFloat, now: CGFloat)? in
                guard row.id != move.workspaceID, let wasTop = move.tops[row.id], let wasHeight = move.heights[row.id] else { return nil }
                let edge = (was: wasTop + wasHeight, now: top(row.frame) + row.frame.height)
                return (rises ? edge.now <= newTop : edge.was <= oldTop) ? edge : nil
            }.max { rises ? $0.now < $1.now : $0.was < $1.was }
            let gap = SidebarExpandedMetrics.workspaceGap
            // The block it passed moves by a row in it, else by the place
            // the mover took or left.
            let block = shifts.first { wasPassed(top($0.frame), down: $0.down) }?.down
                ?? (overEdge.map { $0.now - $0.was } ?? 0) + (rises ? mover.height + gap : -((move.heights[move.workspaceID] ?? mover.height) + gap))
            let own = mover.insetBy(dx: -1, dy: -1)
            // The row over it may end higher now.
            let changeTop = height - (overEdge?.now ?? min(oldTop, newTop))
            // The agents' pane keeps its top: it follows by its own edge, below.
            for view in expandedViews where !(view is GlassPaneView) {
                if own.contains(view.frame) {
                    view.wantsLayer = true
                    view.layer?.add(Self.birthSpring(from: newTop - oldTop, at: move.startedAt, damping: Self.residentDamping), forKey: Self.residentMoveKey)
                    view.layer?.add(Self.riseAbove(at: move.startedAt, by: 2), forKey: Self.residentAboveKey)
                    continue
                }
                guard view.frame.maxY <= changeTop + 0.5 else { continue }
                let down: CGFloat? = shifts.first { $0.frame.insetBy(dx: -1, dy: -1).contains(view.frame) }?.down
                    ?? (wasPassed(top(view.frame), down: block) ? block : nil)
                    ?? shifts.filter { $0.frame.maxY <= view.frame.minY + 1 }.max { $0.frame.maxY < $1.frame.maxY }?.down
                guard let down, abs(down) > 0.5 else { continue }
                view.wantsLayer = true
                view.layer?.add(Self.birthSpring(from: down, at: move.startedAt, damping: Self.residentDamping), forKey: Self.residentMoveKey)
            }
            // The agents' pane takes its new size with them, or comes in.
            if let pane = glassPane {
                if let was = move.paneHeight {
                    paneFollows(pane.frame.height - was, at: move.startedAt, damping: Self.residentDamping, key: Self.residentMoveKey)
                } else {
                    paneArrives(at: move.startedAt, key: Self.residentMoveKey)
                }
            }
            addResidentLift(under: mover, from: newTop - oldTop, at: move.startedAt)
        }
    }

    /// The row picked up off the list while it moves, as a dragged one is:
    /// under its views, riding with them, gone by its landing.
    private func addResidentLift(under card: NSRect, from offset: CGFloat, at start: CFTimeInterval) {
        guard clock() - start < Self.residentRiseDuration else { return }
        let lift = SidebarBackgroundView(frame: card)
        lift.identifier = Self.residentLiftID
        guard let lifted = Self.addLiftedCard(to: lift), let layer = lift.layer else { return }
        // Opaque, as the drag ghost isn't: the rows it passes don't show
        // through. Shown by its animation only, opaque within a frame,
        // before it passes anything.
        lifted.backgroundColor = Theme.Color.raised.cgColor
        lifted.opacity = 0
        let show = CAKeyframeAnimation(keyPath: "opacity")
        show.values = [0, 1, 1, 0]
        show.keyTimes = [0, 0.025, 0.7, 1]
        show.duration = Self.residentRiseDuration
        show.beginTime = start
        lifted.add(show, forKey: Self.residentLiftKey)
        layer.add(Self.birthSpring(from: offset, at: start, damping: Self.residentDamping), forKey: Self.residentMoveKey)
        layer.add(Self.riseAbove(at: start, by: 1), forKey: Self.residentAboveKey)
        addExpandedView(lift)
    }

    /// The folded rail: each move plays once, its icons outliving rebuilds.
    func applyRailResidentMotion() {
        guard animates else { return }
        let now = clock()
        let layerNow = CACurrentMediaTime()
        for index in residentMoves.indices where !residentMoves[index].playedOnRail && !residentMoves[index].railFrames.isEmpty {
            let move = residentMoves[index]
            guard now - move.startedAt < Self.residentMoveDuration else { continue }
            let start = layerNow + (move.startedAt - now)
            if iconRail.playMoves(from: move.railFrames, lifting: move.workspaceID, grows: move.promoted, at: start) {
                residentMoves[index].playedOnRail = true
            }
        }
    }

    /// Above its siblings, `by` layers, while it rises: the rows it passes
    /// slide under it.
    static func riseAbove(at beginTime: CFTimeInterval, by height: CGFloat = 1) -> CABasicAnimation {
        let above = CABasicAnimation(keyPath: "zPosition")
        above.fromValue = height
        above.toValue = height
        above.duration = residentRiseDuration
        above.beginTime = beginTime
        return above
    }
}
