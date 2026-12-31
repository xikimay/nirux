import XCTest
@testable import Nirux

final class MergeRuleTests: XCTestCase {
    /// At least four hours away, on the user's clock, whatever the night does to it.
    func testTheMorningIsTheNextNineOClockAfterANight() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Europe/Paris"))
        let at = { (text: String) in try XCTUnwrap(try? Date(text, strategy: .iso8601)) }
        for (now, morning) in [
            ("2026-07-10T23:30:00+02:00", "2026-07-11T09:00:00+02:00"),
            ("2026-07-11T03:00:00+02:00", "2026-07-11T09:00:00+02:00"),
            ("2026-07-11T05:00:00+02:00", "2026-07-11T09:00:00+02:00"),
            ("2026-07-11T05:00:01+02:00", "2026-07-12T09:00:00+02:00"),
            ("2026-12-31T22:00:00+01:00", "2027-01-01T09:00:00+01:00"),
            // The clocks go forward, then back.
            ("2026-03-28T23:00:00+01:00", "2026-03-29T09:00:00+02:00"),
            ("2026-10-24T23:00:00+02:00", "2026-10-25T09:00:00+01:00"),
        ] { XCTAssertEqual(MergeRule.morning(after: try at(now), in: calendar), try at(morning), now) }
    }

    func testTheEndSaysItsDayOnlyWhenItIsAnother() throws {
        let morning = try XCTUnwrap(Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: Date()))
        XCTAssertEqual(MergeRule.time(morning, from: morning.addingTimeInterval(-3600)), morning.formatted(date: .omitted, time: .shortened))
        XCTAssertEqual(MergeRule.time(morning, from: morning.addingTimeInterval(-12 * 3600)), MergeRule.time(morning))
    }

    /// What needs another goes with it, and doesn't come back by itself.
    func testALineIsTickedOnlyBesideTheOneItNeeds() throws {
        let card = AskCard(
            subject: MergeRule.subject(ofSpace: "space"), verb: "asks", question: "Both?", text: "",
            lines: [.init(id: "first", thing: "first", title: "First"), .init(id: "second", thing: "second", title: "Second", startsTicked: false, needs: "first")],
            yes: "Allow"
        )
        var book = AskBook([])
        _ = book.ask(card, by: .init(workspaceID: "w", agentUUID: "a"), id: "ask", again: true, following: nil, at: 1)
        let ticked = { book.cards["ask"]?.ticked.lines.map(\.id) }
        book.tick("second", of: "ask")
        XCTAssertEqual(ticked(), ["first", "second"])
        book.tick("first", of: "ask")
        XCTAssertEqual(ticked(), [])
        book.tick("second", of: "ask")
        XCTAssertEqual(ticked(), [])
        book.tick("first", of: "ask")
        XCTAssertEqual(ticked(), ["first"])
    }
}
