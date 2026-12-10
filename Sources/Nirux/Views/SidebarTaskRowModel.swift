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
        /// "Clean up" a merged pull request's worktree.
        case cleanUp
        /// "Resume" a restored agent here, without switching rows.
        case resume(columnIndex: Int, columnID: UUID)
        /// "See changes": the task's whole diff in the editor.
        case seeChanges
        case pasteCloudAnswer(CloudAnswerLink)
    }

    let text: String
    let tone: Tone
    var action: Action?
    /// The end of `text` that is the link ("Clean up"); nil: all of it.
    var linkText: String?
    /// What the line can't hold, for its tooltip.
    var detail: String?

    /// The line without its link ("Done", not "Done · See changes"), where
    /// nothing can be pressed.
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
        /// The pull request a "Ready to merge" or "Merged" line doesn't name.
        case pullRequest(Int)

        var text: String {
            switch self {
            case .age(let text), .turn(let text): return text
            case .pullRequest(let number): return "#\(number)"
            }
        }
    }

    /// A block under the row that has the status whole, over what answers
    /// it: the line itself then stays short.
    enum Block: Hashable {
        /// Allow / Deny, the command in its box: the line keeps to one
        /// line.
        case request
        /// A turn's question over its buttons, a dialog's over its
        /// options: the line says "Needs you · a question".
        case question(String)
    }

    let mark: SidebarRowMark
    let status: SidebarStatusLine
    let trailing: Trailing?
    /// The column a click on the row brings up: the one that waits on the
    /// user, broke, or may be going in circles. Nil: the workspace's
    /// focused column.
    var focusColumn: Int?
    /// The block that says the status whole, if one does.
    var saidBelow: Block?
    /// The line is the task's current step in the day plan: an unselected row draws its steps' bar before it.
    var isPlanStep = false
    /// The line is a kept agent's wake (`WorkspaceInfo.wake`).
    var saysWake = false

    /// The status where no bar shows (the command bar, the catch-up card): a step worked on says Working.
    var statusAlone: String { isPlanStep && mark == .working ? "Working · " + status.text : status.words }

    /// What the status line prints: the status, or less under a block that
    /// has it whole. `status.text` stays what the row says where no block
    /// follows (the catch-up card, a tooltip).
    var lineText: String {
        if case .question(let text) = saidBelow { return text }
        return status.text
    }

    /// How many lines the status may take before "…". What stops a task
    /// is read whole (four lines): it waits on the user, something broke,
    /// a blocker; and so is the selected row's line. Any other row gets
    /// two. A branch, a line that ends on a link ("Merged · Clean up") and
    /// a line its block repeats keep to one.
    func statusLineLimit(isSelected: Bool) -> Int {
        if case .pasteCloudAnswer = status.action { return 4 }
        if status.tone == .branch || status.linkText != nil || saidBelow != nil { return 1 }
        return isSelected || [.needsYou, .error, .blocked].contains(mark) ? 4 : 2
    }
}

@MainActor
extension WorkspaceInfo {
    /// Needs you, then broken, then a Mission question the parent may still
    /// answer, then work (in the same grey, that the agent may be going in
    /// circles: it doesn't ask the user either), then an agent to resume,
    /// then the blocker (grey: it doesn't ask the user), then a finished
    /// turn, then the pull request, then the next step, then where the
    /// task stands, else the branch.
    var rowSummary: SidebarRowSummary { rowSummary(includesNextStep: true) }

    func rowSummary(includesNextStep: Bool, now: Date = Date()) -> SidebarRowSummary {
        let age = lastActivityAt.map { SidebarRowSummary.Trailing.age(SidebarView.cardAge(since: $0, now: now)) }
        func row(_ mark: SidebarRowMark, _ text: String, _ tone: SidebarStatusLine.Tone,
                 _ action: SidebarStatusLine.Action? = nil, linkText: String? = nil,
                 trailing: SidebarRowSummary.Trailing? = nil) -> SidebarRowSummary {
            SidebarRowSummary(
                mark: mark, status: SidebarStatusLine(text: text, tone: tone, action: action, linkText: linkText), trailing: trailing ?? age
            )
        }

        if let waitingTask {
            if case .needsYou = waitingTask { return row(.needsYou, waitingTask.line, .needsYou) }
            return row(.blocked, waitingTask.line, .neutral)
        }
        if let cloud {
            if let answer = cloud.answer { return row(cloud.mark, cloud.text, cloud.tone, .pasteCloudAnswer(answer), linkText: cloud.detail) }
            return SidebarRowSummary(
                mark: cloud.mark, status: SidebarStatusLine(text: cloud.text, tone: cloud.tone, detail: cloud.explanation), trailing: age
            )
        }
        let step = agentStep
        if case .needsYou(let waiting, let words, let isHandedOff)? = step {
            let problem = prInfo?.problem
            let concurrentWork = columns.contains {
                $0.index != waiting.index && $0.agentStatus == .working && $0.attention == nil && $0.missionQuestion?.isAnswered != false
            }
            let context = ["Needs you", concurrentWork && problem != nil ? "working" : nil, problem]
                .compactMap { $0 }.joined(separator: " · ")
            var summary: SidebarRowSummary
            if isHandedOff {
                // The question itself: a click on it opens the reply popover.
                summary = row(.needsYou, "\(context) · \(words)", .needsYou, .missionQuestion(columnIndex: waiting.index))
            } else {
                summary = row(.needsYou, "\(context) · \(words)", .needsYou)
                // Its block has it whole: the command in its box, the
                // question over its buttons.
                if waiting.permissionApproval != nil {
                    summary.saidBelow = .request
                } else if waiting.turnQuestion != nil || waiting.dialog != nil {
                    summary.saidBelow = .question(problem == nil ? "Needs you · a question" : context)
                }
            }
            summary.focusColumn = waiting.index
            return summary
        }
        // What a kept agent had asked before the relaunch, as a live question: opening it resumes its conversation.
        if isResident, let resting = columns.first(where: { $0.deferredAgent?.asked != nil }), let asked = resting.deferredAgent?.asked {
            var summary = row(.needsYou, "Needs you · \(asked)", .needsYou)
            summary.focusColumn = resting.index
            return summary
        }
        if case .broken(let broken, let sentence)? = step {
            var summary = row(.error, sentence, .error)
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
            let activity = circling?.circling?.statusText ?? quiet ?? followUp?.roundText
            let problem = prInfo?.problem
            let step = problem == nil && activity == nil ? currentPlanStep.flatMap { $0.isForUser ? nil : $0.title } : nil
            let words = problem.map { "Working · " + $0 } ?? activity ?? step ?? "Working"
            let detail = circling?.circling?.detail ?? (problem == nil ? nil : followUp?.roundText)
            return SidebarRowSummary(
                mark: .working,
                status: SidebarStatusLine(text: words, tone: .neutral, detail: detail),
                trailing: (circling.map { [$0] } ?? working).compactMap(\.elapsedDisplay).first.map { .turn($0) } ?? age,
                focusColumn: circling?.index,
                isPlanStep: step != nil
            )
        }
        if let prInfo, let problem = prInfo.problem {
            let flaky = prInfo.mergeable != "CONFLICTING" && ciFlakyReason != nil ? " · likely flaky" : ""
            return row(.error, "#\(prInfo.number) · \(problem)" + flaky, .error)
        }
        if case .answered(let answered)? = step {
            return row(.asking, SidebarWorkspaceCardRenderer.answeredText(answered), .neutral)
        }
        // A restored agent that hasn't resumed: selecting the row resumes it
        // too. A kept agent still at rest (it asked the user, its cut turn waits, or it can't start here) shows as it did.
        if let paused = columns.first(where: { $0.deferredAgent.map { !isResident || $0.choosesMode } == true }),
           let agent = paused.deferredAgent {
            return SidebarRowSummary(
                mark: .idle,
                status: SidebarStatusLine(
                    text: "Paused · Resume", tone: .neutral,
                    action: .resume(columnIndex: paused.index, columnID: agent.columnID), linkText: "Resume"
                ),
                trailing: age
            )
        }
        // A step for the user stops the agent, until its pull request merged or closed.
        if let current = currentPlanStep, current.isForUser, prInfo.map({ $0.state == .open }) ?? true {
            var summary = row(.needsYou, "Needs you · \(current.title)", .needsYou)
            summary.isPlanStep = true
            return summary
        }
        if let blocker = blockerText {
            return row(.blocked, "Blocked · \(blocker)", .neutral)
        }
        let pullRequest = prInfo.flatMap { pullRequestRow($0, age: age) }
        if let pullRequest, [.readyToMerge, .checksRunning].contains(pullRequest.mark) { return pullRequest }
        // Its question to another agent waits on the user, or on that agent;
        // a wake of its own that needs the user says so first.
        let wakeNeedsYou = switch wake?.state { case .failed?, .held?: true; default: false }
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
            case .next, .waking, .waitsForClaude, .blocked: row(.idle, wake.line, .neutral)
            }
            summary.saysWake = true
            return summary
        }
        if columns.contains(where: { $0.attention == .finished }) {
            if let turnStatusLine { return row(.finished, turnStatusLine, .neutral) }
            guard gitBranch != nil else { return row(.idle, "Done", .neutral) }
            return row(.idle, "Done · See changes", .neutral, .seeChanges, linkText: "See changes")
        }
        // Its work over, what it still holds.
        if let workLeft { return row(.idle, workLeft, .neutral) }
        // A kept agent goes on after its pull request merged.
        if let pullRequest, !(isResident && pullRequest.mark == .merged) { return pullRequest }
        // At rest with no wake noted, it never wakes by itself.
        if isResident { return row(.idle, Self.noWakeLine, .neutral) }
        // The plan's step says itself on every row; the Lead's next step only where asked.
        if let current = currentPlanStep {
            var summary = row(.idle, Self.nextStepLine(current.title), .neutral)
            summary.isPlanStep = true
            return summary
        }
        if includesNextStep, let next = nextStepText {
            return row(.idle, Self.nextStepLine(next), .neutral)
        }
        if let statusLine {
            return row(.idle, statusLine, .neutral)
        }
        let place = gitBranch ?? columns.first(where: \.isFocused)?.abbreviatedCwd ?? columns.first?.abbreviatedCwd
        return row(.idle, place ?? "No activity yet", place == nil ? .neutral : .branch)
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
        /// A column stopped: "Stopped on an API error".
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
        if let broken = columns.first(where: { $0.attention == .error }), let headline = broken.attentionSummary?.headline {
            return .broken(broken, sentence: Self.sentence(headline))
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
    /// unanswered first.
    static func questionColumn(in columns: [ColumnInfo]) -> ColumnInfo? {
        columns.first { $0.missionQuestion.map { !$0.isAnswered } ?? false } ?? columns.first { $0.missionQuestion != nil }
    }

    /// The command to allow, the question, else what the agent waits on.
    private static func needsYouDetail(_ column: ColumnInfo) -> String {
        if let approval = column.permissionApproval, approval.toolName != "ExitPlanMode",
           let text = AgentText.clean(approval.text, maxLength: 300) {
            return text
        }
        let label = column.attentionLabel
        if let detail = column.attentionSummary?.detail, !detail.isEmpty, label != "plan" { return detail }
        switch label {
        case "question": return "a question"
        case "plan": return "plan approval"
        case "permission": return "permission"
        default: return "a reply"
        }
    }

    /// "stopped on an API error" → "Stopped on an API error".
    private static func sentence(_ text: String) -> String {
        text.prefix(1).uppercased() + text.dropFirst()
    }

    /// An open or merged pull request's line; nil for a closed one. "Ready
    /// to merge": checks passed, no conflict (GitHub's "UNKNOWN" while it
    /// recomputes after a push doesn't count, or the line would flicker), no
    /// review asked for or asking for changes, and no feedback waiting to
    /// be dealt with.
    private func pullRequestRow(_ pullRequest: PRInfo, age: SidebarRowSummary.Trailing?) -> SidebarRowSummary? {
        let number = SidebarRowSummary.Trailing.pullRequest(pullRequest.number)
        func row(_ mark: SidebarRowMark, _ text: String, _ action: SidebarStatusLine.Action?,
                 trailing: SidebarRowSummary.Trailing?, linkText: String? = nil) -> SidebarRowSummary {
            SidebarRowSummary(
                mark: mark, status: SidebarStatusLine(text: text, tone: .neutral, action: action, linkText: linkText),
                trailing: trailing
            )
        }
        switch pullRequest.state {
        case .merged:
            let merged = ["Merged", shipping?.words].compactMap { $0 }.joined(separator: " · ")
            switch mergedCleanup {
            case .available?: return row(.merged, "\(merged) · Clean up", .cleanUp, trailing: number, linkText: "Clean up")
            case .inProgress?: return row(.merged, "Merged · cleaning up…", nil, trailing: number)
            case nil: return row(.merged, merged, nil, trailing: number)
            }
        case .open:
            if pullRequest.ciStatus == "PENDING" { return row(.checksRunning, "#\(pullRequest.number) · checks running", nil, trailing: age) }
            if pullRequest.isDraft { return row(.idle, "#\(pullRequest.number) · draft", nil, trailing: age) }
            switch pullRequest.ciStatus {
            case "SUCCESS"?:
                let offersTrains = currentBoardProgress?.offersTrains == true
                let boardAllowsMerge = currentBoardProgress.map {
                    $0.mergeStep == .ready || ($0.readyApartFromLocalReviews && pullRequest.mergeStateIsReady(offersTrains: offersTrains))
                } ?? true
                guard boardAllowsMerge, pullRequest.isReadyToMerge(hasFeedback: prFeedback != nil, offersTrains: offersTrains) else {
                    let reason: String
                    if let review = pullRequest.reviewRequest(hasFeedback: prFeedback != nil) { reason = review.text.lowercased() }
                    else if pullRequest.mergeStateStatus == "BLOCKED" { reason = "merge blocked by GitHub" }
                    else if pullRequest.autoMerges { reason = "auto-merge enabled" }
                    else { reason = "checks passed" }
                    return row(.idle, "#\(pullRequest.number) · " + reason, nil, trailing: age)
                }
                return row(.readyToMerge, "Ready to merge", nil, trailing: number)
            default:
                return row(.idle, "#\(pullRequest.number) · open", nil, trailing: age)
            }
        default:
            return nil
        }
    }
}

extension PRInfo {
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

enum SidebarTaskStep: String {
    case plan = "Plan", code = "Code", review = "Review", checks = "Checks", ready = "Ready", merged = "Merged"

    @MainActor init(_ workspace: WorkspaceInfo) {
        let pr = workspace.prInfo
        let board = workspace.currentBoardProgress
        let working = workspace.columns.filter { $0.agentStatus == .working }
        let planning = working.isEmpty
            ? workspace.columns.first { $0.index == workspace.focusedColumn }?.isPlanning == true
            : working.allSatisfy(\.isPlanning)
        let coding: Self = planning ? .plan : .code
        if pr?.state == .merged {
            self = .merged
            return
        }
        switch board?.station {
        case .code: self = coding
        case .reviews: self = .review
        case .checks: self = .checks
        case .merge:
            if let mergeStep = board?.mergeStep { self = mergeStep }
            else if pr?.isDraft == true { self = coding }
            else if pr?.requiresReview == true || workspace.prFeedback != nil { self = .review }
            else { self = .checks }
        case nil:
            if let pr, pr.state == .open {
                if pr.isReadyToMerge(hasFeedback: workspace.prFeedback != nil, offersTrains: false) { self = .ready }
                else if pr.isDraft { self = coding }
                else if ["PENDING", "FAILURE"].contains(pr.ciStatus) { self = .checks }
                else { self = .review }
            } else {
                self = workspace.phase == .review || workspace.reviewBadges?.counted.isEmpty == false ? .review : coding
            }
        }
    }
}
