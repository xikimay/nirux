import Foundation

extension MergeQueue {
    static func leadStatus(
        repository: GitHubRepository, saved: SavedQueue?, runsElsewhere: Bool, selection: [Int],
        openPRs: Set<Int>?, taskAsks: [TaskAsk] = [], taskHold: String? = nil, leadEnabled: Bool, allowWithoutLocalReview: Bool = false,
        build: String, settingsProblem: String?, journal: JournalSnapshot
    ) -> String {
        var lines = ["Repository: " + repository.ownerAndName]
        if let saved {
            let phase = runsElsewhere ? "running elsewhere" : phaseDescription(saved.status)
            lines.append("Phase: " + phase)
            lines.append("Status: " + journal.status)
            let current = saved.current.flatMap { saved.entries[safe: $0] }
            if let current { lines.append("Current PR: #\(current.number)") }
            if let train = saved.train {
                lines.append("Train: \(train.name) on \(train.branch), at \(MergeQueue.Engine.short(train.head))")
            }
            if saved.isRunning {
                lines.append("Cadence: " + saved.effectiveCadence.title)
                let starter = switch saved.starter {
                case .user: "user"
                case .lead: "Lead"
                case .task: "its tasks"
                case nil: "unknown"
                }
                lines.append("Started by: " + starter)
                let remaining = saved.entries.filter { $0.step == .waiting && $0.number != current?.number }
                lines.append("Remaining PRs: " + list(remaining.map { "#\($0.number)" }))
            }
        } else {
            lines.append("Phase: idle")
        }
        let selected = selection.map { number in
            "#\(number)" + (openPRs?.contains(number) == false ? " (closed or stale)" : "")
        }
        lines.append("Board selection: " + list(selected) + (openPRs == nil && !selected.isEmpty ? " (open status unknown)" : ""))
        if !taskAsks.isEmpty {
            let asked = taskAsks.map { ask in
                let stage = switch ask.stage {
                case .due: "leaves by itself"
                case .proposed: "waits for a Start"
                case .queued: "in the queue"
                }
                return "#\(ask.number) (\(stage))"
            }
            lines.append("Asked by their tasks: " + list(asked) + (taskHold.map { ". Waiting: " + $0 } ?? ""))
        }
        if let settingsProblem { lines.append("Board Settings: " + settingsProblem) }
        let autoStart = !leadEnabled ? "disabled"
            : allowWithoutLocalReview ? "enabled (without local review required)" : "enabled"
        lines.append("Lead auto-start: " + autoStart)
        lines.append("Build: " + build)
        lines.append("Recent journal entries:\n" + (journal.entriesText.isEmpty ? "none" : journal.entriesText))
        return lines.joined(separator: "\n")
    }

    /// What the Lead hears when a queue it started ends: a stop nobody
    /// asked for (a person's, the Lead's or the user's, is theirs to tell),
    /// or its list done. Nil for anything else. Its own words only: a
    /// stop's message can carry GitHub's.
    /// `current`: the pull request it stopped on; `merged`: those that
    /// landed before; `left`: those that left it (an agent stayed busy). A
    /// stop that waiting can't fix (an agent busy, GitHub not answering) asks
    /// for no new queue. `resumable`: the train the stop left to resume
    /// (`SavedQueue.resumableTrain`), the user's once the Lead resumed it
    /// `Limits.leadResumes` times. A quit is the user's own, like a Stop.
    /// `listIsLeads`: whether `queue_merge` takes what the queue left in the
    /// next Start's list (`NextList.isLeads`).
    static func leadEndNotice(
        repository: String, phase: Phase, isLeads: Bool, merged: [Int], left: [Int] = [], waiting: [Int] = [],
        listIsLeads: Bool = true, current: Int?, resumable: Train? = nil
    ) -> String? {
        guard isLeads else { return nil }
        let usersList = listIsLeads ? ""
            : " The Board's list is the user's now, so queue_merge would be refused: suggest yours to them in this conversation."
        switch phase {
        case .stopped(let reason) where reason.kind != .user && (reason.kind != .interrupted || reason.isWithheld):
            let once = reason.kind == .checksUnfinished ? "Now, or once they are done," : "Once that is over,"
            let resume: String? = resumable.map { train in
                guard train.resumes < Limits.leadResumes else {
                    return " its train stays open, resumed \(train.resumes) times already: tell the user, who presses Resume on the Board."
                }
                return " its train stays open. \(once) queue_merge its pull requests again with cadence train: that resumes it."
            }
            let next = switch reason.kind {
            case .interrupted: " What the user had allowed its next merge with doesn't count any more (merge_queue_status says what)."
                + (resumable == nil ? " queue_merge what is left: it asks them on a card." : " Its train stays open: tell the user, who presses "
                    + "Resume on the Board.")
            case .agentBusy: " Its agent stayed busy: queue it again only once that agent is back at its prompt."
            case .dependency where reason.isOnTakenBack: " It holds the commits of a pull request the user said no to: leave that one "
                + "out, and queue this one again once it doesn't hold them."
            case .dependency: " It holds another open pull request's commits: queue the two together, or it once that one landed."
            case .github: " GitHub didn't answer:" + (resume ?? " nothing to fix, merge_queue_status has the journal.")
            case .runner: " GitHub gave its jobs no runner and nothing failed:"
                + (resume ?? " queue_merge its pull requests again once runners are back.")
            case .checksUnfinished: " Its checks weren't done at the checks timeout and nothing failed:"
                + (resume ?? " queue_merge its pull requests again once runners are back.")
            default: " Read merge_queue_status, fix what stopped it, then queue_merge again."
            }
            let landed = merged.isEmpty ? "" : " " + merged.map { "#\($0)" }.joined(separator: ", ")
                + " landed: close their tasks with close_task."
            // A resumed train takes those that waited behind it along.
            let waited = waiting.isEmpty || resumable != nil ? "" : " " + waiting.map { "#\($0)" }.joined(separator: ", ")
                + " waited for the next train: queue \(waiting.count == 1 ? "it" : "them") again."
            return "The merge queue of \(repository) stopped" + (current.map { " on #\($0)" } ?? "")
                + " (\(reason.isWithheld ? "not allowed" : reason.kind.rawValue))." + next + landed + waited + (resumable == nil ? usersList : "")
        case .finished:
            let leftIt = left.isEmpty ? "" : " " + left.map { "#\($0)" }.joined(separator: ", ")
                + " left it, an agent still busy: queue it again once that agent is back at its prompt." + usersList
            return "The merge queue of \(repository) finished: \(merged.count) merged." + leftIt + " Close the merged tasks with close_task."
        default:
            return nil
        }
    }

    /// What the Lead hears when pull requests leave a train of its queue
    /// that goes on: its end may be trains away. Its own words only.
    static func leadLeftNotice(repository: String, left: [(number: Int, reason: StopReason)]) -> String? {
        guard !left.isEmpty else { return nil }
        let one = left.count == 1
        return "The merge queue of \(repository) goes on without "
            + left.map { "#\($0.number) (\($0.reason.kind.rawValue))" }.joined(separator: ", ")
            + ": merge_queue_status has why. Queue \(one ? "it" : "each") again with queue_merge, cadence train, once it can ride "
            + "(a conflict: its agent merged the base after the train landed; a red check: a fix is pushed; a busy agent: it is back "
            + "at its prompt): \(one ? "it rides" : "they ride") this queue's next train."
    }

    /// What the Lead hears of a forecast that leaves pull requests out. Its
    /// own words only: the journal has git's, with the files.
    static func leadForecastNotice(repository: String, left: [Int]) -> String? {
        guard !left.isEmpty else { return nil }
        let one = left.count == 1
        return "Forecast for \(repository): on the running train, git doesn’t merge "
            + left.map { "#\($0)" }.joined(separator: ", ") + " with the rest of the next one (merge_queue_status has the files). "
            + "Unless that changes, \(one ? "it leaves" : "they leave") the next train: once the running one has landed, "
            + "\(one ? "its agent merges" : "their agents merge") the base, then queue_merge \(one ? "it" : "them") again with cadence train."
    }

    private static func phaseDescription(_ status: SavedQueue.Status) -> String {
        switch status {
        case .running: "running"
        case .stopping: "stopping"
        case .stopped, .finished: "ended"
        }
    }

    private static func list(_ items: [String]) -> String {
        items.isEmpty ? "none" : items.joined(separator: ", ")
    }
}
