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

    /// The cause the chip shows ("Needs permission", "Stopped · API error")
    /// and its specifics ("Bash: git push").
    var attentionSummary: (sentence: String, detail: String?)? {
        winningCause.map { ($0.sentence, $0.detail) }
    }

    private var winningCause: AttentionCause? {
        guard let attention else { return nil }
        return attentionCauses.first { $0.signal == attention }
    }

    private struct AttentionCause {
        let signal: AttentionSignal
        let label: String
        let toolTip: String?
        let sentence: String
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
                sentence: stuck.sentence, detail: stuck.detail
            ))
        }
        if let approval = permissionApproval {
            let isPlan = approval.toolName == "ExitPlanMode"
            causes.append(AttentionCause(
                signal: .waiting, label: isPlan ? "plan" : "permission",
                toolTip: "needs permission — \(approval.toolName): \(approval.text)",
                sentence: isPlan ? "Needs plan approval" : "Needs permission",
                // A heredoc, a plan: one line.
                detail: AgentText.clean(isPlan ? approval.text : "\(approval.toolName): \(approval.text)", maxLength: 300)
            ))
        }
        // A child that asked its parent ended its turn to wait: not "done",
        // nor asking the user. A squad's agents tell the user in its thread.
        func endsQuietly(_ reason: AgentAttentionReason) -> Bool {
            reason.isTurnEnd && isInSquad || missionQuestion?.silences(reason) == true
        }
        if let openDialog, !endsQuietly(openDialog) {
            causes.append(AttentionCause(
                signal: openDialog.signal, label: openDialog.chipLabel, toolTip: openDialog.toolTip,
                sentence: openDialog.sentence, detail: openDialog.cleanDetailLine
            ))
        }
        if let question = missionQuestion, question.handOff != nil {
            causes.append(AttentionCause(
                signal: .waiting, label: "question", toolTip: "needs you — a question: \(question.text)",
                sentence: "Needs you · a question", detail: AgentText.clean(question.text, maxLength: 300)
            ))
        }
        if agentStatus == .needsAttention, attentionReason.map(endsQuietly) != true {
            let signal = AttentionSignal.of(attentionReason)
            causes.append(AttentionCause(
                signal: signal, label: attentionReason?.chipLabel ?? (signal == .waiting ? "needs you" : "done"),
                toolTip: attentionReason?.toolTip,
                sentence: attentionReason?.sentence ?? (signal == .waiting ? "Needs you" : "Finished its turn"),
                detail: attentionReason?.cleanDetailLine
            ))
        }
        return causes
    }
}

extension AgentAttentionReason {
    /// `headline` without the agent's name before it.
    var sentence: String {
        if case .apiError = self { return "Stopped · API error" }
        return headline.capitalizedFirst
    }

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

    /// `headline` without the agent's name before it.
    var sentence: String {
        if case .stoppedOnError(let kind, let detail, _, _) = self { return AgentAttentionReason.apiError(kind: kind, detail: detail).sentence }
        return headline.capitalizedFirst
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

    /// Short enough for a chip, the rest in the tooltip.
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
        if ask != nil { return .waiting }
        let signals = columns.compactMap(\.attention)
        if signals.contains(.waiting) { return .waiting }
        if signals.contains(.error) { return .error }
        if columns.contains(where: { $0.agentStatus == .working }) { return .working }
        if prInfo?.problem != nil { return .error }
        if prInfo?.state == .merged { return .done }
        return .idle
    }

    var agents: [SidebarAgent] { columns.flatMap(\.agents) }

    /// The project switcher's ring: what the columns ask, then what
    /// happened while the user looked elsewhere (a child agent's question,
    /// a red check: a pulse for as long as a check stays red would be
    /// noise).
    var attention: AttentionSignal? {
        let away = isActive ? nil : notification
        return (columns.compactMap(\.attention) + [away, ask.map { _ in .waiting }].compactMap { $0 }).max()
    }

    /// An agent waits on the user or broke: the folded archived list
    /// lists the workspace anyway.
    var asksUser: Bool {
        if case .needsYou = waitingTask { return true }
        if ask != nil { return true }
        if columns.contains(where: { $0.attention == .waiting || $0.attention == .error }) { return true }
        // Its agent stopped at the user's step: the row says Needs you.
        return currentPlanStep?.isForUser == true && rowSummary.mark == .needsYou
    }

    /// One line in the archived list: parked work that asks nothing, offers
    /// no clean-up and isn't on screen.
    var showsCompactRow: Bool {
        isInactive && isQuietOffScreen && !cardActions.contains(where: \.asks) && cardState != .working
    }

    /// Not on screen, and no wait, failure (another pull request's too), blocker, held message or clean-up.
    private var isQuietOffScreen: Bool {
        !isActive && mergedCleanup == nil && blockerText == nil && pullSummary?.otherIssue == nil && ![.waiting, .error].contains(cardState)
            && columns.allSatisfy { $0.waitingMessages == nil }
    }

    /// Every column at its prompt, asking nothing (`ColumnInfo.isAtRest`).
    var agentsRest: Bool { columns.allSatisfy(\.isAtRest) }

    /// Two agents of a name: which one asks.
    func askerName(_ column: ColumnInfo) -> String {
        let name = SidebarRenderer.columnName(column)
        return columns.count { SidebarRenderer.columnName($0) == name } > 1 ? "\(name) (column \(column.index + 1))" : name
    }

    /// What a row stacks under its sentence, top to bottom. A Mission
    /// question is the sentence's when it says it; when it says something
    /// else first it gets a line here, so every question opens.
    var cardActions: [SidebarCardAction] { cardActions(rowSummary) }

    /// `cardActions`, its row's `summary` already read.
    func cardActions(_ summary: SidebarRowSummary) -> [SidebarCardAction] {
        var actions: [SidebarCardAction] = []
        let questionShown: Int? = if case .missionQuestion(let columnIndex)? = summary.status.action {
            columnIndex
        } else {
            summary.mark == .asking ? Self.questionColumn(in: columns)?.index : nil
        }
        for column in columns {
            if let approval = column.permissionApproval {
                actions.append(.approval(columnIndex: column.index, agent: askerName(column), approval))
            }
            // A Mission question comes before a turn's question block, which
            // may ask it again.
            if let question = column.missionQuestion, !question.isDismissed {
                if question.handOff != nil, !question.isAnswered {
                    actions.append(.missionRecommendation(columnIndex: column.index, question))
                } else if column.index != questionShown {
                    actions.append(.missionQuestion(columnIndex: column.index, question))
                }
            }
            if let question = column.turnQuestion {
                actions.append(.turnQuestion(columnIndex: column.index, question))
            }
            if let dialog = column.dialog {
                actions.append(.dialog(columnIndex: column.index, dialog))
            }
        }
        if let consent = talk?.consent { actions.append(.talk(consent)) }
        guard isActive else { return actions }
        for column in columns {
            if let question = column.missionQuestion, question.isDismissed {
                actions.append(.missionQuestion(columnIndex: column.index, question))
            }
        }
        // A task with an open day plan step lists its steps instead.
        if currentPlanStep == nil, let nextStepText { actions.append(.next(nextStepText)) }
        if let heldMessages { actions.append(.heldMessages(heldMessages)) }
        if let frontPill { actions.append(.frontPill(frontPill)) }
        if offersFeatures { actions.append(.moveToFeature) }
        return actions
    }
}

/// A row of a card's action block.
enum SidebarCardAction: Hashable {
    /// Allow / Deny a permission request.
    case approval(columnIndex: Int, agent: String, SidebarPermissionApproval)
    /// The next step, on the selected row.
    case next(String)
    /// A Mission question its parent may still answer, or its answer, which
    /// the sentence doesn't say, or one the user put aside, on the open row:
    /// a click opens the reply popover.
    case missionQuestion(columnIndex: Int, SidebarMissionQuestion)
    /// A Mission question that waits on the user, over what it recommends
    /// (or, for access, needs), with Reply… and Accept.
    case missionRecommendation(columnIndex: Int, SidebarMissionQuestion)
    /// The question a Claude turn ended on: the choices it lists, the
    /// question whole, then Yes / No / Reply….
    case turnQuestion(columnIndex: Int, SidebarTurnQuestion)
    /// What a question dialog asks and offers: read here, answered in the
    /// terminal, where a click on it leads.
    case dialog(columnIndex: Int, AgentDialog)
    /// The Lead's messages held until other tasks' pull requests merge.
    case heldMessages(SidebarHeldMessages)
    /// What an agent opened in the task's front editor while the user was
    /// busy: a click on the row brings it up.
    case frontPill(String)
    /// A kept agent's first question to another, over Not Now and Allow.
    case talk(SidebarTalkConsent)
    /// A task in no feature of the day plan: Move to… lists the features.
    case moveToFeature

    /// What only the open row shows, under the rest.
    var isDetail: Bool {
        switch self {
        case .next, .heldMessages, .frontPill, .moveToFeature: true
        case .missionQuestion(_, let question): question.isDismissed
        default: false
        }
    }

    /// The user answers it under the sentence.
    var asks: Bool {
        switch self {
        case .approval, .turnQuestion, .dialog, .missionRecommendation, .talk: true
        case .missionQuestion, .next, .heldMessages, .frontPill, .moveToFeature: false
        }
    }
}
