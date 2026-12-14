import XCTest
@testable import Nirux

/// NIRUX_HISTORY_BENCH=1 swift test -c release --filter HistorySearchBenchmarkTests
final class HistorySearchBenchmarkTests: XCTestCase {
    func testSearch() throws {
        guard ProcessInfo.processInfo.environment["NIRUX_HISTORY_BENCH"] == "1" else {
            throw XCTSkip("Set NIRUX_HISTORY_BENCH=1 to measure history search")
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        try measureQueries(in: Self.corpus(in: folder, withTools: true), label: "tools")
        try measureQueries(in: Self.corpus(in: folder, withTools: false), label: "messages")
    }

    private func measureQueries(in transcripts: [HistorySearch.Transcript], label: String) throws {
        for (text, expected) in [("10x", 0), ("workspace", 192), ("\"décision finale\"", 192), ("merge queue", 96)] {
            var samples: [Double] = []
            for _ in 0..<20 {
                let start = ProcessInfo.processInfo.systemUptime
                var budget = TranscriptSearch.Budget.standard(now: start)
                let query = try HistorySearch.Query(text)
                let result = HistorySearch.search(query, in: transcripts, budget: &budget)
                let answer = HistorySearch.render(result, of: query, transcripts: transcripts, currentSession: nil)
                samples.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
                XCTAssertFalse(answer.isEmpty)
                XCTAssertFalse(result.isCut)
                XCTAssertEqual(result.total, expected)
            }
            samples.sort()
            print("history_search \(label) \(text) median \((samples[9] + samples[10]) / 2) ms, p95 \(samples[18]) ms")
        }
    }

    private static func corpus(in folder: URL, withTools: Bool) throws -> [HistorySearch.Transcript] {
        let french = "La sélection s’affiche dans l’éditeur. Voilà un exemple en français. "
        let english = "Selecting a file opens the editor in a new column. Here is a sample from the project. "
        let source = "    if let current = selection { render(current, theme: theme) } // Open file in workspace\n"
        let excerpt = String(repeating: source, count: 48)
        let outputs = [english, french].map { String(repeating: excerpt + String(repeating: $0, count: 4), count: 6) }
        let messages = withTools ? [french, english] : [french, english, "Открыть файл в новой вкладке. ", "在新标签页中打开文件。"]
        return try (0..<12).map { session in
            var lines = [try HistorySearchTests.line(["type": "ai-title", "aiTitle": "Projet \(session)"])]
            for turn in 0..<256 {
                let time = String(format: "2026-10-%02dT12:%02d:%02d.123Z", session + 1, turn / 60, turn % 60)
                var note = messages[turn % messages.count]
                if turn.isMultiple(of: 32) { note += "DÉCISION FINALE pour le workspace. " }
                if turn.isMultiple(of: 64) { note += "Merge queue " }
                lines.append(try HistorySearchTests.prompt(note, at: time))
                if !withTools {
                    lines.append(try HistorySearchTests.answer(String(repeating: note, count: 16), at: time))
                    continue
                }
                lines.append(try HistorySearchTests.line([
                    "type": "assistant", "message": ["content": [
                        ["type": "thinking", "thinking": String(repeating: note, count: 3)],
                        ["type": "tool_use", "name": "Read", "input": ["file_path": "/repo/Sources/Views/File.swift"]]
                    ]]
                ]))
                let output = outputs[turn.isMultiple(of: 4) ? 0 : 1]
                lines.append(try HistorySearchTests.line([
                    "type": "user", "message": ["content": [["type": "tool_result", "content": output]]]
                ]))
                lines.append(try HistorySearchTests.answer(String(repeating: note, count: 4), at: time))
            }
            let path = folder.appendingPathComponent("\(session).jsonl")
            try lines.joined(separator: "\n").write(to: path, atomically: true, encoding: .utf8)
            return HistorySearch.Transcript(path: path.path, sessionID: "test-\(session)", modified: .distantPast, cwd: nil, record: nil)
        }
    }
}
