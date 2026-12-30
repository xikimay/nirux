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
                else { #"{"full_name": "acme/widgets", "default_branch": "main", "permissions": {"push": true}}"# }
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

            // The user moves one since: Undo leaves it.
            XCTAssertTrue(Persistence.updateSettings(liveLayout: shell.persistedState()) { $0.stuckAgentMinutes = 5 })
            shell.sidebar.onUndoSetup?(task.0.id, row.id)
            XCTAssertEqual(SpaceDefaultsStore.defaults(forSpace: lead.space).leadStartsMergeQueue, true)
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
            config.postMergeWorkflow = .workflow("main.yml")
            XCTAssertEqual(store.load().entries.map(\.config), [config])
            XCTAssertTrue(try change(["merge_queue": [String: Any]()], from: task, harness).text.hasPrefix("Nothing to change"))

            let row = try XCTUnwrap(row(of: task.0, shell))
            XCTAssertEqual(row.line, "Set up: Merge queue of repo and 1 more")
            shell.undoSetupChange(row.id, workspaceID: task.0.id)
            config.postMergeWorkflow = .unset
            XCTAssertEqual(store.load().entries.map(\.config), [config])
            shell.undoSetupChange(try XCTUnwrap(self.row(of: task.0, shell)).id, workspaceID: task.0.id)
            XCTAssertEqual(store.load().entries, [])
            XCTAssertNil(self.row(of: task.0, shell))

            // The user saves since: Undo leaves it.
            XCTAssertFalse(try change(["merge_queue": [String: Any]()], from: task, harness).isError)
            var entries = store.load().entries
            entries[0].config.baseBranch = "release"
            XCTAssertNoThrow(try store.save(entries: entries).get())
            shell.undoSetupChange(try XCTUnwrap(self.row(of: task.0, shell)).id, workspaceID: task.0.id)
            XCTAssertEqual(store.load().entries, entries)
        }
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
