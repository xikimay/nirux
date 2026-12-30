import os
import XCTest
@testable import Nirux

@MainActor
final class ChangeSetupFlowTests: XCTestCase {
    private func task(in lead: UIFlowHarness.Lead, _ harness: UIFlowHarness, title: String = "Task", linked: Bool = false) throws -> (WorkspaceState, String) {
        harness.shell.addWorkspace(title: title, cwd: harness.worktree, profileID: lead.space, startedOutsideNirux: linked)
        let task = try XCTUnwrap(harness.shell.workspaces.first { $0.title == title })
        return (task, try XCTUnwrap(task.columns.first?.agentUUID))
    }

    private func change(_ arguments: [String: Any], from task: (WorkspaceState, String), _ harness: UIFlowHarness) throws -> (text: String, isError: Bool) {
        try harness.callLeadTool(ChangeSetupTool.name, arguments, from: task.0, agentUUID: task.1)
    }

    private func row(of task: WorkspaceState, _ shell: NiruxShellView) -> SidebarSetupChange? {
        shell.setupChange(of: task, now: Date().timeIntervalSince1970)
    }

    /// gh for acme/widgets, whose main requires `test`.
    private func gitHub(_ harness: UIFlowHarness) throws {
        try UIFlowHarness.git(["remote", "add", "origin", "https://github.com/acme/widgets.git"], at: harness.repo)
        harness.shell.sideEffects.gitHub = { call in
            let line = call.arguments.joined(separator: " ")
            let answer = if line.contains("/rules/") { "[]" }
                else if line.contains("/branches/main") { #"{"protection": {"required_status_checks": {"contexts": ["test"]}}}"# }
                else if line.contains("/contents/") { #"[{"type": "file", "name": "main.yml"}]"# }
                else if line.contains("pr list") { #"[{"statusCheckRollup": [{"name": "test", "status": "COMPLETED", "conclusion": "SUCCESS"}]}]"# }
                else { #"{"full_name": "acme/widgets", "default_branch": "main", "allow_merge_commit": true, "permissions": {"push": true}}"# }
            return .success(.init(status: 0, standardOutput: Data(answer.utf8), standardError: Data()))
        }
    }

    func testSettingsAreSetShownAndUndone() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let lead = try harness.makeLead()
            let task = try task(in: lead, harness)
            shell.changeSpaceDefaults(spaceID: lead.space) { $0.leadStartsMergeQueue = true }
            shell.showSpaceSettings(profileID: lead.space, tab: .lead)

            let answer = try change(["settings": ["leadStartsMergeQueue": false, "stuckAgentMinutes": 30, "showCatchUp": false]], from: task, harness)
            XCTAssertFalse(answer.isError, answer.text)
            XCTAssertTrue(answer.text.contains("- Allow Lead to start the merge queue: off (Space Settings › Lead)"), answer.text)
            XCTAssertNil(SpaceDefaultsStore.defaults(forSpace: lead.space).leadStartsMergeQueue)
            XCTAssertEqual(Persistence.load()?.settings?.stuckAgentMinutes, 30)
            XCTAssertEqual(shell.stuckAgentWaitThreshold, 1800)
            XCTAssertFalse(shell.catchUpEnabled)
            let row = try XCTUnwrap(row(of: task.0, shell))
            XCTAssertEqual(row.line, "Set up: 3 settings")

            // The Settings' file can't be written: only their Undo stays.
            let folder = Persistence.stateDirectory.path
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
            shell.sidebar.onUndoSetup?(task.0.id, row.id)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)
            XCTAssertEqual(SpaceDefaultsStore.defaults(forSpace: lead.space).leadStartsMergeQueue, true)
            XCTAssertEqual(Persistence.load()?.settings?.stuckAgentMinutes, 30)
            XCTAssertEqual(self.row(of: task.0, shell)?.id, row.id)

            // The user moves two since: Undo leaves them.
            shell.changeSpaceDefaults(spaceID: lead.space) { $0.leadStartsMergeQueue = nil }
            XCTAssertTrue(Persistence.updateSettings(liveLayout: shell.persistedState()) { $0.stuckAgentMinutes = 5 })
            shell.sidebar.onUndoSetup?(task.0.id, row.id)
            XCTAssertNil(SpaceDefaultsStore.defaults(forSpace: lead.space).leadStartsMergeQueue)
            XCTAssertEqual(Persistence.load()?.settings?.stuckAgentMinutes, 5)
            XCTAssertTrue(shell.catchUpEnabled)
            XCTAssertNil(self.row(of: task.0, shell))
        }
    }

    func testARightIsTheUsersClick() throws {
        try UIFlowHarness.run { harness in
            let lead = try harness.makeLead()
            let task = try task(in: lead, harness)
            let refused = try change(["settings": ["leadStartsMergeQueue": true, "showCatchUp": false]], from: task, harness)
            XCTAssertTrue(refused.isError)
            XCTAssertTrue(refused.text.contains("the user's click"), refused.text)
            XCTAssertTrue(harness.shell.catchUpEnabled)
            XCTAssertNil(row(of: task.0, harness.shell))
            let linked = try self.task(in: lead, harness, title: "Linked", linked: true)
            XCTAssertTrue(try change(["settings": ["showCatchUp": false]], from: linked, harness).isError)
        }
    }

    func testTheMergeQueueIsFilledFromGitHubAndUndone() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let lead = try harness.makeLead()
            let task = try task(in: lead, harness)
            let store = try XCTUnwrap(BoardConfigStore(spaceID: lead.space))
            XCTAssertTrue(try change(["merge_queue": [String: Any]()], from: task, harness).isError, "no remote on GitHub")
            try gitHub(harness)

            let first = try change(["merge_queue": ["repo": "acme/widgets"]], from: task, harness)
            XCTAssertFalse(first.isError, first.text)
            XCTAssertTrue(first.text.contains("main has main.yml"), first.text)
            var config = BoardConfig(repository: "acme/widgets", baseBranch: "main", requiredChecks: ["test"])
            XCTAssertEqual(store.load().entries.map(\.config), [config])

            let second = try change(["merge_queue": ["post_merge_workflow": "main.yml"]], from: task, harness)
            XCTAssertTrue(second.text.contains("Starting it is the user's"), second.text)
            shell.changeSpaceDefaults(spaceID: lead.space) { $0.leadStartsMergeQueue = true }
            config.postMergeWorkflow = .workflow("main.yml")
            XCTAssertEqual(store.load().entries.map(\.config), [config])
            let third = try change(["merge_queue": [String: Any]()], from: task, harness)
            XCTAssertTrue(third.text.hasPrefix("Nothing to change"), third.text)
            XCTAssertTrue(third.text.contains("already allowed the Lead to start it"), third.text)

            let row = try XCTUnwrap(row(of: task.0, shell))
            XCTAssertEqual(row.line, "Set up: Merge queue of repo and 1 more")
            shell.undoSetupChange(row.id, workspaceID: task.0.id)
            config.postMergeWorkflow = .unset
            XCTAssertEqual(store.load().entries.map(\.config), [config])
            shell.undoSetupChange(try XCTUnwrap(self.row(of: task.0, shell)).id, workspaceID: task.0.id)
            XCTAssertEqual(store.load().entries, [])
            XCTAssertNil(self.row(of: task.0, shell))
        }
    }

    /// Another repository's queue saved since is no reason to refuse; its own is.
    func testUndoLooksAtItsOwnRepositoryOnly() throws {
        try UIFlowHarness.run { harness in
            let lead = try harness.makeLead()
            let task = try task(in: lead, harness)
            try gitHub(harness)
            let store = try XCTUnwrap(BoardConfigStore(spaceID: lead.space))
            let place = BoardConfigStore.Slot.anchor(commonDir: harness.repo + "/.git")
            let widgets = BoardConfig(repository: "acme/widgets", baseBranch: "main", requiredChecks: ["test"])
            let gadgets = BoardConfigStore.Entry(
                slot: .anchor(commonDir: "/gadgets/.git"), config: BoardConfig(repository: "acme/gadgets", baseBranch: "main", requiredChecks: ["test"])
            )
            try fillSaveAndUndo([.init(slot: place, config: widgets), gadgets], from: task, store, harness)
            XCTAssertEqual(store.load().entries, [gadgets])

            // Saved by hand, without what the queue needs: put back as it was.
            let bare = #"{"schemaVersion": 1, "repository": "acme/widgets", "requiredChecks": []}"#
            try Data(bare.utf8).write(to: store.fileURL)
            let read = store.load().entries
            XCTAssertFalse(try change(["merge_queue": [String: Any]()], from: task, harness).isError)
            XCTAssertNotEqual(store.load().entries, read)
            let filled = try Data(contentsOf: store.fileURL)
            try Data("{".utf8).write(to: store.fileURL)
            harness.shell.undoSetupChange(try XCTUnwrap(row(of: task.0, harness.shell)).id, workspaceID: task.0.id)
            XCTAssertNotNil(row(of: task.0, harness.shell), "it stays until the file reads again")
            try filled.write(to: store.fileURL)
            harness.shell.undoSetupChange(try XCTUnwrap(row(of: task.0, harness.shell)).id, workspaceID: task.0.id)
            XCTAssertEqual(store.load().entries, read)

            XCTAssertNoThrow(try store.save(entries: []).get())
            var release = widgets
            release.baseBranch = "release"
            try fillSaveAndUndo([.init(slot: place, config: release)], from: task, store, harness)
            XCTAssertEqual(store.load().entries, [.init(slot: place, config: release)])
        }
    }

    private func fillSaveAndUndo(
        _ entries: [BoardConfigStore.Entry], from task: (WorkspaceState, String), _ store: BoardConfigStore, _ harness: UIFlowHarness
    ) throws {
        XCTAssertFalse(try change(["merge_queue": [String: Any]()], from: task, harness).isError)
        XCTAssertNoThrow(try store.save(entries: entries).get())
        harness.shell.undoSetupChange(try XCTUnwrap(row(of: task.0, harness.shell)).id, workspaceID: task.0.id)
        XCTAssertNil(row(of: task.0, harness.shell))
    }

    /// What the user is typing isn't replaced under them.
    func testAMergeQueueBeingEditedIsLeftAlone() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let lead = try harness.makeLead()
            let task = try task(in: lead, harness)
            try gitHub(harness)
            shell.showSpaceSettings(profileID: lead.space, tab: .board)
            harness.waitUntil("Board Settings to open") { shell.boardSettingsPanel?.hostView != nil }
            let form = try XCTUnwrap(shell.boardSettingsPanel)
            form.baseBranchField.stringValue = "release"
            XCTAssertTrue(form.isDirty)
            let answer = try change(["merge_queue": [String: Any]()], from: task, harness)
            XCTAssertTrue(answer.isError && answer.text.contains("Space Settings › Board"), answer.text)
            XCTAssertEqual(try XCTUnwrap(BoardConfigStore(spaceID: lead.space)).load().status, .missing)

            // Nor by the Undo, which stays.
            form.baseBranchField.stringValue = ""
            if form.isDirty { form.baseBranchField.stringValue = "main" }
            XCTAssertFalse(form.isDirty)
            XCTAssertFalse(try change(["merge_queue": [String: Any]()], from: task, harness).isError)
            harness.waitUntil("the saved queue in the form") {
                shell.boardSettingsPanel?.hostView != nil && shell.boardSettingsPanel !== form
            }
            let shown = try XCTUnwrap(shell.boardSettingsPanel)
            shown.baseBranchField.stringValue = "release"
            let row = try XCTUnwrap(row(of: task.0, shell))
            shell.undoSetupChange(row.id, workspaceID: task.0.id)
            XCTAssertIdentical(shell.boardSettingsPanel, shown)
            XCTAssertEqual(shown.baseBranchField.stringValue, "release")
            XCTAssertEqual(self.row(of: task.0, shell), row)
        }
    }

    /// The second save lands while the tab still reads the first one's file.
    func testTheOpenBoardTabEndsOnTheLastSave() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let lead = try harness.makeLead()
            let task = try task(in: lead, harness)
            try gitHub(harness)
            shell.showSpaceSettings(profileID: lead.space, tab: .board)
            harness.waitUntil("Board Settings to open") { shell.boardSettingsPanel?.hostView != nil }
            XCTAssertFalse(try change(["merge_queue": [String: Any]()], from: task, harness).isError)
            XCTAssertTrue(shell.isReadingBoardSettings)
            shell.undoSetupChange(try XCTUnwrap(row(of: task.0, shell)).id, workspaceID: task.0.id)
            harness.waitUntil("the tab to have read") { !shell.isReadingBoardSettings && shell.boardSettingsPanel?.hostView != nil }
            XCTAssertNoThrow(try XCTUnwrap(BoardConfigStore(spaceID: lead.space)).load())
            let form = try XCTUnwrap(shell.boardSettingsPanel)
            form.baseBranchField.stringValue = "next"
            XCTAssertTrue(form.save(), "its file is the one it read")
        }
    }

    /// A checkout of a fork: the queue is set for the one asked, never the other.
    func testAForkAndItsUpstreamAreToldApart() throws {
        try UIFlowHarness.run { harness in
            let lead = try harness.makeLead()
            let task = try task(in: lead, harness)
            try gitHub(harness)
            try UIFlowHarness.git(["remote", "add", "upstream", "https://github.com/upstream/widgets.git"], at: harness.repo)
            let answer = try change(["merge_queue": ["repo": "acme/widgets"]], from: task, harness)
            XCTAssertFalse(answer.isError, answer.text)
            XCTAssertEqual(try XCTUnwrap(BoardConfigStore(spaceID: lead.space)).load().entries.first?.config.repository, "acme/widgets")
            let other = try change(["merge_queue": ["repo": "upstream/widgets"]], from: task, harness)
            XCTAssertTrue(other.isError && other.text.contains("already acme/widgets"), other.text)
        }
    }

    /// A tool that needs the queue says how to set it up.
    func testARefusedQueueNamesTheTool() throws {
        try UIFlowHarness.run { harness in
            let lead = try harness.makeLead()
            let answer = try harness.callLeadTool(LeadTools.mergeQueueStatus, lead: lead)
            XCTAssertTrue(answer.text.contains(ChangeSetupTool.name), answer.text)
        }
    }
}
