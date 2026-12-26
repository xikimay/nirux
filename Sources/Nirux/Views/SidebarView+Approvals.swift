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

/// What a row offers, pressed: its action, or nil for the menu of all of it.
struct SidebarOfferClick: Equatable {
    let workspaceID: String
    let action: SidebarRowAction?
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

    /// The `approvalButtonViews` key of a button region; nil for anything else.
    static func armedButtonKey(for region: SidebarHitRegion) -> String? {
        switch region {
        case let .permissionDecision(_, _, requestID, behavior):
            return SidebarHoverTarget.approvalButtonKey(requestID: requestID, behavior: behavior)
        case let .offer(_, workspaceID, action):
            return SidebarHoverTarget.offerButtonKey(workspaceID: workspaceID, action: action)
        case let .talkChoice(_, questionID, allows):
            return SidebarHoverTarget.talkChoiceButtonKey(questionID: questionID, allows: allows)
        case let .turnAnswer(_, _, question, answer):
            return SidebarHoverTarget.turnAnswerButtonKey(question: question, answer: answer)
        case let .missionAnswer(_, _, questionID, accepts):
            return SidebarHoverTarget.missionAnswerButtonKey(questionID: questionID, accepts: accepts)
        default:
            return nil
        }
    }

    /// Scrolling slides buttons under a still pointer: every button waits
    /// its delay again.
    func restartApprovalArming() {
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

    /// What a click on a row's offer presses, if anything: the same rules, for the same task and action.
    static func offerClick(_ click: SidebarButtonClick) -> SidebarOfferClick? {
        guard case let (.offer(_, pressedTask, pressedAction), .offer(_, releasedTask, releasedAction))? = click.regions,
              releasedTask == pressedTask, releasedAction == pressedAction else { return nil }
        return SidebarOfferClick(workspaceID: releasedTask, action: releasedAction)
    }

    /// The row and question whose Not Now or Allow a click presses, if
    /// any: the same rules, for the same question and button.
    static func talkChoiceClick(_ click: SidebarButtonClick) -> (workspaceIndex: Int, questionID: String, allows: Bool)? {
        guard case let (.talkChoice(_, pressedQuestion, pressedAllows),
                        .talkChoice(workspaceIndex, releasedQuestion, releasedAllows))? = click.regions,
              releasedQuestion == pressedQuestion, releasedAllows == pressedAllows else { return nil }
        return (workspaceIndex, releasedQuestion, releasedAllows)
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
    /// act: the rebuild may have put anything there (a question's block
    /// goes away, the card below moves up). It does nothing.
    static func isLeftoverPress(clickCount: Int, at time: TimeInterval, after action: TimeInterval) -> Bool {
        clickCount > 1 && time - action < NSEvent.doubleClickInterval
    }

    /// A press on an armed button acts only on its release (`act(pressed:released:…)`), never on the press. The
    /// loop also keeps the press from moving the window.
    func trackApprovalClick(_ region: SidebarHitRegion, event: NSEvent) {
        guard let key = Self.armedButtonKey(for: region) else { return }
        // The click that brings the app forward comes before any hover.
        let armedAtPress = isApprovalButtonArmed(key) && approvalButtonViews[key]?.isDrawn == true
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

    /// What a press on a button released on `released` does, by its rules. Whether it acted.
    @discardableResult
    private func act(_ click: SidebarButtonClick, at time: TimeInterval) -> Bool {
        let button = Self.armedButtonKey(for: click.pressed).flatMap { approvalButtonViews[$0] }
        if let decision = Self.approvalClickDecision(click) {
            lastButtonActionAt = time
            onPermissionDecision?(decision.workspaceIndex, decision.columnIndex, decision.requestID, decision.behavior)
        } else if let offer = Self.offerClick(click) {
            lastButtonActionAt = time
            press(offer, under: button)
        } else if let talk = Self.talkChoiceClick(click) {
            lastButtonActionAt = time
            onWorkspaceAction?(talk.allows ? .allowQuestion(talk.questionID) : .declineQuestion(talk.questionID), talk.workspaceIndex)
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
