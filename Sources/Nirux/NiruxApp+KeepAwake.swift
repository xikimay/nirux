import AppKit
import IOKit.ps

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

    /// macOS tells of each percent, and of the adapter plugged in or out.
    func watchBattery() {
        guard let source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let app = Unmanaged<NiruxApp>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { app.shell?.warnOfLowBattery() }
        }, Unmanaged.passUnretained(self).toOpaque())?.takeRetainedValue() else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }
}
