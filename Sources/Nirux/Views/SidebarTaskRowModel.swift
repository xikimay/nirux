import Foundation

/// What a task row says under its title (docs/design/spaces.md, Interface): the
/// one thing to know first. Amber only when the user is needed.
struct SidebarStatusLine: Hashable {
    enum Tone: Hashable {
        /// An agent waits on the user: amber.
        case needsYou
        /// An agent stopped, a check failed: red.
        case error
        /// What goes on: grey.
        case neutral
        /// Nothing goes on: the branch, dimmer, in the machine font.
        case branch
    }

    /// What a click on the line (or on its `linkText`) does; nil: the
    /// row's click. A pull request's line stays the row's: it's where one
    /// clicks to switch rows (the selected row has the links).
    enum Action: Hashable {
        /// The Mission question popover.
        case missionQuestion(columnIndex: Int)
        case pasteCloudAnswer(CloudAnswerLink)
        /// Nirux's card.
        case ask
    }

    let text: String
    let tone: Tone
    var action: Action?
    /// The end of `text` that is the link ("Paste it"); nil: all of it.
    var linkText: String?
    /// The end of `text` its tone doesn't colour: a failed pull request's number.
    var greyEnd: String?
    /// What the line can't hold, for its tooltip.
    var detail: String?

    /// The line without its link, where nothing can be pressed.
    var words: String {
        guard let linkText, text.hasSuffix(" · " + linkText) else { return text }
        return String(text.dropLast(" · ".count + linkText.count))
    }
}

/// A step of a task's line in the day plan (docs/design/plan.md).
struct SidebarPlanStep: Hashable {
    let title: String
    let isDone: Bool
    let isForUser: Bool
    /// Its line's id in the plan: the user checks a step of theirs by it.
    var id = ""
}

/// The sign before a row's title, in the state dots' column.
enum SidebarRowMark: Hashable, CaseIterable {
    case needsYou, error, working, asking, blocked, readyToMerge, merged, idle
    /// A finished turn the user hasn't looked at yet, its status line
    /// beside it: a grey check where the grey dot is.
    case finished
    /// The pull request's checks run: a ring that turns, then the check of
    /// `readyToMerge` or the red of `error`.
    case checksRunning
}

/// The state, status and trailing detail shared by task summaries.
struct SidebarRowSummary: Hashable {
    /// What the time at the end of the title line counts.
    enum Trailing: Hashable {
        /// Since the last activity: how long it has waited, or sat.
        case age(String)
        /// How long the working agent's turn has run.
        case turn(String)

        var text: String {
            switch self {
            case .age(let text), .turn(let text): return text
            }
        }
    }

    let mark: SidebarRowMark
    let status: SidebarStatusLine
    let trailing: Trailing?
    /// The column a click on the row brings up: the one that waits on the
    /// user, broke, or may be going in circles. Nil: the workspace's
    /// focused column.
    var focusColumn: Int?
    /// What the line says over a block that has the status whole: "Needs you · claude wants to run".
    var overBlock: String?
    /// The line is the task's current step in the day plan.
    var isPlanStep = false
    /// The line is a kept agent's wake (`WorkspaceInfo.wake`).
    var saysWake = false
    var saysOnlyBudget = false
    /// Nothing goes on, waits or came out of it: a row is its title alone.
    var isAtRest = false

    /// The status outside the rows (the command bar, the catch-up card): a step worked on says Working.
    var statusAlone: String { isPlanStep && mark == .working ? "Working · " + status.text : status.words }

    /// How many lines the sentence may take before "…": what stops a task,
    /// and an agent that may be going in circles, is read; the open row says
    /// it whole.
    func lineLimit(isOpen: Bool, needsChoice: Bool) -> Int {
        if isOpen { return 10 }
        let isRead = [.needsYou, .error, .blocked, .asking, .merged].contains(mark) || saysWake || focusColumn != nil || status.linkText != nil
        return isRead || needsChoice ? 3 : 1
    }

    /// The row's sentence. `status.text` stays what it says where no block follows (the catch-up card, a tooltip).
    var sentence: String { overBlock ?? status.text }
}

@MainActor
extension WorkspaceInfo {
    /// Needs you, then Nirux's card for its agent, then broken, then a Mission question the parent may still
    /// answer, then work (in the same grey, that the agent may be going in
    /// circles: it doesn't ask the user either), then a pull request's
    /// failure, then the user's step, then an agent to resume, then the
    /// blocker (grey: it doesn't ask the user), then a budget spent, then
    /// the checks an agent waits for, then messages it holds, then a finished turn, then the pull request, then
    /// the next step, then where the task stands, else the branch.
    var rowSummary: SidebarRowSummary { rowSummary(now: Date()) }

    func rowSummary(now: Date) -> SidebarRowSummary {
        let age = lastActivityAt.map { SidebarRowSummary.Trailing.age(SidebarView.cardAge(since: $0, now: now)) }
        func row(_ mark: SidebarRowMark, _ status: SidebarStatusLine) -> SidebarRowSummary {
            SidebarRowSummary(mark: mark, status: status, trailing: age)
        }
        func row(_ mark: SidebarRowMark, _ text: String, _ tone: SidebarStatusLine.Tone,
                 _ action: SidebarStatusLine.Action? = nil, linkText: String? = nil) -> SidebarRowSummary {
            row(mark, SidebarStatusLine(text: text, tone: tone, action: action, linkText: linkText))
        }
        func atRest(_ text: String, _ tone: SidebarStatusLine.Tone = .neutral) -> SidebarRowSummary {
            var summary = row(.idle, text, tone)
            summary.isAtRest = true
            return summary
        }

        if let waitingTask {
            if case .needsYou = waitingTask { return row(.needsYou, waitingTask.line, .needsYou) }
            return row(.blocked, waitingTask.line, .neutral)
        }
        if let cloud {
            if let answer = cloud.answer { return row(cloud.mark, cloud.text, cloud.tone, .pasteCloudAnswer(answer), linkText: cloud.detail) }
            return row(cloud.mark, SidebarStatusLine(text: cloud.text, tone: cloud.tone, detail: cloud.explanation))
        }
        let step = agentStep
        if case .needsYou(let waiting, let words, let isHandedOff)? = step {
            let problem = prInfo?.problem
            let concurrentWork = columns.contains {
                $0.index != waiting.index && $0.agentStatus == .working && $0.attention == nil && $0.missionQuestion?.isAnswered != false
            }
            let context = ["Needs you", concurrentWork && problem != nil ? "working" : nil, problem]
                .compactMap { $0 }.joined(separator: " · ")
            // A question handed to the user opens the reply popover.
            var summary = row(.needsYou, "\(context) · \(words)", .needsYou, isHandedOff ? .missionQuestion(columnIndex: waiting.index) : nil)
            if let approval = waiting.permissionApproval, !isHandedOff {
                summary.overBlock = "\(context) · \(askerName(waiting)) \(RequestChoices.permissionVerb(toolName: approval.toolName))"
            } else if isHandedOff || waiting.turnQuestion != nil || waiting.dialog != nil {
                summary.overBlock = problem == nil ? "Needs you · a question" : context
            }
            summary.focusColumn = waiting.index
            return summary
        }
        if let ask { return row(.needsYou, "Needs you · \(ask)", .needsYou, .ask) }
        // What a kept agent had asked before the relaunch, as a live question: opening it resumes its conversation.
        if isResident, let resting = columns.first(where: { $0.deferredAgent?.asked != nil }), let asked = resting.deferredAgent?.asked {
            var summary = row(.needsYou, "Needs you · \(asked)", .needsYou)
            summary.focusColumn = resting.index
            return summary
        }
        if case .broken(let broken, let sentence)? = step {
            let end: String? = if case .stoppedOnError(_, _, _, let resume)? = broken.stuck, handoff == nil || resume != .needsFix {
                (resume.status ?? broken.cutTurnHold).map { " · " + $0 }
            } else { nil }
            var summary = row(.error, SidebarStatusLine(text: sentence + (end ?? ""), tone: .error, greyEnd: end))
            summary.focusColumn = broken.index
            return summary
        }
        // The pull request's follow-up handed it over: the user's now.
        if case .stopped(let words)? = followUp, !columns.contains(where: { $0.agentStatus == .working }) {
            return row(.needsYou, "Needs you · \(words)", .needsYou)
        }
        // A child that asked ended its turn to wait (a Codex one blocks):
        // asking comes before work. An answer waiting to be typed comes
        // after: a Claude restarted since works through the user's prompt.
        if case .asking(let asking, let pending)? = step {
            let wait = pending.waitAge(now: now).map { " · " + $0 } ?? ""
            return row(.asking, "Asking \(pending.parentTitle)" + wait, .neutral, .missionQuestion(columnIndex: asking.index))
        }
        if case .working(let working)? = step {
            // The one that may be going in circles: its hint, its turn's
            // time, and a click on the row brings it up.
            let circling = circlingColumn
            let quiet = working.lazy.compactMap(\.quietFor).first.map { "Working · no word for \($0)" }
            let activity = circling?.circling?.statusText ?? quiet
            let wentOn = working.lazy.compactMap(\.wentOn).first.map { "Working · " + $0 }
            let waiting = wordsWait ? "Working · your message waits" : nil
            let problem = prInfo?.problem
            let step = problem == nil && activity == nil && waiting == nil && wentOn == nil
                ? currentPlanStep.flatMap { $0.isForUser ? nil : $0.title } : nil
            // Its place among the plan's steps, else the pull request it works on.
            let place = planSteps.count > 1 ? planSteps.firstIndex { !$0.isDone } : nil
            let rank = place.map { " · \($0 + 1)/\(planSteps.count)" } ?? ""
            let onStep: String? = step.map { $0 + rank }
            let onPullRequest: String? = prInfo.flatMap { $0.state == .open ? "Working" + $0.sentenceEnd : nil }
            let said = columns.contains(where: \.isInSquad) ? statusLine : nil
            let words = problem.map { "Working · " + $0 } ?? activity ?? waiting ?? wentOn ?? onStep ?? said ?? onPullRequest ?? "Working"
            return SidebarRowSummary(
                mark: .working,
                status: SidebarStatusLine(text: words, tone: .neutral, detail: circling?.circling?.detail ?? followUp?.roundText),
                trailing: (circling.map { [$0] } ?? working).compactMap(\.elapsedDisplay).first.map { .turn($0) } ?? age,
                focusColumn: circling?.index,
                isPlanStep: step != nil
            )
        }
        if let prInfo, let problem = prInfo.problem, awaitedChecks != .checks(pullRequest: prInfo.number) || !ChecksAsk.mayRunAgain(prInfo) {
            let flaky = prInfo.mergeable != "CONFLICTING" && ciFlakyReason != nil ? " · likely flaky" : ""
            let end = prInfo.sentenceEnd + flaky
            return row(.error, SidebarStatusLine(text: problem.capitalizedFirst + end, tone: .error, greyEnd: end))
        }
        if case .answered(let answered)? = step {
            return row(.asking, SidebarWorkspaceCardRenderer.answeredText(answered), .neutral)
        }
        // A step for the user stops the agent, until its pull request merged or closed.
        if let current = currentPlanStep, current.isForUser, prInfo.map({ $0.state == .open }) ?? true {
            var summary = row(.needsYou, "Needs you · \(current.title)", .needsYou)
            summary.isPlanStep = true
            return summary
        }
        let pullRequest = prInfo.flatMap(pullRequestLine)
        // A restored agent that hasn't resumed. Opening the row resumes it,
        // so a pull request says more, unless its Resume asks something
        // first. A kept agent still at rest (it asked the user, its cut turn
        // waits, or it can't start here) shows as it did.
        if let agent = columns.lazy.compactMap(\.deferredAgent).first(where: { $0.choosesMode || (!isResident && pullRequest == nil) }) {
            return row(.idle, agent.choosesMode ? "Paused · " + agent.modeQuestion : wordsWait ? "Paused · your message waits" : "Paused", .neutral)
        }
        if let blocker = blockerText {
            return row(.blocked, "Blocked · \(blocker)", .neutral)
        }
        // It stops there until the user chooses; the icon says the rest: where its pull request stands, a turn unread.
        if usage?.isOverBudget == true, talk?.consent == nil, wake == nil {
            let isUnread = columns.contains { $0.attention == .finished }
            let mark = pullRequest.flatMap { $0.mark == .idle ? nil : $0.mark } ?? (isUnread ? .finished : .blocked)
            var summary = row(mark, mark == .merged ? "Merged · over budget" : "Over budget", .neutral)
            summary.saysOnlyBudget = mark != .merged
            return summary
        }
        let wakeNeedsYou = switch wake?.state { case .failed?, .held?: true; default: false }
        if let awaitedChecks, talk?.consent == nil, !wakeNeedsYou {
            return row(.checksRunning, awaitedChecks.rowText, .neutral)
        }
        if let pullRequest, [.readyToMerge, .checksRunning].contains(pullRequest.mark) { return row(pullRequest.mark, pullRequest.status) }
        // Its question to another agent waits on the user, or on that agent;
        // a wake of its own that needs the user says so first.
        if let talk, talk.consent != nil || !wakeNeedsYou {
            var summary = talk.consent == nil ? row(.idle, talk.line, .neutral) : row(.needsYou, talk.line, .needsYou)
            summary.saysWake = true
            return summary
        }
        // A kept agent at rest says its next wake, not its finished turn: it falls asleep on it.
        if let wake {
            var summary = switch wake.state {
            case .failed: row(.error, wake.line, .error)
            // A train ends by itself; only the user lets the other holds go.
            case .held(.mergeTrain): row(.idle, wake.line, .neutral)
            case .held: row(.needsYou, wake.line, .needsYou)
            case .next, .waking, .closed, .blocked: row(.idle, wake.line, .neutral)
            }
            summary.saysWake = true
            return summary
        }
        let saysMerged = !isResident && pullRequest?.mark == .merged
        if !saysMerged, let waiting = columns.lazy.compactMap(\.waitingMessages).first { return row(.blocked, waiting.line, .neutral) }
        if columns.contains(where: { $0.attention == .finished }) {
            if let turnStatusLine { return row(.finished, "Done · " + turnStatusLine, .neutral) }
            return row(.idle, "Done", .neutral)
        }
        // Its work over, what it still holds.
        if let workLeft { return row(.idle, workLeft, .neutral) }
        // A kept agent goes on after its pull request merged.
        if let pullRequest, saysMerged || pullRequest.mark != .merged { return row(pullRequest.mark, pullRequest.status) }
        // At rest with no wake noted, it never wakes by itself.
        if isResident { return row(.idle, Self.noWakeLine, .neutral) }
        if let current = currentPlanStep {
            var summary = atRest(Self.nextStepLine(current.title))
            summary.isPlanStep = true
            return summary
        }
        if let next = nextStepText { return atRest(Self.nextStepLine(next)) }
        if let statusLine { return atRest(statusLine) }
        let place = gitBranch ?? columns.first(where: \.isFocused)?.abbreviatedCwd ?? columns.first?.abbreviatedCwd
        return place.map { atRest($0, .branch) } ?? atRest("No activity yet")
    }

    /// Where a click on the row goes, on another workspace: the column that
    /// waits on the user, broke or holds messages. Nil: its focused one.
    var clickedColumn: Int? {
        rowSummary.focusColumn ?? columns.first { $0.waitingMessages != nil }?.index
    }

    static let noWakeLine = "No wake noted"

    /// What its agents do, the most pressing first: the agents' steps of
    /// `rowSummary`'s ladder, which the Board as stages reads too
    /// (`BoardStages.TaskReading`). Nil when no agent waits, stopped, asks
    /// or works, and no answer waits to be typed.
    enum AgentStep {
        /// A column waits on the user: the row's words after "Needs you · ";
        /// a Mission question come to the user is its own question, which a
        /// click answers.
        case needsYou(ColumnInfo, words: String, isHandedOff: Bool)
        /// A column stopped: "Stopped · API error".
        case broken(ColumnInfo, sentence: String)
        /// A column asked the agent that started it, which hasn't answered.
        case asking(ColumnInfo, SidebarMissionQuestion)
        case working([ColumnInfo])
        /// An answer to a column's question waits to be typed: no agent
        /// waits or works meanwhile.
        case answered(SidebarMissionQuestion)
    }

    var agentStep: AgentStep? { agentStep(in: columns, includingWait: { _ in true }) }

    func agentStep(in columns: [ColumnInfo], includingWait: (ColumnInfo) -> Bool) -> AgentStep? {
        if let waiting = columns.first(where: { $0.attention == .waiting && includingWait($0) }) {
            if let question = waiting.missionQuestion, question.handOff != nil, !question.isAnswered {
                return .needsYou(waiting, words: question.needsYouDetail, isHandedOff: true)
            }
            return .needsYou(waiting, words: Self.needsYouDetail(waiting), isHandedOff: false)
        }
        if let broken = columns.first(where: { $0.attention == .error }), let sentence = broken.attentionSummary?.sentence {
            return .broken(broken, sentence: sentence)
        }
        let question = Self.questionColumn(in: columns)
        if let asking = question, let pending = asking.missionQuestion, !pending.isAnswered {
            return .asking(asking, pending)
        }
        let working = columns.filter { $0.agentStatus == .working }
        if !working.isEmpty { return .working(working) }
        return question?.missionQuestion.map(AgentStep.answered)
    }

    /// The working column that may be going in circles, if any.
    var circlingColumn: ColumnInfo? {
        columns.first { $0.agentStatus == .working && $0.circling != nil }
    }

    /// The next step on the status line: "Next · write the import side".
    static func nextStepLine(_ text: String) -> String {
        "Next · \(text)"
    }

    /// The column whose Mission question the status line shows: one still
    /// unanswered first, none the user put aside.
    static func questionColumn(in columns: [ColumnInfo]) -> ColumnInfo? {
        let shown = columns.filter { $0.missionQuestion?.isDismissed == false }
        return shown.first { $0.missionQuestion?.isAnswered == false } ?? shown.first
    }

    /// The command to allow, the question, else what the agent waits on.
    private static func needsYouDetail(_ column: ColumnInfo) -> String {
        if let approval = column.permissionApproval, approval.toolName != "ExitPlanMode",
           let text = AgentText.clean(approval.text, maxLength: 300) {
            return text
        }
        if let stuck = column.stuck, case .waitsOnStartup = stuck { return stuck.headline }
        let label = column.attentionLabel
        if let detail = column.attentionSummary?.detail, !detail.isEmpty, label != "plan" { return detail }
        switch label {
        case "question": return "a question"
        case "plan": return "plan approval"
        case "permission": return "permission"
        default: return "a reply"
        }
    }

    /// An open or merged pull request's line; nil for a closed one. "Ready
    /// to merge": checks passed, no conflict (GitHub's "UNKNOWN" while it
    /// recomputes after a push doesn't count, or the line would flicker), no
    /// review asked for or asking for changes, and no feedback waiting to
    /// be dealt with.
    private func pullRequestLine(_ pullRequest: PRInfo) -> (mark: SidebarRowMark, status: SidebarStatusLine)? {
        func line(_ mark: SidebarRowMark, _ words: String) -> (SidebarRowMark, SidebarStatusLine) {
            (mark, SidebarStatusLine(text: words + pullRequest.sentenceEnd, tone: .neutral))
        }
        switch pullRequest.state {
        case .merged:
            let words = ["Merged" + pullRequest.sentenceEnd, shipping?.words].compactMap(\.self).joined(separator: " · ")
            return (.merged, SidebarStatusLine(text: mergedCleanup == .inProgress ? "Merged · cleaning up…" : words, tone: .neutral))
        case .open:
            if pullRequest.ciStatus == "PENDING" { return line(.checksRunning, "Checks running") }
            if pullRequest.isDraft { return line(.idle, "Draft") }
            guard pullRequest.ciStatus == "SUCCESS" else { return line(.idle, "Open") }
            let offersTrains = currentBoardProgress?.offersTrains == true
            let boardAllowsMerge = currentBoardProgress.map {
                $0.mergeStep == .ready || ($0.readyApartFromLocalReviews && pullRequest.mergeStateIsReady(offersTrains: offersTrains))
            } ?? true
            if boardAllowsMerge, pullRequest.isReadyToMerge(hasFeedback: prFeedback != nil, offersTrains: offersTrains) {
                return line(.readyToMerge, "Ready to merge")
            }
            if let review = pullRequest.reviewRequest(hasFeedback: prFeedback != nil) { return line(.idle, review.text) }
            if pullRequest.mergeStateStatus == "BLOCKED" { return line(.idle, "Merge blocked by GitHub") }
            return line(.idle, pullRequest.autoMerges ? "Auto-merge enabled" : "Checks passed")
        default:
            return nil
        }
    }
}

extension PRInfo {
    /// Which pull request, after what a sentence says of it.
    var sentenceEnd: String { " · #\(number)" }

    var problem: String? {
        guard state == .open else { return nil }
        if mergeable == "CONFLICTING" { return "conflict" }
        return ciStatus == "FAILURE" ? "checks failed" : nil
    }

    func reviewRequest(hasFeedback: Bool) -> BoardStages.ReviewRequest? {
        guard state == .open else { return nil }
        if reviewDecision == "CHANGES_REQUESTED" { return .changesRequested }
        if hasFeedback { return .feedback }
        return reviewDecision == "REVIEW_REQUIRED" ? .reviewRequired : nil
    }

    var checksPage: String { "\(url)/checks" }

    /// What a sentence that says "Checks failed" opens.
    var failedCheckPage: String? {
        state == .open && mergeable != "CONFLICTING" && ciStatus == "FAILURE" ? failedCheckUrl ?? checksPage : nil
    }

    var requiresReview: Bool { reviewRequest(hasFeedback: false) != nil }

    /// GitHub can merge it as it is, or, where the queue offers trains,
    /// once the base is merged into it: the train does that.
    func mergeStateIsReady(offersTrains: Bool) -> Bool {
        mergeStateStatus == "CLEAN" || (offersTrains && mergeStateStatus == "BEHIND")
    }

    func blocksMerge(hasFeedback: Bool, offersTrains: Bool) -> Bool {
        isDraft || ["FAILURE", "PENDING"].contains(ciStatus) || mergeable == "CONFLICTING" || requiresReview || hasFeedback
            || autoMerges || (mergeStateStatus != nil && !mergeStateIsReady(offersTrains: offersTrains))
    }

    func isReadyToMerge(hasFeedback: Bool, offersTrains: Bool) -> Bool {
        state == .open && ciStatus == "SUCCESS" && !blocksMerge(hasFeedback: hasFeedback, offersTrains: offersTrains)
    }
}

struct SidebarBoardProgress: Hashable {
    let station: BoardStages.Station
    var number: Int?
    var mergeStep: SidebarTaskStep?
    var readyApartFromLocalReviews = false
    var offersTrains = false
}

enum SidebarTaskStep {
    case ready, merged
}
