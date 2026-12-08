import XCTest
@testable import Nirux

final class AgyQuotaTests: XCTestCase {
    func testHeadlessUsageRequiresAZeroTurnVersionAndCommandEnvelope() throws {
        XCTAssertFalse(AgyQuota.supportsHeadlessUsage("1.1.9"))
        XCTAssertFalse(AgyQuota.supportsHeadlessUsage("unknown"))
        XCTAssertTrue(AgyQuota.supportsHeadlessUsage("1.1.11"))
        XCTAssertTrue(AgyQuota.supportsHeadlessUsage("1.5.20"))
        let groups = #"""
            [{"name":"Gemini Models","buckets":[
              {"window":"weekly","remaining_fraction":0.96,"reset_time":"2026-12-03T21:40:35.500Z"},
              {"window":"5h","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}]},
             {"name":"Claude and GPT models","buckets":[
              {"window":"5h","remaining_fraction":0,"reset_time":"2026-11-30T18:00:00Z"},
              {"window":"weekly","remaining_amount":81}]},
             {"name":"Other models","buckets":[
              {"window":"5h","remaining_fraction":true},{"window":"weekly","remaining_fraction":1.2}]}]
            """#
        func parse(status: String = "SUCCESS", turns: Int = 0, command: String = "usage") -> AgyQuota? {
            let json = #"{"status":"\#(status)","num_turns":\#(turns),"command":{"name":"\#(command)","data":{"groups":\#(groups)}}}"#
            return AgyQuota.parse(Data(json.utf8), now: 1_796_000_000)
        }
        let result = try XCTUnwrap(parse())
        XCTAssertEqual(result.buckets.map(\.fraction), [0.96, 1, 0, nil, nil, nil])
        XCTAssertNotNil(result.buckets.first?.resetsAt)
        XCTAssertNil(result.buckets[1].resetsAt)
        XCTAssertNil(parse(status: "ERROR"))
        XCTAssertNil(parse(turns: 1))
        XCTAssertNil(parse(command: "credits"))
        XCTAssertNil(AgyQuota.parse(Data("96%".utf8), now: 0))
    }

    func testADisabledWindowIsToldFromAShareThatCantBeRead() throws {
        let json = #"{"status":"SUCCESS","num_turns":0,"command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"window":"5h","disabled":true,"remaining_fraction":0.5},{"window":"weekly"}]}]}}}"#
        let reading = try XCTUnwrap(AgyQuota.parse(Data(json.utf8), now: 0))
        XCTAssertEqual(reading.buckets.map(\.isDisabled), [true, false])
        XCTAssertEqual(reading.buckets.map(\.fraction), [nil, nil], "a disabled window carries no share")
        XCTAssertEqual(QuotaBalance.antigravity(reading, now: 0, calendar: .current).map(\.detail), ["Off in your plan.", "Check /usage in agy."])
    }

    func testExpiredWindowsAndStaleSnapshots() {
        let reading = AgyQuota(buckets: [
            .init(group: "Gemini Models", window: "5h", fraction: 0.5, resetsAt: 100),
            .init(group: "Gemini Models", window: "weekly", fraction: 0.75, resetsAt: 1000)
        ], reportedAt: 0)
        XCTAssertFalse(QuotaBalance.antigravity(reading, now: 301, calendar: .current)[1].stale, "one poll period: its usual age")
        let rows = QuotaBalance.antigravity(reading, now: 601, calendar: .current)
        XCTAssertEqual(rows.map(\.remaining), [nil, 75])
        XCTAssertTrue(rows[1].stale, "a probe was missed")
        XCTAssertTrue(rows[0].detail.hasPrefix("Reset since this reading."))
        XCTAssertTrue(rows[1].detail.contains("Last read"))
        XCTAssertTrue(QuotaBalance.antigravity(reading, now: 1801, calendar: .current).isEmpty)
    }

    @MainActor
    func testPollsOnEnableAndAtFiveMinutes() {
        let monitor = AgyQuotaMonitor(read: { nil })
        var results = 0
        monitor.onUpdate = { _ in results += 1 }
        monitor.refresh(enabled: false, now: 0)
        monitor.refresh(enabled: true, now: 0)
        monitor.refresh(enabled: true, now: 300)
        waitUntil("initial /usage result") { results == 1 }
        monitor.refresh(enabled: true, now: 299)
        monitor.refresh(enabled: true, now: 300)
        waitUntil("five-minute refresh") { results == 2 }
        monitor.refresh(enabled: false, now: 301)
        monitor.refresh(enabled: true, now: 302)
        waitUntil("immediate refresh after enabling") { results == 3 }
    }
}
