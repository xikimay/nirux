import Foundation
import NiruxCore

/// What an agent of a session was asked, wrote and ran, from the transcript its CLI keeps of it.
/// What its tools returned is left out.
struct SessionAgentTranscript: TranscriptLineParser, Sendable {
    enum Entry: Hashable, Sendable {
        case asked(String)
        case wrote(String)
        case called(Call)
        /// Older steps, not read.
        case skipped
    }

    struct Call: Hashable, Sendable {
        let id: String?
        let tool: String
        let target: String?
        let startedAt: Date?
        var isRunning: Bool
    }

    private(set) var entries: [Entry] = []
    private var agent = CodingAgent.claude
    private var id = ""
    private var cwd: String?
    private var home: String?
    /// Codex: an item of its own was read. What comes before is its parent's conversation, forked.
    private var hasStarted = false
    /// Claude: what opens the file was read. It is what the agent was asked, even where Claude marks it as its own words.
    private var isPastOpening = false

    init() {}

    init(agent: CodingAgent, id: String, cwd: String?, home: String?) {
        self.agent = agent
        self.id = id
        self.cwd = cwd
        self.home = home
    }

    /// For a file read from further on.
    var pastOpening: Self {
        var next = self
        next.isPastOpening = true
        return next
    }

    mutating func consume(line: Data) {
        guard let object = line.withUnsafeBytes(TranscriptSearch.object) else { return }
        switch agent {
        case .codex: consumeCodex(object)
        case .agy: consumeAgy(object)
        default: consumeClaude(object)
        }
    }

    // MARK: - Claude Code

    private mutating func consumeClaude(_ object: [String: Any]) {
        let isAgents = object["type"] as? String == "assistant"
        guard isAgents || object["type"] as? String == "user", object["isCompactSummary"] as? Bool != true,
              !isPastOpening || object["isMeta"] as? Bool != true else { return }
        let content = (object["message"] as? [String: Any])?["content"]
        let parts = content as? [[String: Any]] ?? (content as? String).map { [["type": "text", "text": $0]] } ?? []
        for part in parts {
            switch part["type"] as? String {
            case "text":
                let text = part["text"] as? String ?? ""
                if isAgents { say(text) } else if !text.hasPrefix("[Request interrupted") { say(text, as: Entry.asked) }
                isPastOpening = true
            case "tool_use":
                call(part["name"] as? String, part["input"] as? [String: Any], id: part["id"] as? String, at: object["timestamp"])
            case "tool_result":
                finish(part["tool_use_id"] as? String)
            default:
                continue
            }
        }
    }

    // MARK: - Codex

    private mutating func consumeCodex(_ object: [String: Any]) {
        guard let payload = object["payload"] as? [String: Any] else { return }
        switch payload["type"] as? String {
        case "task_started" where !hasStarted:
            entries = []
        case "item_completed" where payload["thread_id"] as? String == id:
            hasStarted = true
            if let item = payload["item"] as? [String: Any] { complete(item, at: object["timestamp"]) }
        case "function_call", "custom_tool_call":
            guard let (tool, input) = Self.codexCall(payload) else { return }
            call(tool, input, id: payload["call_id"] as? String, at: object["timestamp"])
        case "function_call_output", "custom_tool_call_output":
            finish(payload["call_id"] as? String)
        default:
            return
        }
    }

    private mutating func complete(_ item: [String: Any], at timestamp: Any?) {
        if item["type"] as? String == "AgentMessage" {
            return say((item["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n"))
        }
        let done = CloudStepParser.codexCalls(of: item).map { entry($0.tool, $0.input, id: nil, at: timestamp, isRunning: false) }
        guard !done.isEmpty else { return }
        // In the place of its call, which said less.
        let index = index(of: item["id"] as? String)
        entries.replaceSubrange(index.map { $0..<$0 + 1 } ?? entries.endIndex..<entries.endIndex, with: done)
    }

    /// Codex's JavaScript tool: what its script ran completes as items.
    private static let script = "exec"

    /// A call as Codex writes it before it runs. Nil for one that only waits for another.
    private static func codexCall(_ payload: [String: Any]) -> CloudStepParser.Call? {
        let arguments = (payload["arguments"] as? String).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) } as? [String: Any]
        switch payload["name"] as? String {
        case nil, "write_stdin", "wait": return nil
        case "exec_command": return ("Bash", ["command": arguments?["cmd"] as? String ?? ""])
        case "spawn_agent": return ("Agent", ["description": arguments?["task_name"] as? String ?? ""])
        case let name?: return (name, [:])
        }
    }

    // MARK: - Antigravity

    private mutating func consumeAgy(_ object: [String: Any]) {
        let content = object["content"] as? String ?? ""
        switch object["type"] as? String {
        case "SYSTEM_MESSAGE":
            guard let message = content.firstMatch(of: /(?s)\[Message\] [^\n]*?sender=(\S+) [^\n]*?content=(.*?)\n?<\/SYSTEM_MESSAGE>/),
                  message.1 != "system" else { return }
            say(String(message.2), as: Entry.asked)
        case "USER_INPUT":
            guard let request = content.firstMatch(of: /(?s)<USER_REQUEST>(.*?)<\/USER_REQUEST>/) else { return }
            say(String(request.1), as: Entry.asked)
        case "PLANNER_RESPONSE":
            say(content)
            for step in object["tool_calls"] as? [[String: Any]] ?? [] {
                guard let name = step["name"] as? String else { continue }
                let (tool, input) = CloudStepParser.agyCall(name, args: step["args"] as? [String: Any] ?? [:])
                call(tool, input, id: nil, at: object["created_at"])
            }
        case _ where object["source"] as? String == "MODEL":
            // Results name no call: they come in the calls' order.
            let last = entries.lastIndex { if case .called(let call) = $0 { !call.isRunning } else { true } }
            finish(at: last.map { $0 + 1 } ?? 0)
        default:
            return
        }
    }

    // MARK: - Entries

    private mutating func say(_ text: String, as entry: (String) -> Entry = Entry.wrote) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { entries.append(entry(text)) }
    }

    private mutating func call(_ tool: String?, _ input: [String: Any]?, id: String?, at timestamp: Any?) {
        guard let tool, !tool.isEmpty else { return }
        entries.append(entry(tool, input ?? [:], id: id, at: timestamp, isRunning: true))
    }

    private func entry(_ tool: String, _ input: [String: Any], id: String?, at timestamp: Any?, isRunning: Bool) -> Entry {
        .called(Call(
            id: id, tool: tool, target: AgentToolInput.summary(toolName: tool, input: input, cwd: cwd, home: home),
            startedAt: (timestamp as? String).flatMap(TranscriptSearch.date), isRunning: isRunning
        ))
    }

    private func index(of id: String?) -> Int? {
        guard let id else { return nil }
        return entries.lastIndex { if case .called(let call) = $0 { call.id == id } else { false } }
    }

    private mutating func finish(_ id: String?) {
        if let index = index(of: id) { finish(at: index) }
    }

    private mutating func finish(at index: Int) {
        guard entries.indices.contains(index), case .called(var call) = entries[index] else { return }
        call.isRunning = false
        if agent == .codex, call.tool == Self.script { entries.remove(at: index) } else { entries[index] = .called(call) }
    }
}

/// Reads an agent's transcript as it grows: what it was asked, then the end of it.
struct SessionAgentReader: Sendable {
    static let tailBytes = 8 * 1024 * 1024
    /// Room for what it was asked, at the start of the file.
    private static let headBytes = 256 * 1024

    let path: String
    private var transcript: TranscriptLineReader<SessionAgentTranscript>
    private var opening: [SessionAgentTranscript.Entry] = []
    private var file: ino_t?

    init(path: String, parser: SessionAgentTranscript, tailBytes: Int = Self.tailBytes) {
        self.path = path
        transcript = TranscriptLineReader(path: path, parser: parser, tailBytes: tailBytes)
    }

    var entries: [SessionAgentTranscript.Entry] { opening + transcript.parser.entries }

    /// What it reads once it took in what the file gained. Nil when that isn't the file it was: gone, shorter or another.
    func reading() -> Self? {
        guard let found = Self.file(at: path), file == nil || file == found.id, found.size >= transcript.readOffset else { return nil }
        var next = self
        if file == nil, let tailBytes = transcript.tailBytes, found.size > tailBytes {
            var head = TranscriptLineReader(path: path, parser: transcript.parser)
            _ = head.readAppended(budget: Self.headBytes)
            next.opening = head.parser.entries.prefix(1).filter { if case .asked = $0 { true } else { false } } + [.skipped]
            next.transcript = TranscriptLineReader(path: path, parser: transcript.parser.pastOpening, tailBytes: tailBytes)
        }
        next.file = found.id
        while !next.transcript.readAppended() {}
        return next
    }

    static func canRead(_ path: String) -> Bool { file(at: path) != nil }

    private static func file(at path: String) -> (id: ino_t, size: off_t)? {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return (info.st_ino, info.st_size)
    }
}
