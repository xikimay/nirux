import AppKit
import XCTest
@testable import Nirux

/// One request in the glass interface's inbox and callout
/// (docs/design/glass-interface.md).
@MainActor
final class RequestCardViewTests: XCTestCase {
    static func approval(
        _ text: String, id: String? = nil, sent: PermissionApproval.Behavior? = nil, now: TimeInterval = 11
    ) -> SidebarPermissionApproval? {
        var request = AgentPermissionRequest(toolName: "Bash", summary: text, key: "k", agentID: nil, sessionID: "s", requestedAt: 0)
        var ticket = PermissionApprovalTicket(requestID: id ?? "r-\(text)", deadline: 100, text: text)
        ticket.sent = sent
        ticket.sentAt = sent.map { _ in 10 }
        request.approval = ticket
        return SidebarPermissionApproval(request, now: now)
    }

    static func request(_ kind: WaitingRequest.Kind, task: String = "a", title: String? = nil, waited: String = "1m") -> WaitingRequest {
        WaitingRequest(
            taskID: "task-\(task)", columnID: UUID(), taskTitle: title ?? "Task \(task)",
            icon: StateIcon(.needsYou(.command), stage: 1), waited: waited, kind: kind
        )
    }

    private func card(_ kind: WaitingRequest.Kind, trailing: RequestCardView.Trailing = .waited, width: CGFloat = 372) -> RequestCardView {
        let card = RequestCardView(trailing: trailing)
        card.show(Self.request(kind))
        card.frame = NSRect(x: 0, y: 0, width: width, height: card.fittingHeight(width: width))
        card.layoutSubtreeIfNeeded()
        return card
    }

    /// The answers in VoiceOver's order (the views'), which is also left to
    /// right.
    private func answers(_ card: RequestCardView) -> [String] {
        let buttons = card.subviews.compactMap { $0 as? NiruxButton }.filter { card.answerButtons.values.contains($0) }
        XCTAssertEqual(buttons.map(\.frame.minX), buttons.map(\.frame.minX).sorted(), "read left to right")
        return buttons.map(\.title)
    }

    /// Each kind shows the rows' answers in their order, or what stands in
    /// for them and the way to the terminal; VoiceOver names who asks.
    func testEachKindShowsItsAnswers() throws {
        let question = SidebarTurnQuestion(text: "Shall I merge it?", turnEndedAt: 5, isYesNo: true, columnID: UUID())
        let open = SidebarTurnQuestion(text: "Which branch?", turnEndedAt: 5, isYesNo: false, columnID: UUID())
        let mission = SidebarMissionQuestion(questionID: "q", parentTitle: "Lead", text: "Which base?", handOff: .parentClosed)

        let allow = card(.permission(try XCTUnwrap(Self.approval("npm test"))))
        XCTAssertEqual(answers(allow), ["Deny", "Allow"])
        XCTAssertEqual(allow.answerButtons[.permission(.allow)]?.kind, .primary)
        XCTAssertEqual(allow.answerButtons[.permission(.allow)]?.cell?.accessibilityLabel(), "Allow once Bash: npm test")
        XCTAssertEqual(allow.verbLabel.stringValue, "wants to run")
        XCTAssertTrue(allow.terminalButton.isHidden)
        let asks = card(.question(question))
        XCTAssertEqual(answers(asks), ["Dismiss", "Reply…", "No", "Yes"])
        XCTAssertEqual(asks.textLabel.accessibilityLabel(), "Claude asks: Shall I merge it?")
        XCTAssertEqual(answers(card(.question(open))), ["Dismiss", "Reply…"])
        var listed = open
        listed.choices = (1...5).map { TurnEndChoice(marker: "\($0).", text: "Option \($0)") }
        let options = card(.question(listed))
        let labels = options.choicesView.subviews.compactMap { $0 as? NSTextField }
        XCTAssertEqual(labels.compactMap(\.toolTip), (1...5).map { "\($0). Option \($0)" }, "every choice, under its marker, as the row lists them")
        XCTAssertTrue(labels.allSatisfy { options.choicesView.bounds.contains($0.frame) }, "inside their place")
        XCTAssertEqual(labels.map(\.frame.minY), labels.map(\.frame.minY).sorted(by: >), "top down")
        XCTAssertGreaterThan(options.frame.height, card(.question(open)).frame.height)
        let width = options.frame.width
        let fewer = options.fittingHeight(width: width)
        let more = SidebarTurnQuestion(
            text: "Which one first?", turnEndedAt: 6, isYesNo: false, columnID: UUID(),
            choices: (1...6).map { TurnEndChoice(marker: "\($0).", text: "Option \($0)") }
        )
        options.show(Self.request(.question(more)))
        XCTAssertGreaterThan(options.fittingHeight(width: width), fewer, "a new question is measured again")
        options.frame.size.height = options.fittingHeight(width: width)
        options.layoutSubtreeIfNeeded()
        XCTAssertEqual(options.choicesView.subviews.count, 6, "its choices laid out again at the same width")
        let reply = card(.mission(mission))
        XCTAssertEqual(answers(reply), ["Dismiss", "Reply…"])
        XCTAssertEqual(reply.textLabel.accessibilityLabel(), "The agent asks: Which base?")

        let sending = card(.permission(try XCTUnwrap(Self.approval("npm test", sent: .allow))))
        XCTAssertTrue(sending.answerButtons.isEmpty)
        XCTAssertEqual(sending.noteLabel.stringValue, "Allowing…")
        XCTAssertTrue(sending.terminalButton.isHidden)
        let lost = card(.permission(try XCTUnwrap(Self.approval("npm test", sent: .allow, now: 16))))
        XCTAssertEqual(lost.noteLabel.stringValue, "Not delivered — answer in the terminal")
        XCTAssertFalse(lost.terminalButton.isHidden, "the inbox leads to the terminal")
        let dialog = card(.dialog(question: "Which model?", more: 1))
        XCTAssertTrue(dialog.answerButtons.isEmpty)
        XCTAssertEqual(dialog.noteLabel.stringValue, "1 more question in the terminal")
        XCTAssertFalse(dialog.terminalButton.isHidden)
        XCTAssertTrue(card(.dialog(question: "Which model?", more: 0), trailing: .openTask).terminalButton.isHidden, "the callout has it on top")
        let trust = card(.terminal("Trust this folder?"))
        XCTAssertEqual(trust.noteLabel.stringValue, "Answer in the terminal")
        XCTAssertEqual(trust.textLabel.accessibilityLabel(), "The terminal asks: Trust this folder?")
    }

    /// Nirux's own card: a box for each of several lines, none for one that
    /// came ticked; a tick changes neither the boxes nor their place.
    func testAnAsksLinesHaveTheirTicks() throws {
        @MainActor func ask(_ lines: [AskCard.Line]) -> AskCard {
            AskCard(subject: .init(kind: "lamp", scope: "hall"), verb: "wants to change", question: "Change it?", text: "In the hall.",
                    warnings: ["It is late."], lines: lines, yes: "Change", review: "Look…")
        }
        let dim = AskCard.Line(id: "dim@1", thing: "dim", title: "Dim it", detail: "now")
        let one = card(.ask(id: "1", ask([dim])))
        XCTAssertEqual(one.askLines.boxes.count, 0)
        XCTAssertEqual(answers(one), ["Look…", "Not Now", "Change"])
        XCTAssertEqual(one.verbLabel.stringValue, "wants to change")
        XCTAssertEqual(card(.ask(id: "1", ask([AskCard.Line(id: "dim@1", thing: "dim", title: "Dim it", startsTicked: false)]))).askLines.boxes.count, 1,
                       "a line that came unticked needs its box")

        var several = ask([dim, AskCard.Line(id: "paint@1", thing: "paint", title: "Paint it", warnings: ["For good."])])
        let two = card(.ask(id: "2", several), width: 280)
        XCTAssertEqual(two.askLines.boxes.keys.sorted(), ["dim@1", "paint@1"])
        XCTAssertTrue(two.askLines.subviews.allSatisfy { two.askLines.bounds.contains($0.frame) }, "inside their place")
        XCTAssertEqual(two.askLines.subviews.map(\.frame.minY), two.askLines.subviews.map(\.frame.minY).sorted(), "top down")
        let box = try XCTUnwrap(two.askLines.boxes["dim@1"])
        XCTAssertEqual(box.accessibilityHelp(), "now")
        several.lines[0].isTicked = false
        two.show(Self.request(.ask(id: "2", several)))
        XCTAssertTrue(two.askLines.boxes["dim@1"] === box)
        XCTAssertEqual(box.state, .off)
        XCTAssertEqual(two.answerButtons[.ask(.yes)]?.cell?.accessibilityLabel(), "Change Paint it")

        several.lines.removeLast()
        let left = card(.ask(id: "3", several))
        XCTAssertEqual(left.askLines.boxes.count, 1, "alone since, its tick off: the box puts it back")
        several.lines[0].isTicked = true
        left.show(Self.request(.ask(id: "3", several)))
        XCTAssertEqual(left.askLines.boxes["dim@1"]?.state, .on, "not taken from under the pointer")
    }

    /// An answer takes a single click on a button its container armed, and
    /// says which; the buttons stay while the wait ticks; "Open task"
    /// ignores a double-click's second press too.
    func testAnAnswerTakesOneArmedClick() throws {
        let card = card(.permission(try XCTUnwrap(Self.approval("npm test"))))
        var armed = false, answered: [RequestChoice] = []
        card.canAnswer = { _ in armed }
        card.onAnswer = { choice, _ in answered.append(choice) }
        let allow = try XCTUnwrap(card.answerButtons[.permission(.allow)])
        func event(_ type: NSEvent.EventType, _ count: Int) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                context: nil, eventNumber: 0, clickCount: count, pressure: 1
            ))
        }
        XCTAssertEqual(allow.acceptsPress?(try event(.leftMouseDown, 1)), false, "not armed: the press does nothing")
        allow.performClick(nil)
        XCTAssertEqual(answered, [], "nor the release")
        armed = true
        XCTAssertEqual(allow.acceptsPress?(try event(.leftMouseDown, 1)), true)
        XCTAssertEqual(allow.acceptsPress?(try event(.leftMouseDown, 2)), false, "the second press of a double-click does nothing")
        allow.performClick(nil)
        XCTAssertEqual(answered, [.permission(.allow)])

        var later = try XCTUnwrap(card.request)
        later.waited = "2m"
        card.show(later)
        XCTAssertTrue(card.answerButtons[.permission(.allow)] === allow, "the minute ticks, the buttons stay")
        XCTAssertEqual(card.terminalButton.acceptsPress?(try event(.leftMouseDown, 2)), false)

        // Pressed on one request, released after another (the same buttons)
        // took the card: nothing answers.
        XCTAssertEqual(allow.acceptsPress?(try event(.leftMouseDown, 1)), true)
        card.show(Self.request(.permission(try XCTUnwrap(Self.approval("npm test", id: "other"))), task: "b"))
        allow.performClick(nil)
        XCTAssertEqual(answered.count, 1, "the press was on the first request")
        XCTAssertEqual(allow.acceptsPress?(try event(.leftMouseDown, 1)), true)
        allow.performClick(nil)
        XCTAssertEqual(answered.count, 2, "pressed and released on the same one")

        // A press released off the button answers nothing, and is over: a
        // later VoiceOver press on another request answers it.
        XCTAssertEqual(allow.acceptsPress?(try event(.leftMouseDown, 1)), true)
        allow.pressEnded?()
        card.show(Self.request(.permission(try XCTUnwrap(Self.approval("npm test", id: "third"))), task: "c"))
        allow.performClick(nil)
        XCTAssertEqual(answered.count, 3)
    }

    /// The command shows whole, every character, wrapped to fit its box; a
    /// long question wraps; the header gives way without overlapping.
    func testTheCommandIsWholeAndTheHeaderGivesWay() throws {
        let command = "rm -rf ./build && npm ci && npm run build -- --mode production --out ./dist/apps/web"
        let narrow = card(.permission(try XCTUnwrap(Self.approval(command))), width: 300)
        _ = narrow.fittingHeight(width: 500)
        XCTAssertGreaterThan(narrow.commandLines.count, 1, "measuring wider leaves the box as laid out")
        XCTAssertEqual(narrow.commandLines.joined(), command)
        let characterWidth = ("0" as NSString).size(withAttributes: [.font: SidebarExpandedMetrics.approvalFont]).width
        let widest = CGFloat(narrow.commandLines.map(\.count).max() ?? 0) * characterWidth
        XCTAssertLessThanOrEqual(widest, narrow.commandLabel.frame.width - 4, "no character cut at the edge")
        XCTAssertGreaterThanOrEqual(narrow.box.frame.height, CGFloat(narrow.commandLines.count) * SidebarExpandedMetrics.approvalLineHeight)

        let asks = card(.question(SidebarTurnQuestion(
            text: String(repeating: "Shall I switch the invoices to the receipts' font stack? ", count: 3),
            turnEndedAt: 5, isYesNo: true, columnID: UUID()
        )), width: 300)
        let lineHeight = NSLayoutManager().defaultLineHeight(for: try XCTUnwrap(asks.textLabel.font))
        XCTAssertGreaterThan(asks.textLabel.frame.height, 2 * lineHeight, "a long question wraps")

        let long = RequestCardView(trailing: .waited)
        long.show(Self.request(.terminal("Trust this folder?"), title: String(repeating: "Checkout rounding ", count: 6)))
        long.frame = NSRect(x: 0, y: 0, width: 300, height: long.fittingHeight(width: 300))
        long.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(long.titleLabel.frame.maxX, long.verbLabel.frame.minX)
        XCTAssertLessThanOrEqual(long.verbLabel.frame.maxX, long.waitedLabel.frame.minX)
        XCTAssertGreaterThan(long.verbLabel.frame.width, 0, "the verb stays")
        XCTAssertLessThanOrEqual(long.waitedLabel.frame.maxX, 300 - RequestCardView.padding)
    }
}
