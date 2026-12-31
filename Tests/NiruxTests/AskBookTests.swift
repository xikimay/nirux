import XCTest
@testable import Nirux

/// The asks of one space (docs/design/agreements.md, "The card"), without a
/// window.
final class AskBookTests: XCTestCase {
    private static let asker = Ask.Asker(workspaceID: "w", agentUUID: "a")
    private static let day: TimeInterval = 24 * 3600

    private static func card(_ lines: String..., about subject: Ask.Subject = Ask.Subject(kind: "lamp", scope: "hall")) -> AskCard {
        AskCard(
            subject: subject, verb: "wants to change", question: "Change the lamps?", text: "In the hall.",
            lines: lines.map { AskCard.Line(id: $0, thing: String($0.prefix { $0 != "@" }), title: $0) }, yes: "Change"
        )
    }

    private func ask(_ book: inout AskBook, _ card: AskCard, id: String, again: Bool = false, following: String? = nil, at time: TimeInterval = 0) -> AskOutcome {
        book.ask(card, by: Self.asker, id: id, again: again, following: following, at: time)
    }

    func testANoHoldsForItsVersionNinetyDays() {
        var book = AskBook([])
        XCTAssertEqual(ask(&book, Self.card("dim@1"), id: "one"), .asked(inPlaceOf: []))
        XCTAssertNotNil(book.answer("one", isYes: false, at: 10))
        XCTAssertEqual(ask(&book, Self.card("dim@1", "paint@1"), id: "two", at: 20), .refused(lines: ["dim@1"], at: 10))
        XCTAssertEqual(ask(&book, Self.card("dim@2"), id: "three", at: 20), .asked(inPlaceOf: []), "another version")
        XCTAssertEqual(ask(&book, Self.card("dim@1"), id: "four", again: true, at: 30), .asked(inPlaceOf: ["dim@2"]), "the user brought it up")
        XCTAssertNotNil(book.answer("four", isYes: true, at: 40))
        book.settle("four", yes: [], no: [], at: 50)
        XCTAssertEqual(ask(&book, Self.card("dim@1"), id: "five", at: 60), .asked(inPlaceOf: []), "their last word is a yes")
        XCTAssertNotNil(book.answer("five", isYes: false, at: 70))
        XCTAssertEqual(ask(&book, Self.card("dim@1"), id: "six", at: 70 + 91 * Self.day), .asked(inPlaceOf: []))
    }

    /// Asked again at the user's word, it stays asked when the agent adds to the card.
    func testAnOldNoDoesntCloseWhatWaits() {
        var book = AskBook([])
        _ = ask(&book, Self.card("dim@1"), id: "one")
        XCTAssertNotNil(book.answer("one", isYes: false, at: 10))
        _ = ask(&book, Self.card("dim@1"), id: "two", again: true, at: 20)
        XCTAssertEqual(ask(&book, Self.card("dim@1", "paint@1"), id: "three", at: 30), .asked(inPlaceOf: []))
        XCTAssertNotNil(book.answer("three", isYes: false, at: 40))
        XCTAssertEqual(ask(&book, Self.card("dim@1"), id: "four", at: 50), .refused(lines: ["dim@1"], at: 40))
    }

    func testAnotherCardKeepsTheUsersTicks() {
        var book = AskBook([])
        XCTAssertEqual(ask(&book, Self.card("dim@1", "paint@1"), id: "one"), .asked(inPlaceOf: []))
        book.tick("paint@1", of: "one")
        XCTAssertEqual(ask(&book, Self.card("dim@1", "paint@1"), id: "two"), .alreadyAsked(since: 0), "their ticks make it no other card")
        XCTAssertEqual(ask(&book, Self.card("dim@2", "paint@2"), id: "two", following: "one"), .asked(inPlaceOf: ["dim@1", "paint@1"]))
        XCTAssertEqual(book["one"]?.end, .replaced)
        let answered = book.answer("two", isYes: true, at: 10)
        XCTAssertEqual(answered?.ask.yes, ["dim@2"])
        XCTAssertEqual(answered?.ask.no, ["paint@2"], "its new version doesn't tick it again")
        XCTAssertEqual(answered?.card.lines.map(\.id), ["dim@2"])
    }

    /// Their tick was for what the line said then.
    func testATickGoesWhenItsLineWarnsOfMore() {
        func card(_ warnings: String...) -> AskCard {
            var card = Self.card("dim@1")
            card.lines = [AskCard.Line(id: "dim@1", thing: "dim", title: "Dim", warnings: warnings, startsTicked: false)]
            return card
        }
        var book = AskBook([])
        _ = ask(&book, card("Hot."), id: "one")
        book.tick("dim@1", of: "one")
        _ = ask(&book, card("Hot.", "Loud."), id: "two")
        XCTAssertEqual(book.cards["two"]?.lines.map(\.isTicked), [false])
        book.tick("dim@1", of: "two")
        _ = ask(&book, card("Loud."), id: "three")
        XCTAssertEqual(book.cards["three"]?.lines.map(\.isTicked), [true])
    }

    /// The answer goes to who asks now: the first agent may be gone.
    func testAnotherAgentsSameCardIsTheirs() {
        var book = AskBook([])
        let card = Self.card("dim@1", "paint@1"), other = Ask.Asker(workspaceID: "w", agentUUID: "b")
        _ = ask(&book, card, id: "one")
        book.tick("paint@1", of: "one")
        XCTAssertEqual(book.ask(card, by: other, id: "two", again: false, following: nil, at: 1), .asked(inPlaceOf: []))
        XCTAssertEqual(book.open.map(\.asker), [other])
        XCTAssertEqual(book.answer("two", isYes: true, at: 2)?.ask.yes, ["dim@1"], "with the user's ticks")
        XCTAssertEqual(book.untold(at: 2).map(\.id), [])
    }

    func testATickPutForAnotherAgentIsNotTheirs() {
        var card = Self.card("dim@1"), book = AskBook([])
        card.lines = [AskCard.Line(id: "dim@1", thing: "dim", title: "Dim", startsTicked: false)]
        _ = ask(&book, card, id: "one")
        book.tick("dim@1", of: "one")
        _ = book.ask(card, by: .init(workspaceID: "w", agentUUID: "b"), id: "two", again: false, following: nil, at: 10)
        XCTAssertEqual(book.cards["two"]?.lines.map(\.isTicked), [false])
    }

    func testAYesNeedsATick() {
        var book = AskBook([])
        XCTAssertEqual(ask(&book, Self.card("dim@1"), id: "one"), .asked(inPlaceOf: []))
        book.tick("dim@1", of: "one")
        XCTAssertNil(book.answer("one", isYes: true, at: 10))
        XCTAssertEqual(book.open.map(\.id), ["one"])
    }

    /// What the file says was agreed is a record: this run asks again.
    func testAYesOfAnotherRunIsNone() {
        var earlier = AskBook([])
        XCTAssertEqual(ask(&earlier, Self.card("dim@1"), id: "one"), .asked(inPlaceOf: []))
        XCTAssertNotNil(earlier.answer("one", isYes: true, at: 10))
        XCTAssertEqual(ask(&earlier, Self.card("dim@1"), id: "two"), .alreadyAsked(since: 0), "its click is being followed")
        XCTAssertEqual(ask(&earlier, Self.card("paint@1"), id: "two"), .beingAnswered(lines: ["dim@1"]), "it says nothing of this one")

        var book = AskBook(earlier.asks)
        XCTAssertEqual(book.clicked, [])
        XCTAssertEqual(book.leftOver.map(\.id), ["one"])
        XCTAssertEqual(ask(&book, Self.card("dim@1"), id: "two", again: true, following: "one", at: 20), .asked(inPlaceOf: []))
        XCTAssertEqual(book.leftOver, [])
        XCTAssertEqual(book.untold(at: 20), [], "asked again: the agent still waits for one answer")

        var other = AskBook(earlier.asks)
        XCTAssertEqual(ask(&other, Self.card("paint@1"), id: "two", at: 20), .asked(inPlaceOf: []))
        XCTAssertEqual(other.untold(at: 20).map(\.id), ["one"], "not asked again: its agent hears of it")
    }

    /// Answered or gone, they leave the card; the user's ticks on the others stay.
    func testLinesLeaveTheOpenCardWhichGoesOn() throws {
        var book = AskBook([])
        XCTAssertEqual(ask(&book, Self.card("dim@1", "paint@1", "fix@1"), id: "one"), .asked(inPlaceOf: []))
        book.tick("paint@1", of: "one")
        var rest = try XCTUnwrap(book.cards["one"])
        rest.lines.removeAll { $0.id == "dim@1" }
        book.take(["dim@1"], off: "one", leaving: rest)
        XCTAssertEqual(book["one"]?.lines, ["paint@1", "fix@1"])
        XCTAssertEqual(book.cards["one"]?.leftOut.map(\.id), ["paint@1"])
        book.take(["paint@1"], off: "one", leaving: nil)
        XCTAssertEqual(book.leftOver.map(\.id), ["one"], "read again before it shows")
        book.take(["fix@1"], off: "one", leaving: nil)
        XCTAssertEqual(book.asks, [])
    }

    /// Typed, or an Undo: as strong as a click, and as short-lived for a yes.
    func testAWordSaidWithoutTheCardCounts() {
        var book = AskBook([])
        let subject = Self.card().subject
        _ = book.note(isYes: false, to: ["dim@1"], of: subject, by: Self.asker, id: "one", at: 10)
        XCTAssertEqual(ask(&book, Self.card("dim@1"), id: "two", at: 20), .refused(lines: ["dim@1"], at: 10))
        XCTAssertEqual(book.untold(at: 20).map(\.id), ["one"])
        let yes = book.note(isYes: true, to: ["dim@1"], of: subject, by: Self.asker, id: "three", at: 30)
        XCTAssertTrue(yes.isUnused)
        XCTAssertEqual(book.clicked, ["three"])
        XCTAssertNil(book.refusal(of: "dim@1", in: subject, at: 40))
        XCTAssertEqual(AskBook(book.asks).clicked, [], "no yes of the next run")
    }

    /// On any line meant: the last of them, whatever the version.
    func testTheLastWordAcrossVersions() {
        var book = AskBook([])
        let subject = Self.card().subject
        let last = { (book: AskBook, time: TimeInterval) in book.lastWord(in: subject, at: time) { $0.hasPrefix("dim@") } }
        XCTAssertNil(last(book, 0))
        for (index, isYes) in [false, true, false].enumerated() {
            let time = TimeInterval(index + 1) * 10
            _ = book.note(isYes: isYes, to: ["dim@\(index)"], of: subject, by: Self.asker, id: "\(index)", at: time)
            XCTAssertEqual(last(book, time)?.isNo, !isYes)
            XCTAssertEqual(last(book, time)?.at, time)
        }
        XCTAssertNil(book.lastWord(in: subject, at: 30) { $0.hasPrefix("paint@") })
        XCTAssertNil(last(book, 30 + 91 * Self.day))
    }

    func testANoIsKeptItsWholeLifeHoweverManyCameSince() {
        var book = AskBook([])
        let subject = Self.card().subject
        for index in 0...300 { _ = book.note(isYes: false, to: ["dim@\(index)"], of: subject, by: Self.asker, id: "\(index)", at: TimeInterval(index)) }
        book.prune(at: 301)
        XCTAssertNotNil(book.refusal(of: "dim@0", in: subject, at: 301))
        for time in [302.0, 303] {
            _ = book.note(isYes: false, to: ["dim@0"], of: subject, by: Self.asker, id: "\(time)", at: time)
            book.noteTold("\(time)", at: time)
        }
        XCTAssertEqual(book.asks.filter { $0.no == ["dim@0"] }.map(\.id), ["303.0"], "said again, once")
        XCTAssertNil(book["302.0"], "its agent heard of it")
    }

    // MARK: Yeses in a row (Specs/Agreements/Rule.tla, "Row")

    private static let merges = Ask.Subject(kind: MergeVersion.kind, scope: "acme/widgets")

    /// A yes to one merge that `right` would have spared the user, or not.
    private func agree(to line: String, sparedBy right: MergeRight? = .leadStartsQueue, at time: TimeInterval, in book: inout AskBook) {
        _ = book.note(isYes: true, to: [line], of: Self.merges, by: Self.asker, id: line, at: time)
        book.settle(line, yes: [], no: [], at: time)
        if let right { book.noteSpared(line, by: right) }
    }

    private func row(_ book: AskBook, at time: TimeInterval = 100) -> [String] {
        book.yesesInARow(sparedBy: .leadStartsQueue, at: Date(timeIntervalSince1970: time)).map(\.id)
    }

    func testOnlyWhatTheRightWouldHaveSparedCounts() {
        var book = AskBook([])
        agree(to: "1@a", at: 1, in: &book)
        agree(to: "2@a", sparedBy: nil, at: 2, in: &book)
        agree(to: "3@a", sparedBy: .tasksQueue, at: 3, in: &book)
        agree(to: "4@a", at: 4, in: &book)
        XCTAssertEqual(row(book), ["4@a", "1@a"])
        XCTAssertEqual(row(book, at: 2 + MergeRule.lifetime), ["4@a"], "within thirty days")
    }

    /// A no ends the row, and still does once a later yes to the same made it forgotten.
    func testANoInBetweenEndsTheRow() {
        var book = AskBook([])
        agree(to: "1@a", at: 1, in: &book)
        _ = book.note(isYes: false, to: ["2@a"], of: Self.merges, by: Self.asker, id: "no", at: 2)
        agree(to: "3@a", at: 3, in: &book)
        XCTAssertEqual(row(book), ["3@a"])
        book.forgetNo(to: ["2@a"], in: Self.merges)
        XCTAssertEqual(row(book), ["3@a"])
    }

    /// Whichever yes it was about.
    func testAStopEndsTheRow() {
        var book = AskBook([])
        for (index, line) in ["1@a", "2@a"].enumerated() { agree(to: line, at: TimeInterval(index + 1), in: &book) }
        book.endRow(at: 2.5)
        XCTAssertEqual(row(book), [])
        XCTAssertFalse(book.hadNo(in: Self.merges) { _ in true }, "it refuses no pull request")
        agree(to: "3@a", at: 3, in: &book)
        XCTAssertEqual(row(book), ["3@a"])
        XCTAssertTrue(book.hadNo(since: Date(timeIntervalSince1970: 2.5)))
        XCTAssertFalse(book.hadNo(since: Date(timeIntervalSince1970: 2.6)))
    }

    /// A no stays what it was about, once agreed to since.
    func testOnlyWhatWasRefusedHadANo() {
        var book = AskBook([])
        let lines = ["1@a", "2@a"]
        XCTAssertEqual(ask(&book, Self.card("1@a", "2@a", about: Self.merges), id: "card"), .asked(inPlaceOf: []))
        book.settle("card", yes: ["1@a"], no: ["2@a"], at: 1)
        let refused = { lines.filter { line in book.hadNo(in: Self.merges) { $0 == line } } }
        XCTAssertEqual(refused(), ["2@a"])
        book.forgetNo(to: lines, in: Self.merges)
        XCTAssertEqual(refused(), ["2@a"])
        XCTAssertTrue(book.hadNo(since: Date(timeIntervalSince1970: 1)))
        XCTAssertFalse(book.hadNo(since: Date(timeIntervalSince1970: 2)))
    }

    /// They brought it once: turned off since, it takes new ones to be offered again.
    func testARuleAgreedToUsesTheYesesBeforeIt() {
        for way in [MergeRule.Way.always, .morning] {
            var book = AskBook([])
            agree(to: "1@a", at: 1, in: &book)
            let right = MergeRight.leadStartsQueue, rule = MergeRule([right], until: Date(timeIntervalSince1970: 3600), by: way)
            var card = Self.card(rule.line(right), about: MergeRule.subject(ofSpace: "space"))
            card.option = "3600"
            XCTAssertEqual(ask(&book, card, id: "rule", at: 2), .asked(inPlaceOf: []))
            XCTAssertEqual(row(book), ["1@a"], "a card gives nothing")
            XCTAssertNotNil(book.answer("rule", isYes: true, at: 2))
            XCTAssertEqual(row(book), [])
            XCTAssertEqual(book.wasMorning(right, until: rule.end), way == .morning)
            agree(to: "3@a", at: 3, in: &book)
            XCTAssertEqual(row(book), ["3@a"])
        }
    }

    func testAFileItCouldNotReadAgainIsNeverWritten() throws {
        let store = try XCTUnwrap(AskStore(spaceID: "space", stateDirectory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)))
        var book = AskBook([])
        _ = book.note(isYes: false, to: (0..<60_000).map { "dim@\($0)" }, of: Self.card().subject, by: Self.asker, id: "one", at: 1)
        XCTAssertThrowsError(try store.save(book.asks))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path))
    }

    func testOldEndsAreForgottenOpenOnesNever() {
        var book = AskBook([])
        XCTAssertEqual(ask(&book, Self.card("dim@1"), id: "one"), .asked(inPlaceOf: []))
        XCTAssertNotNil(book.answer("one", isYes: false, at: 10))
        XCTAssertEqual(ask(&book, Self.card("dim@2"), id: "two", at: 20), .asked(inPlaceOf: []))
        book.prune(at: 20)
        XCTAssertEqual(book.asks.map(\.id), ["one", "two"])
        book.prune(at: 91 * Self.day)
        XCTAssertEqual(book.asks.map(\.id), ["two"])
    }
}
