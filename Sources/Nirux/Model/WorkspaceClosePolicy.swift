import Foundation
import NiruxCore

/// Text typed at an agent's prompt and not sent, which ending its session
/// loses.
enum UnsentText: Equatable {
    /// As Claude's box shows it, where its own suggestion reads the same.
    case read(String)
    /// Keys that may have left text, at a prompt Nirux can't read.
    case unread

    /// For the user, before the close.
    func sentence(at agent: CodingAgent) -> String {
        switch self {
        case .read(let text):
            "“\(AgentText.clean(text, maxLength: 200) ?? text)”, left at \(agent.name)’s prompt and not sent, goes with it."
        case .unread:
            "Nirux can’t read \(agent.name)’s prompt: any text typed there and not sent goes with it."
        }
    }

    /// For the agent that closed it, without the words: the user sent them
    /// to no model.
    func report(at agent: CodingAgent) -> String {
        switch self {
        case .read:
            "Text left at \(agent.name)’s prompt and not sent went with it: Nirux offers it to the user in a banner (Copy Text)."
        case .unread:
            "Nirux can’t read \(agent.name)’s prompt: any text typed there and not sent went with it."
        }
    }
}

/// Pure decision logic for the close paths that kill live PTY sessions:
/// ⌘W on a column, ⌘W on a workspace's last column, and the sidebar's
/// Close Column / Close Workspace items. A live agent — working, waiting,
/// or idle at its prompt — is never killed without confirmation; a bare
/// shell closes without ceremony.
enum WorkspaceClosePolicy {
    static let worktreeStays = "The git worktree stays on disk."

    /// An agent that closing would kill.
    struct LiveAgent: Equatable {
        var agent: CodingAgent
        /// nil when the status can't be trusted — the alert then only says
        /// the agent is running.
        var status: AgentStatus?
        /// A restored agent that hasn't resumed yet: nothing runs, closing
        /// drops the session from the layout.
        var isPaused = false
        var unsent: UnsentText?

        var statusDescription: String {
            if isPaused { return "paused" }
            switch status {
            case .working: return "working"
            case .needsAttention: return "waiting for you"
            case .idle: return "idle"
            case nil: return "running"
            }
        }
    }

    struct Context: Equatable {
        /// The last one open: Nirux keeps one, so another takes its place.
        var isLast = false
        /// Its worktree is being made.
        var isStarting = false
        var columnCount: Int
        /// Agents in the workspace's columns, any status.
        var liveAgents: [LiveAgent]
        /// Workspace cwd is a linked git worktree checkout.
        var isWorktreeBacked: Bool
    }

    enum Decision: Equatable {
        /// No agent session or other column at stake — close without ceremony.
        case close
        /// Ask first; `details` are the informative lines for the alert.
        case confirm(details: [String])
    }

    static func decision(for context: Context) -> Decision {
        var details: [String] = []
        if !context.liveAgents.isEmpty {
            details.append(agentDetail(context.liveAgents, closing: "workspace"))
        }
        if context.columnCount > 1 {
            details.append("All \(context.columnCount) columns will be closed.")
        }
        if context.isStarting {
            details.append("It is starting — closing it stops that. A worktree already made for it stays on disk.")
        }
        if context.isLast {
            details.append("Nirux keeps one workspace open: a new one opens in its place.")
        }
        guard !details.isEmpty else { return .close }
        if context.isWorktreeBacked {
            details.append(worktreeStays)
        }
        return .confirm(details: details)
    }

    /// Closing one column of a workspace that keeps other columns: the
    /// alert lines, or nil to close without asking. The last column closes
    /// the workspace instead — see `decision(for:)`.
    static func columnConfirmation(for agent: LiveAgent?) -> [String]? {
        agent.map { [agentDetail([$0], closing: "column")] }
    }

    static func agentDetail(_ agents: [LiveAgent], closing target: String) -> String {
        let ends: String
        if agents.count == 1 {
            let agent = agents[0]
            ends = "\(agent.agent.name) is \(agent.statusDescription) — closing the \(target) ends its session."
        } else {
            let list = agents.map { "\($0.agent.name) \($0.statusDescription)" }.joined(separator: ", ")
            ends = "\(agents.count) agents are running (\(list)) — closing the \(target) ends their sessions."
        }
        return ([ends] + unsentDetails(agents)).joined(separator: " ")
    }

    static func unsentDetails(_ agents: [LiveAgent]) -> [String] {
        agents.compactMap { agent in agent.unsent?.sentence(at: agent.agent) }
    }
}

extension WorkspaceClosePolicy.LiveAgent {
    /// Status from the agent's status machine. Idle is only trusted when
    /// Claude's hooks drive it: the output-activity fallback (Codex,
    /// hook-less Claude, Gemini, OpenCode) reads idle until the first
    /// keystroke — an agent launched with a handover prompt works while
    /// showing idle — and through silent tool calls.
    init(agent: CodingAgent, machineStatus: AgentStatus, hookAgent: CodingAgent?) {
        let hookDriven = agent == .claude && hookAgent == .claude
        self.init(agent: agent, status: machineStatus == .idle && !hookDriven ? nil : machineStatus)
    }
}
