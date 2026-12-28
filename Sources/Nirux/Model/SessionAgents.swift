import Foundation
import NiruxCore

/// An agent a session started beside its main one: a subagent, a skill run as a fork.
struct SessionAgent: Codable, Hashable, Sendable {
    let id: String
    /// What it was started for. Nil when only its type is told.
    var name: String?
    var type: String?
    /// Outlives the turn that started it.
    var isInBackground: Bool
    var startedAt: TimeInterval

    init(id: String, name: String? = nil, type: String? = nil, isInBackground: Bool = true, startedAt: TimeInterval) {
        self.id = id
        self.name = name.flatMap { AgentText.clean($0, maxLength: 80) }
        self.type = type.flatMap { AgentText.clean($0, maxLength: 40) }
        self.isInBackground = isInBackground
        self.startedAt = startedAt
    }
}

/// The agents at work that a session started. Its main one isn't among them.
struct SessionAgents: Equatable {
    private(set) var atWork: [SessionAgent]

    init(atWork: [SessionAgent] = []) {
        self.atWork = atWork
    }

    mutating func apply(_ event: AgentHookEvent) {
        switch event.name {
        case .sessionStart where event.source != "compact", .sessionEnd:
            atWork = []
        case .subagentStop:
            atWork.removeAll { $0.id == event.agentID }
        default:
            break
        }
        if let working = event.workingAgent, event.toolEnd != AgentToolEnd.interrupted.rawValue { note(working) }
        if let listed = event.listedAgents {
            atWork.removeAll { agent in agent.isInBackground && !listed.contains { $0.id == agent.id } }
            listed.forEach { note($0) }
        }
    }

    /// Those the main turn waited for end with it: one stopped with Esc
    /// sends no SubagentStop. If the turn goes on, their next event tells.
    mutating func endTurn() {
        atWork.removeAll { !$0.isInBackground }
    }

    private mutating func note(_ agent: SessionAgent) {
        guard let index = atWork.firstIndex(where: { $0.id == agent.id }) else { return atWork.append(agent) }
        atWork[index].name = agent.name ?? atWork[index].name
        atWork[index].type = agent.type ?? atWork[index].type
        atWork[index].isInBackground = agent.isInBackground || atWork[index].isInBackground
    }
}

// MARK: - Claude Code's hooks

extension SessionAgent {
    /// The agent a call sent to the background, which alone says what for;
    /// else the one the event comes from, at work since it says something.
    static func working(claude payload: [String: Any], at name: AgentHookEvent.Name, now: TimeInterval) -> SessionAgent? {
        if name == .postToolUse, let answer = payload["tool_response"] as? [String: Any], answer["status"] as? String == "async_launched",
           let id = answer["agentId"] as? String {
            let input = payload["tool_input"] as? [String: Any]
            return SessionAgent(id: id, name: answer["description"] as? String, type: input?["subagent_type"] as? String, startedAt: now)
        }
        // Claude's own side agents have no type.
        guard ![.subagentStop, .stop, .stopFailure].contains(name), let id = payload["agent_id"] as? String,
              let type = payload["agent_type"] as? String, !type.isEmpty else { return nil }
        let skill = name == .subagentStart ? ReviewChecklist.forkedSkill(payload) : nil
        return SessionAgent(id: id, name: skill.map { "/" + $0 }, type: type, isInBackground: skill != nil, startedAt: now)
    }

    /// The agents `background_tasks` lists at work.
    static func listed(claude payload: [String: Any], at now: TimeInterval) -> [SessionAgent]? {
        (payload["background_tasks"] as? [[String: Any]])?.compactMap { task in
            guard task["type"] as? String == "subagent", let id = task["id"] as? String else { return nil }
            return SessionAgent(id: id, name: task["description"] as? String, type: task["agent_type"] as? String, startedAt: now)
        }
    }
}

// MARK: - Antigravity's hooks

extension SessionAgent {
    /// The agent an `invoke_subagent` call created: its role is in the call, its conversation in the result's text.
    static func invoked(agy payload: [String: Any], at now: TimeInterval) -> SessionAgent? {
        guard let call = payload["toolCall"] as? [String: Any], call["name"] as? String == "invoke_subagent",
              let result = payload["result"] as? String,
              let id = result.firstMatch(of: /"conversationId":\s*"([0-9A-Fa-f-]+)"/)?.1 else { return nil }
        let arguments = call["args"] as? [String: Any]
        return SessionAgent(id: String(id), name: arguments?["Role"] as? String, type: arguments?["TypeName"] as? String, startedAt: now)
    }
}

// MARK: - Codex's files

/// The agents a `codex` started, read from the rollouts it holds open: one per thread, its agents' included.
struct CodexAgents: Sendable {
    let process: ProcessInstance
    private var readers: [String: TranscriptLineReader<Parser>] = [:]
    /// When one was last read at work. Silent or not: a rollout tells its turn's end.
    private(set) var seenAtWorkAt: TimeInterval = 0

    init(process: ProcessInstance) {
        self.process = process
    }

    /// A rollout's name starts with its date. One left by a process that died says it still works.
    var atWork: [SessionAgent] {
        readers.sorted { $0.key < $1.key }.compactMap(\.value.parser.atWork).filter { $0.startedAt >= process.startedAt }
    }

    /// The rollout of the agent `id`, while it works.
    func rollout(of id: String) -> String? {
        readers.first { $0.value.parser.atWork?.id == id }?.key
    }

    func reading(_ rollouts: Set<String>, at now: TimeInterval) -> CodexAgents {
        var next = self
        next.readers = Dictionary(uniqueKeysWithValues: rollouts.map { path in
            var reader = readers[path] ?? TranscriptLineReader(path: path)
            if !reader.parser.isAnotherThread { _ = reader.readAppended() }
            return (path, reader)
        })
        if !next.atWork.isEmpty { next.seenAtWorkAt = now }
        return next
    }

    struct Parser: TranscriptLineParser {
        private enum Rollout { case unread, another, agent(SessionAgent, isAtWork: Bool) }

        private var rollout = Rollout.unread

        var isAnotherThread: Bool { if case .another = rollout { true } else { false } }
        var atWork: SessionAgent? { if case .agent(let agent, isAtWork: true) = rollout { agent } else { nil } }

        mutating func consume(line: Data) {
            switch rollout {
            case .another:
                break
            case .unread:
                guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      object["type"] as? String == "session_meta", let meta = object["payload"] as? [String: Any] else { return }
                rollout = SessionAgent(codexThread: meta).map { .agent($0, isAtWork: false) } ?? .another
            case .agent(var agent, _):
                guard let turn = CodexTurnEnd.boundary(in: line) else { return }
                if turn.starts { agent.startedAt = turn.at }
                rollout = .agent(agent, isAtWork: turn.starts)
            }
        }
    }
}

private extension SessionAgent {
    /// Codex names an agent by its path ("/root/review"), before that by a nickname.
    init?(codexThread meta: [String: Any]) {
        guard let id = meta["id"] as? String, let source = meta["source"] as? [String: Any],
              let spawn = (source["subagent"] as? [String: Any])?["thread_spawn"] as? [String: Any] else { return nil }
        let path = (spawn["agent_path"] as? String)?.replacing(/^\/root\//, with: "")
        self.init(id: id, name: path ?? spawn["agent_nickname"] as? String, type: spawn["agent_role"] as? String, startedAt: 0)
    }
}
