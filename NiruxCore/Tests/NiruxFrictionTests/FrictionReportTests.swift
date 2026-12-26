import Foundation
@testable import nirux_friction
import Testing

struct FrictionReportTests {
    private let start = Transcript.start

    @Test func theDaysSessionsComeFromTheLedgersLastLines() throws {
        let folder = NSTemporaryDirectory() + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try FileManager.default.createDirectory(atPath: folder + "/aaaa/subagents", withIntermediateDirectories: true)
        for name in ["aaaa.jsonl", "aaaa/subagents/agent-1.jsonl", "rollout-2026-bbbb.jsonl"] {
            try Data((Transcript.answer(name, at: 0, input: 1_000_000) + "\n").utf8).write(to: URL(fileURLWithPath: "\(folder)/\(name)"))
        }
        func line(_ id: String, _ agent: String, title: String, last: TimeInterval) -> String {
            """
            {"agent":"\(agent)","sessionID":"\(id)","workspaceTitle":"\(title)","transcriptPath":"\(folder)/\(id).jsonl",\
            "startedAt":\(start - 1),"lastActivityAt":\(start + last)}
            """
        }
        let ledger = [
            line("aaaa", "claude", title: "Old name", last: -90_000), line("aaaa", "claude", title: "One | two", last: 0),
            line("bbbb", "codex", title: "Codex", last: 0), line("cccc", "antigravity", title: "Agy", last: 0),
            line("dddd", "claude", title: "Days ago", last: -90_000)
        ].joined(separator: "\n")

        let sources = SessionSource.all(in: Data(ledger.utf8), during: Transcript.window.range, codexFolder: folder, files: .default)
        #expect(sources.map(\.id).sorted() == ["aaaa", "bbbb", "cccc"])
        let transcripts = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0.transcripts.map { $0.dropFirst(folder.count + 1) }) })
        #expect(transcripts == ["aaaa": ["aaaa.jsonl", "aaaa/subagents/agent-1.jsonl"], "bbbb": ["rollout-2026-bbbb.jsonl"], "cccc": []])

        let report = FrictionReport(day: "2026-11-20", window: Transcript.window, sources: sources, sleeps: Spans([])).text
        #expect(report.contains("| One \\| two | aaaa | claude | 0s | 0s | 1 | 2.00M (100%) | 0 | 1: 1.00M (50%) |"))
        #expect(report.contains("| Agy | cccc | antigravity | **not read** |"))
    }

    @Test func theSleepLogGivesTheMacsSleep() {
        let log = """
        2026-11-20 11:00:00 +0100 Sleep               	Entering Sleep state due to 'Clamshell Sleep':TCPKeepAlive=active Using Batt (Charge:69%) 184 secs
        2026-11-20 11:03:04 +0100 Sleep               	Entering Sleep state due to 'Low Power Sleep'
        """
        #expect(MacSleep.spans(in: log).ranges == [start..<start + 184])
    }
}
