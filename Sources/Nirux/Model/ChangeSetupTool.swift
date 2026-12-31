import Foundation

/// `change_setup`, for every agent Nirux starts: what an agent may set up
/// itself. It gives no right, starts no agent and sends nothing.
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

    enum Call {
        case mergeQueue(MergeQueueAsk)
        /// By name (`SetupSetting`), as JSON gave them.
        case settings([String: Any])
    }

    static var definition: [String: Any] {
        LeadTools.definition(
            name, title: "Change what is set up in Nirux",
            description: """
                Set up in Nirux what is safe, when the user asks for it: a repository's merge queue settings, read from git and GitHub \
                (merge_queue), or settings of the display, local alerts and what agents may do alone, these only towards less \
                (settings). Call read_setup first: it lists what you may set. Pass one of the two. The user sees each change on \
                your row, with Undo. A right is the user's click: the answer says where. Tell the user what it set.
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
            ],
            required: []
        )
    }

    static func parse(_ arguments: [String: Any]) -> Result<Call, LeadTools.ArgumentProblem> {
        func fail(_ message: String) -> Result<Call, LeadTools.ArgumentProblem> { .failure(.init(message: message)) }
        let given = arguments.filter { LeadTools.isGiven(arguments, $0.key) }
        guard given.count == 1, let (key, value) = given.first, ["merge_queue", "settings"].contains(key) else {
            return fail("Pass merge_queue or settings, one of the two.")
        }
        guard let fields = value as? [String: Any] else { return fail("\(key) must be an object.") }
        guard key == "merge_queue" else {
            return fields.isEmpty ? fail("settings must name at least one, as read_setup lists them.") : .success(.settings(fields))
        }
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
