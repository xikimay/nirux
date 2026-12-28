import Foundation

/// The tools of a task kept as an agent (Promote to Agent…), its space's
/// team on or off, as the searches are: wake_me notes its next wake;
/// ask_agent asks another agent of its space one question, which answers
/// it with answer_agent. The Nirux MCP server lists them to a kept task's
/// agent alone, answer_agent while a question to it is open; the app
/// checks each call (NiruxShellView+Wakes, NiruxShellView+Talk).
enum ResidentTools {
    static let wakeMe = "wake_me"
    static let askAgent = "ask_agent"
    static let answerAgent = "answer_agent"
    static let names = [wakeMe, askAgent, answerAgent]

    static func argumentProblem(_ tool: String, _ arguments: [String: Any]) -> String? {
        let allowed: Set<String>
        switch tool {
        case wakeMe: allowed = ["at", "reason"]
        case askAgent: allowed = ["to", "subject", "fields"]
        case answerAgent: allowed = ["fields"]
        default: return nil
        }
        var unknown = Set(arguments.keys).subtracting(allowed)
        if allowed.contains("fields"), let fields = arguments["fields"] as? [Any] {
            for case let field as [String: Any] in fields {
                unknown.formUnion(Set(field.keys).subtracting(["name", "value"]).map { "fields." + $0 })
            }
        }
        return unknown.isEmpty ? nil : "Unknown arguments for \(tool): " + unknown.sorted().joined(separator: ", ") + "."
    }

    static func definitions(answering: Bool) -> [[String: Any]] {
        [definition, askDefinition] + (answering ? [answerDefinition] : [])
    }

    /// Its role, after the server's own instructions.
    static let instructions = """
        The user keeps this task as an agent: a conversation ends, its folder stays. Before resting, write what you need \
        next in your memory notes, and note your next wake with wake_me if one is needed. End on a question \
        only when the user is needed.
        """

    static var definition: [String: Any] {
        LeadTools.definition(
            wakeMe, title: "Note your next wake",
            description: """
                Note when Nirux wakes you next, and why. Codex receives the wake through its thread queue, Antigravity in the \
                conversation that notes it. Claude Code may start a new conversation after an hour at rest with a heavy context, \
                so write down what you need first. One wake at a time: a new one replaces it. From 15 minutes to a year away. \
                For "every morning", note tomorrow morning at each wake. It waits while the user types, a dialog is open or, for Claude Code, your last message asks them something, \
                while your pull request rides a merge train, past the space's week budget, and past \(AgentWake.dailyCap) \
                wakes of your own in a day.
                """,
            properties: [
                "at": ["type": "string", "description": "Local date and time, 2026-12-12T09:00, or with an offset (2026-12-12T08:00:00Z)."],
                "reason": [
                    "type": "string",
                    "description": "What it is for, in a few words (at most \(AgentWake.maxReasonLength) characters): "
                        + "delivered to your conversation and shown on your row."
                ]
            ],
            required: ["at", "reason"]
        )
    }

    /// Blanks filled: the question's, or its answer's.
    private static func fields(_ description: String, least: Int) -> [String: Any] {
        [
            "type": "array", "minItems": least, "maxItems": AgentQuestion.maxFields, "description": description,
            "items": [
                "type": "object", "required": ["name", "value"], "additionalProperties": false,
                "properties": [
                    "name": ["type": "string", "description": "At most \(AgentQuestion.maxNameLength) characters."],
                    "value": ["type": "string", "description": "At most \(AgentQuestion.maxValueLength) characters."]
                ]
            ]
        ]
    }

    static var askDefinition: [String: Any] {
        LeadTools.definition(
            askAgent, title: "Ask another agent",
            description: """
                Ask one question of another agent the user keeps in your space, by its name as the sidebar shows it. Nirux wakes \
                it, it answers once in a few fields, and Nirux types its answer into your prompt, or why none came, within \
                \(Int(AgentQuestion.deadline / 3_600)) hours. Only the subject and the fields go: put what it needs in them. The \
                user allows the first question from you to that agent; their Allow covers the next ones. One question at a time; \
                an agent answering one asks no one. Claude Code, Codex and Antigravity agents can take questions. After asking, end your turn: don't wait or poll.
                """,
            properties: [
                "to": ["type": "string", "description": "The agent's name, as the sidebar shows it."],
                "subject": [
                    "type": "string",
                    "description": "What you ask, in a few words (at most \(AgentQuestion.maxSubjectLength) characters): Deductible amounts."
                ],
                "fields": fields("The question's blanks, filled: what it needs to answer (category: moving costs; year: 2026).", least: 0)
            ],
            required: ["to", "subject"]
        )
    }

    static var answerDefinition: [String: Any] {
        LeadTools.definition(
            answerAgent, title: "Answer an agent's question",
            description: """
                Answer, once, the question another agent of your space asked you through Nirux: Nirux types your fields into \
                its prompt as you wrote them, and the question ends. If you can't answer, say so in a field.
                """,
            properties: ["fields": fields("Your answer, in fields (deductible: yes; up to: 1,480).", least: 1)],
            required: ["fields"]
        )
    }
}
