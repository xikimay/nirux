import AppKit

// MARK: - Nirux Cloud over the worker terminal

extension ColumnState {
    /// Covers the terminal with where its task stands on Nirux Cloud; nil
    /// takes the cover down.
    func showCloud(_ line: SidebarCloudLine?, onAction: @escaping () -> Void, onOpenPage: @escaping () -> Void) {
        guard let line else {
            guard let overlay = cloudOverlay else { return }
            if let window = view.window, window.firstResponder === overlay { window.makeFirstResponder(terminalView) }
            overlay.removeFromSuperview()
            cloudOverlay = nil
            return
        }
        // A held task's worker is covered from launch, laid out or not.
        ensureTerminalViews()
        if cloudOverlay == nil, let terminal = terminalView {
            let overlay = CloudTaskOverlay()
            overlay.frame = terminal.frame
            view.addSubview(overlay)
            cloudOverlay = overlay
            // Keys meant for the terminal now reach nothing: one copy of the agent runs.
            if let window = view.window, window.firstResponder === terminal { window.makeFirstResponder(overlay) }
        }
        cloudOverlay?.onAction = onAction
        cloudOverlay?.onOpenPage = onOpenPage
        cloudOverlay?.configure(line)
    }
}
