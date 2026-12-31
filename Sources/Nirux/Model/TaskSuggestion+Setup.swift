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
            2. Do what its answer lets you do yourself. For what is their click, put the three things that would serve them most on its card, \
            as proposed. Ask first when a value is theirs to choose, such as which repository. Change nothing else: not Nirux's own files, \
            not their code.
            3. Tell them in a few lines what is set up, what you did, what the card asks and why, and what is left, with where to click.
            Never ask for a password, a token or a key.
            """
    )
}
