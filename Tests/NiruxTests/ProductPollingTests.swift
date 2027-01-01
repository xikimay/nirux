import os
import XCTest
@testable import Nirux

@MainActor
final class ProductPollingTests: XCTestCase {
    private let url = "https://github.com/o/r/pull/7"
    private let sha = String(repeating: "a", count: 40)
    private let start = Date(timeIntervalSince1970: 0)

    private func merged(_ tests: ProductEvidence.Tests = [], dated: Bool = true) throws -> ProductTask {
        let id = UUID()
        var register = ProductRegister()
        try register.add(.init(title: "Replies"), id: id, at: start)
        try register.started(.init(id: "mac", title: "Mac"), on: id, at: start)
        try register.settle(id, [.init(number: 7, url: url, state: .merged, mergedAt: dated ? start : nil, head: sha, tests: tests)], at: start)
        return try XCTUnwrap(register.item(id))
    }

    private func poll(_ task: inout ProductTask, minute: Int, answer: ProductEvidence.Tests?, expected: Bool,
                      opened: Int? = nil, line: UInt = #line) throws {
        let date = start.addingTimeInterval(TimeInterval(60 * minute))
        let snapshot = ProductEvidence(live: [:], past: [:], openedAt: opened.map { start.addingTimeInterval(TimeInterval(60 * $0)) })
        let asked = OSAllocatedUnfairLock(initialState: false)
        let news = snapshot.read([task], at: date, lookup: { _ in
            XCTFail("Already merged")
            return .success(nil)
        }, check: { _, _ in
            asked.withLock { $0 = true }
            return answer
        })
        XCTAssertEqual(asked.withLock { $0 }, expected, "minute \(minute)", line: line)
        task.settle(snapshot.pulls(task, changelog: nil, news: news), at: date)
        task = try JSONDecoder().decode(ProductTask.self, from: JSONEncoder().encode(task))
    }

    func testOnlySuccessfulReadsAdvanceTheScheduleAcrossRelaunches() throws {
        var task = try merged(dated: false)
        let events = task.events
        try poll(&task, minute: 0, answer: nil, expected: true)
        try poll(&task, minute: 1, answer: [], expected: true)
        try poll(&task, minute: 4, answer: [], expected: false)
        try poll(&task, minute: 5, answer: [], expected: true)
        try poll(&task, minute: 29, answer: [], expected: false)
        try poll(&task, minute: 30, answer: nil, expected: true)
        try poll(&task, minute: 31, answer: [], expected: true)
        try poll(&task, minute: 1440, answer: [], expected: false, opened: 1440)
        XCTAssertEqual(task.events, events)
        let other = String(repeating: "b", count: 40)
        task.settle([.init(number: 7, url: url, state: .carried, head: other)], at: start)
        try poll(&task, minute: 1441, answer: [], expected: true)
        try poll(&task, minute: 1442, answer: [], expected: false)
    }

    func testLateCIAndBlockingResultsHaveAFinalRead() throws {
        for result in [ProductTask.TestRun.Result.pending, .cancelled, .failed] {
            var task = try merged()
            let block = [ProductTask.TestRun("test", result)]
            try poll(&task, minute: 0, answer: [], expected: true)
            try poll(&task, minute: 30, answer: block, expected: true)
            try poll(&task, minute: 31, answer: block, expected: false)
            for minute in [60, 120, 240, 480] {
                try poll(&task, minute: minute, answer: block, expected: true)
            }
            try poll(&task, minute: 1440, answer: [], expected: false)
            XCTAssertEqual(task.pullRequests.first?.tests, block)
            try poll(&task, minute: 1441, answer: nil, expected: true, opened: 1441)
            try poll(&task, minute: 1442, answer: block, expected: true, opened: 1441)
            try poll(&task, minute: 1443, answer: block, expected: false, opened: 1443)
            try poll(&task, minute: 1452, answer: block, expected: false, opened: 1443)
            try poll(&task, minute: 1452, answer: [.init("test", .passed)], expected: true, opened: 1452)
            XCTAssertEqual(task.pullRequests.first?.tests.first?.result, .passed)
        }
        var task = try merged([.init("test", .failed)])
        try poll(&task, minute: 0, answer: [.init("test", .pending)], expected: true)
        try poll(&task, minute: 5, answer: [.init("test", .passed)], expected: true)
        try poll(&task, minute: 30, answer: [], expected: false)
    }

    func testOpeningProductBetweenPollsAndCorrectingTheClock() throws {
        let failed = [ProductTask.TestRun("test", .failed)]
        var task = try merged(failed)
        try poll(&task, minute: 240, answer: failed, expected: true)
        try poll(&task, minute: 300, answer: failed, expected: false)
        try poll(&task, minute: 300, answer: failed, expected: true, opened: 300)
        try poll(&task, minute: 301, answer: failed, expected: false, opened: 300)
        try poll(&task, minute: 260, answer: failed, expected: true, opened: 300)
        try poll(&task, minute: 261, answer: failed, expected: false, opened: 300)
    }

    private struct StandIn: Sendable {
        let calls = OSAllocatedUnfairLock(initialState: [[String]]())
        let date = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 0))
        let reply: GitHub.CLI.Output

        init(_ body: String, status: Int32 = 0, error: String = "") {
            reply = .init(status: status, standardOutput: Data(body.utf8), standardError: Data(error.utf8))
        }

        func client() -> ProductEvidence.GitHubReads {
            .init(gh: { call in
                calls.withLock { $0.append(call.arguments) }
                return .success(reply)
            }, now: { date.withLock { $0 } })
        }
    }

    func testArchivedLookupSpendsTheLastProductPointAcrossSpaces() throws {
        let github = StandIn("""
        {"data":{"rateLimit":{"remaining":3000,"resetAt":"1970-01-01T00:01:00Z"},
        "repository":{"pullRequest":{"number":7,"url":"\(url)","state":"MERGED","headRefOid":"\(sha)"}}}}
        """)
        let reads = github.client()
        let other = reads
        let pull = try XCTUnwrap(reads.lookup(url).get())
        XCTAssertEqual(pull.head, sha)
        XCTAssertEqual(pull.state, .merged)
        XCTAssertNil(other.check(url, sha))
        XCTAssertNil(try other.lookup(url).get())
        XCTAssertEqual(github.calls.withLock { $0.count }, 1)
        github.date.withLock { [start] in $0 = start.addingTimeInterval(60) }
        XCTAssertNotNil(try reads.lookup(url).get())
        let calls = github.calls.withLock { $0 }
        XCTAssertEqual(calls.count, 2)
        XCTAssertTrue(calls.allSatisfy { $0.contains { $0.contains("rateLimit { remaining resetAt }") && $0.contains("pullRequest(") } })
    }

    func testCheckConsumesItsOwnAnswerThenStopsTheBatch() throws {
        let github = StandIn("""
        {"data":{"rateLimit":{"remaining":2999,"resetAt":"1970-01-01T00:01:00Z"},
        "repository":{"object":{"checkSuites":{"pageInfo":{"hasNextPage":false},"nodes":[]},"status":null}}}}
        """)
        let reads = github.client()
        XCTAssertEqual(reads.check(url, sha), [])
        XCTAssertNil(reads.check(url, sha))
        XCTAssertNil(try reads.lookup(url).get())
        let calls = github.calls.withLock { $0 }
        XCTAssertEqual(calls.count, 1)
        XCTAssertTrue(calls.first?.contains { $0.contains("rateLimit { remaining resetAt }") && $0.contains("checkSuites(") } == true)
    }

    func testRefusalOverridesAnOptimisticBalanceAndMissingReset() {
        for github in [
            StandIn(#"{"errors":[{"type":"RATE_LIMITED"}],"data":{"rateLimit":{"remaining":4999}}}"#),
            StandIn("", status: 1, error: "gh: API rate limit already exceeded for user"),
            StandIn("", status: 1, error: "secondary rate limit")
        ] {
            let reads = github.client()
            XCTAssertNil(reads.check(url, sha))
            github.date.withLock { [start] in $0 = start.addingTimeInterval(60) }
            XCTAssertNil(reads.check(url, sha))
            XCTAssertEqual(github.calls.withLock { $0.count }, 1)
            github.date.withLock { [start] in $0 = start.addingTimeInterval(3600) }
            XCTAssertNil(reads.check(url, sha))
            XCTAssertEqual(github.calls.withLock { $0.count }, 2)
        }
    }

    func testUnreadableCheckBacksOffOnlyThatHead() {
        let github = StandIn(#"{"data":{"repository":{"object":null}}}"#)
        let reads = github.client()
        XCTAssertNil(reads.check(url, sha))
        XCTAssertNil(reads.check(url, sha))
        XCTAssertNil(reads.check(url, String(repeating: "b", count: 40)))
        XCTAssertEqual(github.calls.withLock { $0.count }, 2)
        github.date.withLock { $0.addTimeInterval(15 * 60) }
        XCTAssertNil(reads.check(url, sha))
        XCTAssertEqual(github.calls.withLock { $0.count }, 3)
    }

    func testAResetAlreadyPastCostsOneMinute() {
        let github = StandIn(#"{"errors":[{"type":"RATE_LIMITED"}],"data":{"rateLimit":{"remaining":4999,"resetAt":"1969-12-31T23:59:59Z"}}}"#)
        let reads = github.client()
        XCTAssertNil(reads.check(url, sha))
        XCTAssertNil(reads.check(url, sha))
        github.date.withLock { $0.addTimeInterval(60) }
        XCTAssertNil(reads.check(url, sha))
        XCTAssertEqual(github.calls.withLock { $0.count }, 2)
    }

    func testOnlySavedClosedAnswersSlowTheNextLookup() throws {
        let github = StandIn("""
        {"data":{"rateLimit":{"remaining":4000},
        "repository":{"pullRequest":{"number":7,"url":"\(url)","state":"CLOSED","headRefOid":"\(sha)"}}}}
        """)
        let reads = github.client()
        let id = UUID()
        var register = ProductRegister()
        try register.add(.init(title: "Replies"), id: id, at: start)
        try register.started(.init(id: "mac", title: "Mac"), on: id, at: start)
        try register.settle(id, [.init(number: 7, url: url, state: .open, head: sha)], at: start)
        let task = try XCTUnwrap(register.item(id))
        let snapshot = ProductEvidence(live: [:], past: [:])
        func read(_ item: ProductTask, after seconds: Double) -> ProductEvidence.News {
            snapshot.read([item], at: start.addingTimeInterval(seconds), lookup: reads.lookup, check: { _, _ in [] })
        }
        XCTAssertEqual(read(task, after: 0).found[url]?.state, .closed)
        let news = read(task, after: 60)
        XCTAssertEqual(news.found[url]?.state, .closed)
        var saved = task
        saved.settle(snapshot.pulls(task, changelog: nil, news: news), at: start.addingTimeInterval(60))
        XCTAssertNil(read(saved, after: 120).found[url])
        XCTAssertEqual(read(saved, after: 0).found[url]?.state, .closed)
        XCTAssertEqual(read(saved, after: 660).found[url]?.state, .closed)
        XCTAssertEqual(github.calls.withLock { $0.count }, 4)
    }

    func testTheNextPollRetriesAfterANetworkFailure() {
        let github = StandIn("", status: 1, error: "gh: HTTP 503")
        let reads = github.client()
        XCTAssertNil(reads.check(url, sha))
        XCTAssertNil(reads.check(url, sha))
        XCTAssertNil(reads.check(url, String(repeating: "b", count: 40)))
        XCTAssertEqual(github.calls.withLock { $0.count }, 2)
        github.date.withLock { $0.addTimeInterval(60) }
        XCTAssertNil(reads.check(url, sha))
        XCTAssertEqual(github.calls.withLock { $0.count }, 3)
    }

    func testRefusalWithNoResetRetriesAfterFiveMinutes() {
        let github = StandIn("", status: 1, error: "gh: API rate limit already exceeded")
        let reads = github.client()
        XCTAssertNil(reads.check(url, sha))
        github.date.withLock { $0.addTimeInterval(299) }
        XCTAssertNil(reads.check(url, sha))
        XCTAssertEqual(github.calls.withLock { $0.count }, 1)
        github.date.withLock { $0.addTimeInterval(1) }
        XCTAssertNil(reads.check(url, sha))
        XCTAssertEqual(github.calls.withLock { $0.count }, 2)
    }

    func testLocalHourlyLimitEvenWithStaleReports() {
        let github = StandIn("""
        {"data":{"rateLimit":{"remaining":4999},
        "repository":{"object":{"checkSuites":{"pageInfo":{"hasNextPage":false},"nodes":[]},"status":null}}}}
        """)
        let reads = github.client()
        for _ in 0..<510 { _ = reads.check(url, sha) }
        XCTAssertEqual(github.calls.withLock { $0.count }, 500)
        for n in 1...510 { _ = reads.check(url, String(format: "%040x", n)) }
        XCTAssertEqual(github.calls.withLock { $0.count }, 1000)
        github.date.withLock { [start] in $0 = start.addingTimeInterval(3600) }
        XCTAssertEqual(reads.check(url, sha), [])
        XCTAssertEqual(github.calls.withLock { $0.count }, 1001)
    }
}
