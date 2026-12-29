import Foundation
import XCTest
@testable import Nirux

/// What Nirux reads of the transcript a CLI keeps of an agent its session started.
final class SessionAgentTranscriptTests: XCTestCase {
    private static let stamp = "2026-12-28T10:00:00.000Z"

    private func transcript(_ agent: CodingAgent, id: String = "a1", _ lines: [[String: Any]]) throws -> [String] {
        var parser = SessionAgentTranscript(agent: agent, id: id, cwd: "/work/app", home: "/Users/sam")
        for line in lines { parser.consume(line: try JSONSerialization.data(withJSONObject: line)) }
        return Self.read(parser.entries)
    }

    private static func read(_ entries: [SessionAgentTranscript.Entry]) -> [String] {
        entries.map { entry in
            switch entry {
            case .asked(let text): "asked: \(text)"
            case .wrote(let text): "wrote: \(text)"
            case .called(let call): ([call.isRunning ? "running:" : "ran:", call.tool] + [call.target].compactMap(\.self)).joined(separator: " ")
            case .skipped: "…"
            }
        }
    }

    // MARK: - Claude Code

    private func claude(_ type: String, _ content: Any, _ more: [String: Any] = [:]) -> [String: Any] {
        ["type": type, "isSidechain": true, "timestamp": Self.stamp, "message": ["role": type, "content": content]].merging(more) { $1 }
    }

    func testClaudesSubagentReadsAsWhatItWasAskedWroteAndRan() throws {
        let entries = try transcript(.claude, [
            claude("user", "Compare the two parsers."),
            ["type": "attachment", "attachment": ["type": "skill_listing", "content": "skills"]],
            claude("user", "<system-reminder>…</system-reminder>", ["isMeta": true]),
            claude("assistant", [["type": "thinking", "thinking": "Where are they?"]]),
            claude("assistant", [["type": "text", "text": "I read both files first."]]),
            claude("assistant", [["type": "tool_use", "id": "t1", "name": "Read", "input": ["file_path": "/work/app/Sources/Parser.swift"]]]),
            claude("assistant", [["type": "tool_use", "id": "t2", "name": "Bash", "input": ["command": "swift test"]]]),
            claude("user", [["type": "tool_result", "tool_use_id": "t1", "content": "struct Parser {}"]]),
            ["type": "api-request-blob", "message": ["role": "user", "content": "Compare the two parsers."]],
            claude("user", [["type": "text", "text": "[Request interrupted by user]"]]),
        ])
        XCTAssertEqual(entries, [
            "asked: Compare the two parsers.", "wrote: I read both files first.", "ran: Read Sources/Parser.swift", "running: Bash swift test",
        ])
    }

    func testASkillReadsFromWhatItWasGivenWhichClaudeMarksAsItsOwnWords() throws {
        let entries = try transcript(.claude, [
            ["type": "attachment", "attachment": ["type": "queued_command", "prompt": "later"]],
            claude("user", "Review target: the parser.", ["isMeta": true]),
            claude("user", "<system-reminder>…</system-reminder>", ["isMeta": true]),
            claude("assistant", [["type": "text", "text": "I read it."]]),
        ])
        XCTAssertEqual(entries, ["asked: Review target: the parser.", "wrote: I read it."])
    }

    // MARK: - Codex

    private func codex(_ type: String, _ payload: [String: Any]) -> [String: Any] {
        ["timestamp": Self.stamp, "type": type, "payload": payload]
    }

    private func item(_ thread: String, _ item: [String: Any]) -> [String: Any] {
        codex("event_msg", ["type": "item_completed", "thread_id": thread, "item": item])
    }

    private func command(_ script: String, id: String, in thread: String = "a1") -> [String: Any] {
        item(thread, ["type": "CommandExecution", "id": id, "command": ["/bin/zsh", "-lc", script]])
    }

    func testCodexsAgentReadsWithoutTheConversationItWasForkedFrom() throws {
        func call(_ name: String, _ arguments: String, id: String) -> [String: Any] {
            codex("response_item", ["type": "function_call", "name": name, "arguments": arguments, "call_id": id])
        }
        let entries = try transcript(.codex, [
            codex("event_msg", ["type": "task_started"]),
            item("0", ["type": "AgentMessage", "id": "m0", "content": [["type": "Text", "text": "I start two agents."]]]),
            call("spawn_agent", #"{"task_name":"parsers"}"#, id: "c0"),
            codex("event_msg", ["type": "task_started"]),
            call("exec_command", #"{"cmd":"rg parser"}"#, id: "c1"),
            command("rg -n parser", id: "c1"),
            item("a1", ["type": "AgentMessage", "id": "m1", "content": [["type": "Text", "text": "Both split on commas."]]]),
            call("exec_command", #"{"cmd":"swift test"}"#, id: "c2"),
            call("exec_command", #"{"cmd":"swift build"}"#, id: "c3"),
            command("swift build", id: "c3"),
            call("write_stdin", #"{"session_id":1}"#, id: "c4"),
            codex("event_msg", ["type": "task_started"]),
        ])
        XCTAssertEqual(entries, ["ran: Bash rg -n parser", "wrote: Both split on commas.", "running: Bash swift test", "ran: Bash swift build"])
    }

    func testAScriptCodexRanReadsAsTheCallsItMade() throws {
        let script = codex("response_item", ["type": "custom_tool_call", "name": "exec", "input": "await run()", "call_id": "c1"])
        XCTAssertEqual(try transcript(.codex, [script]), ["running: exec"])
        let output = codex("response_item", ["type": "custom_tool_call_output", "call_id": "c1", "output": "ok"])
        XCTAssertEqual(try transcript(.codex, [script, command("swift test", id: "x1"), output]), ["ran: Bash swift test"])
    }

    // MARK: - Antigravity

    func testAntigravitysSubagentReadsAsWhatItWasAskedWroteAndRan() throws {
        func step(_ type: String, _ content: String, source: String = "MODEL", calls: [[String: Any]] = []) -> [String: Any] {
            ["type": type, "source": source, "content": content, "created_at": Self.stamp, "tool_calls": calls]
        }
        func message(from sender: String, _ content: String) -> [String: Any] {
            step("SYSTEM_MESSAGE", "<SYSTEM_MESSAGE>\n[Message] timestamp=1 sender=\(sender) priority=high content=\(content)\n</SYSTEM_MESSAGE>", source: "SYSTEM")
        }
        func run(_ command: String) -> [String: Any] { ["name": "run_command", "args": ["CommandLine": command]] }
        let entries = try transcript(.agy, [
            message(from: "c0", "Compare the two parsers.\nThen say which is right."),
            message(from: "system", "A task ended."),
            step("PLANNER_RESPONSE", "I run both.", calls: [run("swift test"), run("swift build")]),
            step("GENERIC", "ok"),
        ])
        XCTAssertEqual(entries, [
            "asked: Compare the two parsers.\nThen say which is right.", "wrote: I run both.", "ran: Bash swift test", "running: Bash swift build",
        ])
    }

    // MARK: - The file

    private func file(_ lines: [[String: Any]]) throws -> URL {
        let url = try temporaryFolder("session-agent").appending(path: "agent-a1.jsonl")
        try Data().write(to: url)
        try append(lines, to: url)
        return url
    }

    private func append(_ lines: [[String: Any]], to url: URL) throws {
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.seekToEnd()
        for line in lines { try file.write(contentsOf: try JSONSerialization.data(withJSONObject: line) + Data("\n".utf8)) }
    }

    private func reader(_ url: URL, tailBytes: Int = SessionAgentReader.tailBytes) -> SessionAgentReader {
        SessionAgentReader(path: url.path, parser: SessionAgentTranscript(agent: .claude, id: "a1", cwd: nil, home: nil), tailBytes: tailBytes)
    }

    func testALongTranscriptReadsFromItsEndAfterWhatItWasAsked() throws {
        let url = try file([claude("user", "Compare the two parsers.")] + (0..<200).map { claude("assistant", [["type": "text", "text": "Step \($0)"]]) })
        let reading = try XCTUnwrap(reader(url, tailBytes: 1_000).reading())
        let entries = Self.read(reading.entries)
        XCTAssertEqual(entries.prefix(2), ["asked: Compare the two parsers.", "…"])
        XCTAssertEqual(entries.last, "wrote: Step 199")
        XCTAssertLessThan(entries.count, 12)

        try append([claude("assistant", [["type": "text", "text": "Done."]])], to: url)
        XCTAssertEqual(Self.read(try XCTUnwrap(reading.reading()).entries), entries + ["wrote: Done."])

        let reminders = Array(repeating: claude("user", "<system-reminder>…</system-reminder>", ["isMeta": true]), count: 20)
        let skill = try file([claude("user", "Review target: the parser.", ["isMeta": true])] + reminders)
        XCTAssertEqual(Self.read(try XCTUnwrap(reader(skill, tailBytes: 1_000).reading()).entries), ["asked: Review target: the parser.", "…"])
    }

    func testAFileThatIsNoLongerTheOneReadEndsTheReading() throws {
        let asked = claude("user", "Compare the two parsers."), url = try file([asked, asked])
        let reading = try XCTUnwrap(reader(url).reading())
        try file([asked, asked, asked]).withUnsafeFileSystemRepresentation { from in
            _ = url.withUnsafeFileSystemRepresentation { Darwin.rename(from!, $0!) }
        }
        XCTAssertNil(reading.reading(), "another file in its place")

        let shrunk = try file([asked, asked])
        let long = try XCTUnwrap(reader(shrunk).reading())
        try FileHandle(forWritingTo: shrunk).truncate(atOffset: 10)
        XCTAssertNil(long.reading(), "shorter")
        try FileManager.default.removeItem(at: shrunk)
        XCTAssertNil(long.reading(), "gone")
        XCTAssertFalse(SessionAgentReader.canRead(shrunk.path))
    }
}
