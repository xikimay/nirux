import AppKit

// MARK: - A kept agent sleeps, wakes and asks

/// A kept agent's row: its eyes close when it rests until its wake, a "z"
/// floating off as its "Next" line arrives; they open and blink once when
/// it wakes. When it asks the user, its row grows and its buttons arrive
/// one after another; answered, it takes its size back. Each plays once,
/// for a change seen between two refreshes of the same space, timed from
/// it: the sidebar rebuilds every row on each change, and a rebuild in the
/// middle carries on (`SidebarWorkspaceCardRenderer.buildSleepMotion`).
extension SidebarView {
    struct AgentMoment: Equatable {
        enum Kind: Equatable {
            case fellAsleep, woke, asked, answered
            /// Its wake line changed size, the agent neither falling asleep
            /// nor waking (a failed wake).
            case resized
        }

        let kind: Kind
        let at: CFTimeInterval
        /// Its row's height before: the rows under it move from there.
        let rowHeight: CGFloat?

        /// Its eyes close, then a "z" floats off.
        static let fallAsleepDuration: CFTimeInterval = 1.85
        /// Its eyes open, then blink once.
        static let wakeDuration: CFTimeInterval = 0.85
        /// The rows under its row follow its new size, on a birth's spring
        /// (SidebarView+Birth), as its buttons come in.
        static let resizeDuration: CFTimeInterval = 0.9

        var duration: CFTimeInterval {
            switch kind {
            case .fellAsleep: Self.fallAsleepDuration
            case .woke: Self.wakeDuration
            case .asked, .answered, .resized: Self.resizeDuration
            }
        }

        /// How long it moves rows: its own row, and the rows under it that
        /// follow its new size (`applyAgentResizeMotion`), whichever ends last.
        var motionDuration: CFTimeInterval { max(duration, Self.resizeDuration) }
    }

    static let agentResizeKey = "agentResize"
    /// One per kept agent: two resizing in the same refresh add up.
    static func agentResizeKey(of id: String) -> String { agentResizeKey + "." + id }
    static let answerPressKey = "answerPress"

    /// An answer's button goes down under the click and comes back up; the
    /// row takes its size back once its question is gone.
    func pressDown(_ button: NSView?) {
        guard animates, let button else { return }
        button.wantsLayer = true
        let centre = CGPoint(x: button.bounds.midX, y: button.bounds.midY)
        let press = CAKeyframeAnimation(keyPath: "transform")
        press.values = [1, 0.9, 1].map { Self.scaled($0, about: centre) }
        press.keyTimes = [0, 0.3, 1]
        press.timingFunctions = [CAMediaTimingFunction(name: .easeOut), CAMediaTimingFunction(controlPoints: 0.3, 0.7, 0.3, 1)]
        press.beginTime = clock()
        press.duration = 0.3
        press.fillMode = .backwards
        // Over AppKit's own transform of the button's layer, never in its place.
        press.isAdditive = true
        button.layer?.add(press, forKey: Self.answerPressKey)
    }

    /// Between two refreshes of the same space, before the rows are rebuilt.
    func noteAgentMoments(from previous: [WorkspaceInfo], to infos: [WorkspaceInfo]) {
        let now = clock()
        agentMoments = agentMoments.filter { now - $0.value.at < $0.value.duration }
        guard animates, isExpanded else { return }
        let was = Dictionary(previous.filter(\.isResident).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        lazy var heights = Dictionary(builtRows().map { ($0.id, $0.frame.height) }, uniquingKeysWith: { first, _ in first })
        for info in infos where info.isResident && !info.isInactive {
            guard let old = was[info.id] else { continue }
            let (before, after) = (old.rowSummary, info.rowSummary)
            let (asked, asks) = (before.mark == .needsYou, after.mark == .needsYou)
            // A moment still playing carries on over a new line.
            let resized = (before.saysWake || after.saysWake) && before.status.text != after.status.text && agentMoments[info.id] == nil
            let kind: AgentMoment.Kind? = asks != asked ? (asks ? .asked : .answered)
                : info.sleeps != old.sleeps ? (info.sleeps ? .fellAsleep : .woke)
                : resized ? .resized : nil
            guard let kind else { continue }
            agentMoments[info.id] = AgentMoment(kind: kind, at: now, rowHeight: heights[info.id])
        }
    }

    /// After a rebuild: the views under a kept agent's row that changed size
    /// (it asked or was answered, its wake line came or went) move from
    /// where they were. Not in a list that scrolls (which rows kept their
    /// place on screen depends on the scroll).
    func applyAgentResizeMotion() {
        guard animates, isExpanded, !agentMoments.isEmpty,
              contentDocumentView.frame.height <= bounds.height + 0.5 else { return }
        let now = clock()
        guard agentMoments.values.contains(where: { now - $0.at < AgentMoment.resizeDuration }) else { return }
        let rows = builtRows()
        // The Archived block is laid out from the sidebar's bottom: it never moves.
        let archived = Set(lastInfos.filter(\.isInactive).map(\.id))
        for (id, moment) in agentMoments where now - moment.at < AgentMoment.resizeDuration {
            guard let row = rows.first(where: { $0.id == id })?.frame, let before = moment.rowHeight else { continue }
            let change = row.height - before
            guard abs(change) > 0.5 else { continue }
            let under = rows.filter { $0.frame.maxY <= row.minY + 1 }
            for view in expandedViews where view.frame.maxY <= row.minY + 1 {
                // A section's header goes with the first row under it.
                guard let owner = under.first(where: { $0.frame.insetBy(dx: -1, dy: -1).contains(view.frame) })
                    ?? under.filter({ $0.frame.maxY <= view.frame.minY + 1 }).max(by: { $0.frame.maxY < $1.frame.maxY }),
                    !archived.contains(owner.id) else { continue }
                view.wantsLayer = true
                view.layer?.add(Self.birthSpring(from: change, at: moment.at, damping: 26), forKey: Self.agentResizeKey(of: id))
            }
        }
    }
}
