import Foundation
@testable import NiruxCore
import Testing

struct CodexAgyUsageTests {
    @Test func codexCountsEachResponseOnceWithItsCachedInputApart() throws {
        let folder = UsageFixture.temporaryFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let first = ["input_tokens": 20_000, "cached_input_tokens": 15_000, "output_tokens": 200]
        let second = ["input_tokens": 30_000, "cached_input_tokens": 28_000, "output_tokens": 50]
        let both = ["input_tokens": 50_000, "cached_input_tokens": 43_000, "output_tokens": 250]
        try UsageFixture.write([
            UsageFixture.json(["type": "session_meta", "payload": ["id": "thread-1", "cwd": "/Users/dev/app"]]),
            UsageFixture.json(["type": "turn_context", "payload": ["model": "gpt-6.2-astra", "cwd": "/elsewhere"]]),
            // A resumed rollout's first count repeats old limits without a response: no reading.
            UsageFixture.json(["type": "event_msg", "timestamp": "2026-11-21T11:00:05.000Z", "payload": [
                "type": "token_count", "rate_limits": ["primary": ["used_percent": 12.0, "window_minutes": 300, "resets_at": 1_795_300_000]]
            ]]),
            UsageFixture.codexTokenCount(time: "2026-11-21T11:00:10.000Z", last: first, total: first),
            UsageFixture.codexTokenCount(time: "2026-11-21T11:00:11.000Z", last: first, total: first),
            UsageFixture.codexTokenCount(time: "2026-11-21T11:00:20.000Z", last: second, total: both)
        ], to: folder + "/rollout.jsonl")

        var reader = TranscriptLineReader<CodexRolloutUsageParser>(path: folder + "/rollout.jsonl")
        let caughtUp = reader.readAppended()
        #expect(caughtUp)
        let parser = reader.parser
        #expect(parser.sessionID == "thread-1")
        #expect(parser.cwd == "/Users/dev/app")
        #expect(parser.contextWindow == 258_000)
        #expect(parser.rateLimits?.primary?.usedPercent == 42.5)
        #expect(parser.rateLimits?.secondary == nil)
        // A reading per response; the repeat in between brought old numbers at a new time.
        #expect(parser.rateLimitReadings.map(\.reportedAt) == parser.events.map(\.timestamp))
        #expect(CodexRateLimits.quotaReadings(parser.rateLimitReadings)[300]?.map(\.usedPercent) == [42.5, 42.5])
        #expect(parser.events.map(\.counts) == [
            TokenCounts(input: 5_000, output: 200, cacheRead: 15_000),
            TokenCounts(input: 2_000, output: 50, cacheRead: 28_000)
        ])
        #expect(parser.events.map(\.contextTokens) == [20_000, 30_000])
        #expect(parser.events.allSatisfy { $0.model == "gpt-6.2-astra" })
    }

    @Test func agyCountsPlannerResponsesWhoseInputLeavesOutTheCache() throws {
        let folder = UsageFixture.temporaryFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try UsageFixture.write([
            UsageFixture.json(["type": "USER_INPUT", "created_at": "2026-11-23T17:00:00Z", "input_tokens": 99]),
            UsageFixture.agyResponse(time: "2026-11-23T17:00:02Z", input: 2_500, cacheRead: 9_500, output: 310),
            UsageFixture.json(["type": "GENERIC", "created_at": "2026-11-23T17:00:03Z", "output_tokens": 7])
        ], to: folder + "/transcript_full.jsonl")

        var reader = TranscriptLineReader<AgyTranscriptUsageParser>(path: folder + "/transcript_full.jsonl")
        let caughtUp = reader.readAppended()
        #expect(caughtUp)
        #expect(reader.parser.events == [
            UsageEvent(timestamp: 1_795_453_202, model: "gemini-4-neon-high", counts: TokenCounts(input: 2_500, output: 310, cacheRead: 9_500))
        ])
    }
}


/// The scanner reads a rollout's line as JSONSerialization does, or leaves
/// it to it.
extension CodexAgyUsageTests {
    private static let meta = #"{"timestamp":"2026-11-20T10:00:00.000Z","type":"session_meta","payload":{"id":"0199a6f2-codex","timestamp":"2026-11-20T10:00:00.000Z","cwd":"/Users/dev/app","originator":"codex_cli_rs","cli_version":"0.60.0","instructions":null,"git":{"commit_hash":"abc","branch":"main","repository_url":"https://github.com/acme/app.git"}}}"#
    private static let context = #"{"timestamp":"2026-11-20T10:00:01.000Z","type":"turn_context","payload":{"cwd":"/Users/dev/app","approval_policy":"on-request","sandbox_policy":{"mode":"workspace-write","network_access":false},"model":"gpt-codex","effort":"high","summary":"auto"}}"#
    private static let counts = #""input_tokens":20000,"cached_input_tokens":15000,"output_tokens":200,"reasoning_output_tokens":64,"total_tokens":20200"#

    private static func tokenCount(
        last: String = counts, total: String = counts, window: String = "258000",
        time: String = #""2026-11-20T10:00:10.123Z""#, info: String? = nil, tail: String = ""
    ) -> String {
        let info = info ?? #"{"total_token_usage":{\#(total)},"last_token_usage":{\#(last)},"model_context_window":\#(window)}"#
        return #"{"timestamp":\#(time),"type":"event_msg","payload":{"type":"token_count","info":\#(info)\#(tail)}}"#
    }

    private static let usualLines = [meta, context, tokenCount(), tokenCount(info: "null")]

    private static var oddLines: [String] {
        usualLines + [
            tokenCount(tail: #","rate_limits":{"primary":{"used_percent":42.5,"window_minutes":300,"resets_at":1795300000},"secondary":null}"#),
            tokenCount(last: counts + #","input_tokens":5"#),
            tokenCount(last: #""input_tokens":20000.5,"output_tokens":1"#),
            tokenCount(last: #""input_tokens":-3,"output_tokens":1"#),
            tokenCount(last: #""input_tokens":"3","output_tokens":1"#),
            tokenCount(last: #""input_tokens":null,"output_tokens":1"#),
            tokenCount(last: #""output_tokens":1"#),
            tokenCount(last: #""input_tokens":10,"cached_input_tokens":40,"output_tokens":1"#),
            tokenCount(last: #""input_tokens":100,"cache_write_input_tokens":30,"cached_input_tokens":20,"output_tokens":1"#),
            tokenCount(last: #""input_tokens":0,"output_tokens":0"#),
            tokenCount(last: #""input_tokens":9223372036854775807,"output_tokens":1"#),
            tokenCount(last: #""input_tokens":1e5,"output_tokens":1"#),
            tokenCount(window: "null"),
            tokenCount(window: "258000.0"),
            tokenCount(window: #""258000""#),
            tokenCount(info: "5"),
            tokenCount(info: #"{"last_token_usage":5,"total_token_usage":[]}"#),
            tokenCount(time: #""2026-11-20T10:00:10Z""#),
            tokenCount(time: #""2026-11-20T10:00:10+01:00""#),
            tokenCount(time: "null"),
            #"{"timestamp":"2026-11-20T10:00:00.000Z","type":"session_meta","payload":{"id":"a","id":"b","cwd":"/x"}}"#,
            #"{"timestamp":"2026-11-20T10:00:00.000Z","type":"session_meta","payload":{"id":7,"cwd":null}}"#,
            #"{"type":"turn_context","payload":{"model":"m1","model":"m2"}}"#,
            #"{"type":"turn_context","type":"session_meta","payload":{"model":"m1"}}"#,
            #"{"type":"turn_context","payload":"token_count"}"#,
            #"{"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":1}},"x":"\u00e9"}}"#,
            #"{"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":1}},"x":01}}"#,
            String(tokenCount().prefix(90)),
            tokenCount() + "\r",
        ]
    }

    private func readBoth(_ lines: [String]) -> (scanned: String, reference: String) {
        var scanned = CodexRolloutUsageParser()
        var reference = scanned
        for line in lines {
            scanned.consume(line: Data(line.utf8))
            reference.consume(line: Data(line.utf8), scanning: false)
        }
        return (String(describing: scanned), String(describing: reference))
    }

    @Test func theScannerReadsEachRolloutLineAsJSONSerializationDoes() {
        for (index, line) in Self.oddLines.enumerated() {
            for lines in [[line], [Self.meta, Self.context, line]] {
                let both = readBoth(lines)
                #expect(both.scanned == both.reference, "line \(index), \(lines.count) lines")
            }
        }
        // A repeat without a new response, then the next one.
        let next = #""input_tokens":30000,"cached_input_tokens":28000,"output_tokens":50"#
        let both = readBoth([Self.meta, Self.context, Self.tokenCount(), Self.tokenCount(), Self.tokenCount(last: next, total: next)])
        #expect(both.scanned == both.reference)
    }

    @Test func theScannerReadsTheUsualRolloutLinesItself() {
        for (index, line) in Self.usualLines.enumerated() {
            var parser = CodexRolloutUsageParser()
            let read = parser.fastConsume(line: Data(line.utf8))
            #expect(read, "line \(index)")
        }
    }
}
