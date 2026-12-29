import Foundation

/// A squad's member before it starts.
struct SquadSeat: Codable, Equatable, Sendable {
    var name: String
    var role: String
    /// Nil: its space's own for new tasks.
    var agent: CodingAgent?
    var model: String?
}

/// The tools of squads (docs/design/squads.md): create_squad opens one, for
/// the Lead and the tasks' agents; say is how its members talk, theirs
/// alone. The app checks each call (NiruxShellView+Squads).
enum SquadTools {
    static let createSquad = "create_squad"
    static let say = "say"
    static let names = [createSquad, say]
    /// Those Nirux gives its tools at launch, say among them: Antigravity's come from the user's own configuration.
    static let agents: [CodingAgent] = [.claude, .codex]
    static let maxNameLength = 24
    static let maxRoleLength = 80

    /// What New Squad… starts from.
    static let suggested = [
        SquadSeat(name: "Maker", role: "does the work"), SquadSeat(name: "Critic", role: "looks for what is wrong"),
        SquadSeat(name: "Scout", role: "finds what the others need"),
    ]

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
        return problem(seats)
    }

    static func problem(_ seats: [SquadSeat]) -> String? {
        let names = seats.map { $0.name.lowercased() }
        if Set(names).count < names.count { return "Two agents have the same name." }
        return names.first { ["everyone", "user", "you"].contains($0) }.map { "An agent can’t be named “\($0)”." }
    }

    static func seats(_ arguments: [String: Any]) -> [SquadSeat] {
        (arguments["agents"] as? [[String: Any]] ?? []).compactMap { agent in
            guard let name = (agent["name"] as? String).flatMap({ AgentText.clean($0, maxLength: maxNameLength) }),
                  let role = (agent["role"] as? String).flatMap({ AgentText.clean($0, maxLength: maxRoleLength) }) else { return nil }
            let cli = LeadTools.string(agent, "agent")
            let known = agents.first { $0.rawValue == cli }
            return cli == nil || known != nil ? SquadSeat(name: name, role: role, agent: known, model: LeadTools.string(agent, "model")) : nil
        }
    }

    /// A squad starts as a task does: start_task's arguments for it.
    static func taskArguments(_ arguments: [String: Any]) -> [String: Any] {
        ["title": arguments["shares"], "description": arguments["brief"], "repo": arguments["repo"], "agents": arguments["agents"]].compactMapValues(\.self)
    }

    static func instructions(name: String, role: String, shares: String) -> String {
        "You are \(name) (\(role)) in the squad “\(shares)”: you talk to the others and to the user with the say tool only. "
            + "What they say comes into your prompt as [Nirux Squad] messages: end your turn, never wait."
    }

    static var createDefinition: [String: Any] {
        LeadTools.definition(
            createSquad, title: "Create a squad",
            description: """
                Create a squad: a few agents with a role each, around one thing they share, who act on their own and talk to each other. \
                Call it when the user asks for one, or for several agents that work together. Propose the roles yourself from what they \
                share: the fewest that disagree usefully, one who does and one who checks at least; keep every agent the user names. \
                They work in one folder, each in its own terminal, and start at once: a new worktree of the repository, or a new folder \
                without one. They speak in the squad's thread, which the user reads and writes in: they don't report to you, and you \
                relay nothing between them. When the user turned "Starts tasks without asking" off, it opens the New Squad sheet filled \
                in for the user to start instead.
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
                Say something in your squad's thread. To one agent, by name, nearly always: it is woken and answers. To everyone: rare, \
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
