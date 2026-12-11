import Foundation
import NiruxCore

/// The steps an agent's transcript records as it grows (`TranscriptLineReader`),
/// for Nirux Cloud: each tool the main thread calls, on its short target
/// (`target`), and what the agent wrote before it. What it writes after
/// its last call is its final message, which the journal takes at the
/// turn's end: it never becomes a step. Tool output isn't parsed; a line
/// that looks like a secret is withheld. Claude's transcript, or the
/// rollout of a Codex thread, whose completed items take the names of
/// Claude's tools.
struct CloudStepParser: TranscriptLineParser {
    private(set) var steps: [NiruxCloud.Step] = []
    /// What the agent wrote since its last call: steps once it calls a tool.
    private var unsent: [String] = []
    private var agent = CodingAgent.claude
    private var gate = Gate.open
    private var cwd: String?
    private var home: String?

    /// A rollout read from its start yields steps only once its first user
    /// message proves it the thread Nirux launched (`launchPrompt`).
    private enum Gate: Equatable {
        case open
        case awaiting(digest: String)
        case closed
    }

    init() {}

    init(agent: CodingAgent = .claude, launchPrompt: String? = nil, cwd: String?, home: String?) {
        self.agent = agent
        gate = launchPrompt.map { .awaiting(digest: CodexLaunch.promptDigest($0)) } ?? .open
        self.cwd = cwd
        self.home = home
    }

    mutating func consume(line: Data) {
        if agent == .codex { consumeCodex(line) } else { consumeClaude(line) }
    }

    private mutating func consumeClaude(_ line: Data) {
        guard let object = line.withUnsafeBytes({ bytes in
            bytes.isEmpty || TranscriptSearch.isSkippablePrefix(bytes) || TranscriptSearch.isToolResult(bytes) ? nil : TranscriptSearch.object(bytes)
        }), object["isSidechain"] as? Bool != true else { return }
        switch object["type"] as? String {
        // Whoever wrote it (the user, a task notification, a hook), a turn
        // goes on from there.
        case "user":
            unsent = []
        case "assistant" where !TranscriptSearch.isAside(object):
            let body = object["message"] as? [String: Any]
            guard body?["model"] as? String != "<synthetic>" else { return }
            for part in body?["content"] as? [[String: Any]] ?? [] {
                switch part["type"] as? String {
                case "text":
                    if let text = part["text"] as? String { unsent.append(text) }
                case "tool_use":
                    guard let name = part["name"] as? String else { continue }
                    called(name, input: part["input"] as? [String: Any] ?? [:])
                default:
                    continue
                }
            }
        default:
            return
        }
    }

    /// What Codex's turns completed (`item_completed`): a command, a file
    /// changed, a web search or page, an MCP tool, an image viewed. Its
    /// final answer, its reasoning and the calls behind each item aren't.
    private mutating func consumeCodex(_ line: Data) {
        guard line.range(of: Self.itemCompleted) != nil,
              let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let payload = object["payload"] as? [String: Any], payload["type"] as? String == "item_completed",
              let item = payload["item"] as? [String: Any] else { return }
        let texts = (item["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
        switch item["type"] as? String {
        case "UserMessage":
            if case .awaiting(let digest) = gate { gate = texts.first.map(CodexLaunch.promptDigest) == digest ? .open : .closed }
            unsent = []
        case "AgentMessage" where item["phase"] as? String != "final_answer":
            unsent += texts
        case "CommandExecution":
            called("Bash", input: ["command": Self.script(of: item["command"] as? [String] ?? [])])
        case "FileChange":
            for path in (item["changes"] as? [String: Any] ?? [:]).keys.sorted() { called("Edit", input: ["file_path": path]) }
        case "McpToolCall":
            guard let server = item["server"] as? String, let tool = item["tool"] as? String else { return }
            called("mcp__\(server)__\(tool)", input: item["arguments"] as? [String: Any] ?? [:])
        case "ImageView":
            called("Read", input: ["file_path": item["path"] as? String ?? ""])
        case "Extension" where item["kind"] as? String == "web.search":
            let action = item["action"] as? [String: Any]
            switch action?["type"] as? String {
            case "search": called("WebSearch", input: ["query": item["query"] as? String ?? ""])
            case "openPage", "findInPage": called("WebFetch", input: ["url": action?["url"] as? String ?? ""])
            default: return
            }
        default:
            return
        }
    }

    private static let itemCompleted = Data(#""item_completed""#.utf8)

    /// The script a Codex command runs: its shell's `-lc` one, or the
    /// command as it reads.
    private static func script(of command: [String]) -> String {
        command.count == 3 && ["-c", "-lc"].contains(command[1]) ? command[2] : command.joined(separator: " ")
    }

    /// A tool called: what the agent wrote before it, then the call.
    private mutating func called(_ tool: String, input: [String: Any]) {
        defer { unsent = [] }
        guard gate == .open else { return }
        steps += unsent.compactMap { NiruxCloud.Step(text: TranscriptLastMessage.withholdingSecrets($0).text) }
        steps += [NiruxCloud.Step(tool: tool, target: Self.target(of: tool, input: input, cwd: cwd, home: home))].compactMap { $0 }
    }

    /// What a step says a call works on: a shell command's program alone,
    /// as its arguments may carry a secret; a URL without its query or
    /// credentials; the call's summary otherwise.
    static func target(of tool: String, input: [String: Any], cwd: String?, home: String?) -> String {
        let raw: String? = switch tool {
        case _ where AgentToolInput.shellTools.contains(tool):
            (input["command"] as? String).flatMap { AgentShellCommand($0).family }
        case "WebFetch":
            (input["url"] as? String).flatMap(URLComponents.init(string:)).flatMap { url in
                var bare = url
                (bare.user, bare.password, bare.query, bare.fragment) = (nil, nil, nil, nil)
                return bare.string
            }
        default:
            AgentToolInput.summary(toolName: tool, input: input, cwd: cwd, home: home)
        }
        return raw.map { TranscriptLastMessage.withholdingSecrets($0).text } ?? ""
    }

    /// The steps read since the last call.
    mutating func takeSteps() -> [NiruxCloud.Step] {
        defer { steps = [] }
        return steps
    }
}

typealias CloudStepReader = TranscriptLineReader<CloudStepParser>
