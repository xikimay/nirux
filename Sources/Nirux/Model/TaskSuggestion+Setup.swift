import NiruxCore

extension TaskSuggestion {
    /// Beside a project's first tasks, in ⌘P and in Getting Started: a
    /// session in the space's folder, on no branch. `read_setup`'s answer says
    /// what its agent may change, not this prompt.
    static let setUpNirux = TaskSuggestion(
        title: "Set Up Nirux",
        description: """
            The user clicked Set Up Nirux, in the app this terminal runs in. Set it up with them.
            1. Read what is set up with Nirux's \(SetupTool.name) tool. If you don't have it, this command prints the same:
            \(AgentToolCLI.command(SetupTool.name))
            2. Do what its answer lets you do yourself. Ask first when the choice is theirs, such as which repository. Change nothing else: \
            not Nirux's own files, not their code.
            3. Tell them in a few lines what is set up, what you did, and what is left to them: the three steps that would serve them most, \
            each with where to click. Then offer to go on with the first.
            Never ask for a password, a token or a key.
            """
    )
}
