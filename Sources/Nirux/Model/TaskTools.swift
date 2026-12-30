import Foundation

/// The tools of a task's agent: any Claude agent Nirux launches in a
/// workspace that isn't a space's Lead. The Nirux MCP server lists them
/// with the Lead's names, scoped to the caller's own sub-tasks. Each call
/// goes to the running app through `LeadChannel`, which checks it against
/// its own state: the caller must be a task, and it reaches only its own
/// sub-tasks. A sub-task can't start sub-tasks (two levels), and a task
/// runs at most `maxRunningSubtasks` at once. Nothing here removes a worktree
/// or a branch; `queuePullRequest` reaches the merge queue for the caller's
/// own pull request only, and only the space tools, where the task's space
/// allows them, reach another space.
enum TaskTools {
    static let queuePullRequest = "queue_pull_request"
    static let names = [LeadTools.startTask] + followUpNames + [queuePullRequest]
    /// Still answered while the task's space has its team off, so the sub-tasks its agent started before don't wait on it.
    static let followUpNames = [LeadTools.listTasks, LeadTools.tell, LeadTools.reply, LeadTools.askUser]

    /// With the Lead's space tools, listed where the task's space lets its
    /// tasks manage spaces (SpaceToolCaller), and checked by the app at each
    /// call.
    static let callableNames = names + LeadTools.spaceNames

    static func definitions(managingSpaces: Bool) -> [[String: Any]] {
        guard managingSpaces else { return definitions }
        let spaceTools = LeadTools.spaceNames.compactMap { name in LeadTools.definitions.first { $0["name"] as? String == name } }
        return definitions.map { $0["name"] as? String == LeadTools.listTasks ? listTasksDefinition(readsSpaces: true) : $0 } + spaceTools
    }

    /// How a tool names one of the caller's sub-tasks.
    static let subtaskDescription = "The sub-task's branch (its folder, as list_tasks shows it, or the folder's name, "
        + "for a sub-task without a repository), or its title."

    /// Sub-tasks of one task at once, not counting archived ones nor those
    /// that completed.
    static let maxRunningSubtasks = 6

    static var definitions: [[String: Any]] {
        [
            LeadTools.definition(
                LeadTools.startTask, title: "Start a sub-task",
                description: """
                    Start a sub-task of your task: another agent does part of the work in a new worktree of the same \
                    repository, from origin's base branch, fetched (for a task without a repository, in a folder \
                    inside your task's folder). Nirux writes the description into its handover, launches the chosen \
                    agent, lists it under your task and links it to you: its questions and its result come back as \
                    [Nirux Mission] messages. A sub-task can't start sub-tasks, and a task runs at most \
                    \(maxRunningSubtasks) at once. It starts with none of your context: worth it for work that stands \
                    on its own (a separate change, a long search), not for a step you would finish sooner yourself. \
                    When the user turned "Starts tasks without asking" off for the \
                    space, it opens the New Sub-task sheet filled in for them to start instead.
                    """,
                properties: LeadTools.startTaskProperties([
                    "description": ["type": "string", "description": "What the sub-task must do, as you would tell the agent."],
                    "template": ["type": "string", "description": "A task template's name (Space Settings › Templates), if one fits."]
                ]),
                required: ["description"]
            ),
            listTasksDefinition(readsSpaces: false),
            LeadTools.definition(
                LeadTools.tell, title: "Tell a sub-task",
                description: """
                    Type a message into one of your sub-tasks' prompt once its agent's turn is over (more work, an \
                    answer it didn't ask for, a slash command such as /code-review). Claude Code, Codex and \
                    Antigravity sub-tasks only; slash commands are Claude Code's (Codex gets the text through its queue).
                    """,
                properties: [
                    "task": ["type": "string", "description": subtaskDescription],
                    "message": ["type": "string", "description": "At most \(MissionEventCLI.maxMessageLength) characters."]
                ],
                required: ["task", "message"]
            ),
            LeadTools.definition(
                LeadTools.reply, title: "Answer a sub-task's question",
                description: "Answer the question one of your sub-tasks asked you, by its id (in the [Nirux Mission] message and "
                    + "list_tasks). " + LeadTools.replyKindsDescription,
                properties: LeadTools.replyProperties, required: ["question"]
            ),
            LeadTools.definition(
                LeadTools.askUser, title: "Hand a sub-task's question to the user",
                description: """
                    Hand the question one of your sub-tasks waits on to the user, when neither the code nor the \
                    user's words settle it: its row turns amber and shows your reason, and the sub-task's \
                    recommendation, if it gave one, which the user can accept (for access, what it needs, with \
                    nothing to accept). Their answer goes to the sub-task, and a line comes to you.
                    """,
                properties: [
                    "task": ["type": "string", "description": subtaskDescription],
                    "why": ["type": "string", "description": "Why you can't answer it yourself, in one sentence."]
                ],
                required: ["task", "why"]
            ),
            LeadTools.definition(
                queuePullRequest, title: "Queue your pull request",
                description: """
                    Put your own branch's open pull request in Nirux's merge queue, once it is finished, pushed and \
                    reviewed. Not while the user, or the agent that started you, still wants to look at it; a \
                    sub-task waits for that agent's go. In a squad, one of you calls it for all, once the others are \
                    done with the branch and the user said yes. Nirux finds the pull request and reads its state, checks, \
                    reviews and files first; a refusal says what to fix. Where the space lets its tasks queue, it \
                    rides the next merge train with other tasks' pull requests, once /code-review ran to its end on \
                    its head: a push after it, its own fixes included, asks for another. Elsewhere it is only proposed \
                    in the Board's list, and merges once the user or the Lead starts the queue. End your turn right \
                    after: the queue takes it only while every agent in its folder sits at its prompt, and a line comes \
                    when it is merged, leaves its train or the queue stops. Never call it from a subagent.
                    """,
                properties: [:], required: []
            )
        ]
    }

    private static func listTasksDefinition(readsSpaces: Bool) -> [String: Any] {
        let space = "Pass space to read a space's tasks instead, yours included, as its Lead sees them."
        return LeadTools.definition(
            LeadTools.listTasks, title: "List your sub-tasks",
            description: """
                Your task's sub-tasks: each one's title, branch or folder, agent state (working, needs the user, \
                idle), pull request and checks, the last questions it got answered, the question or result \
                it sent you, and a line when it is past its space's week budget. Read it again after a \
                /clear: Nirux keeps the state, your conversation doesn't.
                """ + (readsSpaces ? " " + space : ""),
            properties: readsSpaces ? ["space": ["type": "string", "description": "Optional: a space to read. \(LeadTools.spaceDescription)"]] : [:],
            required: [], readOnly: true
        )
    }
}
