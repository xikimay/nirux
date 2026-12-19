import AppKit

// MARK: - Allow / Deny clicks (sidebar permission approvals)

/// When an Allow / Deny button starts accepting clicks: once it has sat
/// at the same place for `SidebarView.approvalArmingDelay`.
struct SidebarApprovalButtonArming: Equatable {
    let frame: NSRect
    /// `ProcessInfo.systemUptime` seconds.
    let armedAt: TimeInterval

    /// After a rebuild: buttons at a new place (or new) start their delay
    /// again; buttons that stayed put keep theirs. The rows and the glass
    /// interface's requests (`RequestArming`) arm alike.
    @MainActor
    static func rearmed(_ previous: [String: Self], frames: [String: NSRect], now: TimeInterval) -> [String: Self] {
        frames.reduce(into: [:]) { arming, entry in
            if let kept = previous[entry.key], kept.frame == entry.value {
                arming[entry.key] = kept
            } else {
                arming[entry.key] = Self(frame: entry.value, armedAt: now + SidebarView.approvalArmingDelay)
            }
        }
    }

    /// Scrolling slides buttons under a still pointer: every button waits
    /// its delay again.
    @MainActor
    static func restarted(_ arming: [String: Self], now: TimeInterval) -> [String: Self] {
        arming.mapValues { Self(frame: $0.frame, armedAt: now + SidebarView.approvalArmingDelay) }
    }
}

/// A decision clicked in the sidebar, where its button was released.
struct SidebarApprovalClick: Equatable {
    let workspaceIndex: Int
    let columnIndex: Int
    let requestID: String
    let behavior: PermissionApproval.Behavior
}

/// Resume clicked in the sidebar, where its button was released.
struct SidebarResumeClick: Equatable {
    let workspaceIndex: Int
    let columnIndex: Int
    let failedAt: TimeInterval
}

/// Interrupt clicked in the sidebar, where its button was released.
struct SidebarInterruptClick: Equatable {
    let workspaceIndex: Int
    let columnIndex: Int
    let since: TimeInterval
}

/// A budget choice clicked under a task.
struct SidebarBudgetClick: Equatable {
    let workspaceID: String
    let choice: BudgetChoice
}

/// Compact or Fresh start clicked under a Claude column.
struct SidebarContextOfferClick: Equatable {
    let workspaceIndex: Int
    let columnIndex: Int
    let choice: ContextOffer.Choice
}

/// Type it now clicked on a row of waiting Mission messages.
struct SidebarTypeNowClick: Equatable {
    let workspaceIndex: Int
    let columnIndex: Int
    let since: TimeInterval
}

/// Yes, No or Reply… clicked under a turn's question.
struct SidebarTurnAnswerClick: Equatable {
    let question: SidebarTurnQuestion
    let answer: SidebarTurnAnswer
}

/// Reply… or Accept clicked under a Mission question's recommendation,
/// where the button was released.
struct SidebarMissionAnswerClick: Equatable {
    let workspaceIndex: Int
    let columnIndex: Int
    let questionID: String
    let accepts: Bool
}

/// Resume clicked on the row of a restored agent that hasn't resumed yet.
struct SidebarDeferredResumeClick: Equatable {
    let workspaceIndex: Int
    let columnIndex: Int
    let columnID: UUID
}

/// A press on one of the sidebar's buttons and its release.
struct SidebarButtonClick {
    let pressed: SidebarHitRegion
    let released: SidebarHitRegion?
    let clickCount: Int
    let armedAtPress: Bool
    let armedAtRelease: Bool

    /// Where it was pressed and released, if it may act at all: a single
    /// click, armed at both ends.
    var regions: (pressed: SidebarHitRegion, released: SidebarHitRegion)? {
        guard clickCount == 1, armedAtPress, armedAtRelease, let released else { return nil }
        return (pressed, released)
    }
}

extension SidebarView {
    /// A block appears, moves or changes to the next request on its own
    /// (the agent asks, a decision lands, a card above grows): a button
    /// that just got under the pointer must not take a click aimed at
    /// what was there.
    static let approvalArmingDelay: TimeInterval = 0.6

    /// After a rebuild: buttons at a new place (or new) start their delay
    /// again; buttons that stayed put keep theirs.
    func refreshApprovalArming(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        approvalButtonArming = SidebarApprovalButtonArming.rearmed(approvalButtonArming, frames: approvalButtonViews.mapValues(\.frame), now: now)
    }

    func isApprovalButtonArmed(_ key: String, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        approvalButtonArming[key].map { now >= $0.armedAt } ?? false
    }

    /// The `approvalButtonViews` key of a button region: Allow, Deny,
    /// Resume, Interrupt. Nil for anything else.
    static func armedButtonKey(for region: SidebarHitRegion) -> String? {
        switch region {
        case let .permissionDecision(_, _, requestID, behavior):
            return SidebarHoverTarget.approvalButtonKey(requestID: requestID, behavior: behavior)
        case let .agentResume(workspaceIndex, columnIndex, failedAt):
            return SidebarHoverTarget.resumeButtonKey(workspaceIndex: workspaceIndex, columnIndex: columnIndex, failedAt: failedAt)
        case let .agentInterrupt(workspaceIndex, columnIndex, since):
            return SidebarHoverTarget.interruptButtonKey(workspaceIndex: workspaceIndex, columnIndex: columnIndex, since: since)
        case let .contextOffer(workspaceIndex, columnIndex, offer, choice):
            return SidebarHoverTarget.contextOfferButtonKey(workspaceIndex: workspaceIndex, columnIndex: columnIndex, offer: offer, choice: choice)
        case let .budgetChoice(_, offer, choice):
            return SidebarHoverTarget.budgetChoiceButtonKey(offer: offer, choice: choice)
        case let .cloudAction(_, offer):
            return SidebarHoverTarget.cloudButtonKey(offer: offer)
        case let .wakeOffer(_, workspaceID):
            return SidebarHoverTarget.wakeOfferButtonKey(workspaceID: workspaceID)
        case let .handoffOffer(_, offer):
            return SidebarHoverTarget.handoffButtonKey(offer: offer)
        case let .talkChoice(_, questionID, allows):
            return SidebarHoverTarget.talkChoiceButtonKey(questionID: questionID, allows: allows)
        case let .missionTypeNow(workspaceIndex, columnIndex, since):
            return SidebarHoverTarget.typeNowButtonKey(workspaceIndex: workspaceIndex, columnIndex: columnIndex, since: since)
        case let .deferredAgentResume(_, _, columnID):
            return SidebarHoverTarget.deferredResumeButtonKey(columnID: columnID)
        case let .turnAnswer(_, _, question, answer):
            return SidebarHoverTarget.turnAnswerButtonKey(question: question, answer: answer)
        case let .missionAnswer(_, _, questionID, accepts):
            return SidebarHoverTarget.missionAnswerButtonKey(questionID: questionID, accepts: accepts)
        default:
            return nil
        }
    }

    func observeScrollingForApprovalArming() {
        contentScrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(approvalClipViewScrolled(_:)),
            name: NSView.boundsDidChangeNotification,
            object: contentScrollView.contentView
        )
    }

    /// Scrolling slides buttons under a still pointer: every button waits
    /// its delay again.
    @objc func approvalClipViewScrolled(_ notification: Notification) {
        approvalButtonArming = SidebarApprovalButtonArming.restarted(approvalButtonArming, now: ProcessInfo.processInfo.systemUptime)
    }

    /// The decision a click makes, if any: a single click, released on the
    /// button it pressed (the same request and decision, wherever a rebuild
    /// meanwhile put it), armed at both ends.
    static func approvalClickDecision(_ click: SidebarButtonClick) -> SidebarApprovalClick? {
        guard case let (.permissionDecision(_, _, pressedID, pressedBehavior),
                        .permissionDecision(workspaceIndex, columnIndex, releasedID, releasedBehavior))? = click.regions,
              releasedID == pressedID, releasedBehavior == pressedBehavior else { return nil }
        return SidebarApprovalClick(
            workspaceIndex: workspaceIndex, columnIndex: columnIndex, requestID: releasedID, behavior: releasedBehavior
        )
    }

    /// The Resume a click makes, if any: the same rules as a decision, for
    /// the same failure.
    static func resumeClick(_ click: SidebarButtonClick) -> SidebarResumeClick? {
        guard case let (.agentResume(_, _, pressedFailure),
                        .agentResume(workspaceIndex, columnIndex, releasedFailure))? = click.regions,
              releasedFailure == pressedFailure else { return nil }
        return SidebarResumeClick(workspaceIndex: workspaceIndex, columnIndex: columnIndex, failedAt: releasedFailure)
    }

    /// The Interrupt a click makes, if any: the same rules, for the same
    /// silence.
    static func interruptClick(_ click: SidebarButtonClick) -> SidebarInterruptClick? {
        guard case let (.agentInterrupt(_, _, pressedSilence),
                        .agentInterrupt(workspaceIndex, columnIndex, releasedSilence))? = click.regions,
              releasedSilence == pressedSilence else { return nil }
        return SidebarInterruptClick(workspaceIndex: workspaceIndex, columnIndex: columnIndex, since: releasedSilence)
    }

    /// The Compact or Fresh start a click makes, if any: the same rules, for
    /// the same offer and choice.
    static func contextOfferClick(_ click: SidebarButtonClick) -> SidebarContextOfferClick? {
        guard case let (.contextOffer(_, _, pressedOffer, pressedChoice),
                        .contextOffer(workspaceIndex, columnIndex, releasedOffer, releasedChoice))? = click.regions,
              releasedOffer == pressedOffer, releasedChoice == pressedChoice else { return nil }
        return SidebarContextOfferClick(workspaceIndex: workspaceIndex, columnIndex: columnIndex, choice: releasedChoice)
    }

    /// The budget choice a click makes, if any: the same rules, for the same
    /// task, budget and choice.
    static func budgetChoiceClick(_ click: SidebarButtonClick) -> SidebarBudgetClick? {
        guard case let (.budgetChoice(_, pressedOffer, pressedChoice),
                        .budgetChoice(_, releasedOffer, releasedChoice))? = click.regions,
              releasedOffer == pressedOffer, releasedChoice == pressedChoice else { return nil }
        return SidebarBudgetClick(workspaceID: releasedOffer.workspaceID, choice: releasedChoice)
    }

    /// The row whose held wake a click on Continue lets go, if any: the
    /// same rules, for the same task, where the row is now.
    static func wakeOfferClick(_ click: SidebarButtonClick) -> Int? {
        guard case let (.wakeOffer(_, pressedTask),
                        .wakeOffer(workspaceIndex, releasedTask))? = click.regions,
              releasedTask == pressedTask else { return nil }
        return workspaceIndex
    }

    /// The row whose handoff a click starts, queues or cancels, if any: the
    /// same rules, for the same task and button.
    static func handoffClick(_ click: SidebarButtonClick) -> (workspaceIndex: Int, offer: SidebarHandoffOffer)? {
        guard let (pressed, released) = click.regions,
              case .handoffOffer = pressed, case let .handoffOffer(workspaceIndex, offer) = released,
              armedButtonKey(for: pressed) == armedButtonKey(for: released) else { return nil }
        return (workspaceIndex, offer)
    }

    /// The row and question whose Not Now or Allow a click presses, if
    /// any: the same rules, for the same question and button.
    static func talkChoiceClick(_ click: SidebarButtonClick) -> (workspaceIndex: Int, questionID: String, allows: Bool)? {
        guard case let (.talkChoice(_, pressedQuestion, pressedAllows),
                        .talkChoice(workspaceIndex, releasedQuestion, releasedAllows))? = click.regions,
              releasedQuestion == pressedQuestion, releasedAllows == pressedAllows else { return nil }
        return (workspaceIndex, releasedQuestion, releasedAllows)
    }

    /// The row whose Nirux Cloud button a click presses, if any: the same
    /// rules, for the same task and action, where the row is now.
    static func cloudActionClick(_ click: SidebarButtonClick) -> Int? {
        guard case let (.cloudAction(_, pressedOffer),
                        .cloudAction(workspaceIndex, releasedOffer))? = click.regions,
              releasedOffer == pressedOffer else { return nil }
        return workspaceIndex
    }

    /// The Type it now a click makes, if any: the same rules, for the same
    /// waiting messages.
    static func typeNowClick(_ click: SidebarButtonClick) -> SidebarTypeNowClick? {
        guard case let (.missionTypeNow(_, _, pressedSince),
                        .missionTypeNow(workspaceIndex, columnIndex, releasedSince))? = click.regions,
              releasedSince == pressedSince else { return nil }
        return SidebarTypeNowClick(workspaceIndex: workspaceIndex, columnIndex: columnIndex, since: releasedSince)
    }

    /// The Resume of a not-resumed agent a click makes, if any: the same
    /// rules, for the same column.
    static func deferredResumeClick(_ click: SidebarButtonClick) -> SidebarDeferredResumeClick? {
        guard case let (.deferredAgentResume(_, _, pressedColumn),
                        .deferredAgentResume(workspaceIndex, columnIndex, releasedColumn))? = click.regions,
              releasedColumn == pressedColumn else { return nil }
        return SidebarDeferredResumeClick(workspaceIndex: workspaceIndex, columnIndex: columnIndex, columnID: releasedColumn)
    }

    /// A one-point spot under the pointer in the scrolled rows, for a
    /// popover whose button a rebuild replaced between press and release.
    func anchorAtPointer() -> (view: NSView, rect: NSRect)? {
        guard let window else { return nil }
        let point = contentDocumentView.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        return (contentDocumentView, NSRect(origin: point, size: NSSize(width: 1, height: 1)))
    }

    /// The quick answer a click makes, if any: the same rules, for the same
    /// question and answer ("yes" can start a merge or a push).
    static func turnAnswerClick(_ click: SidebarButtonClick) -> SidebarTurnAnswerClick? {
        guard case let (.turnAnswer(_, _, pressedQuestion, pressedAnswer),
                        .turnAnswer(_, _, releasedQuestion, releasedAnswer))? = click.regions,
              releasedQuestion.columnID == pressedQuestion.columnID, releasedQuestion.turnEndedAt == pressedQuestion.turnEndedAt,
              releasedAnswer == pressedAnswer else { return nil }
        return SidebarTurnAnswerClick(question: releasedQuestion, answer: releasedAnswer)
    }

    /// Reply… or Accept, if a click makes one: the same rules, for the same
    /// question and button (Accept answers for the user).
    static func missionAnswerClick(_ click: SidebarButtonClick) -> SidebarMissionAnswerClick? {
        guard case let (.missionAnswer(_, _, pressedQuestion, pressedAccepts),
                        .missionAnswer(workspaceIndex, columnIndex, releasedQuestion, releasedAccepts))? = click.regions,
              releasedQuestion == pressedQuestion, releasedAccepts == pressedAccepts else { return nil }
        return SidebarMissionAnswerClick(
            workspaceIndex: workspaceIndex, columnIndex: columnIndex, questionID: releasedQuestion, accepts: releasedAccepts
        )
    }

    /// The second press of a double-click whose first click made a button
    /// act: the rebuild may have put anything there (a deferred agent's
    /// Resume row goes away, the card below moves up). It does nothing.
    static func isLeftoverPress(clickCount: Int, at time: TimeInterval, after action: TimeInterval) -> Bool {
        clickCount > 1 && time - action < NSEvent.doubleClickInterval
    }

    /// A press on Allow / Deny / Resume / Interrupt / Type it now acts only on
    /// its release (`act(pressed:released:…)`), never on the press. The
    /// loop also keeps the press from moving the window.
    func trackApprovalClick(_ region: SidebarHitRegion, event: NSEvent) {
        guard let key = Self.armedButtonKey(for: region) else { return }
        let armedAtPress = isApprovalButtonArmed(key)
        guard event.clickCount == 1, armedAtPress, let window else { return }
        while true {
            guard let next = window.nextEvent(
                matching: [.leftMouseUp, .leftMouseDragged],
                until: Date(timeIntervalSinceNow: 0.25),
                inMode: .eventTracking,
                dequeue: true
            ) else {
                if !window.isVisible || NSEvent.pressedMouseButtons & 1 == 0 { return }
                continue
            }
            guard next.type == .leftMouseUp else { continue }
            let point = contentDocumentView.convert(next.locationInWindow, from: nil)
            act(SidebarButtonClick(
                pressed: region, released: hitArea(at: point)?.region, clickCount: event.clickCount,
                armedAtPress: armedAtPress, armedAtRelease: isApprovalButtonArmed(key)
            ), at: next.timestamp)
            return
        }
    }

    /// VoiceOver's press on a button: a single click, released where the
    /// button is now, armed as a click must be. Whether it acted.
    func pressApprovalButton(_ region: SidebarHitRegion) -> Bool {
        guard let key = Self.armedButtonKey(for: region) else { return false }
        let armed = isApprovalButtonArmed(key)
        return act(SidebarButtonClick(
            pressed: region, released: hitAreas.first { Self.armedButtonKey(for: $0.region) == key }?.region, clickCount: 1,
            armedAtPress: armed, armedAtRelease: armed
        ), at: ProcessInfo.processInfo.systemUptime)
    }

    /// What a press on a button released on `released` does, by its rules
    /// (`approvalClickDecision`, `resumeClick`, `interruptClick`,
    /// `typeNowClick`, `deferredResumeClick`, `turnAnswerClick`,
    /// `missionAnswerClick`). Whether it acted.
    @discardableResult
    private func act(_ click: SidebarButtonClick, at time: TimeInterval) -> Bool {
        let button = Self.armedButtonKey(for: click.pressed).flatMap { approvalButtonViews[$0] }
        if let decision = Self.approvalClickDecision(click) {
            lastButtonActionAt = time
            onPermissionDecision?(decision.workspaceIndex, decision.columnIndex, decision.requestID, decision.behavior)
        } else if let resume = Self.resumeClick(click) {
            lastButtonActionAt = time
            onAgentResume?(resume.workspaceIndex, resume.columnIndex, resume.failedAt)
        } else if let interrupt = Self.interruptClick(click) {
            lastButtonActionAt = time
            onAgentInterrupt?(interrupt.workspaceIndex, interrupt.columnIndex, interrupt.since)
        } else if let offer = Self.contextOfferClick(click) {
            lastButtonActionAt = time
            onContextOffer?(offer.workspaceIndex, offer.columnIndex, offer.choice)
        } else if let budget = Self.budgetChoiceClick(click) {
            lastButtonActionAt = time
            onBudgetChoice?(budget.workspaceID, budget.choice)
        } else if let workspaceIndex = Self.cloudActionClick(click) {
            lastButtonActionAt = time
            onWorkspaceAction?(.resumeHere, workspaceIndex)
        } else if let workspaceIndex = Self.wakeOfferClick(click) {
            lastButtonActionAt = time
            onWorkspaceAction?(.wakeNow, workspaceIndex)
        } else if let handoff = Self.handoffClick(click) {
            lastButtonActionAt = time
            onWorkspaceAction?(.continueWithOtherAgent(handoff.offer), handoff.workspaceIndex)
        } else if let talk = Self.talkChoiceClick(click) {
            lastButtonActionAt = time
            onWorkspaceAction?(talk.allows ? .allowQuestion(talk.questionID) : .declineQuestion(talk.questionID), talk.workspaceIndex)
        } else if let typeNow = Self.typeNowClick(click) {
            lastButtonActionAt = time
            onMissionTypeNow?(typeNow.workspaceIndex, typeNow.columnIndex, typeNow.since)
        } else if let resume = Self.deferredResumeClick(click) {
            lastButtonActionAt = time
            onDeferredAgentResume?(resume.workspaceIndex, resume.columnIndex, resume.columnID)
        } else if let answer = Self.turnAnswerClick(click) {
            lastButtonActionAt = time
            if lastInfos.contains(where: { $0.isResident && $0.columns.contains { $0.id == answer.question.columnID } }) { pressDown(button) }
            onTurnAnswer?(answer.question, answer.answer, button)
        } else if let answer = Self.missionAnswerClick(click) {
            lastButtonActionAt = time
            onMissionAnswer?(answer, button)
        } else {
            return false
        }
        return true
    }
}
