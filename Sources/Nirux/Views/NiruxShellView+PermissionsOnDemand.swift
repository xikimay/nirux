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

    /// A fresh install's hooks, written as its first agent starts rather
    /// than at launch, with a line that says why.
    func writeHooksForFirstAgent() {
        guard permissionsOnDemand?.hooksWait == true else { return }
        permissionsOnDemand?.hooksWait = false
        recordPermissionsOnDemand()
        let before = AgentHookInstaller.status(home: URL(fileURLWithPath: sideEffects.homeDirectory()))
        if let line = Self.hooksAddedLine(before: before, after: writeAgentHooks()) { presentToast(line, tone: .info) }
    }

    /// An agent typed by hand in a Nirux terminal counts too: its next
    /// session reads them.
    func writeHooksForAgentTypedByHand(snapshot: ProcessSnapshot) {
        guard permissionsOnDemand?.hooksWait == true,
              workspaces.contains(where: { $0.columns.contains { $0.pty?.runningAgent(snapshot: snapshot) != nil } })
        else { return }
        writeHooksForFirstAgent()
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

    /// Nil when it added none.
    nonisolated static func hooksAddedLine(before: AgentHooksStatus, after: AgentHooksStatus) -> String? {
        let files = [
            after.claude && !before.claude ? "~/.claude/settings.json" : nil,
            after.codex && !before.codex ? "~/.codex/config.toml" : nil
        ].compactMap { $0 }
        guard !files.isEmpty else { return nil }
        return "Nirux added its hooks to \(files.joined(separator: " and ")): they tell it when an agent works, finishes or needs you."
    }
}
