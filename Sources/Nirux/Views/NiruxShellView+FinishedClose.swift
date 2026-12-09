import AppKit

extension NiruxShellView {
    /// Close… on the Finished row: its tasks in a preview (`FinishedClosePreview`). The checked ones still under
    /// Finished close as Close Workspace does, their folders and branches kept.
    func closeFinishedTasks() {
        let entries = FinishedClosePreview.entries(sidebar.lastInfos.filter { sidebar.finishedIDs.contains($0.id) })
        guard !entries.isEmpty else { return }
        let preview = FinishedClosePreview(entries: entries)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = entries.count == 1 ? "Close 1 finished task?" : "Close \(entries.count) finished tasks?"
        alert.informativeText = "Their folders and branches stay. The ones holding work aren't checked."
        alert.accessoryView = preview.view
        guard confirmDestructiveClose(alert, confirmTitle: "Close") else { return }
        for id in preview.checkedIDs where sidebar.finishedIDs.contains(id) {
            guard let index = workspaces.firstIndex(where: { $0.id == id }) else { continue }
            closeWorkspace(at: index)
        }
    }
}
