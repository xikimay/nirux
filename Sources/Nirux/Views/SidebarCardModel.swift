import Foundation

/// What a workspace card's first line says, from its columns and its PR.
enum SidebarCardState: Hashable {
    case working, waiting, error, done, idle
}

extension ColumnInfo {
    /// What the column asks of the user, if anything: the most urgent of
    /// its causes.
    var attention: AttentionSignal? { attentionCauses.map(\.signal).max() }

    /// `attention` while the user looks elsewhere: the focused column of
    /// the workspace on screen shows its own (column indicator, edge
    /// glows, borders).
    var offScreenAttention: AttentionSignal? { isFocused ? nil : attention }

    /// The word a chip says for `attention`: "permission", "stopped",
    /// "done"…
    var attentionLabel: String? { winningCause?.label }

    /// What exactly the column waits on ("needs permission — Bash: git
    /// push"), for the cause the chip shows.
    var attentionToolTip: String? { winningCause?.toolTip }

    /// The cause the chip shows, as a phrase after the agent's name
    /// ("needs permission", "stopped on an API error") and its specifics
    /// ("Bash: git push"): the collapsed rail's tooltip.
    var attentionSummary: (headline: String, detail: String?)? {
        winningCause.map { ($0.headline, $0.detail) }
    }

    private var winningCause: AttentionCause? {
        guard let attention else { return nil }
        return attentionCauses.first { $0.signal == attention }
    }

    private struct AttentionCause {
        let signal: AttentionSignal
        let label: String
        let toolTip: String?
        let headline: String
        let detail: String?
    }

    /// A stuck agent says so whatever its status, and so do an approval the
    /// card offers and a dialog on screen: focusing the column, or the app,
    /// clears the attention, not the dialog.
    private var attentionCauses: [AttentionCause] {
        var causes: [AttentionCause] = []
        if let stuck {
            causes.append(AttentionCause(
                signal: stuck.isFailure ? .error : .waiting, label: stuck.chipLabel, toolTip: stuck.tooltip,
                headline: stuck.headline, detail: stuck.detail
            ))
        }
        if let approval = permissionApproval {
            let isPlan = approval.toolName == "ExitPlanMode"
            causes.append(AttentionCause(
                signal: .waiting, label: isPlan ? "plan" : "permission",
                toolTip: "needs permission — \(approval.toolName): \(approval.text)",
                headline: isPlan ? "needs plan approval" : "needs permission",
                // A heredoc, a plan: one line.
                detail: AgentText.clean(isPlan ? approval.text : "\(approval.toolName): \(approval.text)", maxLength: 300)
            ))
        }
        // A child that asked its parent ended its turn to wait: not "done",
        // nor asking the user.
        let waitsOnParent = missionQuestion.map { $0.handOff == nil } ?? false
        if let openDialog, !(waitsOnParent && openDialog.isTurnEnd) {
            causes.append(AttentionCause(
                signal: openDialog.signal, label: openDialog.chipLabel, toolTip: openDialog.toolTip,
                headline: openDialog.headline, detail: openDialog.cleanDetailLine
            ))
        }
        if let question = missionQuestion, question.handOff != nil {
            causes.append(AttentionCause(
                signal: .waiting, label: "question", toolTip: "needs you — a question: \(question.text)",
                headline: "needs you · a question", detail: AgentText.clean(question.text, maxLength: 300)
            ))
        }
        if agentStatus == .needsAttention, !(waitsOnParent && attentionReason?.isTurnEnd == true) {
            let signal = AttentionSignal.of(attentionReason)
            causes.append(AttentionCause(
                signal: signal, label: attentionReason?.chipLabel ?? (signal == .waiting ? "needs you" : "done"),
                toolTip: attentionReason?.toolTip,
                headline: attentionReason?.headline ?? (signal == .waiting ? "needs you" : "finished its turn"),
                detail: attentionReason?.cleanDetailLine
            ))
        }
        return causes
    }
}

extension AgentAttentionReason {
    /// "needs permission — Bash: git push": a chip's tooltip.
    var toolTip: String {
        [headline, cleanDetailLine].compactMap { $0 }.joined(separator: " — ")
    }

    /// `detailLine` cleaned for one line of a tooltip.
    var cleanDetailLine: String? {
        detailLine.flatMap { AgentText.clean($0, maxLength: 300) }
    }

    /// One word for a column chip.
    var chipLabel: String {
        switch self {
        case .permission(let tool, _): return tool == "ExitPlanMode" ? "plan" : "permission"
        case .question: return "question"
        case .message: return "needs you"
        case .turnFinished: return "done"
        case .askedInReply: return "asks"
        case .apiError: return "stopped"
        case .exitedMidTurn: return "exited"
        case .didNotStart: return "didn't start"
        case .silent: return "silent"
        case .stillWaiting(let dialog, _): return dialog.chipLabel
        }
    }
}

extension SidebarStuckState {
    /// What the agent is stuck on, after its name: "stopped on an API
    /// error", "exited mid-turn".
    var headline: String {
        switch self {
        case .waiting(let reason, _): return reason.headline
        case .stoppedOnError: return "stopped on an API error"
        case .exitedMidTurn: return "exited mid-turn"
        case .didNotStart: return "didn't start"
        case .waitsOnStartup: return "waits on your shell's startup"
        case .silent(let duration, _, _): return "silent for \(duration)"
        }
    }

    /// The dialog's or the error's specifics.
    var detail: String? {
        switch self {
        case .waiting(let reason, _): return reason.cleanDetailLine
        case .stoppedOnError(let kind, let detail, _, _):
            return AgentAttentionReason.apiError(kind: kind, detail: detail).cleanDetailLine
        case .exitedMidTurn: return nil
        case .didNotStart: return "its terminal says why"
        case .waitsOnStartup: return "answer it in its terminal"
        case .silent: return AgentAttentionReason.silentAdvice
        }
    }

    /// Short enough for a chip, the rest in the tooltip (and the Resume
    /// block).
    var chipLabel: String {
        switch self {
        case .waiting(_, let duration): return "waiting \(duration)"
        case .stoppedOnError: return "stopped"
        case .exitedMidTurn: return "exited"
        case .didNotStart: return "didn't start"
        case .waitsOnStartup: return "starting"
        case .silent(let duration, _, _): return "silent \(duration)"
        }
    }
}

@MainActor
extension WorkspaceInfo {
    /// Waiting on the user first, then something broken, then work; a red
    /// check only once no agent works (it may be fixing it).
    var cardState: SidebarCardState {
        if case .needsYou = waitingTask { return .waiting }
        let signals = columns.compactMap(\.attention)
        if signals.contains(.waiting) { return .waiting }
        if signals.contains(.error) { return .error }
        if columns.contains(where: { $0.agentStatus == .working }) { return .working }
        if prInfo?.problem != nil { return .error }
        if prInfo?.state == .merged { return .done }
        return .idle
    }

    /// The project switcher's ring: what the columns ask, then what
    /// happened while the user looked elsewhere (a child agent's question,
    /// a red check: a pulse for as long as a check stays red would be
    /// noise).
    var attention: AttentionSignal? {
        let away = isActive ? nil : notification
        return (columns.compactMap(\.attention) + [away].compactMap { $0 }).max()
    }

    /// An agent waits on the user or broke: the folded archived list
    /// lists the workspace anyway.
    var asksUser: Bool {
        if case .needsYou = waitingTask { return true }
        if columns.contains(where: { $0.attention == .waiting || $0.attention == .error }) { return true }
        // Its agent stopped at the user's step: the row says Needs you.
        return currentPlanStep?.isForUser == true && rowSummary.mark == .needsYou
    }

    /// One line in the archived list: parked work that asks nothing, offers
    /// no clean-up and isn't on screen.
    var showsCompactRow: Bool {
        isInactive && isQuietOffScreen && !cardActions.contains { !$0.isQuiet } && cardState != .working
    }

    /// One line in the day plan's list (docs/design/plan.md): a task that
    /// isn't on screen, isn't amber or red (its dot), asks nothing, isn't
    /// going in circles or quiet, and has nothing under its line.
    func fitsOnOneLine(_ summary: SidebarRowSummary) -> Bool {
        guard summary.mark != .blocked, isQuietOffScreen, circlingColumn == nil, !columns.contains(where: { $0.quietFor != nil }),
              !featureDot(summary).wantsAttention, cardActions(summary).isEmpty
        else { return false }
        if case .missionQuestion = summary.status.action { return false }
        return true
    }

    /// Not on screen, and no wait, failure, blocker or clean-up.
    private var isQuietOffScreen: Bool {
        !isActive && mergedCleanup == nil && blockerText == nil && ![.waiting, .error].contains(cardState)
    }

    /// The block under a row's status, top to bottom; empty hides it.
    /// "Clean up" and a Mission question are the status line's
    /// (`rowSummary`) when it shows them; when it says something else first
    /// they get a line here, so every question opens and every clean-up
    /// shows.
    /// Every column at its prompt, asking nothing (`ColumnInfo.isAtRest`).
    var agentsRest: Bool { columns.allSatisfy(\.isAtRest) }

    var cardActions: [SidebarCardAction] { cardActions(rowSummary) }

    /// `cardActions`, its row's `summary` already read.
    func cardActions(_ summary: SidebarRowSummary) -> [SidebarCardAction] {
        var actions: [SidebarCardAction] = []
        if let cloud, let action = cloud.action {
            actions.append(.cloud(SidebarCloudOffer(workspaceID: id, action: action, place: "on " + cloud.place)))
        }
        let names = columns.map(SidebarRenderer.columnName)
        // The Lead's row has no status line: its question gets a line here.
        let questionShown: Int? = switch summary.status.action {
        case _ where isLead: nil
        case .missionQuestion(let columnIndex)?: columnIndex
        default: summary.mark == .asking ? Self.questionColumn(in: columns)?.index : nil
        }
        for column in columns {
            if let approval = column.permissionApproval {
                // Two agents of a name: which one asks.
                let name = SidebarRenderer.columnName(column)
                let agent = names.filter { $0 == name }.count > 1 ? "\(name) (column \(column.index + 1))" : name
                actions.append(.approval(columnIndex: column.index, agent: agent, approval))
            }
            if case let .stoppedOnError(kind, detail, failedAt, resume)? = column.stuck {
                actions.append(.resume(
                    columnIndex: column.index, kind: kind, detail: detail, failedAt: failedAt, resume: resume
                ))
            }
            if case let .silent(_, since, true)? = column.stuck {
                actions.append(.interrupt(columnIndex: column.index, since: since))
            }
            switch column.stuck {
            case .didNotStart(let agent)?: actions.append(.startAgain(columnIndex: column.index, agent: agent))
            case .waitsOnStartup(let agent)?: actions.append(.showStartup(columnIndex: column.index, agent: agent))
            default: break
            }
            // A Mission question and what it recommends come before a
            // turn's question block, which may ask it again.
            if let question = column.missionQuestion, column.index != questionShown {
                actions.append(.missionQuestion(columnIndex: column.index, question))
            }
            if let question = column.missionQuestion, question.handOff != nil, !question.isAnswered, question.recommendation != nil {
                actions.append(.missionRecommendation(columnIndex: column.index, question))
            }
            if let question = column.turnQuestion {
                actions.append(.turnQuestion(columnIndex: column.index, question))
            }
            if let dialog = column.dialog {
                actions.append(.dialog(columnIndex: column.index, dialog))
            }
            if let waiting = column.waitingMessages {
                actions.append(.waitingMessages(columnIndex: column.index, waiting))
            }
            if let offer = column.contextOffer {
                actions.append(.contextOffer(columnIndex: column.index, offer))
            }
        }
        if let heldMessages {
            actions.append(.heldMessages(heldMessages))
        }
        if let frontPill { actions.append(.frontPill(frontPill)) }
        // Only a task's usage has a budget (`taskUsage(of:)`).
        if let usage, usage.isOverBudget, let budget = usage.budget {
            actions.append(.budget(SidebarBudgetOffer(
                workspaceID: id, budget: budget, choices: agentsRest ? BudgetChoice.allCases : [.keepGoing, .close]
            )))
        }
        if let handoff { actions.append(.handoff(handoff)) }
        if let offer = wake.flatMap({ SidebarWakeOffer($0.state) }) { actions.append(.wake(offer)) }
        if let consent = talk?.consent { actions.append(.talk(consent)) }
        // The blocker is the status line's, or waits behind what comes
        // first (the tooltip has it). The selected row adds the next step
        // below its columns.
        // A task with an open day plan step lists its steps instead.
        if isActive, currentPlanStep == nil, let next = nextStepText {
            actions.append(.next(next))
        }
        if isLead, let leadLaunchIssue { actions.append(.leadRecovery(leadLaunchIssue)) }
        // One line for both: what waits comes first, its tooltip has the note.
        if isLead, !leadReview.kinds.isEmpty {
            actions.append(.leadReview(leadReview))
        } else if isLead, let dailyPassNote {
            actions.append(.dailyPass(dailyPassNote))
        }
        // The status line says "Merged · Clean up" unless an agent's state
        // comes first: then a line of its own keeps it.
        if let mergedCleanup, let prInfo, summary.mark != .merged || isLead {
            actions.append(.cleanup(mergedCleanup, pullRequest: prInfo.number))
        }
        if isActive, let reviewBadges {
            actions.append(.reviewBadges(reviewBadges))
        }
        if isActive, offersFeatures { actions.append(.moveToFeature) }
        return actions
    }
}

/// A row of a card's action block.
enum SidebarCardAction: Hashable {
    /// Allow / Deny a permission request.
    case approval(columnIndex: Int, agent: String, SidebarPermissionApproval)
    /// Resume an agent whose turn failed on an API error.
    case resume(
        columnIndex: Int, kind: String?, detail: String?, failedAt: TimeInterval, resume: SidebarStuckState.Resume
    )
    /// Interrupt an agent whose turn went silent: Esc, never Enter.
    case interrupt(columnIndex: Int, since: TimeInterval)
    /// Run once more the launch of an agent that didn't start.
    case startAgain(columnIndex: Int, agent: CodingAgent)
    /// Bring forward the terminal of a launch still in its shell's startup files.
    case showStartup(columnIndex: Int, agent: CodingAgent)
    /// "Clean up" a merged pull request's worktree, when the status line
    /// says something else.
    case cleanup(MergedCleanupOffer, pullRequest: Int)
    case reviewBadges(ReviewBadges)
    /// The next step, on the selected row.
    case next(String)
    /// A Mission question the status line doesn't show: a click opens the
    /// reply popover.
    case missionQuestion(columnIndex: Int, SidebarMissionQuestion)
    /// What a Mission question that waits on the user recommends (or, for
    /// access, needs), with Reply… and Accept.
    case missionRecommendation(columnIndex: Int, SidebarMissionQuestion)
    /// The question a Claude turn ended on: the choices it lists, the
    /// question whole, then Yes / No / Reply….
    case turnQuestion(columnIndex: Int, SidebarTurnQuestion)
    /// What a question dialog asks and offers: read here, answered in the
    /// terminal, where a click on it leads.
    case dialog(columnIndex: Int, AgentDialog)
    /// The Lead's row: broken proofs and what it proposed wait for the
    /// user; a click shows the oldest, or a menu of the kinds.
    case leadReview(LeadReview)
    /// The Lead's row: what its last daily pass read, for a day.
    case dailyPass(String)
    case leadRecovery(LeadLaunchIssue)
    /// Mission messages that wait too long for an agent's prompt: a click
    /// shows its column.
    case waitingMessages(columnIndex: Int, SidebarWaitingMessages)
    /// The Lead's messages held until other tasks' pull requests merge.
    case heldMessages(SidebarHeldMessages)
    /// What an agent opened in the task's front editor while the user was
    /// busy: a click on the row brings it up.
    case frontPill(String)
    /// A Claude column at rest whose context costs to go on with: Compact
    /// or Fresh start, never imposed.
    case contextOffer(columnIndex: Int, ContextOffer)
    /// A task Nirux Cloud holds: Resume Here, or what its failure leaves to do.
    case cloud(SidebarCloudOffer)
    /// A task past its space's budget (D4): Continue, Fresh start or
    /// Close…; its follow-ups wait meanwhile.
    case budget(SidebarBudgetOffer)
    /// Going on with the other agent at a plan limit.
    case handoff(SidebarHandoffOffer)
    /// What a kept agent's due wake offers the user to press.
    case wake(SidebarWakeOffer)
    /// A kept agent's first question to another, over Not Now and Allow.
    case talk(SidebarTalkConsent)
    /// A task in no feature of the day plan: Move to… lists the features.
    case moveToFeature

    /// A nested row keeps its indent over it: it neither asks the user nor
    /// needs the width.
    var keepsIndent: Bool {
        if case .heldMessages = self { return true }
        return false
    }

    /// Information rather than something to do: no separator above. No
    /// agent waits on what the Lead proposed: it stays as quiet.
    var isQuiet: Bool {
        switch self {
        case .next, .reviewBadges, .leadReview, .dailyPass, .heldMessages, .frontPill, .leadRecovery, .contextOffer, .budget, .cloud,
             .moveToFeature, .wake, .handoff:
            return true
        case .missionQuestion(_, let question): return question.handOff == nil
        case .approval, .resume, .interrupt, .startAgain, .showStartup, .cleanup, .turnQuestion, .dialog, .waitingMessages, .missionRecommendation, .talk:
            return false
        }
    }
}
