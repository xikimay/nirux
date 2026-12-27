import XCTest
@testable import Nirux

final class RecentStartsTests: XCTestCase {
    private let now: TimeInterval = 1_000_000

    private func other(_ title: String, ago: TimeInterval, goal: String? = nil, starter: String = "the user") -> RecentStarts.Other {
        .init(place: "- “\(title)” · branch feat/\(title.lowercased())", goal: goal, starter: starter, startedAt: now - ago)
    }

    func testTheNewestComeFirstWithTheirGoalAndStarter() {
        let note = RecentStarts.note([
            other("Export", ago: 2 * 3600),
            other("Search", ago: 23 * 60, goal: "Find a task by its words", starter: "the agent of “Sidebar”")
        ], now: now, listener: "the user or the Lead")
        XCTAssertEqual(note, """
            Others started these in this space recently, and they are still open:
            - “Search” · branch feat/search · started by the agent of “Sidebar”, 23 min ago
              goal: “Find a task by its words”
            - “Export” · branch feat/export · started by the user, 2 h ago
            If one of them is the same work, only one should go on: tell the user or the Lead, and stop the new one if you can.
            """)
    }

    func testOldStartsAreLeftOutAndTheRestIsCapped() {
        XCTAssertNil(RecentStarts.note([], now: now, listener: "the user"))
        XCTAssertNil(RecentStarts.note([other("Old", ago: RecentStarts.window)], now: now, listener: "the user"))
        let many = (1...RecentStarts.maxListed + 2).map { other("T\($0)", ago: Double($0) * 60) }
        let lines = RecentStarts.note(many, now: now, listener: "the user")?.components(separatedBy: "\n") ?? []
        XCTAssertEqual(lines.filter { $0.hasPrefix("- ") }.count, RecentStarts.maxListed)
        XCTAssertTrue(lines[1].hasPrefix("- “T1”"), lines[1])
        XCTAssertEqual(lines.dropLast().last, "(and 2 more)")
    }
}
