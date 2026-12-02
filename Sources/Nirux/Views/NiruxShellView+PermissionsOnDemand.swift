import AppKit

// MARK: - Permissions when they serve (PermissionsOnDemand)

extension NiruxShellView {
    /// Getting Started refreshes after, so it reports them as written.
    @discardableResult
    func writeAgentHooks() -> AgentHooksStatus {
        let hooks = sideEffects.writeAgentHooks()
        refreshOnboardingChecklist()
        return hooks
    }

    /// A fresh install's hooks, written before its first agent starts
    /// rather than at launch, with a line that says why.
    func writeHooksForFirstAgent() {
        guard permissionsOnDemand?.hooksWait == true else { return }
        permissionsOnDemand?.hooksWait = false
        recordPermissionsOnDemand()
        if let line = Self.hooksWrittenLine(writeAgentHooks()) { presentToast(line, tone: .info) }
    }

    /// A fresh install asked for the permission at its first notification.
    func notificationsAsked() {
        permissionsOnDemand?.notificationsWait = false
        recordPermissionsOnDemand()
    }

    /// At once: a restore may be under way, whose layout isn't one to save.
    private func recordPermissionsOnDemand() {
        let permissions = permissionsOnDemand
        Persistence.updateSettings(liveLayout: persistedState()) { $0.permissionsOnDemand = permissions }
    }

    /// Nil when it wrote none.
    nonisolated static func hooksWrittenLine(_ hooks: AgentHooksStatus) -> String? {
        let files = [hooks.claude ? "~/.claude/settings.json" : nil, hooks.codex ? "~/.codex/config.toml" : nil].compactMap { $0 }
        guard !files.isEmpty else { return nil }
        return "Nirux added its hooks to \(files.joined(separator: " and ")): they tell it when an agent works, finishes or needs you."
    }
}
