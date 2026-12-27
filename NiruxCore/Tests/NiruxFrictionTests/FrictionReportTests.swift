import Foundation
@testable import nirux_friction
import Testing

struct FrictionReportTests {
    private let start = Transcript.start

    @Test func theDaysSessionsComeFromTheLedgersLastLines() throws {
        let folder = NSTemporaryDirectory() + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: folder) }
        for id in ["aaaa", "iiii"] { try FileManager.default.createDirectory(atPath: "\(folder)/\(id)/subagents", withIntermediateDirectories: true) }
        let answer = { Transcript.answer($0, at: 0, input: 1_000_000) + "\n" }
        for (name, text) in [
            "aaaa.jsonl": answer("1"), "aaaa/subagents/agent-1.jsonl": answer("2"), "rollout-2026-0000bbbb.jsonl": "",
            "rollout-2026-eeee.jsonl": #"{"type":"session_meta","payload":{"session_id":"0000bbbb","id":"eeee"}}"#, "rollout-2026-ffff.jsonl": "", "gggg.jsonl": answer("3"), "hhhh.jsonl": "",
            "iiii.jsonl": "", "iiii/subagents/agent-1.jsonl": answer("4")
        ] {
            try Data(text.utf8).write(to: URL(fileURLWithPath: "\(folder)/\(name)"))
        }
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: start - 90_000)], ofItemAtPath: folder + "/iiii.jsonl")
        func line(_ id: String, _ agent: String, title: String, last: TimeInterval) -> String {
            """
            {"agent":"\(agent)","sessionID":"\(id)","workspaceTitle":"\(title)","transcriptPath":"\(folder)/\(id).jsonl",\
            "startedAt":\(start - 1),"lastActivityAt":\(start + last)}
            """
        }
        let ledger = [
            line("aaaa", "claude", title: "Old name", last: -90_000), line("aaaa", "claude", title: "One | two", last: 0),
            line("0000bbbb", "codex", title: "Codex", last: 0), line("cccc", "antigravity", title: "Agy", last: 0),
            line("dddd", "claude", title: "Days ago", last: -90_000), line("gggg", "claude", title: "A long turn", last: -90_000),
            line("hhhh", "claude", title: "Opened", last: 0), line("iiii", "claude", title: "Its sub-agent went on", last: -90_000)
        ].joined(separator: "\n")

        let sources = SessionSource.all(in: Data(ledger.utf8), during: Transcript.day, codexFolder: folder, files: .default)
        #expect(sources.map(\.id).sorted() == ["0000bbbb", "aaaa", "cccc", "gggg", "hhhh", "iiii"])
        let transcripts = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0.transcripts.map { $0.dropFirst(folder.count + 1) }) })
        #expect(transcripts == ["aaaa": ["aaaa.jsonl", "aaaa/subagents/agent-1.jsonl"], "0000bbbb": ["rollout-2026-0000bbbb.jsonl", "rollout-2026-eeee.jsonl"], "cccc": [], "gggg": ["gggg.jsonl"], "hhhh": ["hhhh.jsonl"], "iiii": ["iiii.jsonl", "iiii/subagents/agent-1.jsonl"]])

        let report = FrictionReport(day: "2026-11-20", range: Transcript.day, sources: sources, sleep: SleepLog("")).text
        #expect(report.contains("| One \\| two | aaaa | claude | 0s | 0s | 1 | 2.00M (50%) | 0 | 1: 1.00M (25%) |"))
        #expect(report.contains("| A long turn | gggg |"))
        #expect(!report.contains("Opened"))
        #expect(report.contains("| Agy | cccc | antigravity | **not read** |"))
        #expect(report.contains("The Mac's sleep that day isn't known"))
    }

    @Test func aCodexSessionIsNamedByTheEndOfItsID() {
        let ledger = #"{"agent":"codex","sessionID":"01a2b389-cea5-7211-8598-fb7333a23421","startedAt":0,"lastActivityAt":1}"#
        let sources = SessionSource.all(in: Data(ledger.utf8), during: 0..<10, codexFolder: "/none", files: .default)
        #expect(sources.map(\.id) == ["33a23421"])
    }

    @Test func theSleepLogGivesTheMacsSleep() {
        let log = SleepLog("""
        2026-11-20 10:30:00 +0100 Assertions          	Summary- [System: PrevIdle DeclUser kDisp] Using AC(Charge: 1)
        2026-11-20 11:00:00 +0100 Sleep               	Entering Sleep state due to 'Clamshell Sleep':TCPKeepAlive=active Using Batt (Charge:69%) 184 secs
        2026-11-20 11:03:04 +0100 Sleep               	Entering Sleep state due to 'Low Power Sleep'
        """)
        #expect(log.start == start - 1_800)
        #expect(log.spans.ranges == [start..<start + 184])
    }
}
