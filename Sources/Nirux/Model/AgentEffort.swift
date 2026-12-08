import Foundation

/// How hard a task's agents work (`start_task`'s effort, the ⌘N sheet's):
/// Claude Code's `--effort` and Codex's `model_reasoning_effort` take the
/// same levels. Antigravity and Grok Build get none from Nirux.
enum AgentEffort: String, Codable, CaseIterable, Sendable {
    case low, medium, high, xhigh, max

    static let agents: Set<CodingAgent> = [.claude, .codex]

    /// Why `agent` takes no effort, or nil.
    static func refusal(for agent: CodingAgent) -> String? {
        agents.contains(agent) ? nil : "\(agent.productName) takes no effort from Nirux: leave effort out, or choose Claude Code or Codex."
    }

    /// "Extra high" for `xhigh`.
    var title: String { BranchReview.ExplainSettings.effortTitle(rawValue) }

    /// What `agent`'s launch line adds for it: nothing for an agent without the setting.
    func arguments(for agent: CodingAgent) -> [String] {
        switch agent {
        case .claude: ["--effort", rawValue]
        case .codex: ["-c", "model_reasoning_effort=\(rawValue)"]
        default: []
        }
    }
}
