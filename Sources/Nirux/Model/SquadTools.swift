import CryptoKit
import Foundation

struct SquadPosition: Codable, Equatable {
    var folded = false
    var readThrough = 0
    var threadSelected = false
}

/// A squad's member before it starts.
struct SquadSeat: Codable, Equatable, Sendable {
    var name: String
    var role: String
    /// Nil: its space's own for new tasks.
    var agent: CodingAgent?
    var model: String?
    var keptID: String?
}

struct SquadCandidate: Equatable {
    let kept: Squad.Kept
    let agentUUID: String
    let title: String
    let character: AgentCharacter
    let agent: CodingAgent

    var id: String {
        Self.id(space: kept.spaceID, task: kept.workspaceID, agent: agentUUID, conversation: kept.conversation)
    }

    static func id(space: String, task: String, agent: String, conversation: Squad.Conversation?) -> String {
        let identity = [space, task, agent, conversation?.cli.rawValue ?? "", conversation?.id.lowercased() ?? ""].joined(separator: "\0")
        return SHA256.hash(data: Data(identity.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    var label: String { "\(title) · \(agent.productName) · \(agentUUID.prefix(8))" }
}

/// The app checks membership on every call, even when a client caches the tool list.
enum SquadTools {
    static let createSquad = "create_squad"
    static let say = "say"
    static let listAgents = "list_squad_agents"
    static let creationNames = [createSquad, listAgents]
    static let names = creationNames + [say]
    /// New terminals need Nirux's tools at launch.
    static let agents: [CodingAgent] = [.claude, .codex, .agy]
    static let maxNameLength = 24
    static let maxRoleLength = Squad.maxRoleLength
    /// Open at once, for one task.
    static let maxPerTask = 3
    static let unavailable = "Resume the original conversation in its terminal. Check Unavailable in New Squad for details."
    static var agySetup: String {
        let path = AgentHookInstaller.defaultExecutablePath
        let command = (path as NSString).lastPathComponent == "Nirux" ? path.shellQuoted : #""$NIRUX_CLI_PATH""#
        return """

        Antigravity needs the nirux MCP server. If missing, run this once in a Nirux terminal:
        agy mcp add nirux -- \(command) --hook claude --mcp
        """
    }

    /// What New Squad… starts from.
    static let suggested = [
        SquadSeat(name: "Maker", role: "does the work"), SquadSeat(name: "Critic", role: "looks for what is wrong"),
        SquadSeat(name: "Scout", role: "finds what the others need"),
    ]

    static func sayProblem(_ arguments: [String: Any]) -> String? {
        guard Set(arguments.keys).isSubset(of: ["to", "text", "yes_or_no"]) else {
            return "say accepts only to, text and yes_or_no. Nirux identifies the sender."
        }
        return nil
    }

    static func problem(_ arguments: [String: Any]) -> String? {
        guard let shares = LeadTools.string(arguments, "shares"), shares.count <= LeadTools.maxTaskTitleLength else {
            return "shares must hold 1 to \(LeadTools.maxTaskTitleLength) characters: its row shows no more."
        }
        guard LeadTools.string(arguments, "brief") != nil else { return "brief must say what they share and what to do." }
        if LeadTools.isGiven(arguments, "repo"), LeadTools.string(arguments, "repo") == nil { return "repo must name a repository in this space." }
        let seats = seats(arguments)
        guard Squad.sizes.contains(seats.count), seats.count == (arguments["agents"] as? [Any])?.count else {
            return "agents must hold \(Squad.sizes.lowerBound) to \(Squad.sizes.upperBound) agents, each with a name and a role, "
                + "and an agent among \(agents.map(\.rawValue).joined(separator: ", ")) if any."
        }
        if seats.contains(where: { $0.keptID != nil }) {
            guard arguments["repo"] == nil else { return "Kept agents keep their folders. Omit repo." }
            return problemWithKept(seats, brief: LeadTools.string(arguments, "brief") ?? "")
        }
        return Squad.problem(withNames: seats.map(\.name))
    }

    static func problemWithKept(_ seats: [SquadSeat], brief: String) -> String? {
        let ids = seats.compactMap(\.keptID)
        guard Squad.sizes.contains(seats.count), ids.count == seats.count else {
            return "Choose 2–8 kept agents, or start new agents and add existing agents from the thread."
        }
        guard Set(ids).count == ids.count else { return "Choose each kept agent once." }
        guard !brief.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              brief.unicodeScalars.count <= Squad.maxUserTextLength else {
            return "The shared brief takes 1 to \(Squad.maxUserTextLength) characters."
        }
        return Squad.problem(withNames: seats.map(\.name))
    }

    static func seats(_ arguments: [String: Any]) -> [SquadSeat] {
        (arguments["agents"] as? [[String: Any]] ?? []).compactMap { agent in
            guard let name = (agent["name"] as? String).flatMap({ AgentText.clean($0, maxLength: maxNameLength) }),
                  let role = (agent["role"] as? String).flatMap({ AgentText.clean($0, maxLength: maxRoleLength) }) else { return nil }
            guard Set(agent.keys).isSubset(of: ["name", "role", "agent", "model", "kept_id"]) else { return nil }
            if agent["kept_id"] != nil {
                guard let id = LeadTools.string(agent, "kept_id"), agent["agent"] == nil, agent["model"] == nil else { return nil }
                return SquadSeat(name: name, role: role, keptID: id)
            }
            let cli = LeadTools.string(agent, "agent")
            let known = agents.first { $0.rawValue == cli }
            return cli == nil || known != nil ? SquadSeat(name: name, role: role, agent: known, model: LeadTools.string(agent, "model")) : nil
        }
    }

    /// A squad starts as a task does: start_task's arguments for it, with `seats` once checked.
    static func taskArguments(_ arguments: [String: Any], seats: [SquadSeat]) -> [String: Any] {
        let agents = seats.map { ["name": $0.name, "role": $0.role, "agent": $0.agent?.rawValue, "model": $0.model].compactMapValues(\.self) }
        return ["title": arguments["shares"], "description": arguments["brief"], "repo": arguments["repo"], "agents": agents].compactMapValues(\.self)
    }

    static func instructions(name: String, role: String, shares: String) -> String {
        "While in “\(shares)” you are \(name) (\(role)). Use say only for squad work. All members see even targeted replies. "
            + "Keep private chats, wakes, personal questions and unrelated replies out of say. [Nirux Squad] messages arrive in your prompt."
    }

    static var listDefinition: [String: Any] {
        LeadTools.definition(
            listAgents, title: "List available kept agents",
            description: "List kept agents for create_squad in this space. Only available terminals have a kept_id. Use the full ID, never a title. "
                + "For unavailable agents, explain the recovery step. Never send a dummy message or replace a session.",
            properties: [:], required: [], readOnly: true
        )
    }

    static var createDefinition: [String: Any] {
        LeadTools.definition(
            createSquad, title: "Create a squad",
            description: """
                Create a squad: a few agents with a role each, around one thing they share, who act on their own and talk to each other. \
                Call it when the user asks for one, or for several agents that work together. Propose the roles yourself from what they \
                share: the fewest that disagree usefully, one who does and one who checks at least; keep every agent the user names. \
                For existing kept agents, call list_squad_agents first. Give every seat a kept_id, name and role, without repo, agent or model. \
                They keep their terminals and folders. Tasks always propose existing agents for user approval. Otherwise all agents are new. \
                They work in one folder, each in its own terminal, and start at once: a new worktree of the repository, or a new folder \
                without one. They speak in the squad's thread, which the user reads and writes in: they don't report to you, and you \
                relay nothing between them. When the user turned "Starts tasks without asking" off, it opens the New Squad sheet filled \
                in for the user to start instead. For agy the user must have the nirux MCP server enabled. If missing, \
                give them the setup command from the error and wait for them to retry. Never edit their configuration.
                """,
            properties: [
                "shares": [
                    "type": "string",
                    "description": "What they share, its name in the sidebar: two or three words, at most \(LeadTools.maxTaskTitleLength) characters: Online shop."
                ],
                "brief": ["type": "string", "description": "What they all need to know to start: the goal, the files, the limits. In the user's language."],
                "repo": [
                    "type": "string",
                    "description": "The repository's name in this space; its default one when left out. "
                        + "\"\(LeadTools.noRepository)\": a new folder, for work that needs no repository."
                ],
                "agents": [
                    "type": "array", "minItems": Squad.sizes.lowerBound, "maxItems": Squad.sizes.upperBound,
                    "items": [
                        "type": "object", "required": ["name", "role"], "additionalProperties": false,
                        "properties": [
                            "name": ["type": "string", "description": "One word that says what it does: Critic."],
                            "role": ["type": "string", "description": "Its role, a few words after its name, in the user's language: looks for what is wrong."],
                            "kept_id": ["type": "string", "description": "Full id from list_squad_agents. For existing agents only."],
                            "agent": [
                                "type": "string", "enum": agents.map(\.rawValue),
                                "description": "Left out, the space's own for tasks. Two different ones disagree more usefully."
                            ],
                            "model": ["type": "string", "description": "Only when the user names one."]
                        ]
                    ]
                ]
            ],
            required: ["shares", "brief", "agents"]
        )
    }

    static var sayDefinition: [String: Any] {
        LeadTools.definition(
            say, title: "Say something to your squad",
            description: """
                Only while a member, for squad work only. All members see every message, even a targeted reply. \
                Never share private chats, wakes, personal questions or unrelated replies. To one agent, by name, nearly always: it is woken and answers. To everyone: rare, \
                a fact that changes the work of all; nobody is woken, so nobody answers. To user: only when you need the user's yes, a \
                choice or an access, and no question to them is open; they answer in the thread. What is said to you comes into your \
                prompt: after this call go on with your own work, or end your turn.
                """,
            properties: [
                "to": ["type": "string", "description": "An agent's name, everyone, or user."],
                "text": ["type": "string", "description": "What you say, short: at most \(Squad.maxTextLength) characters, in the user's language."],
                "yes_or_no": ["type": "boolean", "description": "To user: true when yes or no answers it."]
            ],
            required: ["to", "text"]
        )
    }
}
