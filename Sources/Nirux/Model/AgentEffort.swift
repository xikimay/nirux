import Foundation

/// How hard a task's agents work (`start_task`'s effort, the ⌘N sheet's):
/// Claude Code's and Antigravity's `--effort` and Codex's
/// `model_reasoning_effort` take the same levels. Grok Build gets none from
/// Nirux.
enum AgentEffort: String, Codable, CaseIterable, Sendable {
    case low, medium, high, xhigh, max

    static let agents: Set<CodingAgent> = [.claude, .codex, .agy]

    /// Whether a task that runs `running` shows and offers its effort: an
    /// agent that takes one, or none started yet.
    static func reaches(_ running: [CodingAgent]) -> Bool {
        running.isEmpty || running.contains(where: agents.contains)
    }

    /// Why `agent` takes no effort, or nil.
    static func refusal(for agent: CodingAgent) -> String? {
        agents.contains(agent) ? nil : "\(agent.productName) takes no effort from Nirux: leave effort out, or choose Claude Code, Codex or Antigravity."
    }

    /// "Extra high" for `xhigh`.
    var title: String { BranchReview.ExplainSettings.effortTitle(rawValue) }

    /// What `agent`'s launch line adds for it: nothing for an agent without the setting.
    func arguments(for agent: CodingAgent) -> [String] {
        switch agent {
        case .claude, .agy: ["--effort", rawValue]
        case .codex: ["-c", "model_reasoning_effort=\(rawValue)"]
        default: []
        }
    }
}
