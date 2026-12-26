import AppKit
import XCTest
@testable import Nirux

/// "Clean up" beside a row's sentence: shown only when the merged pull
/// request is the branch of the worktree the clean-up would remove, and a
/// click runs the ⋯ menu's "Clean Up Worktree…". "See changes" after a
/// finished turn: a click shows the task's whole diff in the editor.
@MainActor
final class MergedCleanupLinkTests: XCTestCase {
    func testCleanUpShowsForTheMergedWorktreeAndRunsTheCleanup() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.isSidebarExpanded = true
            shell.sidebar.isExpanded = true
            shell.relayout(animated: false)
            let mainCheckout = try XCTUnwrap(shell.activeWorkspace)
            shell.addWorkspace(title: "in worktree", cwd: harness.worktree)
            let worktreeWorkspace = try XCTUnwrap(shell.activeWorkspace)

            // The card's pull request is the focused folder's branch's: on
            // an editor of the main checkout, it isn't the worktree's.
            worktreeWorkspace.addEditorColumn(workspaceCwd: harness.repo)
            waitForGitContext(of: worktreeWorkspace, at: harness.repo, shell: shell, harness: harness)
            // Set and read in one run-loop turn: a git refresh can't clear
            // them in between.
            worktreeWorkspace.prInfo = pullRequest(state: .merged)
            mainCheckout.prInfo = pullRequest(state: .merged)
            shell.updateSidebar()
            XCTAssertNil(area(of: .cleanUp, in: shell.sidebar), "merged, but in the main checkout")
            let sentences = shell.sidebar.expandedViews.compactMap { ($0 as? NSTextField)?.stringValue }
            XCTAssertEqual(sentences.filter { $0 == "Merged · #7" }.count, 2, "both cards show the merged PR")

            shell.focusColumnByIndex(0)
            waitForGitContext(of: worktreeWorkspace, at: harness.worktree, shell: shell, harness: harness)
            worktreeWorkspace.prInfo = pullRequest(state: .open)
            shell.updateSidebar()
            XCTAssertNil(area(of: .cleanUp, in: shell.sidebar), "open")

            worktreeWorkspace.prInfo = pullRequest(state: .merged)
            shell.updateSidebar()
            let cleanUp = try XCTUnwrap(area(of: .cleanUp, in: shell.sidebar))
            XCTAssertEqual(cleanUp.offer?.workspaceID, worktreeWorkspace.id)
            harness.waitUntil("Clean up, armed, pressed") {
                worktreeWorkspace.prInfo = self.pullRequest(state: .merged)
                shell.updateSidebar()
                return shell.sidebar.pressApprovalButton(cleanUp.region)
            }
            XCTAssertEqual(texts(in: shell.sidebar).filter { $0.hasSuffix("cleaning up…") }, ["Merged · cleaning up…"])
            XCTAssertNil(area(of: .cleanUp, in: shell.sidebar), "a second click does nothing")
            // No GitHub remote: the checks refuse, and nothing goes.
            harness.waitUntil("the clean-up verdict") { !harness.alerts.isEmpty && shell.worktreeCleanupsInFlight.isEmpty }
            XCTAssertTrue(harness.alerts.last?.hasPrefix("Can’t clean up") == true, "\(harness.alerts)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: harness.worktree))
        }
    }

    /// What the branch committed and what isn't added yet, under the
    /// banner that offers Branch Review; the task comes to the front.
    func testSeeChangesShowsTheTasksWholeDiff() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.isSidebarExpanded = true
            shell.sidebar.isExpanded = true
            shell.relayout(animated: false)
            let mainCheckout = try XCTUnwrap(shell.activeWorkspace)
            try "# Flow\n\nCommitted.\n".write(toFile: harness.worktree + "/README.md", atomically: true, encoding: .utf8)
            try UIFlowHarness.git(["-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-qam", "edit"], at: harness.worktree)
            try "new\n".write(toFile: harness.worktree + "/notes.txt", atomically: true, encoding: .utf8)
            shell.addWorkspace(title: "in worktree", cwd: harness.worktree)
            let task = try XCTUnwrap(shell.activeWorkspace)
            let agent = AgentStandIn()
            defer { agent.remove() }
            task.addColumn(command: agent.command(), agentUUID: UUID().uuidString, cwd: harness.worktree)
            let column = try XCTUnwrap(task.columns.last)
            // The system notification needs an app bundle, which xctest isn't.
            column.onAgentAttention = { _ in }
            let pty = try XCTUnwrap(column.pty)
            harness.waitUntil("its claude") { pty.foregroundProcess(snapshot: harness.shownReading())?.name == "claude" }
            let claude = try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot()))
            waitForGitContext(of: task, at: harness.worktree, shell: shell, harness: harness)
            shell.switchToWorkspace(try XCTUnwrap(shell.workspaces.firstIndex { $0 === mainCheckout }))

            for name in [AgentHookEvent.Name.sessionStart, .userPromptSubmit, .stop] {
                _ = pty.applyAgentHook(
                    AgentHookEvent(kind: .claude, name: name, sessionID: "s", emitterProcess: claude.instance, timestamp: Date().timeIntervalSince1970),
                    isUserFocused: false
                )
            }
            harness.waitUntil("See changes, armed, pressed") {
                shell.updateSidebar()
                return self.area(of: .seeChanges, in: shell.sidebar).map { shell.sidebar.pressApprovalButton($0.region) } == true
            }

            harness.waitUntil("the editor in front") { task.front?.editorColumn != nil }
            let editor = try XCTUnwrap(task.front?.editorColumn)
            harness.waitUntil("the branch's diff") { editor.activePath.flatMap { editor.diffGroupTabs[$0] }?.isLoading == false }
            let group = try XCTUnwrap(editor.activePath.flatMap { editor.diffGroupTabs[$0] })
            XCTAssertEqual(group.title, "Full Branch Diff (2)")
            XCTAssertEqual(group.mode, .branch)
            XCTAssertFalse(editor.branchReviewBanner.isHidden)
            XCTAssertTrue(shell.activeWorkspace === task)
        }
    }

    private func waitForGitContext(of workspace: WorkspaceState, at folder: String, shell: NiruxShellView, harness: UIFlowHarness) {
        let expected = folder.comparablePath
        XCTAssertEqual(workspace.focusedWorkingDirectory.comparablePath, expected)
        shell.refreshGitContextNow(for: workspace)
        harness.waitUntil("the git context of \(folder)") {
            workspace.gitContext.map(\.identity.repositoryRoot.comparablePath) == expected
        }
    }

    private func pullRequest(state: GitHub.PullRequestState) -> PRInfo {
        PRInfo(
            number: 7, state: state, isDraft: false, ciStatus: nil, checks: [], reviewDecision: nil,
            mergeable: nil, url: "https://example.test/pull/7", additions: nil, deletions: nil, changedFiles: nil
        )
    }

    private func texts(in sidebar: SidebarView) -> [String] {
        sidebar.expandedViews.compactMap { ($0 as? NSTextField)?.stringValue }
    }

    private func area(of action: SidebarRowAction, in sidebar: SidebarView) -> SidebarHitArea? {
        sidebar.hitAreas.first { $0.offer?.action == action }
    }
}
