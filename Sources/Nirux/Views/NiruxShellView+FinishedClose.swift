import AppKit

extension NiruxShellView {
    /// Close… on the Finished row: its tasks in a preview (`FinishedClosePreview`), standing for Close Workspace's
    /// question about their agents. The checked ones still under Finished close, the one on screen last, each after
    /// its unsaved edits, folders and branches kept. One listed holding no work that holds some by then stays.
    func closeFinishedTasks() {
        let snapshot = ProcessSnapshot()
        let finished = workspaces.filter { sidebar.finishedIDs.contains($0.id) }
        let agents = Dictionary(finished.map { ($0.id, $0.openColumns.compactMap { $0.liveAgent(snapshot: snapshot) }) }) { first, _ in first }
        let entries = FinishedClosePreview.entries(sidebar.lastInfos.filter { sidebar.finishedIDs.contains($0.id) }, agents: agents)
        guard !entries.isEmpty else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Close finished tasks?"
        alert.informativeText = "Their folders and branches stay."
            + (entries.contains(where: \.holdsWork) ? " The ones holding work aren't checked." : "")
        let preview = FinishedClosePreview(entries: entries) { [weak alert] count in
            guard let confirm = alert?.buttons.last else { return }
            confirm.title = Self.closeFinishedConfirmTitle(count)
            confirm.isEnabled = count > 0
        }
        alert.accessoryView = preview.view
        let checked = preview.checkedIDs.count
        guard confirmDestructiveClose(alert, confirmTitle: Self.closeFinishedConfirmTitle(checked), prepare: { $0.isEnabled = checked > 0 })
        else { return }
        let listedClean = Set(entries.filter { !$0.holdsWork }.map(\.id))
        let now = Dictionary(sidebar.lastInfos.map { ($0.id, $0) }) { first, _ in first }
        let closing = preview.checkedIDs.filter { id in
            sidebar.finishedIDs.contains(id) && !(listedClean.contains(id) && now[id]?.workLeft != nil)
        }.compactMap { id in workspaces.first { $0.id == id } }
        for workspace in closing.filter({ $0 !== activeWorkspace }) + closing.filter({ $0 === activeWorkspace }) {
            afterUnsavedEdits(in: workspace.openColumns) { [weak self, weak workspace] in
                guard let self, let workspace, let index = self.workspaces.firstIndex(where: { $0 === workspace }) else { return }
                self.closeWorkspace(at: index)
            }
        }
    }

    static func closeFinishedConfirmTitle(_ count: Int) -> String {
        count == 1 ? "Close 1 Task" : "Close \(count) Tasks"
    }
}
