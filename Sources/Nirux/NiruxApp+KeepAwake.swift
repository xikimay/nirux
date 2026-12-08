import AppKit

// MARK: - Keep Mac Awake

extension NiruxApp {
    /// Before the session restore, so the first sidebar refresh after it
    /// already counts the restored agents.
    func setUpKeepAwake(shell: NiruxShellView) {
        let controller = KeepAwakeController(
            enabled: NiruxShellView.currentKeepMacAwakeEnabled(),
            waitsForChecks: NiruxShellView.currentKeepMacAwakeForChecksEnabled()
        )
        controller.onChange = { [weak self, weak controller] in
            guard let controller else { return }
            let held = controller.heldFor
            self?.titleBarReadout?.update(keepAwake: controller.isActive ? KeepAwakeController.notice(
                workingAgentCount: held.agents, isMergeQueueRunning: held.queue, isAwaitingChecks: held.checks
            ) : nil)
        }
        controller.onRefresh = { [weak shell] in
            shell?.refreshAgentStatusInBackground()
        }
        keepAwakeController = controller
        shell.keepAwake = controller
    }
}
