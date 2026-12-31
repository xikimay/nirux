import Foundation

/// Tools as commands, for the agents Nirux gives none: Antigravity, whose
/// tools come from the user's own configuration, which Nirux leaves alone (as
/// `KeepFactCLI`), and Grok.
enum AgentToolCLI {
    static let argument = "--agent-tool"
    /// A terminal's, whichever conversation calls.
    static let terminalTools = [SetupTool.name, ChangeSetupTool.name]

    /// `arguments`: the tool, then for `ResidentTools` the conversation that
    /// calls. Its standard input holds the tool's arguments. Prints what Nirux
    /// answers.
    static func run(_ arguments: [String]) -> Int32 {
        guard let tool = arguments.first,
              terminalTools.contains(tool) ? arguments.count == 1 : ResidentTools.names.contains(tool) && arguments.count == 2,
              let given = KeepFactCLI.standardInputObject()
        else {
            let usage = (ResidentTools.names.map { command($0, for: "<conversation>") } + terminalTools.map { command($0) }).joined(separator: "\n")
            try? FileHandle.standardError.write(contentsOf: Data("Nothing done: it takes one JSON object, as here.\n\(usage)\n".utf8))
            return 2
        }
        let result = NiruxMCPServer.callAppTool(tool, arguments: given, context: .current(), callerThreadID: arguments[safe: 1])
        try? FileHandle.standardOutput.write(contentsOf: Data((result.text + "\n").utf8))
        return result.isError ? 1 : 0
    }

    static func command(
        _ tool: String, for conversation: String? = nil, executablePath: String = AgentHookInstaller.defaultExecutablePath
    ) -> String {
        """
        \([executablePath.shellQuoted, argument, tool, conversation].compactMap(\.self).joined(separator: " ")) <<'END'
        \(example(of: tool))
        END
        """
    }

    private static func example(of tool: String) -> String {
        switch tool {
        case ResidentTools.askAgent: #"{"to": "…", "subject": "…", "fields": [{"name": "…", "value": "…"}]}"#
        case ResidentTools.answerAgent: #"{"fields": [{"name": "…", "value": "…"}]}"#
        case SetupTool.name: "{}"
        case ChangeSetupTool.name: #"{"merge_queue": {}}"#
        default: #"{"at": "2026-12-12T09:00", "reason": "…"}"#
        }
    }

    /// What an Antigravity conversation the user types in is told.
    static var setupInstructions: String {
        """
        When they ask what Nirux can do or to set it up, this lists what is set here, what isn't, and what you may change:
        \(command(SetupTool.name))
        """
    }

    /// What an Antigravity conversation of a kept agent is told.
    static func instructions(for conversation: String) -> String {
        """
        You run in Nirux. \(ResidentTools.instructions) Ask it with ask_question: a wake waits for its answer, not for a \
        question in your last message.
        Use the tools \(ResidentTools.names.joined(separator: ", ")) if you have them, else these commands, which do the same.
        \(ResidentTools.wakeMe): Nirux types your next wake here at that local date and time, with its reason (a few words). One at a time, \
        a new one replaces it:
        \(command(ResidentTools.wakeMe, for: conversation))
        \(ResidentTools.askAgent): one question to another agent of this space, by its name in the sidebar. Its answer is typed here: end \
        your turn, don't wait or poll:
        \(command(ResidentTools.askAgent, for: conversation))
        \(ResidentTools.answerAgent): your answer, once, when another agent's question is typed here:
        \(command(ResidentTools.answerAgent, for: conversation))
        """
    }
}
