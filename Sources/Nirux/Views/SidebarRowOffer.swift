import Foundation

/// What a press on a row's button does, or on its line in a menu. What it
/// holds tells the press apart from a later one at the same place: another
/// failure, another silence.
enum SidebarRowAction: Hashable {
    /// Types `continue` after an API error.
    case resumeTurn(columnIndex: Int, failedAt: TimeInterval)
    /// Presses Esc in a silent agent's terminal.
    case interrupt(columnIndex: Int, since: TimeInterval)
    case startAgain(columnIndex: Int)
    case showStartup(columnIndex: Int)
    /// Types one waiting Mission message.
    case typeNow(columnIndex: Int, since: TimeInterval)
    /// Starts a restored agent in its terminal.
    case resumeAgent(columnIndex: Int, columnID: UUID)
    case context(columnIndex: Int, lastResponseAt: TimeInterval, ContextOffer.Choice)
    case budget(BudgetChoice)
    case handoff(SidebarHandoffOffer.Step, to: CodingAgent)
    /// Resume Here, Retry, Recheck…: `SidebarCloudLine.action`.
    case cloud(String)
    case wake
    case recoverLead(LeadLaunchIssue)
    case reviewProposals
    case undoKept(brick: String)
    case undoMerge(answer: String)
    case undoSetup(change: String)
    case always(MergeRight)
    case cleanUp
    case seeCheck(url: String)
    case seeChanges

    /// The row's "⋯" menu has an item of its own for it.
    var hasMenuItem: Bool {
        switch self {
        case .wake, .recoverLead, .cleanUp: true
        default: false
        }
    }
}

/// Something a row offers: what can be pressed, and why.
struct SidebarRowOffer: Hashable {
    struct Choice: Hashable {
        let action: SidebarRowAction
        let title: String
        let toolTip: String
        /// Under its title in a menu.
        var detail: String?
    }

    /// Empty: the row only says the reason.
    var choices: [Choice] = []
    /// Something stays stopped until the user chooses, or was just done in their name.
    var isNeeded = true
    /// Follows the sentence, unless the sentence says it.
    var reason: String?
    /// Over its choices in a menu, where the reason alone says less.
    var heading: String?
    /// The reason at length, in the sentence's tooltip.
    var explanation: String?

    /// For the row's "⋯" menu, beside the items it always has.
    var withoutMenuItems: Self {
        var rest = self
        rest.choices.removeAll(where: \.action.hasMenuItem)
        return rest
    }
}

@MainActor
extension WorkspaceInfo {
    /// What the row offers, what is needed first. It has one place, at the
    /// right of the sentence (`SidebarCardLayout.Corner`); the row's menu
    /// has all of it.
    func offers(now: Date) -> [SidebarRowOffer] {
        typealias Choice = SidebarRowOffer.Choice
        var offers: [SidebarRowOffer] = []
        func heading(_ column: ColumnInfo, _ reason: String?) -> String? {
            columns.count > 1 ? reason.map { "\(askerName(column)) · \($0)" } : nil
        }
        if let cloud, let action = cloud.action {
            offers.append(SidebarRowOffer(choices: [Choice(action: .cloud(action), title: action, toolTip: cloud.explanation ?? "On \(cloud.place)")]))
        }
        for column in columns {
            if let stuck = column.stuck, let choice = Self.choice(for: stuck, columnIndex: column.index) {
                offers.append(SidebarRowOffer(choices: [choice], reason: stuck.reason, heading: heading(column, stuck.reason)))
            }
            if let waiting = column.waitingMessages {
                let typeNow = Choice(
                    action: .typeNow(columnIndex: column.index, since: waiting.since), title: "Type it now", toolTip: SidebarWaitingMessages.typeNowAdvice
                )
                offers.append(SidebarRowOffer(
                    choices: waiting.offersTypeNow ? [typeNow] : [], reason: waiting.line, heading: heading(column, waiting.line), explanation: waiting.tooltip
                ))
            }
        }
        // Showing its column resumes it, unless its Resume asks something first.
        let paused = columns.compactMap { column in column.deferredAgent.map { (column: column, agent: $0) } }
            .filter { $0.agent.choosesMode || $0.agent.goesOn || !isResident }
        let resume = SidebarRowOffer(
            choices: paused.map { column, agent in Choice(
                action: .resumeAgent(columnIndex: column.index, columnID: agent.columnID),
                title: paused.count > 1 ? "Resume \(askerName(column))" : "Resume", toolTip: agent.tooltip
            ) },
            isNeeded: paused.contains(where: \.agent.choosesMode), reason: paused.first(where: \.agent.choosesMode)?.agent.modeQuestion
        )
        if resume.isNeeded { offers.append(resume) }
        if let usage, let budget = usage.budget, !budgetChoices.isEmpty {
            offers.append(SidebarRowOffer(
                choices: budgetChoices.map { Choice(action: .budget($0), title: $0.title, toolTip: $0.accessibilityLabel, detail: $0.detail) },
                reason: "over budget",
                heading: "\(UsageText.tokens(usage.weekTokens)) used in 7 days · \(UsageText.tokens(budget)) limit",
                explanation: "Its pull request’s follow-ups wait. The limit is in Space Settings › Defaults."
            ))
        }
        if let handoff {
            offers.append(SidebarRowOffer(
                choices: [Choice(action: .handoff(handoff.step, to: handoff.handoff.to), title: handoff.button, toolTip: handoff.toolTip)],
                reason: handoff.caption(now: now.timeIntervalSince1970, calendar: .current)
            ))
        }
        if let wake, let offer = SidebarWakeOffer(wake.state) {
            offers.append(SidebarRowOffer(choices: [Choice(action: .wake, title: offer.button, toolTip: offer.toolTip)], reason: wake.line))
        }
        // Over what the Lead's row can say for days.
        if isLead, let issue = leadLaunchIssue, issue != .olderOptions { offers.append(Self.recovery(from: issue)) }
        for receipt in mergeReceipts {
            offers.append(SidebarRowOffer(
                choices: [Choice(action: .undoMerge(answer: receipt.id), title: "Undo", toolTip: receipt.undoToolTip)],
                isNeeded: !offers.contains(where: \.isNeeded), reason: receipt.line, explanation: receipt.explanation
            ))
        }
        if isLead { offers += leadOffers }
        if mergedCleanup == .inProgress { offers.append(SidebarRowOffer(reason: "cleaning up…")) }
        if let kept {
            // What waits for the user keeps the corner.
            offers.append(SidebarRowOffer(
                choices: [Choice(action: .undoKept(brick: kept.id), title: "Undo", toolTip: "Take “\(kept.title)” out of Knowledge: no agent gets it")],
                isNeeded: !offers.contains(where: \.isNeeded), reason: kept.line, explanation: kept.sentence
            ))
        }
        if let setupChange {
            offers.append(SidebarRowOffer(
                choices: [Choice(action: .undoSetup(change: setupChange.id), title: "Undo", toolTip: "Put it back as it was before")],
                isNeeded: !offers.contains(where: \.isNeeded), reason: setupChange.line, explanation: setupChange.explanation
            ))
        }
        // Once the yes that brings it can't be undone any more.
        if let ruleOffer, mergeReceipts.isEmpty {
            let isNeeded = !offers.contains(where: \.isNeeded)
            offers.append(SidebarRowOffer(
                choices: [Choice(action: .always(ruleOffer.right), title: "Always…", toolTip: "See what it would allow, and until when")],
                isNeeded: isNeeded, reason: isNeeded ? ruleOffer.line : nil, heading: ruleOffer.line
            ))
        }
        // Said for a day, with nothing to press: under what has a button.
        if isLead, leadReview.title == nil, let dailyPassNote {
            offers.append(SidebarRowOffer(
                isNeeded: !offers.contains(where: \.isNeeded), reason: dailyPassNote,
                explanation: "What the Lead's daily pass read of the space's day. Its reply in its terminal says what it proposes, and why."
            ))
        }

        if let page = prInfo?.failedCheckPage {
            offers.append(SidebarRowOffer(
                choices: [Choice(action: .seeCheck(url: page), title: "See check", toolTip: "Open the check that failed")], isNeeded: false
            ))
        }
        if mergedCleanup == .available {
            offers.append(SidebarRowOffer(choices: [Choice(
                action: .cleanUp, title: "Clean up", toolTip: "Clean Up Worktree…: checks, then asks before deleting this worktree’s folder and "
                    + "local branch and closing the workspaces open in it. The remote branch is kept."
            )], isNeeded: false))
        }
        if !resume.isNeeded, !paused.isEmpty { offers.append(resume) }
        for column in columns {
            guard let context = column.contextOffer else { continue }
            offers.append(SidebarRowOffer(
                choices: context.choices.map {
                    Choice(
                        action: .context(columnIndex: column.index, lastResponseAt: context.lastResponseAt, $0),
                        title: $0.title, toolTip: $0.accessibilityLabel, detail: $0.detail
                    )
                },
                isNeeded: false, reason: context.text, heading: heading(column, context.text)
            ))
        }
        if !isLead, gitBranch != nil, columns.contains(where: { $0.attention == .finished }) {
            offers.append(SidebarRowOffer(choices: [Choice(
                action: .seeChanges, title: "See changes",
                toolTip: "What this task changed since its branch left the base branch, committed or not, in the editor."
            )], isNeeded: false))
        }
        return offers
    }

    /// A task past its space's budget: Fresh start only at rest, as it ends the worker's shell.
    var budgetChoices: [BudgetChoice] {
        // Only a task's usage has a budget (`taskUsage(of:)`).
        guard usage?.isOverBudget == true else { return [] }
        return agentsRest ? BudgetChoice.allCases : [.keepGoing, .close]
    }

    private var leadOffers: [SidebarRowOffer] {
        var offers: [SidebarRowOffer] = []
        if leadLaunchIssue == .olderOptions, !keepsOlderLeadOptions { offers.append(Self.recovery(from: .olderOptions)) }
        if let title = leadReview.title {
            let explanation = leadReview.toolTip(dailyPassNote: dailyPassNote)
            let choice = SidebarRowOffer.Choice(action: .reviewProposals, title: "Review", toolTip: explanation)
            offers.append(SidebarRowOffer(choices: [choice], reason: title, explanation: explanation))
        }
        if !mergeReceipts.isEmpty { offers.indices.forEach { offers[$0].isNeeded = false } }
        return offers
    }

    private static func recovery(from issue: LeadLaunchIssue) -> SidebarRowOffer {
        SidebarRowOffer(choices: [.init(action: .recoverLead(issue), title: issue.action, toolTip: issue.title)], reason: issue.title)
    }

    private static func choice(for stuck: SidebarStuckState, columnIndex: Int) -> SidebarRowOffer.Choice? {
        switch stuck {
        case .stoppedOnError(_, _, let failedAt, .offered):
            .init(action: .resumeTurn(columnIndex: columnIndex, failedAt: failedAt), title: "Resume", toolTip: "Type “continue” into Claude")
        case .silent(_, let since, true):
            .init(action: .interrupt(columnIndex: columnIndex, since: since), title: "Interrupt", toolTip: "Press Esc in Claude’s terminal: it stops the turn")
        case .didNotStart:
            .init(action: .startAgain(columnIndex: columnIndex), title: "Start again", toolTip: stuck.tooltip)
        case .waitsOnStartup:
            .init(action: .showStartup(columnIndex: columnIndex), title: "Show", toolTip: stuck.tooltip)
        case .waiting, .stoppedOnError, .exitedMidTurn, .silent:
            nil
        }
    }
}

extension SidebarStuckState {
    /// After a sentence about something else.
    var reason: String {
        if case .stoppedOnError = self { return "API error" }
        return headline
    }
}

extension SidebarDeferredAgent {
    var modeQuestion: String { "\(agent.productName) asks before it starts" }
}
