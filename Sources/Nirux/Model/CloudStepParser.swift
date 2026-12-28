import Foundation
import NiruxCore

/// The steps an agent's transcript records as it grows (`TranscriptLineReader`),
/// for Nirux Cloud: each tool the main thread calls, on its short target
/// (`target`), and what the agent wrote before it. What it writes after
/// its last call is its final message, which the journal takes at the
/// turn's end: it never becomes a step. Tool output isn't parsed; a line
/// that looks like a secret is withheld. Claude's transcript, the rollout
/// of a Codex thread, or an Antigravity conversation's; the last two take
/// the names of Claude's tools.
struct CloudStepParser: TranscriptLineParser {
    private(set) var steps: [NiruxCloud.Step] = []
    /// What the agent wrote since its last call: steps once it calls a tool.
    private var unsent: [String] = []
    private var agent = CodingAgent.claude
    /// Codex and Antigravity: until a read reaches the file's end, each user
    /// message drops what came before it, so one read from its start keeps
    /// its latest turn's.
    private var catchesUp = false
    /// Antigravity: when its process began, to the second as its transcript
    /// dates a step. A conversation it took up holds turns from before.
    private(set) var turnsSince = Date.distantPast
    private var isInEarlierTurn = true
    private var cwd: String?
    private var home: String?

    init() {}

    init(agent: CodingAgent = .claude, cwd: String?, home: String?, turnsSince: TimeInterval = 0) {
        self.agent = agent
        catchesUp = agent != .claude
        self.turnsSince = Date(timeIntervalSince1970: turnsSince.rounded(.down))
        self.cwd = cwd
        self.home = home
    }

    mutating func consume(line: Data) {
        switch agent {
        case .codex: consumeCodex(line)
        case .agy: consumeAgy(line)
        default: consumeClaude(line)
        }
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
        guard let (item, texts) = Self.codexItem(line) else { return }
        switch item["type"] as? String {
        case "UserMessage":
            if catchesUp { steps = [] }
            unsent = []
        case "AgentMessage" where item["phase"] as? String != "final_answer":
            unsent += texts
        default:
            for call in Self.codexCalls(of: item) { called(call.tool, input: call.input) }
        }
    }

    typealias Call = (tool: String, input: [String: Any])

    /// The calls an item of a Codex turn stands for.
    static func codexCalls(of item: [String: Any]) -> [Call] {
        switch item["type"] as? String {
        case "CommandExecution":
            return [("Bash", ["command": script(of: item["command"] as? [String] ?? [])])]
        case "FileChange":
            return (item["changes"] as? [String: Any] ?? [:]).keys.sorted().map { ("Edit", ["file_path": $0]) }
        case "McpToolCall":
            guard let server = item["server"] as? String, let tool = item["tool"] as? String else { return [] }
            return [("mcp__\(server)__\(tool)", item["arguments"] as? [String: Any] ?? [:])]
        case "ImageView":
            return [("Read", ["file_path": item["path"] as? String ?? ""])]
        case "Extension" where item["kind"] as? String == "web.search":
            let action = item["action"] as? [String: Any]
            switch action?["type"] as? String {
            case "search": return [("WebSearch", ["query": item["query"] as? String ?? ""])]
            case "openPage", "findInPage": return [("WebFetch", ["url": action?["url"] as? String ?? ""])]
            default: return []
            }
        default:
            return []
        }
    }

    /// A step of an Antigravity conversation (agy 1.6.0). A prompt only says
    /// that a turn starts: what it holds is never read, nor what the model
    /// thinks, what a tool returned, or what agy tells the model.
    private mutating func consumeAgy(_ line: Data) {
        guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return }
        switch object["type"] as? String {
        case "USER_INPUT":
            if catchesUp { (steps, unsent) = ([], []) } else { sayUnsent() }
            let typedAt = (object["created_at"] as? String).flatMap { try? Date($0, strategy: .iso8601) }
            isInEarlierTurn = typedAt.map { $0 < turnsSince } ?? true
        case "PLANNER_RESPONSE" where !isInEarlierTurn:
            if let text = object["content"] as? String, !text.isEmpty { unsent.append(text) }
            for call in object["tool_calls"] as? [[String: Any]] ?? [] {
                guard let name = call["name"] as? String else { continue }
                let (tool, input) = Self.agyCall(name, args: call["args"] as? [String: Any] ?? [:])
                called(tool, input: input)
            }
        default:
            return
        }
    }

    static func agyCall(_ name: String, args: [String: Any]) -> Call {
        switch name {
        case "run_command": ("Bash", ["command": args["CommandLine"] as? String ?? ""])
        case "read_file": ("Read", ["file_path": args["Path"] as? String ?? ""])
        case "edit_file": ("Edit", ["file_path": args["Path"] as? String ?? ""])
        case "write_file": ("Write", ["file_path": args["Path"] as? String ?? ""])
        case "search_web": ("WebSearch", ["query": args["query"] as? String ?? ""])
        case "call_mcp_tool": ("mcp__\(args["ServerName"] as? String ?? "")__\(args["ToolName"] as? String ?? "")", [:])
        case "invoke_subagent": ("Agent", ["description": args["Role"] as? String ?? ""])
        case "ask_question": ("AskUserQuestion", args)
        default: (name, [:])
        }
    }

    /// The turn is over. What the agent ended it on, once, when it answered;
    /// the rest of what it wrote since its last call becomes steps.
    mutating func endTurn(answered: Bool) -> String? {
        let final = answered ? unsent.popLast() : nil
        sayUnsent()
        return final
    }

    private static let itemCompleted = Data(#""item_completed""#.utf8)

    /// An item a Codex turn completed, and its texts.
    static func codexItem(_ line: Data) -> (item: [String: Any], texts: [String])? {
        guard line.range(of: itemCompleted) != nil,
              let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let payload = object["payload"] as? [String: Any], payload["type"] as? String == "item_completed",
              let item = payload["item"] as? [String: Any] else { return nil }
        return (item, (item["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String })
    }

    /// The script a Codex command runs: its shell's `-lc` one, or the
    /// command as it reads.
    private static func script(of command: [String]) -> String {
        command.count == 3 && ["-c", "-lc"].contains(command[1]) ? command[2] : command.joined(separator: " ")
    }

    /// A tool called: what the agent wrote before it, then the call.
    private mutating func called(_ tool: String, input: [String: Any]) {
        sayUnsent()
        steps += [NiruxCloud.Step(tool: tool, target: Self.target(of: tool, input: input, cwd: cwd, home: home))].compactMap { $0 }
    }

    private mutating func sayUnsent() {
        steps += unsent.compactMap { NiruxCloud.Step(text: TranscriptLastMessage.withholdingSecrets(CloudReplyPictures.shared($0)).text) }
        unsent = []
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
        return raw.map { TranscriptLastMessage.withholdingSecrets(CloudReplyPictures.shared($0)).text } ?? ""
    }

    /// The steps read since the last call; none while a catch-up hasn't
    /// read through (`readThrough`: the read reached the file's end).
    mutating func takeSteps(readThrough: Bool) -> [NiruxCloud.Step] {
        guard readThrough || !catchesUp else { return [] }
        catchesUp = false
        defer { steps = [] }
        return steps
    }
}

typealias CloudStepReader = TranscriptLineReader<CloudStepParser>

/// Whether a Codex thread read `text`: its rollout records a prompt once the
/// model gets it, one sent in the middle of a turn after the running tool.
struct CodexPromptParser: TranscriptLineParser {
    var text = ""
    private(set) var isRead = false

    mutating func consume(line: Data) {
        guard !isRead, let (item, texts) = CloudStepParser.codexItem(line), item["type"] as? String == "UserMessage" else { return }
        isRead = texts.joined() == text
    }
}

typealias CodexPromptReader = TranscriptLineReader<CodexPromptParser>
