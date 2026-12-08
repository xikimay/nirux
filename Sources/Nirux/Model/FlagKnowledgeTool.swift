import Foundation

/// `flag_knowledge`, for every agent Nirux starts: a signal about the
/// space's knowledge or the agent's environment
/// (docs/design/knowledge-bricks.md, "Flags"), written by the MCP server
/// itself to `knowledge/flags.jsonl`. It changes no brick:
/// the user reads it in Space Memory, and an error or contradiction on a
/// brick from two tasks makes it suspect.
enum FlagKnowledgeTool {
    static let name = "flag_knowledge"
    /// The same flag from the same task within this time is refused.
    static let repeatWindow: TimeInterval = 86_400

    static var definition: [String: Any] {
        [
            "name": name,
            "title": "Flag the space's knowledge, or your environment",
            "description": """
                Flag, for the user, what the space's knowledge (its bricks, the Nirux space knowledge you may get when you \
                open a file, or memory_search's) got wrong or lacks: "error" when a brick proved wrong (a test, CI, the \
                code says otherwise), "contradiction" when two bricks, or a brick and the code, disagree, "gap" when you \
                needed a fact it didn't have and found it the hard way. Name the brick (b-…) when one is concerned. Or \
                flag what in your environment got in your way and isn't your task's to fix: "environment", with no brick \
                (a tool missing or broken, a setup step that fails, a sign-in that expired, a test that already fails on \
                the base branch). A flag changes nothing and nobody answers it: the user sees it in Space Memory and decides, \
                and a Lead's daily pass reads the environment ones. When you can't go on without it, ask instead of \
                flagging. Not for bugs in your task's code, nor for the user's instructions. One line each, no secrets, \
                keys or personal details. Then go on with your task.
                """,
            "inputSchema": [
                "type": "object",
                "properties": [
                    "kind": ["type": "string", "enum": KnowledgeFlag.Kind.allCases.map(\.rawValue)],
                    "about": ["type": "string", "maxLength": KnowledgeFlag.maxAbout, "description": "What it is about, in a few words."],
                    "text": ["type": "string", "maxLength": KnowledgeFlag.maxText, "description": "What is wrong or missing, in one line."],
                    "brick": ["type": "string", "description": "The brick concerned (b-…), if one is."],
                    "evidence": ["type": "string", "maxLength": KnowledgeFlag.maxEvidence, "description": "Where it showed: a test, a PR, a file and line."]
                ],
                "required": ["kind", "about", "text"],
                "additionalProperties": false
            ],
            "annotations": ["readOnlyHint": false, "destructiveHint": false, "idempotentHint": false, "openWorldHint": false]
        ]
    }

    static func call(_ arguments: [String: Any], context: NiruxMCPServer.Context, now: TimeInterval = Date().timeIntervalSince1970) -> NiruxMCPServer.ToolResult {
        func refused(_ text: String) -> NiruxMCPServer.ToolResult { .init(text: text, isError: true) }
        guard arguments.keys.allSatisfy({ ["kind", "about", "text", "brick", "evidence"].contains($0) }) else {
            return refused("Only kind, about, text, brick and evidence are accepted.")
        }
        guard let kind = (arguments["kind"] as? String).flatMap(KnowledgeFlag.Kind.init(rawValue:)) else {
            return refused("kind must be gap, error, contradiction or environment.")
        }
        func text(_ key: String) -> String? { (arguments[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let about = text("about"), let said = text("text") else { return refused("about and text must be strings.") }
        let evidence = text("evidence").flatMap { $0.isEmpty ? nil : $0 }
        if let problem = KnowledgeFlag.problem(about: about, text: said, evidence: evidence) { return refused(problem) }
        // The space whose bricks the agent was served (the hook's), else its workspace's.
        guard context.isLead || context.isWorkspaceAgent, let spaceID = context.spaceID ?? context.workspaceSpaceID,
              let store = SpaceKnowledge.store(spaceID: spaceID, stateDirectory: context.stateDirectory)
        else { return refused("Only an agent Nirux started in a space can flag its knowledge.") }
        if arguments["brick"] != nil, !(arguments["brick"] is String) { return refused("brick must be a brick's id (b-…).") }
        let brick = text("brick").flatMap { $0.isEmpty ? nil : $0 }
        if kind == .environment, brick != nil { return refused("An environment flag names no brick: leave brick out.") }
        if let brick {
            guard KnowledgeLinks.isBrickID(brick), store.load().bricks[brick] != nil else { return refused("This space holds no brick \(brick).") }
        }
        let task = context.nonEmpty("NIRUX_WORKSPACE_ID")
        let flag = KnowledgeFlag(time: now, kind: kind, brick: brick, about: about, text: said, evidence: evidence, task: task)
        do {
            // Counted where it is written: two calls at once can't both pass.
            let refusal = try KnowledgeFlag.append(flag, in: store) { flags in
                let today = flags.filter { $0.task == task && now - $0.time < repeatWindow }
                if today.count >= KnowledgeFlag.maxPerTaskPerDay {
                    return "You flagged \(today.count) things today: tell the user the rest in your reply."
                }
                let again = today.contains { $0.kind == kind && $0.brick == brick && ProjectMemory.folded($0.about) == ProjectMemory.folded(about) }
                return again ? "You flagged this already today: the user has it." : nil
            }
            if let refusal { return refused(refusal) }
        } catch {
            return refused("Nirux couldn't record the flag: \(error.localizedDescription)")
        }
        let told = kind == .environment
            ? "Flagged. Nobody is told now: the user sees it in Space Memory, a Lead in its daily pass. Say it in your result too when it "
                + "changed what you could do, then go on with your task."
            : "Flagged for the user, who sees it in Space Memory. It changes no brick: go on with your task."
        return .init(text: told, isError: false)
    }
}
