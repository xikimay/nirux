import AppKit
import XCTest
@testable import Nirux

@MainActor
final class FinishedCloseFlowTests: XCTestCase {
    /// Close… on the Finished row: Cancel closes nothing; Close the tasks checked and still under Finished.
    func testCloseClosesTheCheckedFinishedTasks() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.isSidebarExpanded = true
            shell.sidebar.isExpanded = true
            try UIFlowHarness.git(["update-ref", "refs/remotes/origin/main", "HEAD"], at: harness.worktree)
            let old = Date().timeIntervalSince1970 - 2 * 86_400
            var finished: [WorkspaceState] = []
            for title in ["done", "kept"] {
                shell.addWorkspace(title: title, cwd: harness.worktree)
                let task = try XCTUnwrap(shell.activeWorkspace)
                task.lastFinish = .merged(pullRequest: 7)
                finished.append(task)
            }
            let (done, kept) = (finished[0], finished[1])
            shell.addWorkspace(title: "next", cwd: harness.repo)
            for task in finished { task.lastActivityAt = old }
            shell.updateSidebar()
            XCTAssertEqual(shell.sidebar.finishedIDs, [done.id, kept.id])
            let row = try XCTUnwrap(shell.sidebar.contentDocumentView.subviews.lazy.compactMap { $0 as? SidebarSectionToggleView }
                .first { $0.accessibilityLabel()?.hasPrefix(SidebarView.finishedTitle) == true })
            let close = try XCTUnwrap(row.accessibilityCustomActions()?.first { $0.name == SidebarView.closeFinishedTitle })
            @MainActor func pressClose() {
                XCTAssertEqual(close.handler?(), true)
                harness.waitUntil("the batch finished inspecting the checked tasks") { !shell.inspectingFinishedTasks }
            }
            pressClose()
            XCTAssertEqual(harness.alerts.last, "Close finished tasks?")
            XCTAssertFalse(done.isClosing, "cancelled")

            // The one unchecked stays.
            var confirmTitles: [String?] = []
            harness.whileAlertIsUp = { alert in
                let box = alert.accessoryView.flatMap { Self.view(in: $0, identifier: "nirux.finishedClose.\(kept.id)") } as? NSButton
                confirmTitles.append(alert.buttons.last?.title)
                box?.performClick(nil)
                confirmTitles.append(alert.buttons.last?.title)
            }
            harness.alertResponses = [.alertSecondButtonReturn]
            pressClose()
            XCTAssertEqual(confirmTitles, ["Close 2 Tasks", "Close 1 Task"])
            XCTAssertTrue(done.isClosing)
            XCTAssertFalse(kept.isClosing)

            // An unread task returns to Tasks while the preview is open.
            harness.alertResponses = [.alertSecondButtonReturn]
            harness.whileAlertIsUp = { _ in
                kept.notification = .finished
                shell.updateSidebar()
            }
            pressClose()
            XCTAssertFalse(kept.isClosing, "it left Finished")
        }
    }

    func testClosedPullRequestWithLaterWorkNeedsAnExplicitCheck() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.isSidebarExpanded = true
            shell.sidebar.isExpanded = true
            let folder = harness.worktree
            let commit = ["-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-q", "--allow-empty", "-m"]
            try UIFlowHarness.git(["update-ref", "refs/remotes/origin/main", "HEAD"], at: folder)
            try UIFlowHarness.git(commit + ["reviewed"], at: folder)
            let reviewed = try XCTUnwrap(GitDetect.context(at: folder))
            let pushed = try XCTUnwrap(reviewed.identity.head)
            try UIFlowHarness.git(commit + ["after review"], at: folder)
            let notes = folder + "/notes"
            try "first edit".write(toFile: notes, atomically: true, encoding: .utf8)
            shell.addWorkspace(title: "Cedar", cwd: folder)
            let task = try XCTUnwrap(shell.activeWorkspace)
            shell.addWorkspace(title: "Juniper", cwd: harness.repo)
            task.updateGitContext(reviewed)
            task.prInfo = try XCTUnwrap(PRDetect.pullRequestInfo(from: [
                "number": 12, "state": "CLOSED", "url": "https://github.com/acme/widgets/pull/12", "headRefOid": pushed
            ]))
            task.lastActivityAt = Date().timeIntervalSince1970 - 2 * 86_400
            task.lastFinish = .closedUnmerged(pullRequest: 12)
            shell.updateSidebar()
            XCTAssertEqual(shell.sidebar.finishedIDs, [task.id])

            var previews = 0
            harness.whileAlertIsUp = { alert in
                previews += 1
                let box = alert.accessoryView.flatMap { Self.view(in: $0, identifier: "nirux.finishedClose.\(task.id)") } as? NSButton
                XCTAssertEqual(box?.accessibilityHelp(), "Closed unmerged #12 · 1 commit not pushed · changes not committed")
                XCTAssertEqual(box?.state, .off)
                XCTAssertEqual(alert.buttons.last?.isEnabled, false)
                box?.performClick(nil)
                XCTAssertEqual(alert.buttons.last?.isEnabled, true)
                XCTAssertFalse(task.isClosing)
            }
            harness.alertResponses = [.alertSecondButtonReturn]
            shell.closeFinishedTasks()
            harness.waitUntil("the confirmed batch finishes") { !shell.inspectingFinishedTasks }
            XCTAssertEqual(previews, 1)
            XCTAssertTrue(task.isClosing)
            XCTAssertEqual(try String(contentsOfFile: notes, encoding: .utf8), "first edit")
            XCTAssertEqual(try UIFlowHarness.git(["branch", "--show-current"], at: folder).trimmingCharacters(in: .newlines), harness.worktreeBranch)
        }
    }

    func testNewWorkDuringConfirmationStaysOpen() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.isSidebarExpanded = true
            shell.sidebar.isExpanded = true
            try UIFlowHarness.git(["update-ref", "refs/remotes/origin/main", "HEAD"], at: harness.worktree)
            shell.addWorkspace(title: "Aspen", cwd: harness.worktree)
            let task = try XCTUnwrap(shell.activeWorkspace)
            shell.addWorkspace(title: "Birch", cwd: harness.repo)
            task.lastActivityAt = Date().timeIntervalSince1970 - 2 * 86_400
            task.lastFinish = .merged(pullRequest: 1)
            shell.updateSidebar()
            let path = harness.worktree + "/notes"
            var previews = 0
            harness.whileAlertIsUp = { alert in
                previews += 1
                XCTAssertEqual(alert.buttons.last?.title, "Close 1 Task")
                do { try "new".write(toFile: path, atomically: true, encoding: .utf8) }
                catch { XCTFail("Could not edit the fixture: \(error)") }
            }
            harness.alertResponses = [.alertSecondButtonReturn]
            shell.closeFinishedTasks()
            harness.waitUntil("the second inspection finishes") { !shell.inspectingFinishedTasks }
            XCTAssertEqual(previews, 1)
            XCTAssertFalse(task.isClosing)
        }
    }

    func testUnsafeTasksStayInThePreviewWithTheirRefusals() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.isSidebarExpanded = true
            shell.sidebar.isExpanded = true
            let folder = harness.worktree
            try UIFlowHarness.git(["update-ref", "refs/remotes/origin/main", "HEAD"], at: folder)
            shell.addWorkspace(title: "Cedar", cwd: folder)
            let unsaved = try XCTUnwrap(shell.activeWorkspace)
            let file = folder + "/README.md"
            shell.openInEditorColumn(path: file, in: unsaved)
            let editor = try XCTUnwrap(unsaved.columns.compactMap(\.editorColumn).first)
            let page = try UIFlowHarness.loadedPage(of: editor)
            let model = "monaco.editor.getEditors().find(e => e.getContainerDomNode().id === 'editor').getModel()"
            UIFlowHarness.waitForAnswer("the file in Monaco", to: "\(model)?.getValue()", in: page) { $0 == "# Flow\n" }
            UIFlowHarness.run("\(model).setValue('unsaved draft')", in: page)
            harness.waitUntil("the editor holds the draft") { editor.unsavedPaths == [file] }
            shell.addWorkspace(title: "Larch", cwd: folder)
            let paused = try XCTUnwrap(shell.activeWorkspace)
            paused.addColumn(deferredAgent: DeferredAgentLaunch(launch: .codex(resume: .picker, mode: .default),
                title: nil, lastStatus: .idle), agentUUID: UUID().uuidString, cwd: folder)
            shell.addWorkspace(title: "Alder", cwd: folder)
            let browser = try XCTUnwrap(shell.activeWorkspace)
            browser.addColumn(webViewURL: "about:blank", isIsolated: true)
            shell.addWorkspace(title: "Willow", cwd: folder)
            let journal = try XCTUnwrap(shell.activeWorkspace)
            journal.cloudJournal = CloudJournal(server: try XCTUnwrap(URL(string: "https://example.invalid")),
                title: journal.title, line: .init(key: UUID()))
            shell.addWorkspace(title: "Maple", cwd: folder)
            let awaited = try XCTUnwrap(shell.activeWorkspace)
            let holder = try XCTUnwrap(shell.workspaces.first)
            holder.mergeWaits = [MergeWait(id: UUID().uuidString, awaited: .init(workspaceID: awaited.id, title: awaited.title),
                action: .tell(message: "Review the result"), createdAt: Date().timeIntervalSince1970)]
            shell.addWorkspace(title: "Fir", cwd: folder)
            let onScreen = try XCTUnwrap(shell.activeWorkspace)
            for task in [unsaved, paused, browser, journal, awaited, onScreen] {
                task.lastFinish = .merged(pullRequest: 1)
                task.lastActivityAt = Date().timeIntervalSince1970 - 2 * 86_400
            }
            shell.updateSidebar()
            shell.sidebar.toggleFinished()
            XCTAssertEqual(shell.sidebar.finishedIDs, [unsaved.id, paused.id, browser.id, journal.id, awaited.id, onScreen.id])
            var previews = 0
            harness.whileAlertIsUp = { alert in
                previews += 1
                let reasons = [(unsaved, "unsaved editor changes"), (paused, "no session ID"), (browser, "private browser session"),
                    (journal, "retire its cloud journal"), (awaited, "waiting for this task"), (onScreen, "on screen")]
                for (task, reason) in reasons {
                    let box = alert.accessoryView.flatMap { Self.view(in: $0, identifier: "nirux.finishedClose.\(task.id)") } as? NSButton
                    XCTAssertEqual(box?.isEnabled, false)
                    XCTAssertEqual(box?.state, .off)
                    XCTAssertEqual(box?.accessibilityHelp()?.contains(reason), true, box?.accessibilityHelp() ?? task.title)
                }
                XCTAssertEqual(alert.buttons.last?.isEnabled, false)
            }
            harness.alertResponses = [.alertSecondButtonReturn]
            shell.closeFinishedTasks()
            harness.waitUntil("the refused batch finishes") { !shell.inspectingFinishedTasks }
            XCTAssertEqual(previews, 1)
            XCTAssertFalse([unsaved, paused, browser, journal, awaited, onScreen].contains(where: \.isClosing))
            XCTAssertEqual(editor.unsavedPaths, [file])
        }
    }

    private static func view(in root: NSView, identifier: String) -> NSView? {
        root.identifier?.rawValue == identifier ? root : root.subviews.lazy.compactMap { view(in: $0, identifier: identifier) }.first
    }
}
