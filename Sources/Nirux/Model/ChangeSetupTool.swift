import Foundation

/// `change_setup`, for every agent Nirux starts: what an agent may set up
/// itself, and the card that asks the user for the rest (`SetupAsk`). Without
/// their click it gives no right, starts no agent and sends nothing.
enum ChangeSetupTool {
    static let name = "change_setup"
    /// For the refusals of a queue that isn't set up.
    static let fillsQueue = "\(name) with merge_queue fills in what is missing."

    struct MergeQueueAsk: Equatable, Sendable {
        /// Its name in the space, or owner/name; nil for the only one.
        var repository: String?
        var baseBranch: String?
        /// Added to those GitHub requires.
        var checks: [String] = []
        /// `.unset` when left out: the answer then lists the choices.
        var postMergeWorkflow = BoardConfig.PostMergeWorkflow.unset
    }

    struct SettingsAsk {
        /// By name (`SetupSetting`), as JSON gave them.
        var values: [String: Any] = [:]
        /// Those the user didn't ask for.
        var proposed: Set<String> = []
        var steps: [SetupAsk.Step] = []
        /// The user wants to be asked what they said no to.
        var asksAgain = false
    }

    enum Call {
        case mergeQueue(MergeQueueAsk)
        case settings(SettingsAsk)
    }

    static var definition: [String: Any] {
        LeadTools.definition(
            name, title: "Change what is set up in Nirux",
            description: """
                Set up Nirux when the user asks for it: a repository's merge queue settings, read from git and GitHub (merge_queue), \
                or settings and steps. Call read_setup first: it lists them. What is safe is set at once, on your row with Undo. What gives \
                a right, uses their plan or leaves this Mac goes on one card, which the user answers with a click: their yes in a \
                message isn't one. End your turn then: the answer comes as a [Nirux Mission] line. Tell the user what it set and asked.
                """,
            properties: [
                "merge_queue": [
                    "type": "object",
                    "description": "Fills what isn't set yet: repository, base branch, checks to wait for, merge method. It replaces nothing the user chose.",
                    "properties": [
                        "repo": ["type": "string", "description": "Needed when the space has several."],
                        "base_branch": ["type": "string", "description": "Omit for the default branch."],
                        "checks": ["type": "array", "items": ["type": "string"], "description": "Checks to require besides GitHub's."],
                        "post_merge_workflow": [
                            "type": "string",
                            "description": "The workflow file that checks the base branch after a merge, or \"none\". Left out, the answer lists them.",
                        ],
                    ],
                    "additionalProperties": false,
                ],
                "settings": ["type": "object", "description": "Values by name, as read_setup lists them. One refused, none changes."],
                "proposed": [
                    "type": "array", "items": ["type": "string"],
                    "description": "Names in settings that are your idea and not the user's request: they come unticked on the card.",
                ],
                "user_steps": [
                    "type": "array", "items": ["type": "string", "enum": SetupAsk.Step.allCases.map(\.rawValue)],
                    "description": "What only the user can do. The card has a button for each, takes them from one step to the next, and you hear of each one done.",
                ],
                "ask_again": ["type": "boolean", "description": "True only when the user brings up again what they said no to."],
            ],
            required: []
        )
    }

    static func parse(_ arguments: [String: Any]) -> Result<Call, LeadTools.ArgumentProblem> {
        func fail(_ message: String) -> Result<Call, LeadTools.ArgumentProblem> { .failure(.init(message: message)) }
        let given = arguments.filter { LeadTools.isGiven(arguments, $0.key) }
        guard let queue = given["merge_queue"] else { return parseSettings(given).map(Call.settings) }
        guard given.count == 1 else { return fail("Pass merge_queue alone, or settings and user_steps.") }
        guard let fields = queue as? [String: Any] else { return fail("merge_queue must be an object.") }
        let unknown = Set(fields.keys).subtracting(["repo", "base_branch", "checks", "post_merge_workflow"])
        guard unknown.isEmpty else {
            return fail("merge_queue doesn't take \(unknown.sorted().joined(separator: ", ")): the user sets the rest in Space Settings › Board.")
        }
        if let key = ["repo", "base_branch", "post_merge_workflow"].first(where: { LeadTools.isGiven(fields, $0) && LeadTools.string(fields, $0) == nil }) {
            return fail("\(key) must be a string.")
        }
        let checks = LeadTools.stringArray(fields, "checks")
        guard checks != nil || !LeadTools.isGiven(fields, "checks") else { return fail("checks must be an array of strings.") }
        return .success(.mergeQueue(MergeQueueAsk(
            repository: LeadTools.string(fields, "repo"), baseBranch: LeadTools.string(fields, "base_branch"), checks: checks ?? [],
            postMergeWorkflow: .init(storedValue: LeadTools.string(fields, "post_merge_workflow"))
        )))
    }

    private static func parseSettings(_ given: [String: Any]) -> Result<SettingsAsk, LeadTools.ArgumentProblem> {
        func fail(_ message: String) -> Result<SettingsAsk, LeadTools.ArgumentProblem> { .failure(.init(message: message)) }
        let unknown = Set(given.keys).subtracting(["settings", "proposed", "user_steps", "ask_again"])
        guard unknown.isEmpty else { return fail("change_setup doesn't take \(unknown.sorted().joined(separator: ", ")).") }
        guard let values = (given["settings"] ?? [:]) as? [String: Any] else { return fail("settings must be an object.") }
        guard let proposed = (given["proposed"] ?? []) as? [String], let steps = (given["user_steps"] ?? []) as? [String] else {
            return fail("proposed and user_steps must be arrays of strings.")
        }
        guard !values.isEmpty || !steps.isEmpty else {
            return fail("Pass merge_queue, or settings with at least one name as read_setup lists them, or user_steps.")
        }
        let strangers = Set(proposed).subtracting(values.keys)
        guard strangers.isEmpty else { return fail("proposed names what settings doesn't: \(strangers.sorted().joined(separator: ", ")).") }
        let known = steps.compactMap(SetupAsk.Step.init(rawValue:))
        guard known.count == steps.count else {
            return fail("user_steps takes \(SetupAsk.Step.allCases.map(\.rawValue).joined(separator: ", ")).")
        }
        return .success(SettingsAsk(
            values: values, proposed: Set(proposed), steps: SetupAsk.Step.allCases.filter(known.contains),
            asksAgain: LeadTools.optionalFlag(given, "ask_again") == true
        ))
    }
}

extension BoardConfigStore.Loaded {
    /// Why the queue can't start, and what the agent told so does next.
    var queueStartProblemForAgent: String? {
        let isFillable = status == .missing || status == .loaded && config?.withBlanksFilled.problems.isEmpty != false
        return queueStartProblems.first.map { $0 + " " + (isFillable ? ChangeSetupTool.fillsQueue : "Tell the user.") }
    }
}

private extension BoardConfig {
    /// Its problems left are values someone chose.
    var withBlanksFilled: BoardConfig {
        var filled = self
        filled.repository = repository ?? "owner/name"
        filled.baseBranch = baseBranch ?? "main"
        filled.requiredChecks = requiredChecks.isEmpty ? ["test"] : requiredChecks
        return filled
    }
}
