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

/// What a Codex rollout's completed items become in Nirux Cloud.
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
        XCTAssertEqual(parser.takeSteps(), [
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
        XCTAssertEqual(parser.takeSteps(), [])
    }

    func testARolloutReadFromItsStartWaitsForItsLaunchPrompt() throws {
        func steps(first: String) throws -> [NiruxCloud.Step] {
            var parser = CloudStepParser(agent: .codex, launchPrompt: "Fix the login page", cwd: "/work", home: nil)
            for item in [
                CodexRollout.ran("ls"), CodexRollout.user(first), CodexRollout.said("Looking."), CodexRollout.ran("make"),
                ["type": "AgentMessage", "content": [["type": "Text", "text": "Made."]]], CodexRollout.user("Go on"), CodexRollout.ran("git status"),
            ] { parser.consume(line: try CodexRollout.completed(item)) }
            return parser.takeSteps()
        }
        XCTAssertEqual(try steps(first: "Fix the login page"), [.text("Looking."), .tool("Bash", target: "make"), .tool("Bash", target: "git status")], "a Codex without phases: the words its turn ends on stay out")
        XCTAssertEqual(try steps(first: "Write a title for: Fix the login page"), [], "another thread's rollout")
    }
}
