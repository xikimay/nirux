import Foundation
@testable import NiruxCore
import Testing

struct ClaudeUsageTests {
    @Test func aSessionReadsItsSubagentsFilesAndKeepsSidechainLinesForThem() throws {
        let folder = UsageFixture.temporaryFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let main = folder + "/session.jsonl"
        try UsageFixture.write([
            UsageFixture.claudeUser(cwd: "/Users/dev/app"),
            UsageFixture.claudeResponse(id: "m1", time: "2026-11-20T10:00:00.000Z", cacheWrite: 30_000, hourCacheWrite: 25_000),
            UsageFixture.claudeResponse(id: "inline", time: "2026-11-20T10:00:01.000Z", cacheRead: 90_000, sidechain: true)
        ], to: main)
        try UsageFixture.write([
            UsageFixture.claudeResponse(id: "a1", time: "2026-11-20T10:00:02.500Z", cacheRead: 5_000, sidechain: true)
        ], to: folder + "/session/subagents/agent-a.jsonl")

        var reader = ClaudeSessionReader(path: main)
        var caughtUp = reader.readAppended()
        #expect(caughtUp)
        #expect(reader.sessionID == "session")
        #expect(reader.main.parser.cwd == "/Users/dev/app")
        #expect(reader.main.parser.usage.contextTokens == 30_002)
        #expect(reader.main.parser.events.first?.counts.hourCacheWrite == 25_000)
        #expect(reader.events.map(\.subagentID) == [nil, "agent-a"])
        #expect(reader.events.map(\.timestamp) == [1_795_168_800, 1_795_168_802.5])

        try UsageFixture.write([
            UsageFixture.claudeResponse(id: "b1", time: "2026-11-20T10:01:00.000Z", cacheRead: 7_000, sidechain: true)
        ], to: folder + "/session/subagents/agent-b.jsonl")
        // Replaced: read again from the start, still as a subagent's.
        try UsageFixture.write([
            UsageFixture.claudeResponse(id: "a2", time: "2026-11-20T10:02:00.000Z", cacheRead: 1_000, sidechain: true)
        ], to: folder + "/session/subagents/agent-a.jsonl")
        caughtUp = reader.readAppended()
        #expect(caughtUp)
        #expect(reader.subagents["agent-a"]?.parser.events.map(\.contextTokens) == [1_002])
        #expect(reader.events.compactMap(\.subagentID).sorted() == ["agent-a", "agent-b"])
    }

    @Test func aColumnHeadersParserKeepsTheUsageAlone() {
        var parser = ClaudeTranscriptUsageParser()
        for index in 0..<100 {
            parser.consume(line: Data(UsageFixture.claudeResponse(id: "m\(index)", time: "2026-11-20T10:00:00Z", cacheRead: 1_000).utf8))
        }
        #expect(parser.usage.responses == 100)
        #expect(parser.events.isEmpty)
    }

    @Test func aLinkIsNeverRead() throws {
        let folder = UsageFixture.temporaryFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try UsageFixture.write([UsageFixture.claudeResponse(id: "m1", time: "2026-11-20T10:00:00Z", cacheRead: 9_000)], to: folder + "/real.jsonl")
        try FileManager.default.createSymbolicLink(atPath: folder + "/link.jsonl", withDestinationPath: folder + "/real.jsonl")

        var reader = ClaudeSessionReader(path: folder + "/link.jsonl")
        let caughtUp = reader.readAppended()
        #expect(caughtUp)
        #expect(reader.events.isEmpty)
    }
}


/// The scanner reads a line as JSONSerialization does, or leaves it to it:
/// each line here is read both ways, alone and after the session's first
/// line, by a session's parser and a subagent's.
extension ClaudeUsageTests {
    private static let firstLine = #"{"parentUuid":null,"isSidechain":false,"userType":"external","cwd":"/Users/dev/app","sessionId":"s1","version":"2.1.3","gitBranch":"main","type":"user","message":{"role":"user","content":"Fix the build in /Users/dev/app/vite.config.ts"},"uuid":"u1","timestamp":"2026-11-20T10:00:00.000Z"}"#

    private static let usage = #""input_tokens":12,"cache_creation_input_tokens":30000,"cache_read_input_tokens":1200,"cache_creation":{"ephemeral_5m_input_tokens":5000,"ephemeral_1h_input_tokens":25000},"output_tokens":340,"service_tier":"standard""#

    /// A response as Claude Code writes it: no escaped slash, raw non-ASCII.
    private static func response(
        id: String = "msg_01",
        usage: String = usage,
        text: String = "Voilà — c'est fait ✅ in /Users/dev/app",
        model: String = #""claude-opus-5-5""#,
        sidechain: String = "false",
        time: String = #""2026-11-20T10:00:05.123Z""#,
        head: String = "",
        tail: String = ""
    ) -> String {
        #"{\#(head)"parentUuid":"u1","isSidechain":\#(sidechain),"cwd":"/Users/dev/app","sessionId":"s1","message":{"id":"\#(id)","type":"message","role":"assistant","model":\#(model),"content":[{"type":"text","text":"\#(text)"},{"type":"tool_use","id":"toolu_1","name":"Bash","input":{"command":"ls -la /Users/dev/app && echo \"done\"","description":"List"}}],"stop_reason":"tool_use","usage":{\#(usage)}},"requestId":"req_01","type":"assistant","uuid":"a1","timestamp":\#(time)\#(tail)}"#
    }

    private static func bytes(_ before: String, _ middle: [UInt8], _ after: String) -> Data {
        Data(Array(before.utf8) + middle + Array(after.utf8))
    }

    /// Lines the scanner must read itself.
    private static let usualLines: [String] = [
        response(),
        response(text: #"He said \"hi\" at C:\\dev\\app\nthen\tleft"#),
        response(text: "日本語 🎉 é"),
        response(sidechain: "true"),
        response(model: #""<synthetic>""#, tail: #","isApiErrorMessage":true"#),
        #"{"type":"system","subtype":"compact_boundary","content":"Conversation compacted","isSidechain":false,"timestamp":"2026-11-20T10:05:00.000Z","cwd":"/Users/dev/app"}"#,
        #"{ "type" : "assistant" , "timestamp" : "2026-11-20T10:00:05Z" ,\#t"message" : { "usage" : { "output_tokens" : 7 , "input_tokens" : 3 } , "model" : "claude-opus-5-5" , "id" : "msg_02" } }"#,
        response() + "\r",
    ]

    private static var oddLines: [Data] {
        var lines = usualLines.map { Data($0.utf8) }
        let strings: [String] = [
            response(text: #"\u00e9\u001b[0m"#),
            response(text: #"\ud83d\ude00"#),
            response(text: #"\ud83d"#),
            response(text: #"\x41"#),
            response(text: "a\u{1}b"),
            response(text: "a\tb"),
            response(head: #""toolUseResult":{"type":"assistant","usage":{"input_tokens":7},"message":{"usage":{"output_tokens":9}}},"#),
            response(text: #"\"usage\":{\"input_tokens\":5}"#),
            response(tail: #","type":"user""#),
            response(usage: usage + #","input_tokens":99"#),
            response(usage: #""input_tokens":5,"cache_creation":{"ephemeral_1h_input_tokens":3},"cache_creation":{"ephemeral_1h_input_tokens":4},"cache_creation_input_tokens":9"#),
            response(model: "null"),
            response(model: "7"),
            response(usage: #""input_tokens":null,"output_tokens":5"#),
            response(usage: #""input_tokens":"12","output_tokens":3"#),
            response(usage: #""input_tokens":12.5,"output_tokens":3"#),
            response(usage: #""input_tokens":-12,"output_tokens":3"#),
            response(usage: #""input_tokens":1e3,"output_tokens":3"#),
            response(usage: #""input_tokens":true,"output_tokens":3"#),
            response(usage: #""input_tokens":9223372036854775807,"cache_read_input_tokens":1"#),
            response(usage: #""input_tokens":3000000000,"output_tokens":1"#),
            response(usage: #""input_tokens":2147483647,"output_tokens":1"#),
            response(usage: #""input_tokens":2147483648,"output_tokens":1"#),
            response(usage: #""input_tokens":99999999999999999999999,"output_tokens":1"#),
            response(usage: #""input_tokens":0,"output_tokens":0"#),
            response(usage: #""input_tokens":012,"output_tokens":3"#),
            response(usage: usage + #","iterations":[{"input_tokens":4}]"#),
            response(head: #""x":1e400,"#),
            response(head: #""x":-1e400,"#),
            response(head: #""x":1E5,"y":1e+5,"z":1.5e-3,"#),
            response(head: #""x":123456789012345678901234567890,"#),
            response(head: #""x":0.1234567890123456789,"#),
            response(head: #""x":1-2,"#),
            response(head: #""x":01,"#),
            response(head: #""x":1.,"#),
            response(head: #""x":.5,"#),
            response(head: #""x":-,"#),
            response(head: #""x":+1,"#),
            response(head: #""x":-0,"#),
            response(head: #""x":[1,],"#),
            response(tail: ","),
            response(head: #""x":nul,"#),
            response(head: #""x":truex,"#),
            response(sidechain: "1"),
            response(sidechain: "0"),
            response(sidechain: #""true""#),
            response(sidechain: "null"),
            response(model: #""<synthetic>""#, tail: #","isApiErrorMessage":1"#),
            response(time: #""2026-11-20T10:00:05Z""#),
            response(time: #""2026-11-20T10:00:05.1Z""#),
            response(time: #""2026-11-20T10:00:05.123456Z""#),
            response(time: #""2026-11-20T10:00:05.123456789Z""#),
            response(time: #""2026-11-20 10:00:05Z""#),
            response(time: #""2026-11-20t10:00:05z""#),
            response(time: #""2026-11-20T10:00:05.123z""#),
            response(time: #""2026-11-20T10:00:60Z""#),
            response(time: #""2026-11-20T24:00:00Z""#),
            response(time: #""2026-11-20T10:00:05+02:00""#),
            response(time: #""2026-11-20T10:00:05,5Z""#),
            response(time: #""2026-02-29T10:00:00Z""#),
            response(time: #""""#),
            response(time: "1795168805"),
            response(time: "null"),
            #"{"type":"assistant","message":"x"}"#,
            #"{"type":"assistant","message":{"usage":5,"model":"claude-opus-5-5"}}"#,
            #"{"type":"assistant","message":{"usage":{"cache_creation":5,"input_tokens":3}}}"#,
            #"{"type":"system","subtype":"compact_boundary","subtype":"other"}"#,
            #"{"type":"system","subtype":"compact_boundary"} {"type":"assistant"}"#,
            "[1,2]",
            "{}",
            String(response().prefix(120)),
            response(head: #""deep":"# + String(repeating: "[", count: 70) + String(repeating: "]", count: 70) + ","),
            response(text: String(repeating: "x", count: 1 << 20)),
        ]
        lines += strings.map { Data($0.utf8) }
        let line = response(text: "TEXT")
        let parts = line.components(separatedBy: "TEXT")
        for middle: [UInt8] in [[0xC3, 0x28], [0xFF], [0xC0, 0xAF], [0xED, 0xA0, 0x80], [0xF4, 0x90, 0x80, 0x80], [0xE2, 0x82], [0xF0, 0x9F, 0x8E, 0x89]] {
            lines.append(bytes(parts[0], middle, parts[1]))
        }
        lines.append(Data([0xEF, 0xBB, 0xBF]) + Data(response().utf8))
        lines.append(Data(response().utf8) + Data([0x00]))
        return lines
    }

    private func readBoth(_ lines: [Data], subagent: Bool) -> (scanned: String, reference: String) {
        var scanned = ClaudeTranscriptUsageParser.recordingEvents(subagentID: subagent ? "agent-a" : nil)
        var reference = scanned
        for line in lines {
            scanned.consume(line: line)
            reference.consume(line: line, scanning: false)
        }
        return (String(describing: scanned), String(describing: reference))
    }

    @Test func theScannerReadsEachLineAsJSONSerializationDoes() {
        let first = Data(Self.firstLine.utf8)
        for (index, line) in Self.oddLines.enumerated() {
            for lines in [[line], [first, line]] {
                for subagent in [false, true] {
                    let both = readBoth(lines, subagent: subagent)
                    #expect(both.scanned == both.reference, "line \(index), \(lines.count) lines, subagent: \(subagent)")
                }
            }
        }
        // Repeats of one response, as Claude Code writes a block per line.
        let repeated = [
            first, Data(Self.response(usage: #""input_tokens":3,"output_tokens":10"#).utf8),
            Data(Self.response(usage: #""input_tokens":3,"output_tokens":20"#).utf8),
            Data(Self.response(id: "msg_02").utf8),
        ]
        let both = readBoth(repeated, subagent: false)
        #expect(both.scanned == both.reference)
    }

    @Test func theScannerReadsTheUsualLinesItself() {
        for (index, line) in Self.usualLines.enumerated() {
            var parser = ClaudeTranscriptUsageParser.recordingEvents()
            let read = parser.fastConsume(line: Data(line.utf8))
            #expect(read, "line \(index)")
        }
    }

    @Test func aHugeCountIsClampedOnTheScannersPathToo() {
        let line = Data(#"{"type":"assistant","message":{"usage":{"input_tokens":9223372036854775807,"cache_read_input_tokens":1}}}"#.utf8)
        var parser = ClaudeTranscriptUsageParser.recordingEvents()
        let read = parser.fastConsume(line: line)
        #expect(read)
        #expect(parser.events.map(\.counts) == [TokenCounts(input: Int(Int32.max), cacheRead: 1)])
    }

    @Test func timestampsReadAsTheFormatStyleReadsThem() {
        let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        func reference(_ text: String) -> TimeInterval? {
            ((try? fractional.parse(text)) ?? (try? Date.ISO8601FormatStyle().parse(text)))?.timeIntervalSince1970
        }
        var samples = [
            "2026-11-20T10:00:05Z", "2026-11-20T10:00:05.1Z", "2026-11-20T10:00:05.123Z", "2026-11-20T10:00:05.123456Z",
            "2026-11-20T10:00:05.123456789Z", "2026-11-20 10:00:05Z", "2026-11-20t10:00:05z", "2026-11-20T10:00:05.123z",
            "2026-11-20T10:00:60Z", "2026-11-20T24:00:00Z", "2026-11-20T10:00:05+02:00", "2026-11-20T10:00:05,5Z",
            "2026-02-29T10:00:00Z", "2024-02-29T10:00:00Z", "2026-04-31T10:00:00Z", "2026-11-20T10:00:05.Z", "+2026-11-20T10:00:05Z", "",
        ]
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        func next(_ bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(bound))
        }
        for _ in 0..<4000 {
            let digits = next(7)
            let fraction = digits == 0 ? "" : "." + (0..<digits).map { _ in String(next(10)) }.joined()
            samples.append(String(
                format: "%04d-%02d-%02dT%02d:%02d:%02d%@Z",
                1990 + next(60), 1 + next(12), 1 + next(28), next(24), next(60), next(60), fraction
            ))
        }
        for text in samples {
            guard let fast = ISO8601Timestamp.parse(text) else { continue }
            #expect(fast == reference(text), "\(text)")
        }
        #expect(ISO8601Timestamp.parse("2026-11-20T10:00:05.123Z") != nil)
        #expect(ISO8601Timestamp.parse("2026-11-20T10:00:05+02:00") == nil)
    }
}
