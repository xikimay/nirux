import AppKit
import XCTest
@testable import Nirux

@MainActor
final class FinishedCloseFlowTests: XCTestCase {
    private func setPullRequest(_ harness: UIFlowHarness, folder: String, number: Int, state: String, head: String) throws -> PRInfo {
        let branch = try XCTUnwrap(GitDetect.context(at: folder)?.branch)
        _ = try harness.stubCleanupTools()
        try UIFlowHarness.git(["config", "remote.acme.url", "https://github.com/acme/widgets.git"], at: folder)
        try UIFlowHarness.git(["config", "branch.\(branch).pushRemote", "acme"], at: folder)
        let record: [String: Any] = [
            "number": number, "state": state, "headRefOid": head, "url": "https://github.com/acme/widgets/pull/\(number)",
            "headRepositoryOwner": ["login": "acme"], "headRepository": ["name": "widgets"]
        ]
        let file = harness.root + "/prs/" + branch.replacingOccurrences(of: "/", with: "-") + ".json"
        try JSONSerialization.data(withJSONObject: [record]).write(to: URL(fileURLWithPath: file))
        return try XCTUnwrap(PRDetect.pullRequestInfo(from: record))
    }

    func merged(_ task: WorkspaceState, at folder: String, in harness: UIFlowHarness) throws {
        let head = try XCTUnwrap(GitDetect.head(at: folder))
        let pr = try setPullRequest(harness, folder: folder, number: 7, state: "MERGED", head: head)
        task.updateGitContext(try XCTUnwrap(GitDetect.context(at: folder)))
        task.prInfo = pr
        task.lastFinish = .merged(pullRequest: 7)
    }

    func waitForQuietFinished(_ tasks: [WorkspaceState], in harness: UIFlowHarness) {
        for pty in tasks.flatMap({ $0.openColumns.compactMap(\.pty) }) {
            guard harness.waitUntil("the task shell starts", { pty.shellPID != nil }) else { return }
            let marker = harness.root + "/prompt-" + UUID().uuidString
            pty.sendRaw("printf ready > " + marker.shellQuoted + "\r")
            guard harness.waitUntil("the shell executed a command after startup", {
                (try? String(contentsOfFile: marker, encoding: .utf8)) == "ready"
            }) else { return }
        }
        harness.waitUntil("the finished tasks have settled shell prompts", timeout: .gitWork) {
            let snapshot = ProcessSnapshot()
            guard tasks.allSatisfy({ task in
                task.openColumns.compactMap(\.pty).allSatisfy { pty in
                    guard let pid = pty.shellPID, snapshot.foregroundInstance(shellPID: pid)?.pid == pid else { return false }
                    return snapshot.firstDescendantName(of: pid, where: { _ in true }) == nil
                }
            }) else { return false }
            harness.shell.updateSidebar(snapshot: snapshot)
            return Set(tasks.map(\.id)).isSubset(of: harness.shell.sidebar.finishedTaskIDsForClose)
        }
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
                try merged(task, at: harness.worktree, in: harness)
                finished.append(task)
            }
            let (done, kept) = (finished[0], finished[1])
            shell.addWorkspace(title: "next", cwd: harness.repo)
            for task in finished { task.lastActivityAt = old }
            waitForQuietFinished(finished, in: harness)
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
            XCTAssertNil(shell.finishedCloseUndo)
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
            task.prInfo = try setPullRequest(harness, folder: folder, number: 12, state: "CLOSED", head: pushed)
            task.lastActivityAt = Date().timeIntervalSince1970 - 2 * 86_400
            task.lastFinish = .closedUnmerged(pullRequest: 12)
            waitForQuietFinished([task], in: harness)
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
            try merged(task, at: harness.worktree, in: harness)
            waitForQuietFinished([task], in: harness)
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

    func testEachRowNamesWhatGoesAndClosesAnywayOnceChecked() throws {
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
                title: journal.title, agent: .claude, line: .init(key: UUID()))
            shell.addWorkspace(title: "Maple", cwd: folder)
            let awaited = try XCTUnwrap(shell.activeWorkspace)
            shell.addWorkspace(title: "Spruce", cwd: folder)
            let holder = try XCTUnwrap(shell.activeWorkspace)
            holder.mergeWaits = [MergeWait(id: UUID().uuidString, awaited: .init(workspaceID: awaited.id, title: awaited.title),
                action: .tell(message: "Review the result"), createdAt: Date().timeIntervalSince1970)]
            shell.addWorkspace(title: "Fir", cwd: folder)
            let onScreen = try XCTUnwrap(shell.activeWorkspace)
            let tasks = [unsaved, paused, browser, journal, awaited, holder, onScreen]
            for task in tasks {
                try merged(task, at: harness.worktree, in: harness)
                task.lastActivityAt = Date().timeIntervalSince1970 - 2 * 86_400
            }
            shell.updateSidebar()
            shell.sidebar.toggleFinished()
            XCTAssertEqual(shell.sidebar.finishedIDs, Set(tasks.map(\.id)).subtracting([holder.id]))
            let losses = [(unsaved, "unsaved editor changes"), (paused, "Undo can’t reopen its Codex conversation"),
                (browser, "its private browser session is erased"), (journal, "its thread on Nirux Cloud ends"),
                (awaited, "“Spruce” waits for its merge"), (onScreen, "on screen")]
            var changesUnderQuestion = false
            harness.whileAlertIsUp = { alert in
                guard let rows = alert.accessoryView else {
                    if changesUnderQuestion { unsaved.columns.first?.isClosing = true }
                    return
                }
                for (task, loss) in losses where !task.isClosing {
                    let box = Self.view(in: rows, identifier: "nirux.finishedClose.\(task.id)") as? NSButton
                    XCTAssertEqual(box?.isEnabled, true)
                    XCTAssertEqual(box?.state, .off)
                    XCTAssertEqual(box?.accessibilityHelp()?.contains(loss), true, box?.accessibilityHelp() ?? task.title)
                    box?.performClick(nil)
                }
            }
            // Cancel, at the question about its edits, keeps that task alone.
            harness.alertResponses = [.alertSecondButtonReturn, .alertSecondButtonReturn]
            shell.closeFinishedTasks()
            harness.waitUntil("the checked tasks had their turn") { !shell.inspectingFinishedTasks }
            XCTAssertEqual(losses.map(\.0).filter { !$0.isClosing }.map(\.title), [unsaved.title])
            XCTAssertEqual(editor.unsavedPaths, [file])
            XCTAssertEqual(shell.toast?.message, "Tasks with unsaved editor changes stayed open.")
            let undone = try XCTUnwrap(shell.finishedCloseUndo?.tasks.first { $0.saved.id == journal.id })
            XCTAssertNil(undone.saved.cloudJournal, "Undo starts another thread, not the one it ended")

            unsaved.mustVerifyMissionFolder = true
            changesUnderQuestion = true
            harness.alertResponses = [.alertSecondButtonReturn, .alertThirdButtonReturn]
            shell.closeFinishedTasks()
            harness.waitUntil("it changed since its row") { !shell.inspectingFinishedTasks }
            XCTAssertFalse(unsaved.isClosing)
            XCTAssertEqual(shell.toast?.message, "Tasks that changed during the preview stayed open.")

            changesUnderQuestion = false
            unsaved.columns.first?.isClosing = false
            harness.alertResponses = [.alertSecondButtonReturn, .alertThirdButtonReturn]
            shell.closeFinishedTasks()
            harness.waitUntil("the edits were discarded") { !shell.inspectingFinishedTasks }
            XCTAssertTrue(unsaved.isClosing)
            shell.finishedCloseUndo?.banner.buttons.first?.performClick(nil)
            harness.waitUntil("Undo, its folder still not known to be its own") {
                shell.workspaces.first { $0.id == unsaved.id && $0 !== unsaved }?.mustVerifyMissionFolder == true
            }
        }
    }

    func testATypedShellCommandLeavesItsTaskCheckedUnlikeAJobOrAWebPage() throws {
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
            draft.sendRaw("\u{1B}")
            harness.waitUntil("the pending shell command") { draft.hasPromptDraft }
            job.sendRaw("sleep 60 >/dev/null 2>&1 &\r")
            harness.waitUntil("the background job with its shell back in front") {
                let snapshot = ProcessSnapshot()
                return job.shellPID.flatMap { snapshot.firstDescendantName(of: $0, where: { $0 == "sleep" }) } != nil
                    && job.foregroundProcessName(snapshot: snapshot).map(Shell.isShell) == true
            }
            for task in tasks {
                try merged(task, at: folder, in: harness)
                task.lastActivityAt = Date().timeIntervalSince1970 - 2 * 86_400
            }
            shell.updateSidebar()
            var previews = 0
            harness.whileAlertIsUp = { alert in
                previews += 1
                for (task, (state, words)) in zip(tasks, [
                    (NSControl.StateValue.on, "Merged #7 · Any command typed in its terminal and not run goes with it."), (.off, "Merged #7 · sleep stops"), (.off, "Merged #7 · anything typed in its web page is lost")
                ]) {
                    let box = alert.accessoryView.flatMap { Self.view(in: $0, identifier: "nirux.finishedClose.\(task.id)") } as? NSButton
                    XCTAssertEqual(box?.state, state, task.title)
                    XCTAssertEqual(box?.accessibilityHelp(), words)
                }
            }
            harness.alertResponses = [.alertSecondButtonReturn]
            shell.closeFinishedTasks()
            harness.waitUntil("the checked task closed") { !shell.inspectingFinishedTasks }
            XCTAssertEqual(previews, 1)
            XCTAssertEqual(tasks.map(\.isClosing), [true, false, false])
        }
    }

    func testForeignAndUnverifiedPullRequestsStartUnchecked() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.isSidebarExpanded = true
            shell.sidebar.isExpanded = true
            shell.addWorkspace(title: "Foreign checkout", cwd: harness.worktree)
            let foreign = try XCTUnwrap(shell.activeWorkspace)
            shell.addWorkspace(title: "Relaunched", cwd: harness.worktree)
            let saved = try XCTUnwrap(shell.activeWorkspace)
            shell.addWorkspace(title: "Reading", cwd: harness.repo)
            try merged(foreign, at: harness.repo, in: harness)
            saved.lastFinish = .merged(pullRequest: 8)
            for task in [foreign, saved] { task.lastActivityAt = Date().timeIntervalSince1970 - 2 * 86_400 }
            waitForQuietFinished([foreign, saved], in: harness)
            var previews = 0
            harness.whileAlertIsUp = { alert in
                previews += 1
                for task in [foreign, saved] {
                    let box = alert.accessoryView.flatMap { Self.view(in: $0, identifier: "nirux.finishedClose.\(task.id)") } as? NSButton
                    XCTAssertEqual(box?.state, .off)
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
            waitForQuietFinished([task], in: harness)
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
                try merged(task, at: folder, in: harness)
                task.lastActivityAt = Date().timeIntervalSince1970 - 2 * 86_400
            }
            waitForQuietFinished(tasks, in: harness)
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
            XCTAssertEqual(shell.finishedCloseUndo?.banner.message, "1 task closed")
            XCTAssertEqual(shell.finishedCloseUndo?.tasks.compactMap(\.saved.id), [tasks[0].id])
        }
    }

    func testMainCheckoutFoldedByALeadMissionStartsUnchecked() throws {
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
            try merged(checkout, at: harness.repo, in: harness)
            checkout.lastActivityAt = Date().timeIntervalSince1970 - 2 * 86_400
            waitForQuietFinished([checkout], in: harness)
            XCTAssertTrue(shell.sidebar.finishedIDs.contains(checkout.id))
            var previews = 0
            harness.whileAlertIsUp = { alert in
                previews += 1
                let box = alert.accessoryView.flatMap { Self.view(in: $0, identifier: "nirux.finishedClose.\(checkout.id)") } as? NSButton
                XCTAssertEqual(box?.accessibilityHelp()?.contains("isn't a task"), true)
                XCTAssertEqual(box?.state, .off)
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
            try merged(child, at: harness.worktree, in: harness)
            child.lastActivityAt = Date().timeIntervalSince1970 - 2 * 86_400
            waitForQuietFinished([child], in: harness)
            var offered: [NSControl.StateValue?] = []
            harness.whileAlertIsUp = { alert in
                let box = alert.accessoryView.flatMap { Self.view(in: $0, identifier: "nirux.finishedClose.\(child.id)") } as? NSButton
                offered.append(box?.state)
            }
            let ledger = MissionStore.shared.fileURL
            let saved = try Data(contentsOf: ledger)
            try FileManager.default.removeItem(at: ledger)
            try FileManager.default.createDirectory(at: ledger, withIntermediateDirectories: false)
            defer { if rmdir(ledger.path) == 0 { try? saved.write(to: ledger) } }
            harness.alertResponses = [.alertSecondButtonReturn]
            shell.closeFinishedTasks()
            harness.waitUntil("the Mission write failed") { !shell.inspectingFinishedTasks }
            XCTAssertFalse(child.isClosing)
            XCTAssertEqual(shell.toast?.message, "Couldn’t save Mission completion. The affected tasks stayed open.")
            XCTAssertEqual(rmdir(ledger.path), 0)
            try saved.write(to: ledger)
            XCTAssertTrue(MissionStore.shared.load())
            waitForQuietFinished([child], in: harness)
            harness.alertResponses = [.alertSecondButtonReturn]
            shell.closeFinishedTasks()
            harness.waitUntil("the batch finished closing the child") { !shell.inspectingFinishedTasks }
            XCTAssertEqual(offered, [.on, .on])
            XCTAssertTrue(child.isClosing, shell.toast?.message ?? "No close result")
            XCTAssertEqual(MissionStore.shared.missions.first { $0.id == mission.id }?.status, .completed)
            let completed = try XCTUnwrap(MissionStore.shared.missions.first { $0.id == mission.id })
            let undo = try XCTUnwrap(shell.finishedCloseUndo?.banner.buttons.first)
            undo.performClick(nil)
            harness.waitUntil("the child reopened with its Mission") {
                shell.workspaces.contains { $0.id == child.id && $0 !== child && $0.missionID == mission.id }
            }
            XCTAssertEqual(MissionStore.shared.missions.first { $0.id == mission.id }, completed)
        }
    }

    /// A parent hears that a sub-task closed, and that a message it hadn't got
    /// is dropped; not when it closes too, last if it is on screen: that would
    /// wake it.
    func testAParentClosesAfterItsSubTaskInTheSameBatch() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.isSidebarExpanded = true
            shell.sidebar.isExpanded = true
            let old = Date().timeIntervalSince1970 - 2 * 86_400
            shell.addWorkspace(title: "Reading", cwd: harness.repo)
            shell.addWorkspace(title: "Cedar", cwd: harness.worktree)
            let parent = try XCTUnwrap(shell.activeWorkspace)
            let children = try ["Fir", "Spruce"].map { title -> WorkspaceState in
                let mission = try XCTUnwrap(MissionStore.shared.create(MissionCreationRequest(
                    id: UUID().uuidString, parentWorkspaceID: parent.id, parentAgentUUID: try XCTUnwrap(parent.columns.first?.agentUUID),
                    childWorkspaceID: UUID().uuidString, childAgentUUID: UUID().uuidString, childAgentKind: "claude",
                    branch: harness.worktreeBranch, reportsToTask: true
                ), enabled: true))
                guard case .accepted = MissionStore.shared.process(MissionEvent(
                    id: UUID().uuidString, missionID: mission.id, childWorkspaceID: mission.childWorkspaceID, childAgentUUID: mission.childAgentUUID,
                    parentWorkspaceID: parent.id, parentAgentUUID: mission.parentAgentUUID, kind: .instruction, message: "Go on.",
                    timestamp: Date().timeIntervalSince1970
                ), enabled: true) else { throw XCTSkip("the message wasn't recorded") }
                shell.addWorkspace(title: title, cwd: harness.worktree, workspaceID: mission.childWorkspaceID, missionID: mission.id, reportsToTask: true)
                return try XCTUnwrap(shell.activeWorkspace)
            }
            shell.focusWorkspace(id: parent.id)
            for task in [parent] + children {
                try merged(task, at: harness.worktree, in: harness)
                task.lastActivityAt = old
            }
            waitForQuietFinished(children, in: harness)
            shell.sidebar.toggleFinished()
            waitForQuietFinished([parent], in: harness)
            let batches = [
                [(children[0], "won’t reach it")], [(parent, "its sub-task “Spruce” stays open without it"), (children[1], "won’t reach it")]
            ]
            var batch = batches[0]
            harness.whileAlertIsUp = { alert in
                for (task, loss) in batch {
                    let box = alert.accessoryView.flatMap { Self.view(in: $0, identifier: "nirux.finishedClose.\(task.id)") } as? NSButton
                    XCTAssertEqual(box?.accessibilityHelp()?.contains(loss), true, box?.accessibilityHelp() ?? task.title)
                    box?.performClick(nil)
                }
            }
            for tasks in batches {
                batch = tasks
                harness.alertResponses = [.alertSecondButtonReturn]
                shell.closeFinishedTasks()
                harness.waitUntil("the batch") { !shell.inspectingFinishedTasks }
                XCTAssertTrue(tasks.allSatisfy(\.0.isClosing), shell.toast?.message ?? "no toast")
                XCTAssertEqual(parent.isClosing, tasks.count == 2)
                XCTAssertFalse(shell.pendingLeadNotices.contains { $0.text.contains("Spruce") })
                if tasks.count == 1 {
                    XCTAssertTrue(shell.pendingLeadNotices.contains {
                        $0.text.contains("Nirux closed your sub-task “Fir”: what was on its way between you is dropped, and no result")
                    })
                }
            }
        }
    }

    func testOnlyAJobLeavesAnIdleAgentsTaskUnchecked() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let folder = harness.worktree
            let actors = [AgentStandIn(), AgentStandIn(), AgentStandIn()]
            defer { actors.forEach { $0.remove() } }
            var stoppedJob: ProcessInstance?
            defer { if let stoppedJob, ProcessSnapshot().contains(stoppedJob) { kill(stoppedJob.pid, SIGKILL) } }
            let conversations = URL(fileURLWithPath: harness.home).appendingPathComponent(".claude/projects/cedar")
            try FileManager.default.createDirectory(at: conversations, withIntermediateDirectories: true)
            var tasks: [WorkspaceState] = []
            for (index, actor) in actors.enumerated() {
                shell.addWorkspace(title: ["Notes", "Editor", "Menu"][index], cwd: folder)
                let task = try XCTUnwrap(shell.activeWorkspace)
                let uuid = UUID().uuidString.lowercased()
                try Data().write(to: conversations.appendingPathComponent(uuid + ".jsonl"))
                let jobFile = harness.root + "/stopped-job"
                let background = index != 1 ? "" : "set +m; nohup /bin/sleep 120 </dev/null >/dev/null 2>&1 & echo $! > '\(jobFile)'; "
                task.addColumn(command: background + actor.command(), agentUUID: uuid, cwd: folder)
                let column = try XCTUnwrap(task.columns.last)
                let pty = try XCTUnwrap(column.pty)
                harness.waitUntil("Claude owns the foreground") { pty.runningAgent(snapshot: ProcessSnapshot()) == .claude }
                let snapshot = ProcessSnapshot()
                let process = try XCTUnwrap(pty.foregroundProcess(snapshot: snapshot))
                for name in [AgentHookEvent.Name.sessionStart, .userPromptSubmit, .stop] {
                    let event = AgentHookEvent(kind: .claude, name: name, agentUUID: uuid, sessionID: uuid,
                        emitterProcess: process.instance, timestamp: Date().timeIntervalSince1970)
                    _ = column.admitClaudeHook(event, foregroundProcess: process, snapshot: snapshot)
                    _ = pty.applyAgentHook(event, isUserFocused: false)
                }
                XCTAssertEqual(shell.persistedColumn(column, in: task, snapshot: snapshot).claudeSessionID, uuid)
                if index == 0 { pty.sendRaw("unsent notes") }
                else if index == 2 { pty.sendRaw(Data([0x7f])) }
                else {
                    let pid = try XCTUnwrap(Int32(try String(contentsOfFile: jobFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
                    stoppedJob = pty.shellPID.flatMap { ProcessSnapshot().tree(of: $0).first { $0.process.pid == pid }?.process }
                    let stopped = try XCTUnwrap(stoppedJob)
                    XCTAssertEqual(getpgid(stopped.pid), getpgid(process.instance.pid))
                    XCTAssertEqual(kill(stopped.pid, SIGSTOP), 0)
                    harness.waitUntil("the second process is stopped") {
                        var info = proc_bsdinfo()
                        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout.size(ofValue: info))) > 0
                            && info.pbi_status == SSTOP
                    }
                }
                try merged(task, at: folder, in: harness)
                tasks.append(task)
            }
            shell.addWorkspace(title: "Reading", cwd: harness.repo)
            for task in tasks { task.lastActivityAt = Date().timeIntervalSince1970 - 2 * 86_400 }
            shell.updateSidebar()
            var previews = 0
            harness.whileAlertIsUp = { alert in
                previews += 1
                for (task, (state, words)) in zip(tasks, [
                    (NSControl.StateValue.on, "Nirux can’t read Claude’s prompt"), (.off, " stops"), (.on, "ends Claude")
                ]) {
                    let box = alert.accessoryView.flatMap { Self.view(in: $0, identifier: "nirux.finishedClose.\(task.id)") } as? NSButton
                    XCTAssertEqual(box?.state, state, box?.accessibilityHelp() ?? task.title)
                    XCTAssertEqual(box?.accessibilityHelp()?.contains(words), true, box?.accessibilityHelp() ?? task.title)
                    XCTAssertEqual(box?.accessibilityHelp()?.contains("prompt"), task === tasks[0], "Backspace left no text")
                }
            }
            harness.alertResponses = [.alertSecondButtonReturn]
            shell.closeFinishedTasks()
            harness.waitUntil("the checked agents closed") { !shell.inspectingFinishedTasks }
            XCTAssertEqual(previews, 1)
            XCTAssertEqual(tasks.map(\.isClosing), [true, false, true])
        }
    }

    func testDirtyResultSentCheckoutShowsTheFreshFinishAndClosesWithoutGitHubOnceChecked() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let folder = harness.worktree
            shell.addWorkspace(title: "Cedar", cwd: folder)
            let task = try XCTUnwrap(shell.activeWorkspace)
            shell.addWorkspace(title: "Reading", cwd: harness.repo)
            let head = try XCTUnwrap(GitDetect.head(at: folder))
            let old = Date().timeIntervalSince1970 - 2 * 86_400
            task.lastActivityAt = old
            task.lastFinish = .resultSent(at: old)
            try "draft".write(toFile: folder + "/draft.txt", atomically: true, encoding: .utf8)
            _ = try setPullRequest(harness, folder: folder, number: 7, state: "MERGED", head: head)
            waitForQuietFinished([task], in: harness)
            let gh = harness.root + "/gh"
            var visits = 0
            harness.whileAlertIsUp = { alert in
                visits += 1
                let box = alert.accessoryView.flatMap { Self.view(in: $0, identifier: "nirux.finishedClose.\(task.id)") } as? NSButton
                XCTAssertEqual(box?.accessibilityHelp(), [
                    "Merged #7 · changes not committed", "Closed unmerged #7 · changes not committed", "Couldn’t check GitHub. Try again."
                ][visits - 1])
                XCTAssertEqual(box?.state, .off)
                if visits == 3 { box?.performClick(nil) }
                if visits == 2 {
                    box?.performClick(nil)
                    do { try "#!/bin/sh\nexit 1\n".write(toFile: gh, atomically: false, encoding: .utf8) }
                    catch { XCTFail(String(describing: error)) }
                }
            }
            shell.closeFinishedTasks()
            harness.waitUntil("the merged PR was read") { !shell.inspectingFinishedTasks }
            _ = try setPullRequest(harness, folder: folder, number: 7, state: "CLOSED", head: head)
            harness.alertResponses = [.alertSecondButtonReturn]
            shell.closeFinishedTasks()
            harness.waitUntil("GitHub verification finished") { !shell.inspectingFinishedTasks }
            XCTAssertEqual(visits, 2)
            XCTAssertFalse(task.isClosing)
            XCTAssertEqual(shell.toast?.message, "Couldn’t check GitHub. Try again.")

            harness.alertResponses = [.alertSecondButtonReturn]
            shell.closeFinishedTasks()
            harness.waitUntil("closed all the same") { !shell.inspectingFinishedTasks }
            XCTAssertTrue(task.isClosing)
            shell.finishedCloseUndo?.banner.buttons.first?.performClick(nil)
            harness.waitUntil("Undo, on the same branch") { shell.workspaces.contains { $0.id == task.id && $0 !== task } }
        }
    }

    func testCommitDuringChangedFileScanInvalidatesTheRead() throws {
        try UIFlowHarness.run { harness in
            let folder = harness.worktree
            let before = try XCTUnwrap(GitDetect.context(at: folder))
            let files = GitDetect.changedFilesAtHead(in: before, startFolder: folder) { context, path in
                let files = GitDetect.changedFiles(in: context, startFolder: path)
                do { try UIFlowHarness.git(["-c", "user.name=Test", "-c", "user.email=test@example.com",
                    "commit", "-q", "--allow-empty", "-m", "late"], at: path) }
                catch { XCTFail(String(describing: error)) }
                return files
            }
            XCTAssertNil(files)
            XCTAssertNotEqual(GitDetect.head(at: folder), before.identity.head)
        }
    }

    func testFreshPullRequestAndHeadAreReadAtConfirmation() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let folder = harness.worktree
            shell.addWorkspace(title: "Cedar", cwd: folder)
            let task = try XCTUnwrap(shell.activeWorkspace)
            shell.addWorkspace(title: "Reading", cwd: harness.repo)
            try merged(task, at: folder, in: harness)
            task.lastActivityAt = Date().timeIntervalSince1970 - 2 * 86_400
            waitForQuietFinished([task], in: harness)
            let head = try XCTUnwrap(GitDetect.head(at: folder))
            let gh = harness.root + "/gh"
            let original = try String(contentsOfFile: gh, encoding: .utf8)
            let marker = harness.root + "/changed"
            var previews = 0
            defer { harness.whileAlertIsUp = nil }
            harness.whileAlertIsUp = { _ in
                previews += 1
                do {
                    if previews == 1 {
                        _ = try self.setPullRequest(harness, folder: folder, number: 7, state: "OPEN", head: head)
                    } else {
                        let mutate = """
                        if [ ! -f '\(marker)' ]; then
                            git -c user.name=Test -c user.email=test@example.com commit -q --allow-empty -m late && touch '\(marker)'
                        fi
                        """
                        try original.replacingOccurrences(of: "#!/bin/sh", with: "#!/bin/sh\n" + mutate)
                            .write(toFile: gh, atomically: false, encoding: .utf8)
                    }
                } catch { XCTFail(String(describing: error)) }
            }
            for n in 1...2 {
                _ = try setPullRequest(harness, folder: folder, number: 7, state: "MERGED", head: head)
                harness.alertResponses = [.alertSecondButtonReturn]
                shell.closeFinishedTasks()
                harness.waitUntil("the confirm finished reading the checkout") { !shell.inspectingFinishedTasks }
                XCTAssertEqual(previews, n)
                XCTAssertFalse(task.isClosing)
                XCTAssertEqual(shell.toast?.message, "Tasks that changed during the preview stayed open.")
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: marker))
            XCTAssertNotEqual(GitDetect.head(at: folder), head)
        }
    }

    func testPersistedTaskKeepsItsOwnCheckoutAfterTheShellChangesDirectory() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.addWorkspace(title: "Spruce", cwd: harness.worktree)
            let task = try XCTUnwrap(shell.activeWorkspace)
            let pty = try XCTUnwrap(task.columns.first?.pty)
            harness.waitUntil("the task shell starts") { pty.shellPID != nil }
            pty.sendRaw("cd " + harness.repo.shellQuoted + "\r")
            harness.waitUntil("the shell entered the other checkout") {
                pty.childCwd.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } ==
                    URL(fileURLWithPath: harness.repo).resolvingSymlinksInPath().path
            }
            let saved = try XCTUnwrap(shell.persistedState().workspaces.first { $0.id == task.id })
            XCTAssertEqual(saved.cwd, harness.worktree)
            let terminalFolder = try XCTUnwrap(pty.childCwd)
            XCTAssertEqual(saved.columns.first?.cwd, terminalFolder)
            XCTAssertTrue(Persistence.save(shell.persistedState()))
            shell.restoreState()
            let restored = try XCTUnwrap(shell.workspaces.first { $0.id == task.id })
            XCTAssertFalse(restored === task)
            let terminal = try XCTUnwrap(restored.columns.first?.pty)
            harness.waitUntil("the relaunched terminal is in its own directory") {
                terminal.childCwd == terminalFolder
            }
        }
    }

    func testOlderMissionKeepsTheVisitedWorktreeWhenClosedFromItsMenuOrByTheLead() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.createSpace(NewSpacePanel.Draft(name: "Fir", colorHex: WorkspaceProfile.palette[1].hex, anchors: []))
            let recorded = harness.root + "/repo.feat-recorded"
            _ = try harness.stubCleanupTools()
            try UIFlowHarness.git(["remote", "add", "acme", "https://github.com/acme/widgets.git"], at: harness.repo)
            try harness.mergedWorktree("feat/recorded", in: recorded, number: 8)
            shell.addWorkspace(title: "Parent", cwd: harness.repo)
            let parent = try XCTUnwrap(shell.activeWorkspace)
            let child = UUID().uuidString
            let mission = try XCTUnwrap(MissionStore.shared.create(MissionCreationRequest(
                id: UUID().uuidString, parentWorkspaceID: parent.id, parentAgentUUID: UUID().uuidString,
                childWorkspaceID: child, childAgentUUID: UUID().uuidString, childAgentKind: "claude",
                branch: harness.worktreeBranch, reportsToTask: true
            ), enabled: true))
            let done = MissionEvent(id: UUID().uuidString, missionID: mission.id, childWorkspaceID: child,
                childAgentUUID: mission.childAgentUUID, kind: .completed, message: "Ready", timestamp: Date().timeIntervalSince1970)
            guard case .accepted = MissionStore.shared.process(done, enabled: true) else { return XCTFail("the child reports completion") }
            shell.addWorkspace(title: "Child", cwd: recorded, workspaceID: child, missionID: mission.id, reportsToTask: true)
            let original = try XCTUnwrap(shell.activeWorkspace)
            original.parentWorkspaceID = nil
            try merged(original, at: harness.worktree, in: harness)
            original.lastActivityAt = Date().timeIntervalSince1970 - 2 * 86_400
            shell.addWorkspace(title: "Reading", cwd: harness.repo)
            var state = shell.persistedState()
            XCTAssertEqual(state.workspaceCwdsAreTaskFolders, true)
            state.workspaceCwdsAreTaskFolders = nil
            var saved = try XCTUnwrap(state.workspaces.first { $0.id == child })
            saved.taskFolder = harness.home
            XCTAssertEqual(NiruxShellView.restoredTaskFolder(saved, in: state).cwd, harness.home)
            XCTAssertTrue(Persistence.save(state))
            @MainActor func leaveVisitedFolder(_ task: WorkspaceState) throws {
                let pty = try XCTUnwrap(task.columns.first?.pty)
                harness.waitUntil("the task's terminal is running") { pty.shellPID != nil }
                pty.sendRaw("cd " + harness.repo.shellQuoted + "\r")
                harness.waitUntil("the visited folder is free for cleanup") { pty.childCwd?.comparablePath == harness.repo.comparablePath }
            }
            try leaveVisitedFolder(original)
            shell.restoreState()
            let gh = harness.root + "/gh"
            let lookedUp = harness.root + "/looked-up"
            let script = try String(contentsOfFile: gh, encoding: .utf8)
            try script.replacingOccurrences(of: "#!/bin/sh", with: "#!/bin/sh\ntouch " + lookedUp.shellQuoted)
                .write(toFile: gh, atomically: false, encoding: .utf8)
            @MainActor func inspect() throws -> WorkspaceState {
                let task = try XCTUnwrap(shell.workspaces.first { $0.id == child })
                XCTAssertEqual(task.cwd, recorded)
                XCTAssertTrue(task.mustVerifyMissionFolder)
                waitForQuietFinished([task], in: harness)
                let trace = harness.root + "/git-trace"
                let previousTrace = ProcessInfo.processInfo.environment["GIT_TRACE"]
                setenv("GIT_TRACE", trace, 1)
                defer {
                    if let previousTrace { setenv("GIT_TRACE", previousTrace, 1) } else { unsetenv("GIT_TRACE") }
                }
                _ = GitWorktree.list(repoRoot: harness.repo)
                XCTAssertTrue(try String(contentsOfFile: trace, encoding: .utf8).contains("git worktree list"))
                try Data().write(to: URL(fileURLWithPath: trace))
                var visited = false
                harness.whileAlertIsUp = { alert in
                    let box = alert.accessoryView.flatMap { Self.view(in: $0, identifier: "nirux.finishedClose.\(child)") } as? NSButton
                    visited = true
                    XCTAssertEqual(box?.state, .off)
                    XCTAssertEqual(box?.accessibilityHelp(), "saved before Nirux kept task folders")
                }
                shell.closeFinishedTasks()
                harness.waitUntil("the preview closed") { !shell.inspectingFinishedTasks }
                harness.whileAlertIsUp = nil
                XCTAssertTrue(visited)
                XCTAssertFalse(try String(contentsOfFile: trace, encoding: .utf8).contains("git worktree list"))
                XCTAssertFalse(FileManager.default.fileExists(atPath: lookedUp))
                XCTAssertFalse(task.isClosing)
                XCTAssertEqual(task.cwd, recorded)
                return task
            }
            let task = try inspect()
            let stillUnverified = shell.persistedState()
            XCTAssertEqual(stillUnverified.workspaces.first { $0.id == child }?.mustVerifyMissionFolder, true)
            let index = try XCTUnwrap(shell.workspaces.firstIndex { $0 === task })
            XCTAssertNil(shell.worktreeCleanupOffer(workspaceIndex: index))
            try leaveVisitedFolder(task)
            shell.handleWorkspaceSidebarAction(.close, workspaceIndex: index)
            harness.waitUntil("the menu closed the old Mission") { !shell.workspaces.contains { $0.id == child } }
            XCTAssertEqual(shell.toast?.message, WorkspaceState.legacyMissionCloseNotice)
            XCTAssertTrue(FileManager.default.fileExists(atPath: recorded))
            XCTAssertEqual(GitDetect.context(at: recorded)?.branch, "feat/recorded")

            XCTAssertTrue(Persistence.save(stillUnverified))
            shell.restoreState()
            let restored = try inspect()
            try leaveVisitedFolder(restored)
            XCTAssertEqual(NiruxShellView.processNames(workingIn: recorded.realPath ?? recorded), [])
            var answer: String?
            let call = Date().timeIntervalSince1970
            shell.leadCloseTask(["task": restored.leadTaskReference], in: shell.workspaceStore.activeProfile, calledAt: call) { text, isError in
                XCTAssertFalse(isError, text)
                answer = text
            }
            harness.waitUntil("the Lead closed the old Mission") { answer != nil && !shell.workspaces.contains { $0.id == child } }
            XCTAssertEqual(answer, "Closed “Child”. " + WorkspaceState.legacyMissionCloseNotice)
            XCTAssertTrue(FileManager.default.fileExists(atPath: recorded))
            XCTAssertEqual(try UIFlowHarness.git(["branch", "--list", "feat/recorded"], at: harness.repo)
                .trimmingCharacters(in: .whitespacesAndNewlines), "+ feat/recorded")
        }
    }

    func testPaletteAndWorkspacesMenuOpenTheFinishedPreview() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.addWorkspace(title: "Cedar", cwd: harness.worktree)
            let task = try XCTUnwrap(shell.activeWorkspace)
            shell.addWorkspace(title: "Juniper", cwd: harness.repo)
            try merged(task, at: harness.worktree, in: harness)
            task.lastActivityAt = Date().timeIntervalSince1970 - 2 * 86_400
            waitForQuietFinished([task], in: harness)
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
            try merged(task, at: harness.worktree, in: harness)
            task.lastActivityAt = Date().timeIntervalSince1970 - 2 * 86_400
            waitForQuietFinished([task], in: harness)
            let window = harness.window
            let app = NiruxApp()
            app.shell = shell
            app.mainWindow = window
            let tab = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48))
            let received = harness.root + "/tab-byte"
            let ready = harness.root + "/tab-ready"
            let workspace = try XCTUnwrap(shell.activeWorkspace)
            workspace.addColumn(command: "set +m; stty raw; touch '\(ready)'; exec dd bs=1 count=1 of='\(received)' 2>/dev/null",
                                cwd: workspace.cwd)
            let terminal = try XCTUnwrap(workspace.columns[workspace.focusedIndex].terminalView)
            XCTAssertTrue(window.makeFirstResponder(terminal))
            harness.waitUntil("the terminal is reading one byte") { FileManager.default.fileExists(atPath: ready) }
            XCTAssertNil(app.routeMainWindowKey(tab))
            harness.waitUntil("Tab reached the terminal") { (try? Data(contentsOf: URL(fileURLWithPath: received))) == Data([9]) }
            let toggle = try XCTUnwrap(shell.sidebar.contentDocumentView.subviews.compactMap { $0 as? SidebarSectionToggleView }
                .first { $0.accessibilityLabel()?.hasPrefix(SidebarView.finishedTitle) == true })
            XCTAssertTrue(window.makeFirstResponder(toggle))
            try harness.withApp { harness.press("\t", keyCode: 48, []) }
            XCTAssertTrue(window.firstResponder === shell.sidebar.finishedCloseButton, "Tab from the Finished row reaches Close")
            shell.sidebar.rebuildContent()
            XCTAssertTrue(window.firstResponder === shell.sidebar.finishedCloseButton)
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
            XCTAssertNil(app.routeMainWindowKey(event))
            harness.waitUntil("the keyboard opened the preview") { harness.alerts.last == "Close finished tasks?" }
        }
    }

    func testRightClickedTerminalKeepsTheNewTerminalShortcutAndTheCanaryReportsFocus() throws {
        try UIFlowHarness.run { harness in
            try harness.withApp {
                let app = try XCTUnwrap(NSApp.delegate as? NiruxApp)
                let workspace = try XCTUnwrap(harness.shell.activeWorkspace)
                harness.shell.addColumn()
                let second = try XCTUnwrap(workspace.columns.last?.terminalView)
                harness.shell.focusColumnByIndex(0)
                let click = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: second.convert(.zero, to: nil),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: harness.window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                second.rightMouseDown(with: click)
                XCTAssertTrue(harness.window.firstResponder === second)
                XCTAssertEqual(workspace.focusedIndex, 0)
                let before = workspace.columns.count
                let shortcut = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: harness.window.windowNumber,
                    context: nil, characters: "t", charactersIgnoringModifiers: "t", isARepeat: false, keyCode: 17))
                XCTAssertNil(app.routeMainWindowKey(shortcut))
                XCTAssertEqual(workspace.columns.count, before + 1)

                harness.window.makeFirstResponder(nil)
                let request = LeadChannel.Request(id: UUID().uuidString, tool: "text", arguments: #"{"text":"hello"}"#,
                    workspaceID: workspace.id, agentUUID: UUID().uuidString, createdAt: Date().timeIntervalSince1970)
                var refused: Bool?
                app.performCanaryRequest(request) { text, isError in
                    XCTAssertEqual(text, "Not sent: nothing in the main window has the keyboard.")
                    refused = isError
                }
                XCTAssertEqual(refused, true)
            }
        }
    }

    func testReturnOnTheFinishedDisclosureKeepsTheTerminalCommandUnsubmitted() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.isSidebarExpanded = true
            shell.sidebar.isExpanded = true
            shell.addWorkspace(title: "Cedar", cwd: harness.worktree)
            let task = try XCTUnwrap(shell.activeWorkspace)
            shell.addWorkspace(title: "Reading", cwd: harness.repo)
            try merged(task, at: harness.worktree, in: harness)
            task.lastActivityAt = Date().timeIntervalSince1970 - 2 * 86_400
            waitForQuietFinished([task], in: harness)
            let pty = try XCTUnwrap(shell.activeWorkspace?.columns.first?.pty)
            harness.waitUntil("the current task has a shell") { pty.shellPID != nil }
            let submitted = harness.root + "/submitted"
            pty.sendRaw("printf 'once:%s\\n' >> " + submitted.shellQuoted)
            harness.waitUntil("the terminal holds an unsubmitted command") { pty.hasPromptDraft }
            let row = try XCTUnwrap(shell.sidebar.finishedDisclosure)
            XCTAssertTrue(harness.window.makeFirstResponder(row))
            let unfolded = shell.sidebar.showsFinished
            try harness.withApp {
                harness.press("\r", keyCode: 36, [])
                XCTAssertNotEqual(shell.sidebar.showsFinished, unfolded)
                harness.waitUntil("the rebuilt disclosure takes focus") {
                    shell.sidebar.finishedDisclosure !== row && harness.window.firstResponder === shell.sidebar.finishedDisclosure
                }
                harness.press("\r", keyCode: 36, [], isARepeat: true)
                XCTAssertNotEqual(shell.sidebar.showsFinished, unfolded)
                harness.window.makeFirstResponder(nil)
                harness.press("\r", keyCode: 36, [], isARepeat: true)
                shell.focusActiveTerminal(in: harness.window)
                for character in " suffix" { harness.press(String(character), keyCode: 0, []) }
                harness.press("\r", keyCode: 36, [])
            }
            harness.waitUntil("the original command wrote its suffix exactly once") {
                (try? String(contentsOfFile: submitted, encoding: .utf8)) == "once:suffix\n"
            }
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
