import AppKit

// MARK: - A kept agent sleeps, wakes and asks

/// A kept agent's row changes size when it has something to read or press
/// (it asks the user, its wake waits or failed, it is selected) and takes
/// its one line back after: the rows under it follow, and a question's
/// buttons arrive one after another. Each plays once, for a change seen
/// between two refreshes of the same space, timed from it: the sidebar
/// rebuilds every row on each change, and a rebuild in the middle carries
/// on. Its character's own change: SidebarView+Characters.
extension SidebarView {
    struct AgentMoment: Equatable {
        enum Kind: Equatable {
            /// Selected, its "Next" line comes in.
            case fellAsleep
            /// Its buttons come in one after another.
            case asked
            /// Its row changed size and nothing comes in: answered, woken,
            /// a wake that waits or failed, a row selected or left.
            case resized
        }

        let kind: Kind
        let at: CFTimeInterval
        /// Its row's height before: the rows under it move from there.
        let rowHeight: CGFloat?

        /// The rows under its row follow its new size, on a birth's spring
        /// (SidebarView+Birth), as what it shows more comes in.
        static let duration: CFTimeInterval = 0.9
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
        let now = clock(), date = wallClock()
        agentMoments = agentMoments.filter { now - $0.value.at < AgentMoment.duration }
        guard animates, isExpanded else { return }
        let was = Dictionary(previous.filter(\.isResident).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        lazy var heights = Dictionary(builtRows().map { ($0.id, $0.frame.height) }, uniquingKeysWith: { first, _ in first })
        for info in infos where info.isResident && !info.isInactive {
            guard let old = was[info.id] else { continue }
            let (before, after) = (old.rowSummary, info.rowSummary)
            let (asked, asks) = (before.mark == .needsYou, after.mark == .needsYou)
            let (slept, sleeps) = (old.characterState(summary: before) == .asleep, info.characterState(summary: after) == .asleep)
            // A moment still playing carries on over a new line.
            let resized = agentMoments[info.id] == nil && ((before.saysWake || after.saysWake) && before.status.text != after.status.text
                || info.isActive && old.watch != info.watch
                || SidebarCardLayout.isQuiet(old, summary: before, now: date) != SidebarCardLayout.isQuiet(info, summary: after, now: date))
            let kind: AgentMoment.Kind? = asks != asked ? (asks ? .asked : .resized)
                : sleeps != slept ? (sleeps ? .fellAsleep : .resized)
                : resized ? .resized : nil
            guard let kind else { continue }
            // On the sleepers' line it had no row to resize.
            agentMoments[info.id] = AgentMoment(kind: kind, at: now, rowHeight: heights[info.id])
        }
    }

    /// After a rebuild: the views under a kept agent's row that changed size
    /// (it asked or was answered, its wake line came or went) move from
    /// where they were. Not in a list that scrolls (which rows kept their
    /// place on screen depends on the scroll).
    func applyAgentResizeMotion() {
        guard animates, isExpanded, !agentMoments.isEmpty,
              contentDocumentView.frame.height <= listFrame.height + 0.5 else { return }
        let now = clock()
        guard agentMoments.values.contains(where: { now - $0.at < AgentMoment.duration }) else { return }
        let rows = builtRows()
        // The Archived block is laid out from the sidebar's bottom: it never moves.
        let archived = Set(lastInfos.filter(\.isInactive).map(\.id))
        for (id, moment) in agentMoments where now - moment.at < AgentMoment.duration {
            guard let row = rows.first(where: { $0.id == id })?.frame, let before = moment.rowHeight else { continue }
            let change = row.height - before
            guard abs(change) > 0.5 else { continue }
            let under = rows.filter { $0.frame.maxY <= row.minY + 1 }
            // The pane its line stands in keeps its top and follows too.
            let pane = characterViews[id] == nil ? nil : glassPane?.frame.insetBy(dx: -1, dy: -1)
            if pane != nil { paneFollows(change, at: moment.at, damping: 26, key: Self.agentResizeKey(of: id)) }
            for view in expandedViews where view.frame.maxY <= row.minY + 1 {
                let within = under.first { $0.frame.insetBy(dx: -1, dy: -1).contains(view.frame) }
                // A section's header goes with the first row under it. What the pane holds outside
                // any row (the sleepers' line, a band out to the next line) goes with the pane.
                let owner = within ?? under.filter { $0.frame.maxY <= view.frame.minY + 1 }.max { $0.frame.maxY < $1.frame.maxY }
                let withPane = within == nil && pane?.contains(view.frame) == true
                guard withPane || owner.map({ !archived.contains($0.id) }) == true else { continue }
                view.wantsLayer = true
                view.layer?.add(Self.birthSpring(from: change, at: moment.at, damping: 26), forKey: Self.agentResizeKey(of: id))
            }
        }
    }
}
