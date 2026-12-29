import Foundation

/// `ResidentTools` as commands, for Antigravity: its tools come from the
/// user's own configuration, which Nirux leaves alone (as `KeepFactCLI`).
enum ResidentToolCLI {
    static let argument = "--agent-tool"

    /// `arguments`: the tool, then the conversation that calls. Its standard
    /// input holds the tool's arguments. Prints what Nirux answers.
    static func run(_ arguments: [String]) -> Int32 {
        guard arguments.count == 2, ResidentTools.names.contains(arguments[0]), let given = KeepFactCLI.standardInputObject() else {
            let usage = ResidentTools.names.map { command($0, for: "<conversation>") }.joined(separator: "\n")
            try? FileHandle.standardError.write(contentsOf: Data("Nothing done: it takes one JSON object, as here.\n\(usage)\n".utf8))
            return 2
        }
        let result = NiruxMCPServer.callAppTool(arguments[0], arguments: given, context: .current(), callerThreadID: arguments[1])
        try? FileHandle.standardOutput.write(contentsOf: Data((result.text + "\n").utf8))
        return result.isError ? 1 : 0
    }

    static func command(_ tool: String, for conversation: String, executablePath: String = AgentHookInstaller.defaultExecutablePath) -> String {
        """
        \(executablePath.shellQuoted) \(argument) \(tool) \(conversation) <<'END'
        \(example(of: tool))
        END
        """
    }

    private static func example(of tool: String) -> String {
        switch tool {
        case ResidentTools.askAgent: #"{"to": "…", "subject": "…", "fields": [{"name": "…", "value": "…"}]}"#
        case ResidentTools.answerAgent: #"{"fields": [{"name": "…", "value": "…"}]}"#
        default: #"{"at": "2026-12-12T09:00", "reason": "…"}"#
        }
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
