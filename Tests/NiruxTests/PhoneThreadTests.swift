import NiruxCore
import XCTest
@testable import NiruxPhoneModel

final class PhoneThreadTests: XCTestCase {
    private let question = NiruxCloud.Wait(id: "paper", ask: .reply(said: "Quel papier ?"), answered: false)
    private let permission = NiruxCloud.Wait(id: "print", ask: .permission(tool: "Print", summary: "Carnet"), answered: false)

    private func state(
        _ status: NiruxCloud.Status?, owner: NiruxCloud.Side = .mac, waits: [NiruxCloud.Wait] = [], sent: Set<String> = []
    ) -> ThreadState {
        ThreadState(owner: owner, status: status, waits: waits, dialogOnMac: false) { $0.answered || sent.contains($0.id) }
    }

    func testQuoteUsesOneLineAndPreservesTheExistingDraft() throws {
        let first = try XCTUnwrap(ThreadQuote(" \nOn avait des jours bleus,\nLa mer au bord des yeux."))
        let second = try XCTUnwrap(ThreadQuote("Le soir a pris la mer"))
        let original = "Oui, les deux.\n\nGarde la ponctuation."
        let draft = first.adding(to: original)
        XCTAssertEqual(draft, "> «On avait des jours bleus,»\n\n" + original)
        XCTAssertEqual(ThreadQuote.removing(from: draft), original)
        XCTAssertFalse(ReplyPhotos().canSend(first.adding(to: " ")))
        XCTAssertTrue(ReplyPhotos().canSend(draft))
        XCTAssertEqual(second.adding(to: draft), second.adding(to: original))
        XCTAssertEqual(ThreadQuote.removing(from: "> A Markdown quote\n\nBody"), "> A Markdown quote\n\nBody")
        XCTAssertNil(ThreadQuote("\t \n"))
        XCTAssertEqual(ThreadQuote(String(repeating: "é", count: 300))?.line.count, 160)
    }

    func testASentQuoteLeavesItsBodyAndOtherChevronsAlone() throws {
        let quote = try XCTUnwrap(ThreadQuote("On avait des jours bleus,"))
        let sent = ThreadQuote.split(quote.adding(to: "Oui.\n\nLes deux."))
        XCTAssertEqual(sent.quote, "«On avait des jours bleus,»")
        XCTAssertEqual(sent.body, "Oui.\n\nLes deux.")
        let besidePhoto = ThreadQuote.split(quote.adding(to: "").trimmingCharacters(in: .whitespacesAndNewlines))
        XCTAssertEqual(besidePhoto.quote, "«On avait des jours bleus,»")
        XCTAssertEqual(besidePhoto.body, "")
        for text in ["> A Markdown quote\n\nBody", "a > b", "> «one»\nnext line", "", "Oui"] {
            XCTAssertNil(ThreadQuote.split(text).quote)
            XCTAssertEqual(ThreadQuote.split(text).body, text)
        }
    }

    func testOnlyADeliveredReplyMarksItsQuestionAnswered() {
        func history(closedBy by: Int?) -> ThreadHistory {
            ThreadHistory([
                .init(seq: 1, data: .message(from: .agent, text: "Quel papier ?", answers: nil)), .init(seq: 2, data: .waitOpened("q")),
                .init(seq: 3, data: .message(from: .user, text: "Mat", answers: "q")), .init(seq: 4, data: .waitClosed("q", by: by))
            ])
        }
        XCTAssertEqual(history(closedBy: 3).answered, [1])
        XCTAssertTrue(history(closedBy: nil).answered.isEmpty)
        XCTAssertTrue(history(closedBy: 9).answered.isEmpty)
    }

    func testADiffMarksItsChangedLinesOnly() {
        let lines = "--- a.swift\n+++ b.swift\n- sleep(1)\n+ wait()\n  done".split(separator: "\n")
        XCTAssertEqual(lines.map(ThreadBlock.change), [nil, nil, .removed, .added, nil])
    }

    func testQuietOrHiddenTurnKeepsLegacyDeliveryAndDirectInputWithoutARequestOrReceipt() {
        let target = NiruxCloud.DirectTarget(target: UUID(), mode: .send)
        for owner: NiruxCloud.Side in [.mac, .cloud] {
            let state = ThreadState(owner: owner, status: .idle, waits: [question], dialogOnMac: false, suggests: { _ in false }) { $0.answered }
            XCTAssertEqual(state.activity, .idle)
            XCTAssertNil(state.question)
            XCTAssertEqual(state.input, owner == .mac ? .reply(question) : .message)
            XCTAssertTrue(state.available)
        }
        let direct = ThreadState(owner: .mac, status: .idle, waits: [question, permission], target: target,
                                 dialogOnMac: false, suggests: { _ in false }) { $0.answered }
        XCTAssertEqual(direct.activity, .asking)
        XCTAssertNil(direct.question)
        XCTAssertEqual(direct.input, .direct(target))
    }

    func testPinnedMessageAndReplyNeverSwitchWhenQuestionsArriveOrClose() {
        let target = NiruxCloud.DirectTarget(target: UUID(), mode: .send)
        let active = ThreadState(owner: .mac, status: .working, waits: [permission, question], target: target, dialogOnMac: false) { $0.answered }
        XCTAssertEqual(active.input, .direct(target))
        XCTAssertEqual(active.question, question)
        XCTAssertNil(active.reply)
        let closed = ThreadState(owner: .mac, status: .idle, waits: [], target: target, selection: .reply(question), dialogOnMac: false) { $0.answered }
        XCTAssertEqual(closed.input, .reply(question))
        XCTAssertFalse(closed.available)
        XCTAssertEqual(closed.free, .direct(target))
        let moved = ThreadState(owner: .cloud, status: .idle, waits: [question], selection: active.input, dialogOnMac: false) { $0.answered }
        XCTAssertFalse(moved.available)
        XCTAssertEqual(moved.input, .direct(target))
        let changed = NiruxCloud.DirectTarget(target: UUID(), mode: .send)
        let other = ThreadState(owner: .mac, status: .idle, waits: [], target: changed, selection: active.input, dialogOnMac: false) { $0.answered }
        XCTAssertFalse(other.available)
        XCTAssertEqual(other.input, active.input)
    }

    func testADialogInTheTerminalAsksButTakesNothingFromThePhone() {
        let target = NiruxCloud.DirectTarget(target: UUID(), mode: .send)
        let dialog = ThreadState(owner: .mac, status: .needsYou, waits: [], target: target, dialogOnMac: true) { $0.answered }
        XCTAssertEqual(dialog.activity, .asking)
        XCTAssertEqual(dialog.input, .direct(target), "the draft stays with its destination")
        XCTAssertFalse(dialog.available)
    }

    func testStoppedMacNeedsExplicitResumeOnTheProvenConversation() {
        let target = NiruxCloud.DirectTarget(target: UUID(), mode: .send)
        let stale = ThreadState(owner: .mac, status: .stopped, waits: [question], target: target, dialogOnMac: false) { $0.answered }
        XCTAssertEqual(stale.input, .readOnly)
        let resume = NiruxCloud.DirectTarget(target: target.target, mode: .resume)
        let ready = ThreadState(owner: .mac, status: .stopped, waits: [], target: resume, selection: .direct(target), dialogOnMac: false) { $0.answered }
        XCTAssertEqual(ready.input, .direct(resume))
        XCTAssertTrue(ready.available)
    }

    func testEqualMessagesKeepTheirTwoRowIDsWhenReceiptsAndJournalArriveOutOfOrder() {
        let target = NiruxCloud.DirectTarget(target: UUID(), mode: .send)
        let messages = [UUID(), UUID()].map { NiruxCloud.DirectMessage(id: $0, to: target, text: "Encore", images: []) }
        var notes = PhoneNotes()
        for message in messages {
            notes.edit(message.text, in: "book")
            XCTAssertTrue(notes.stage(message, in: "book"))
        }
        var journal: [NiruxCloud.Entry] = []
        func lines() -> [ThreadHistory.Line] {
            ThreadHistory(journal).lines(NiruxCloud.Moment.timeline(journal), including: notes.letters)
        }
        let ids = messages.map { ThreadHistory.Line.ID.direct($0.id) }
        XCTAssertEqual(lines().map(\.id), ids)
        notes.received(.init(messages[0].id, .queued), in: "book")
        notes.cancel(messages[0].id)
        journal.append(.init(seq: 1, data: .direct(messages[0])))
        XCTAssertEqual(lines().first?.phase, .cancelling)
        notes.received(.init(messages[0].id, .cancelled), in: "book")
        XCTAssertEqual(lines().first?.phase, .recorded(.cancelled))
        journal.append(.init(seq: 2, data: .direct(messages[1])))
        journal.append(.init(seq: 3, data: .receipt(.init(messages[0].id, .cancelled))))
        journal.append(.init(seq: 4, data: .receipt(.init(messages[1].id, .active))))
        notes.reconcile("book", journal: journal)
        XCTAssertTrue(notes.letters.isEmpty)
        XCTAssertEqual(lines().map(\.id), ids)
        XCTAssertEqual(lines().map(\.phase), [.recorded(.cancelled), .recorded(.active)])
    }

    func testDelayedJournalCannotUndoTheReceiptThatWonACancellationRace() throws {
        let target = NiruxCloud.DirectTarget(target: UUID(), mode: .send)
        let outcomes: [NiruxCloud.DirectReceipt.State] = [.claimed, .delivered, .active, .uncertain, .refused]
        for outcome in outcomes {
            var notes = PhoneNotes()
            let message = NiruxCloud.DirectMessage(id: UUID(), to: target, text: "OK", images: [])
            notes.edit(message.text, in: "book")
            XCTAssertTrue(notes.stage(message, in: "book"))
            notes.received(.init(message.id, .queued), in: "book")
            notes.cancel(message.id)
            notes.received(.init(message.id, outcome), in: "book")
            var journal = [NiruxCloud.Entry(seq: 1, data: .direct(message))]
            var states: [NiruxCloud.DirectReceipt.State] = [.claimed]
            if outcome == .active { states.append(.delivered) }
            if outcome != .claimed { states.append(outcome) }
            for state in states {
                journal.append(.init(seq: journal.count + 1, data: .receipt(.init(message.id, state))))
                notes.reconcile("book", journal: journal)
                notes = try JSONDecoder().decode(PhoneNotes.self, from: JSONEncoder().encode(notes))
                notes.cancel(message.id)
                notes.retry(message.id)
                XCTAssertNil(notes.nextLetter("book"))
                let lines = ThreadHistory(journal).lines(NiruxCloud.Moment.timeline(journal), including: notes.letters)
                XCTAssertEqual(lines.map(\.id), [.direct(message.id)])
                XCTAssertEqual(lines.map(\.phase), [.recorded(outcome)], "Journal only through \(state)")
            }
            XCTAssertEqual(notes.letters.isEmpty, outcome != .claimed)
        }
    }

    func testADeclinedMessageKeepsTheReasonThisBuildKnows() throws {
        let known: [(json: String, reason: NiruxCloud.DirectReason?)] = [
            (#","reason":"turn-running""#, .turnRunning), (#","reason":"newer""#, nil), ("", nil)
        ]
        for (json, reason) in known {
            let id = UUID()
            let entry = #"{"seq":1,"type":"direct.receipt","data":{"id":"\#(id)","state":"refused"\#(json)}}"#
            let history = ThreadHistory([try JSONDecoder().decode(NiruxCloud.Entry.self, from: Data(entry.utf8))])
            XCTAssertEqual(history.deliveries[id], .refused, json)
            XCTAssertEqual(history.reasons[id], reason, json)
        }
    }

    func testMacRequiresAnOpenReplyAndNeverTreatsPermissionAsOne() {
        for status: NiruxCloud.Status? in [.working, .idle, .needsYou, .stopped, nil] {
            XCTAssertEqual(state(status).input, .readOnly)
            XCTAssertEqual(state(status, waits: [permission]).input, .readOnly)
        }
        let stopped = state(.stopped, waits: [question])
        XCTAssertEqual(stopped.activity, .stopped)
        XCTAssertEqual(stopped.input, .readOnly)
        let active = state(.working, waits: [permission, question])
        XCTAssertEqual(active.input, .reply(question))
        XCTAssertEqual(active.activity, .asking)
        let sent = state(.needsYou, waits: [question], sent: [question.id])
        XCTAssertEqual(sent.activity, .received)
        XCTAssertEqual(sent.input, .readOnly)
        XCTAssertEqual(state(.working).activity, .working)
    }

    func testCloudTargetsAQuestionOnlyUntilAnswered() {
        XCTAssertEqual(state(.needsYou, owner: .cloud, waits: [question]).input, .reply(question))
        let answered = NiruxCloud.Wait(id: question.id, ask: question.ask, answered: true)
        let pending = state(.needsYou, owner: .cloud, waits: [answered])
        XCTAssertEqual(pending.activity, .received)
        XCTAssertEqual(pending.input, .message)
        XCTAssertEqual(state(.working, owner: .cloud, waits: [permission]).input, .message)
    }

    func testAStoppedOnlineSessionTakesNothingAndKeepsWhatWasWritten() {
        for selection: ThreadState.Input? in [nil, .message] {
            let over = ThreadState(owner: .cloud, status: .stopped, waits: [question], selection: selection, dialogOnMac: false, closing: .over) { $0.answered }
            XCTAssertEqual(over.activity, .stopped)
            XCTAssertEqual(over.input, selection ?? .readOnly)
            XCTAssertFalse(over.available)
        }
        XCTAssertTrue(state(.idle, owner: .cloud).available)
        let ending = ThreadState(owner: .cloud, status: .needsYou, waits: [question], dialogOnMac: false, closing: .goingBack) { $0.answered }
        XCTAssertEqual(ending.input, .readOnly, "nobody reads what is sent before the machine says stopped")
        XCTAssertEqual(ending.activity, .idle)
    }

    func testAMachineReadsNothingFromAStopOrOnceTheMacAsks() throws {
        func closing(_ entries: [NiruxCloud.EntryData], wanted: String = "cloud", _ machine: String = "") throws -> ThreadState.Closing? {
            let task = try JSONDecoder().decode(NiruxCloud.TaskSummary.self, from: Data(
                #"{"id":"t","title":"Invoices","owner":"cloud","wanted":"\#(wanted)","machine":{"id":"m1","name":"box","active":true\#(machine)} }"#.utf8
            ))
            let status = entries.compactMap { if case .status(let status) = $0 { NiruxCloud.Status(rawValue: status) } else { nil } }.last
            return task.closing(.init(entries.enumerated().map { .init(seq: $0.offset + 1, data: $0.element) }), status: status)
        }
        let after = #","machineStopV1":true"#
        let ended: [NiruxCloud.EntryData] = [.status("working"), .unread("stop.requested"), .waitOpened("turn-1"), .status("idle")]
        XCTAssertNil(try closing([.status("working")]))
        XCTAssertEqual(try closing(ended), .over, "it only finishes its turn")
        XCTAssertNil(try closing(ended, after))
        XCTAssertEqual(try closing([.status("stopped")], after), .over, "stopped by an older runner")
        XCTAssertNil(try closing(ended + [.unread("owner.changed"), .status("working")]), "back on a machine since")
        let asked = ended + [.status("stopped"), .unread("owner.requested")]
        XCTAssertEqual(try closing(asked, wanted: "mac", after), .goingBack)
        XCTAssertNil(try closing(asked + [.handBackFailed(reason: "too big"), .status("idle")]), "it goes on there")
        XCTAssertNil(try closing(asked + [.unread("owner.requested"), .status("idle")]), "asked to stay")
    }

    func testPassagesUseMessageAndBlockEvenWhenTheQuestionIDReturns() async throws {
        let journal: [NiruxCloud.Entry] = [
            .init(seq: 1, data: .message(from: .agent, text: "## Carnet\n\n> Les **marées**", answers: nil)),
            .init(seq: 2, data: .waitOpened("paper")),
            .init(seq: 3, data: .waitClosed("paper", by: nil)),
            .init(seq: 4, data: .message(from: .agent, text: "**Marées**\n\nUne voile", answers: nil)),
            .init(seq: 5, data: .waitOpened("paper")),
            .init(seq: 6, data: .message(from: .user, text: "Marées du soir", answers: "paper"))
        ]
        let history = ThreadHistory(journal)
        let before = try XCTUnwrap(NiruxCloud.Digest(Array(journal.prefix(2))).current.first)
        let after = NiruxCloud.Wait(id: "paper", ask: .reply(said: "Marées"), answered: false, opened: 5)
        XCTAssertEqual(history.sequence(for: before), 1)
        XCTAssertEqual(history.sequence(for: after), 4)
        let wrong = NiruxCloud.Wait(id: "other", ask: after.ask, answered: false, opened: after.opened)
        XCTAssertNil(history.sequence(for: wrong))
        XCTAssertEqual(history.latestReply, 4)
        let lines = history.lines(NiruxCloud.Moment.timeline(journal), including: [])
        let hits = await ThreadPassage.find("  marees ", in: lines)
        XCTAssertEqual(hits.map(\.id), [.init(line: .journal(6), block: nil), .init(line: .journal(4), block: 0),
                                       .init(line: .journal(1), block: 1)])
        XCTAssertEqual(hits.map(\.excerpt), ["Marées du soir", "Marées", "Les marées"])
        XCTAssertEqual(hits.map(\.mine), [true, false, false])
        let quote = await ThreadPassage.find("les marees", in: lines)
        XCTAssertEqual(quote.map(\.id), [.init(line: .journal(1), block: 1)])
    }

    func testRepeatedQuestionsAndCompetingRepliesAreIdentifiedByWaitAndSequence() {
        var journal: [NiruxCloud.Entry] = []
        func add(_ data: NiruxCloud.EntryData) { journal.append(.init(seq: journal.count + 1, data: data)) }
        add(.message(from: .agent, text: "Quel papier ?", answers: nil))
        add(.steps([.text("Vérification")], skipped: 0))
        add(.waitOpened("paper"))
        add(.message(from: .user, text: "Mat", answers: "paper"))
        XCTAssertEqual(ThreadHistory(journal).receipts[4], .sent)
        XCTAssertEqual(ThreadHistory(journal).questions["paper"], 1)
        add(.message(from: .user, text: "Satin", answers: "paper"))
        add(.waitClosed("paper", by: 5))
        add(.message(from: .agent, text: "Quel papier ?", answers: nil))
        add(.waitOpened("cover"))
        add(.message(from: .user, text: "Mat", answers: "cover"))
        let history = ThreadHistory(journal)
        XCTAssertEqual(history.questions, ["cover": 7])
        XCTAssertEqual(history.receipts, [4: .missed, 5: .delivered, 9: .sent])
        add(.waitClosed("cover", by: nil))
        XCTAssertEqual(ThreadHistory(journal).receipts[9], .missed)
        add(.waitOpened("empty"))
        XCTAssertTrue(ThreadHistory(journal).questions.isEmpty)
    }

    func testLostResponseOnlyMatchesTheSubmittedWaitAndPhotosAfterSending() {
        let photo = UUID()
        let sent = ThreadSubmission(after: 3, wait: "cover", text: "Mat", images: [photo])
        let message = NiruxCloud.EntryData.message(from: .user, text: "Mat", answers: "cover", images: [photo])
        var journal: [NiruxCloud.Entry] = [
            .init(seq: 3, data: message),
            .init(seq: 4, data: .message(from: .user, text: "Mat", answers: nil, images: [photo])),
            .init(seq: 5, data: .message(from: .user, text: "Mat", answers: "cover"))
        ]
        XCTAssertFalse(sent.recorded(in: journal))
        journal.append(.init(seq: 6, data: message))
        journal.append(.init(seq: 7, data: .waitClosed("cover", by: 6)))
        XCTAssertTrue(sent.recorded(in: journal))
    }

    func testLateEchoOfIdenticalFreeMessageDoesNotConfirmTheNextOne() {
        let second = ThreadSubmission(after: 10, wait: nil, text: "OK", images: [])
        let first = NiruxCloud.Entry(seq: 11, data: .message(from: .user, text: "OK", answers: nil))
        XCTAssertFalse(second.recorded(in: [first]))
    }

    func testRecoveredReplyOnlyClearsTheOriginalDraftIncludingWhitespaceAndPhotoOrder() {
        let photos = [UUID(), UUID()]
        let reply = ThreadSubmission(after: 2, wait: "paper", text: " Mat ", images: photos)
        let echo = NiruxCloud.Entry(seq: 3, data: .message(from: .user, text: "Mat", answers: "paper", images: photos))
        XCTAssertTrue(reply.recorded(in: [echo]))
        XCTAssertTrue(reply.matches(draft: " Mat ", images: photos))
        XCTAssertFalse(reply.matches(draft: "Mat", images: photos))
        XCTAssertFalse(reply.matches(draft: " Mat et blanc", images: photos))
        XCTAssertFalse(reply.matches(draft: " Mat ", images: photos.reversed()))
    }

    func testFormattingKeepsNumberingContinuationPathsLinksAndCode() throws {
        let blocks = ThreadBlock.parse("""
        ## Carnet

        3. **La carte** du [port](https://example.org)
           - Lire `Atlas/Port.swift`
           - Vérifier

        4. Le phare

           Une autre ligne
           à conserver.

        ```swift
        let paper = "Mat"
            // - intact
        ```
        """)
        XCTAssertEqual(blocks.count, 7)
        guard blocks.count == 7 else { return }
        XCTAssertEqual(blocks.first?.style, .heading(2))
        XCTAssertEqual(blocks.map(\.marker), [nil, "3.", "•", "•", "4.", nil, nil])
        XCTAssertEqual(blocks.map(\.depth), [0, 1, 2, 2, 1, 1, 0])
        XCTAssertTrue(blocks[1].content.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        XCTAssertEqual(blocks[1].content.runs.compactMap(\.link).first?.absoluteString, "https://example.org")
        XCTAssertTrue(blocks[2].content.runs.contains { $0.inlinePresentationIntent?.contains(.code) == true })
        XCTAssertEqual(String(blocks[5].content.characters), "Une autre ligne\nà conserver.")
        XCTAssertEqual(blocks[6].style, .code("swift"))
        XCTAssertEqual(String(blocks[6].content.characters), "let paper = \"Mat\"\n    // - intact")
    }

    func testLongQuestionKeepsVersesQuotesAndFormattingOnBothSidesOfATable() throws {
        let long = String(repeating: "La mer se retire. ", count: 800) + "Dernière page."
        let blocks = ThreadBlock.parse("""
        ## Carnet

        > Le **jour** se lève
        > sur le   quai
        >
        > Une voile glisse.

        | Papier | Encre |
        | --- | --- |
        | Mat | [Bleu](https://example.org) |
        | | [Noir](file:///atelier/noir) |

        3. **Vérifier** la marge

        ```swift
        let titre = "**Carnet**"
        ```

        \(long)
        """)
        XCTAssertEqual(blocks.map(\.style), [
            .heading(2), .paragraph, .paragraph, .tableRow(header: true), .tableRow(header: false),
            .tableRow(header: false), .paragraph, .code("swift"), .paragraph
        ])
        guard blocks.count == 9 else { return }
        XCTAssertEqual(blocks.filter(\.quoted).map { String($0.content.characters) }, [
            "Le jour se lève\nsur le   quai", "Une voile glisse."
        ])
        for index in [1, 6] {
            XCTAssertTrue(blocks[index].content.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        }
        XCTAssertEqual(String(blocks[3].content.characters), "Papier  │  Encre")
        XCTAssertEqual(blocks[4].content.runs.compactMap(\.link).map(\.absoluteString), ["https://example.org"])
        XCTAssertTrue(blocks[5].content.runs.compactMap(\.link).isEmpty)
        XCTAssertEqual(String(blocks[5].content.characters), "—  │  Noir (file:///atelier/noir)")
        XCTAssertEqual(blocks[6].marker, "3.")
        XCTAssertEqual(String(blocks[7].content.characters), #"let titre = "**Carnet**""#)
        XCTAssertEqual(String(blocks[8].content.characters), long)
    }

    func testShortQuestionAndTableAtEndKeepTheLastRow() {
        let short = ThreadBlock.parse("Quel **papier** ?")
        XCTAssertEqual(short.map { String($0.content.characters) }, ["Quel papier ?"])
        let rows = ThreadBlock.parse("""
        | A | B | C |
        |---|---|---|
        | 1 |   | 3 |
        | 4 | 5 |   |
        """)
        XCTAssertEqual(rows.map { $0.cells.map { String($0.characters) } }, [["A", "B", "C"], ["1", "—", "3"], ["4", "5", "—"]])
        XCTAssertEqual(rows.map { String($0.content.characters) }, ["A  │  B  │  C", "1  │  —  │  3", "4  │  5  │  —"])
    }

    func testLocalLinksRemainCopyableAndLongTextIsNotTruncated() throws {
        let path = "/Atelier/Planche%201/Port.swift"
        let long = String(repeating: "longue légende ", count: 800)
        let blocks = ThreadBlock.parse("[Port](\(path))\n\n\(long)fin")
        XCTAssertEqual(String(try XCTUnwrap(blocks.first).content.characters), "Port (/Atelier/Planche 1/Port.swift)")
        XCTAssertNil(blocks.first?.content.link)
        XCTAssertEqual(String(try XCTUnwrap(blocks.last).content.characters), long + "fin")
    }
}
