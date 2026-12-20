import NiruxCore
import XCTest
@testable import Nirux

/// Lines of a Codex rollout, shaped as Codex 0.174 writes them.
enum CodexRollout {
    static func completed(_ item: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["type": "event_msg", "payload": ["type": "item_completed", "thread_id": "t1", "item": item]])
    }

    static func user(_ text: String) -> [String: Any] { ["type": "UserMessage", "content": [["type": "text", "text": text]]] }

    static func said(_ text: String, phase: String = "commentary") -> [String: Any] {
        ["type": "AgentMessage", "content": [["type": "Text", "text": text]], "phase": phase]
    }

    static func ran(_ script: String) -> [String: Any] { ["type": "CommandExecution", "command": ["/bin/zsh", "-lc", script]] }
}

/// Steps of an Antigravity transcript, shaped as agy 1.6.0 writes them.
enum AgyTranscript {
    static func file(_ steps: [[String: Any]]) throws -> Data {
        try steps.reduce(Data()) { try $0 + JSONSerialization.data(withJSONObject: $1) + Data("\n".utf8) }
    }

    static func typed(_ text: String, at date: Date = Date()) -> [String: Any] {
        ["source": "USER_EXPLICIT", "type": "USER_INPUT", "status": "DONE", "created_at": date.formatted(.iso8601), "content": text]
    }

    /// A message one of its hooks gave.
    static func given(_ text: String) -> [String: Any] {
        typed("<USER_REQUEST>\n\(text)\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\n</ADDITIONAL_METADATA>").merging(["source": "SYSTEM_SDK"]) { $1 }
    }

    static func said(_ text: String) -> [String: Any] {
        ["source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE", "content": text, "thinking": "THOUGHT"]
    }

    static func called(_ name: String, _ args: [String: Any]) -> [String: Any] {
        ["source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE", "thinking": "THOUGHT", "tool_calls": [["name": name, "args": args]]]
    }

    static func said(_ text: String, calling name: String, _ args: [String: Any]) -> [String: Any] {
        called(name, args).merging(["content": text]) { $1 }
    }
}

/// What an agent's transcript becomes in Nirux Cloud.
final class CloudStepParserTests: XCTestCase {
    func testCodexsCompletedItemsTakeClaudesToolNames() throws {
        var parser = CloudStepParser(agent: .codex, cwd: "/work", home: "/Users/me")
        for item in [
            CodexRollout.user("Fix the login page"),
            CodexRollout.said("Checking the login page."),
            ["type": "Reasoning", "summary": ["Reading the form"]],
            CodexRollout.ran("curl -H 'Authorization: Bearer abc123def' https://api.example.com"),
            ["type": "FileChange", "changes": ["/work/b.swift": ["type": "update"], "/work/a.swift": ["type": "add"]]],
            ["type": "McpToolCall", "server": "nirux", "tool": "list_tasks", "arguments": [String: Any]()],
            ["type": "Extension", "kind": "web.search", "query": "swift regex", "action": ["type": "search", "query": "swift regex"]],
            ["type": "Extension", "kind": "web.search", "action": ["type": "openPage", "url": "https://me:pw@docs.example.com/a?token=abc#top"]],
            ["type": "Extension", "kind": "clock.sleep"],
            ["type": "ImageView", "path": "/Users/me/shot.png"],
            CodexRollout.said("Shall I deploy?", phase: "final_answer"),
            ["type": "CommandExecution", "command": ["git", "push"]],
        ] { parser.consume(line: try CodexRollout.completed(item)) }
        parser.consume(line: Data(#"{"type":"response_item","payload":{"type":"function_call","name":"exec","arguments":"{}"}}"#.utf8))
        XCTAssertEqual(parser.takeSteps(readThrough: true), [
            .text("Checking the login page."),
            .tool("Bash", target: "curl"),
            .tool("Edit", target: "a.swift"),
            .tool("Edit", target: "b.swift"),
            .tool("mcp__nirux__list_tasks", target: ""),
            .tool("WebSearch", target: "swift regex"),
            .tool("WebFetch", target: "https://docs.example.com/a"),
            .tool("Read", target: "~/shot.png"),
            .tool("Bash", target: "git push"),
        ], "no secret, no final answer, nothing but completed items")
        XCTAssertEqual(parser.takeSteps(readThrough: true), [])
    }

    func testACatchUpKeepsTheLatestTurnUntilItReadsThrough() throws {
        var parser = CloudStepParser(agent: .codex, cwd: "/work", home: nil)
        func read(_ items: [[String: Any]], through: Bool) throws -> [NiruxCloud.Step] {
            for item in items { parser.consume(line: try CodexRollout.completed(item)) }
            return parser.takeSteps(readThrough: through)
        }
        XCTAssertEqual(try read([CodexRollout.user("Fix the login page"), CodexRollout.ran("make")], through: false), [])
        XCTAssertEqual(try read([
            ["type": "AgentMessage", "content": [["type": "Text", "text": "Made."]]], CodexRollout.user("Go on"),
            CodexRollout.said("Looking."), CodexRollout.ran("ls"),
        ], through: true), [.text("Looking."), .tool("Bash", target: "ls")], "the latest turn, without the words a Codex without phases ended the last on")
        XCTAssertEqual(try read([CodexRollout.ran("pwd"), CodexRollout.user("Again"), CodexRollout.ran("git status")], through: true), [
            .tool("Bash", target: "pwd"), .tool("Bash", target: "git status"),
        ], "read through, each turn counts")
    }

    func testAntigravitysTranscriptGivesItsCallsAndWordsNeverWhatTheUserTyped() throws {
        var parser = CloudStepParser(agent: .agy, cwd: "/work", home: "/Users/me")
        func read(_ lines: [[String: Any]]) throws {
            for line in lines { parser.consume(line: try JSONSerialization.data(withJSONObject: line)) }
        }
        try read([
            AgyTranscript.typed("PROMPT one"), AgyTranscript.said("Earlier answer."), AgyTranscript.typed("PROMPT two"),
            AgyTranscript.said("Reading the note.", calling: "read_file", ["Path": "/work/note.txt"]),
            ["type": "GENERIC", "content": "TOOL OUTPUT"],
            AgyTranscript.called("run_command", ["CommandLine": "curl -H 'Authorization: Bearer abc123def' https://api.example.com"]),
            AgyTranscript.called("ask_question", ["questions": [["question": "Red or blue?", "options": ["Red", "Blue"]]]]),
            AgyTranscript.called("invoke_subagent", ["Role": "Reviewer", "Prompt": "PROMPT of the subagent"]),
            AgyTranscript.called("write_file", ["Path": "/work/a.swift", "Content": "CONTENT"]),
            AgyTranscript.called("search_web", ["query": "swift 7"]),
            AgyTranscript.called("call_mcp_tool", ["ServerName": "nirux", "ToolName": "tell", "Arguments": ["message": "ARGUMENT"]]),
            AgyTranscript.called("new_tool", ["Text": "ARGUMENT"]),
            AgyTranscript.said("I'm waiting for its reply."), ["type": "SYSTEM_MESSAGE", "content": "SYSTEM"],
            AgyTranscript.said("All done."),
        ])
        XCTAssertEqual(parser.endTurn(answered: true), "All done.")
        XCTAssertNil(parser.endTurn(answered: true))
        XCTAssertEqual(parser.takeSteps(readThrough: true), [
            .text("Reading the note."), .tool("Read", target: "note.txt"), .tool("Bash", target: "curl"),
            .tool("AskUserQuestion", target: "Red or blue?"), .tool("Agent", target: "Reviewer"),
            .tool("Write", target: "a.swift"), .tool("WebSearch", target: "swift 7"), .tool("mcp__nirux__tell", target: ""), .tool("new_tool", target: ""),
            .text("I'm waiting for its reply."),
        ], "the latest turn: no prompt, thought, tool output, system message or unknown argument")

        try read([AgyTranscript.said("Stopped here."), AgyTranscript.typed("PROMPT three"), AgyTranscript.said("Next answer.")])
        XCTAssertEqual(parser.endTurn(answered: true), "Next answer.")
        XCTAssertEqual(parser.takeSteps(readThrough: true), [.text("Stopped here.")], "a message whose turn ended unread is kept")

        try read([AgyTranscript.typed("PROMPT four"), AgyTranscript.said("Half an answer")])
        XCTAssertNil(parser.endTurn(answered: false))
        XCTAssertEqual(parser.takeSteps(readThrough: true), [.text("Half an answer")], "Esc or an error ended it")
    }

    func testAConversationAntigravityTookUpGivesOnlyTheTurnsOfItsProcess() throws {
        let began = Date(timeIntervalSince1970: 1_797_700_000.7)
        var parser = CloudStepParser(agent: .agy, cwd: "/work", home: nil, turnsSince: began.timeIntervalSince1970)
        let old = [AgyTranscript.typed("PROMPT", at: began.addingTimeInterval(-60)), AgyTranscript.called("run_command", ["CommandLine": "ls"]),
                   AgyTranscript.said("Old answer.")]
        for line in old { parser.consume(line: try JSONSerialization.data(withJSONObject: line)) }
        XCTAssertNil(parser.endTurn(answered: true))
        XCTAssertEqual(parser.takeSteps(readThrough: true), [])
        for line in [AgyTranscript.typed("PROMPT", at: began), AgyTranscript.said("New answer.")] {
            parser.consume(line: try JSONSerialization.data(withJSONObject: line))
        }
        XCTAssertEqual(parser.endTurn(answered: true), "New answer.", "typed in the second its process began")
    }
}
