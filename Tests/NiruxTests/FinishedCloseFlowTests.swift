import AppKit
import XCTest
@testable import Nirux

@MainActor
final class FinishedCloseFlowTests: XCTestCase {
    private func merged(_ task: WorkspaceState, at folder: String) throws {
        let context = try XCTUnwrap(GitDetect.context(at: folder))
        let head = try XCTUnwrap(context.identity.head)
        task.updateGitContext(context)
        task.prInfo = try XCTUnwrap(PRDetect.pullRequestInfo(from: [
            "number": 7, "state": "MERGED", "url": "https://github.com/acme/widgets/pull/7", "headRefOid": head
        ]))
        task.lastFinish = .merged(pullRequest: 7)
    }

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
                try merged(task, at: harness.worktree)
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
            XCTAssertTrue(harness.alertDetails.last?.contains("start checked") == true)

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
            var sawThirdPreview = false
            harness.whileAlertIsUp = { _ in
                sawThirdPreview = true
                kept.notification = .finished
                shell.updateSidebar()
            }
            pressClose()
            XCTAssertTrue(sawThirdPreview)
            XCTAssertEqual(kept.notification, .finished)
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
            try "first".write(toFile: harness.worktree + "/first", atomically: true, encoding: .utf8)
            shell.addWorkspace(title: "Aspen", cwd: harness.worktree)
            let task = try XCTUnwrap(shell.activeWorkspace)
            shell.addWorkspace(title: "Birch", cwd: harness.repo)
            task.lastActivityAt = Date().timeIntervalSince1970 - 2 * 86_400
            try merged(task, at: harness.worktree)
            shell.updateSidebar()
            let path = harness.worktree + "/notes"
            var previews = 0
            harness.whileAlertIsUp = { alert in
                previews += 1
                let box = alert.accessoryView.flatMap { Self.view(in: $0, identifier: "nirux.finishedClose.\(task.id)") } as? NSButton
                XCTAssertEqual(box?.state, .off)
                box?.performClick(nil)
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
                try merged(task, at: harness.worktree)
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

    func testShellDraftJobAndBrowserFormStayOpen() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let folder = harness.worktree
            shell.isSidebarExpanded = true
            shell.sidebar.isExpanded = true
            var tasks: [WorkspaceState] = []
            for name in ["draft", "job", "browser"] {
                shell.addWorkspace(title: name, cwd: folder)
                tasks.append(try XCTUnwrap(shell.activeWorkspace))
            }
            tasks[2].addColumn(webViewURL: "about:blank", isIsolated: false)
            shell.addWorkspace(title: "Reading", cwd: harness.repo)
            let draft = try XCTUnwrap(tasks[0].columns.first?.pty)
            let job = try XCTUnwrap(tasks[1].columns.first?.pty)
            harness.waitUntil("both shell prompts") {
                let snapshot = ProcessSnapshot()
                return [draft, job].allSatisfy { $0.foregroundProcessName(snapshot: snapshot).map(Shell.isShell) == true }
            }
            draft.sendRaw("echo cedar")
            harness.waitUntil("the pending shell command") { draft.hasPromptDraft }
            job.sendRaw("sleep 60 >/dev/null 2>&1 &\r")
            harness.waitUntil("the background job with its shell back in front") {
                let snapshot = ProcessSnapshot()
                return job.shellPID.flatMap { snapshot.firstDescendantName(of: $0, where: { $0 == "sleep" }) } != nil
                    && job.foregroundProcessName(snapshot: snapshot).map(Shell.isShell) == true
            }
            for task in tasks {
                try merged(task, at: folder)
                task.lastActivityAt = Date().timeIntervalSince1970 - 2 * 86_400
            }
            shell.updateSidebar()
            var previews = 0
            harness.whileAlertIsUp = { alert in
                previews += 1
                for (task, reason) in zip(tasks, ["draft command", "job (sleep)", "browser form"]) {
                    let box = alert.accessoryView.flatMap { Self.view(in: $0, identifier: "nirux.finishedClose.\(task.id)") } as? NSButton
                    XCTAssertEqual(box?.accessibilityHelp()?.contains(reason), true, box?.accessibilityHelp() ?? task.title)
                    XCTAssertEqual(box?.isEnabled, false)
                }
            }
            harness.alertResponses = [.alertSecondButtonReturn]
            shell.closeFinishedTasks()
            harness.waitUntil("the blocked tasks were inspected") { !shell.inspectingFinishedTasks }
            XCTAssertEqual(previews, 1)
            XCTAssertFalse(tasks.contains(where: \.isClosing))
        }
    }

    func testForeignAndUnverifiedPullRequestsCannotAuthorizeAClose() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.isSidebarExpanded = true
            shell.sidebar.isExpanded = true
            shell.addWorkspace(title: "Foreign checkout", cwd: harness.worktree)
            let foreign = try XCTUnwrap(shell.activeWorkspace)
            shell.addWorkspace(title: "Relaunched", cwd: harness.worktree)
            let saved = try XCTUnwrap(shell.activeWorkspace)
            shell.addWorkspace(title: "Reading", cwd: harness.repo)
            try merged(foreign, at: harness.repo)
            saved.lastFinish = .merged(pullRequest: 8)
            for task in [foreign, saved] { task.lastActivityAt = Date().timeIntervalSince1970 - 2 * 86_400 }
            shell.updateSidebar()
            var previews = 0
            harness.whileAlertIsUp = { alert in
                previews += 1
                for task in [foreign, saved] {
                    let box = alert.accessoryView.flatMap { Self.view(in: $0, identifier: "nirux.finishedClose.\(task.id)") } as? NSButton
                    XCTAssertEqual(box?.isEnabled, false)
                    XCTAssertEqual(box?.accessibilityHelp(), "Finish could not be verified for this checkout.")
                }
            }
            shell.closeFinishedTasks()
            harness.waitUntil("the verification completed") { !shell.inspectingFinishedTasks }
            XCTAssertEqual(previews, 1)
        }
    }

    func testSavedSquashMergeUsesThePushedHeadAfterPruning() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let folder = harness.worktree
            shell.isSidebarExpanded = true
            shell.sidebar.isExpanded = true
            try UIFlowHarness.git(["remote", "add", "origin", "https://github.com/acme/widgets.git"], at: folder)
            try UIFlowHarness.git(["update-ref", "refs/remotes/origin/main", "HEAD"], at: folder)
            try UIFlowHarness.git(["-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-q",
                "--allow-empty", "-m", "squashed work"], at: folder)
            let pushed = try XCTUnwrap(GitDetect.head(at: folder))
            let remoteBranch = "refs/remotes/origin/" + harness.worktreeBranch
            try UIFlowHarness.git(["update-ref", remoteBranch, pushed], at: folder)
            try UIFlowHarness.git(["branch", "--set-upstream-to", "origin/" + harness.worktreeBranch], at: folder)
            try UIFlowHarness.git(["update-ref", "-d", remoteBranch], at: folder)
            let gh = harness.root + "/read-pr"
            try """
            #!/bin/sh
            if [ "$6" = open ]; then echo '[]'; else
                echo '[{"number":7,"state":"MERGED","headRefOid":"\(pushed)","headRepositoryOwner":{"login":"acme"},"headRepository":{"name":"widgets"},"url":"https://github.com/acme/widgets/pull/7"}]'
            fi
            """.write(toFile: gh, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gh)
            shell.worktreeCleanupTools = { .init(ghPath: gh) }
            shell.addWorkspace(title: "Cedar", cwd: folder)
            let task = try XCTUnwrap(shell.activeWorkspace)
            shell.addWorkspace(title: "Reading", cwd: harness.repo)
            task.lastActivityAt = Date().timeIntervalSince1970 - 2 * 86_400
            task.lastFinish = .merged(pullRequest: 7)
            shell.updateSidebar()
            var previews = 0
            harness.whileAlertIsUp = { alert in
                previews += 1
                let box = alert.accessoryView.flatMap { Self.view(in: $0, identifier: "nirux.finishedClose.\(task.id)") } as? NSButton
                XCTAssertEqual(box?.accessibilityHelp(), "Merged #7")
                XCTAssertEqual(box?.state, .on)
            }
            shell.closeFinishedTasks()
            harness.waitUntil("the saved merge was verified") { !shell.inspectingFinishedTasks }
            XCTAssertEqual(previews, 1)
        }
    }

    func testEachTaskIsRecheckedAfterThePreviousTaskCloses() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let folder = harness.worktree
            shell.isSidebarExpanded = true
            shell.sidebar.isExpanded = true
            var tasks: [WorkspaceState] = []
            for title in ["Maple", "Birch"] {
                shell.addWorkspace(title: title, cwd: folder)
                tasks.append(try XCTUnwrap(shell.activeWorkspace))
            }
            shell.addWorkspace(title: "Reading", cwd: harness.repo)
            for task in tasks {
                try merged(task, at: folder)
                task.lastActivityAt = Date().timeIntervalSince1970 - 2 * 86_400
            }
            shell.updateSidebar()
            var edited = false
            shell.sideEffects.appIsActive = {
                if tasks[0].isClosing, !edited {
                    edited = FileManager.default.createFile(atPath: folder + "/new-work", contents: Data())
                }
                return false
            }
            harness.alertResponses = [.alertSecondButtonReturn]
            shell.closeFinishedTasks()
            harness.waitUntil("all selected tasks have had their turn") { !shell.inspectingFinishedTasks }
            XCTAssertTrue(edited)
            XCTAssertTrue(tasks[0].isClosing)
            XCTAssertFalse(tasks[1].isClosing)
        }
    }

    func testMainCheckoutFoldedByALeadMissionIsRefused() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.isSidebarExpanded = true
            shell.sidebar.isExpanded = true
            let lead = try XCTUnwrap(shell.activeWorkspace)
            lead.isLead = true
            let mission = try XCTUnwrap(MissionStore.shared.create(MissionCreationRequest(
                id: UUID().uuidString, parentWorkspaceID: lead.id, parentAgentUUID: try XCTUnwrap(lead.columns.first?.agentUUID),
                childWorkspaceID: UUID().uuidString, childAgentUUID: UUID().uuidString, childAgentKind: "claude",
                branch: "main", reportsToLead: true
            ), enabled: true))
            shell.addWorkspace(title: "Cedar", cwd: harness.repo, workspaceID: mission.childWorkspaceID, missionID: mission.id)
            let checkout = try XCTUnwrap(shell.activeWorkspace)
            shell.addWorkspace(title: "Reading", cwd: harness.worktree)
            try merged(checkout, at: harness.repo)
            checkout.lastActivityAt = Date().timeIntervalSince1970 - 2 * 86_400
            shell.updateSidebar()
            XCTAssertTrue(shell.sidebar.finishedIDs.contains(checkout.id))
            var previews = 0
            harness.whileAlertIsUp = { alert in
                previews += 1
                let box = alert.accessoryView.flatMap { Self.view(in: $0, identifier: "nirux.finishedClose.\(checkout.id)") } as? NSButton
                XCTAssertEqual(box?.accessibilityHelp()?.contains("isn't a task"), true)
                XCTAssertEqual(box?.isEnabled, false)
            }
            shell.closeFinishedTasks()
            harness.waitUntil("the checkout was inspected") { !shell.inspectingFinishedTasks }
            XCTAssertEqual(previews, 1)
        }
    }

    func testClosingAMergedChildEndsTheFollowedMission() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.isSidebarExpanded = true
            shell.sidebar.isExpanded = true
            let parent = try XCTUnwrap(shell.activeWorkspace)
            let mission = try XCTUnwrap(MissionStore.shared.create(MissionCreationRequest(
                id: UUID().uuidString, parentWorkspaceID: parent.id, parentAgentUUID: try XCTUnwrap(parent.columns.first?.agentUUID),
                childWorkspaceID: UUID().uuidString, childAgentUUID: UUID().uuidString, childAgentKind: "claude",
                branch: harness.worktreeBranch, reportsToTask: true
            ), enabled: true))
            shell.addWorkspace(title: "Spruce", cwd: harness.worktree, workspaceID: mission.childWorkspaceID,
                missionID: mission.id, parentWorkspaceID: parent.id, reportsToTask: true)
            let child = try XCTUnwrap(shell.activeWorkspace)
            shell.addWorkspace(title: "Reading", cwd: harness.repo)
            // The parent's own group would keep its sub-task in Tasks.
            child.parentWorkspaceID = nil
            try merged(child, at: harness.worktree)
            child.lastActivityAt = Date().timeIntervalSince1970 - 2 * 86_400
            shell.updateSidebar()
            XCTAssertTrue(shell.sidebar.finishedIDs.contains(child.id))
            harness.alertResponses = [.alertSecondButtonReturn]
            shell.closeFinishedTasks()
            harness.waitUntil("the batch finished closing the child") { !shell.inspectingFinishedTasks }
            XCTAssertTrue(child.isClosing)
            XCTAssertEqual(MissionStore.shared.missions.first { $0.id == mission.id }?.status, .completed)
        }
    }

    func testPaletteAndWorkspacesMenuOpenTheFinishedPreview() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.addWorkspace(title: "Cedar", cwd: harness.worktree)
            let task = try XCTUnwrap(shell.activeWorkspace)
            shell.addWorkspace(title: "Juniper", cwd: harness.repo)
            try merged(task, at: harness.worktree)
            task.lastActivityAt = Date().timeIntervalSince1970 - 2 * 86_400
            shell.updateSidebar()
            harness.runPaletteCommand("Close Finished Tasks…")
            harness.waitUntil("the palette opened the preview") { harness.alerts == ["Close finished tasks?"] }
            let app = NiruxApp()
            app.shell = shell
            let menu = try XCTUnwrap(app.workspacesMenuItem().submenu)
            let item = try XCTUnwrap(menu.item(withTitle: "Close Finished Tasks…"))
            item.target = app
            menu.performActionForItem(at: menu.index(of: item))
            harness.waitUntil("the menu reopened the preview") { harness.alerts == Array(repeating: "Close finished tasks?", count: 2) }
            XCTAssertFalse(task.isClosing)
        }
    }

    func testSpaceOnTheFocusedCloseButtonReachesThePreview() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.isSidebarExpanded = true
            shell.sidebar.isExpanded = true
            shell.addWorkspace(title: "Cedar", cwd: harness.worktree)
            let task = try XCTUnwrap(shell.activeWorkspace)
            shell.addWorkspace(title: "Juniper", cwd: harness.repo)
            try merged(task, at: harness.worktree)
            task.lastActivityAt = Date().timeIntervalSince1970 - 2 * 86_400
            shell.updateSidebar()
            let button = try XCTUnwrap(shell.sidebar.finishedCloseButton)
            let window = harness.window
            let app = NiruxApp()
            app.shell = shell
            app.mainWindow = window
            let tab = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48))
            let terminal = try XCTUnwrap(shell.activeWorkspace?.columns.first?.terminalView)
            XCTAssertTrue(window.makeFirstResponder(terminal))
            XCTAssertNil(app.routeMainWindowKey(tab), "Tab reaches the terminal for shell completion")
            let previous = NSButton(title: "Previous", target: nil, action: nil)
            shell.sidebar.addSubview(previous)
            XCTAssertTrue(window.makeFirstResponder(previous))
            XCTAssertTrue(app.routeMainWindowKey(tab) === tab, "AppKit traverses the sidebar controls")
            XCTAssertTrue(window.makeFirstResponder(button))
            XCTAssertTrue(window.firstResponder === button)
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
            XCTAssertNil(app.routeMainWindowKey(event))
            harness.waitUntil("the keyboard opened the preview") { harness.alerts.last == "Close finished tasks?" }
        }
    }

    func testChangedTaskNoticeSnapsWithEitherMotionSetting() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            for (animate, reduce) in [(true, false), (false, false), (true, true)] {
                shell.animatesInterface = animate
                shell.sideEffects.reducesMotion = { reduce }
                shell.presentToast("Changed", tone: .info)
                let toast = try XCTUnwrap(shell.toast)
                XCTAssertEqual(toast.layer?.animation(forKey: "toast") != nil, animate && !reduce)
                XCTAssertEqual(toast.alphaValue, 1)
                shell.dismissToast()
                XCTAssertEqual(toast.layer?.animation(forKey: "toast") != nil, animate && !reduce)
                XCTAssertEqual(toast.alphaValue, 0)
            }
        }
    }

    private static func view(in root: NSView, identifier: String) -> NSView? {
        root.identifier?.rawValue == identifier ? root : root.subviews.lazy.compactMap { view(in: $0, identifier: identifier) }.first
    }
}
