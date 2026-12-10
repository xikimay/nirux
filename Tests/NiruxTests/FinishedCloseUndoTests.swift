import AppKit
import XCTest
@testable import Nirux

extension FinishedCloseFlowTests {
    private func finishedTask(_ title: String, in folder: String, harness: UIFlowHarness) throws -> WorkspaceState {
        harness.shell.addWorkspace(title: title, cwd: folder)
        let task = try XCTUnwrap(harness.shell.activeWorkspace)
        try merged(task, at: folder, in: harness)
        task.lastActivityAt = Date().timeIntervalSince1970 - 2 * 86_400
        return task
    }

    private func confirmFinished(in harness: UIFlowHarness) {
        harness.alertResponses = [.alertSecondButtonReturn]
        harness.shell.closeFinishedTasks()
        harness.waitUntil("the batch finished checking its tasks") { !harness.shell.inspectingFinishedTasks }
    }

    private func addIdleClaude(
        _ actor: AgentStandIn, uuid: String, conversation: String, to task: WorkspaceState, harness: UIFlowHarness
    ) throws -> (PtySession, ProcessInstance) {
        task.addColumn(command: actor.command(), agentUUID: uuid, cwd: task.cwd)
        let worker = try XCTUnwrap(task.columns.last)
        let pty = try XCTUnwrap(worker.pty)
        harness.waitUntil("the task's conversation is in the foreground") { pty.runningAgent(snapshot: ProcessSnapshot()) == .claude }
        let snapshot = ProcessSnapshot()
        let foreground = try XCTUnwrap(pty.foregroundProcess(snapshot: snapshot))
        for name in [AgentHookEvent.Name.sessionStart, .userPromptSubmit, .stop] {
            let event = AgentHookEvent(kind: .claude, name: name, agentUUID: uuid, sessionID: conversation,
                emitterProcess: foreground.instance, timestamp: Date().timeIntervalSince1970)
            _ = worker.admitClaudeHook(event, foregroundProcess: foreground, snapshot: snapshot)
            _ = pty.applyAgentHook(event, isUserFocused: false)
        }
        return (pty, foreground.instance)
    }

    func testOneUndoRestoresBothTasksInOrderWithTheirSessionsDirectoriesAndColumns() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let secondFolder = harness.root + "/fern"
            try UIFlowHarness.git(["worktree", "add", "-q", "-b", "feat/fern", secondFolder], at: harness.repo)
            try UIFlowHarness.git(["update-ref", "refs/remotes/origin/main", "HEAD"], at: harness.repo)
            let first = try finishedTask("Cedar", in: harness.worktree, harness: harness)
            shell.addWorkspace(title: "Reading", cwd: harness.repo)
            let middle = try XCTUnwrap(shell.activeWorkspace)
            let second = try finishedTask("Fern", in: secondFolder, harness: harness)
            let terminal = try XCTUnwrap(second.columns.first?.pty)
            let secondColumn = try XCTUnwrap(second.columns.first?.agentUUID)
            second.addEditorColumn(initialFile: secondFolder + "/README.md", workspaceCwd: secondFolder)
            let front = try XCTUnwrap(second.addFrontEditorColumn(workspaceCwd: secondFolder))
            front.editorColumn?.open(path: secondFolder + "/README.md", interactive: false)
            second.frontPill = "README.md"
            shell.addWorkspace(title: "Desk", cwd: harness.repo)
            let active = try XCTUnwrap(shell.activeWorkspace)
            waitForQuietFinished([first, second], in: harness)
            terminal.sendRaw("cd " + NiruxShellView.shellQuotedArgument(harness.repo) + "\r")
            harness.waitUntil("Fern's terminal entered another directory") { terminal.childCwd?.comparablePath == harness.repo.comparablePath }
            waitForQuietFinished([first, second], in: harness)

            let actor = AgentStandIn()
            defer { actor.remove() }
            let uuid = UUID().uuidString
            let conversation = UUID().uuidString.lowercased()
            let (pty, process) = try addIdleClaude(actor, uuid: uuid, conversation: conversation, to: first, harness: harness)
            first.lastActivityAt = Date().timeIntervalSince1970 - 2 * 86_400
            shell.updateSidebar()
            let order = shell.workspaces.map(\.id)
            let received = harness.root + "/resumed-arguments"
            let cli = harness.root + "/resume-cli"
            try ("#!/bin/sh\npwd -P > " + NiruxShellView.shellQuotedArgument(received)
                + "\nprintf '%s\\n' \"$@\" >> " + NiruxShellView.shellQuotedArgument(received))
                .write(toFile: cli, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli)
            var launches: [String?] = []
            shell.sideEffects.startRestoredAgent = { column, command in
                guard command.hasPrefix("command claude ") else { return XCTFail("expected the Claude resume command") }
                launches.append(column.agentUUID)
                column.startShell(command: NiruxShellView.shellQuotedArgument(cli) + String(command.dropFirst("command claude".count)))
            }
            confirmFinished(in: harness)
            let offer = try XCTUnwrap(shell.finishedCloseUndo)
            XCTAssertEqual(offer.banner.message, "2 tasks closed")
            XCTAssertEqual(offer.banner.buttons.map(\.title), ["Undo"])
            harness.waitUntil("the old shells and agent ended") { pty.hasExited && terminal.hasExited }
            XCTAssertNil(ProcessInstance.running(pid: process.pid))
            let focusedTerminal = try XCTUnwrap(active.columns.first?.terminalView)
            XCTAssertTrue(harness.window.makeFirstResponder(focusedTerminal))
            offer.banner.buttons.first?.performClick(nil)
            harness.waitUntil("one Undo restored both original tasks and resumed the conversation") {
                shell.workspaces.contains { $0.id == first.id && $0 !== first }
                    && shell.workspaces.contains { $0.id == second.id && $0 !== second } && !launches.isEmpty
            }
            XCTAssertNil(shell.finishedCloseUndo)
            XCTAssertEqual(shell.workspaces.map(\.id), order)
            XCTAssertTrue(shell.activeWorkspace === active)
            XCTAssertTrue(harness.window.firstResponder === focusedTerminal)
            XCTAssertTrue(shell.workspaces.contains { $0 === middle })
            let cedar = try XCTUnwrap(shell.workspaces.first { $0.id == first.id })
            let fern = try XCTUnwrap(shell.workspaces.first { $0.id == second.id })
            XCTAssertEqual(cedar.cwd, harness.worktree)
            XCTAssertEqual(fern.cwd, secondFolder)
            XCTAssertEqual(GitDetect.context(at: cedar.cwd)?.branch, harness.worktreeBranch)
            XCTAssertEqual(GitDetect.context(at: fern.cwd)?.branch, "feat/fern")
            XCTAssertEqual(launches, [uuid])
            harness.waitUntil("the CLI received this conversation in its original worktree") {
                let arguments = (try? String(contentsOfFile: received, encoding: .utf8))?.components(separatedBy: "\n")
                return arguments?.first?.comparablePath == harness.worktree.comparablePath
                    && arguments?.dropFirst().prefix(2).elementsEqual(["--resume", conversation]) == true
            }
            XCTAssertEqual(cedar.columns.map(\.agentUUID), first.columns.map(\.agentUUID))
            XCTAssertEqual(fern.columns.first?.agentUUID, secondColumn)
            XCTAssertEqual(fern.openRowColumns.last?.editorColumn?.activePath, secondFolder + "/README.md")
            XCTAssertEqual(fern.front?.editorColumn?.activePath, secondFolder + "/README.md")
            XCTAssertEqual(fern.front?.rowWidthFraction, front.rowWidthFraction)
            XCTAssertEqual(fern.frontPill, "README.md")
            XCTAssertEqual(fern.frontReturnIndex, second.frontReturnIndex)
            XCTAssertEqual(fern.focusedIndex, second.focusedIndex)
            harness.waitUntil("the restored terminal is back in its own directory") {
                fern.columns.first?.pty?.childCwd?.comparablePath == harness.repo.comparablePath
            }
            XCTAssertEqual(shell.persistedState().workspaces.map(\.id), order.map(Optional.some))
        }
    }

    func testInterruptedConversationStaysOpenForRecovery() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            try UIFlowHarness.git(["update-ref", "refs/remotes/origin/main", "HEAD"], at: harness.repo)
            let task = try finishedTask("Cedar", in: harness.worktree, harness: harness)
            shell.addWorkspace(title: "Reading", cwd: harness.repo)
            waitForQuietFinished([task], in: harness)
            let column = try XCTUnwrap(task.columns.first)
            let pty = try XCTUnwrap(column.pty)
            let now = Date().timeIntervalSince1970
            let sessionID = UUID().uuidString
            for name in [AgentHookEvent.Name.sessionStart, .userPromptSubmit] {
                _ = pty.applyAgentHook(AgentHookEvent(kind: .claude, name: name, agentUUID: column.agentUUID,
                    sessionID: sessionID, timestamp: now), isUserFocused: false)
            }
            pty.noteAgentExited(.init(agent: .claude, exitedAt: now, lastSeenAt: now, sessionID: sessionID,
                arguments: ["claude"], firedHooks: true))
            XCTAssertEqual(pty.agentMidTurnExit?.sessionID, sessionID)
            var reason: String?
            harness.whileAlertIsUp = { alert in
                let row = alert.accessoryView?.subviews.lazy.compactMap { ($0 as? NSStackView)?.arrangedSubviews.first as? NSButton }.first
                if row?.isEnabled == false { reason = row?.accessibilityHelp() }
            }
            confirmFinished(in: harness)
            XCTAssertTrue(reason?.contains("session to recover") == true, reason ?? "missing disabled row")
            XCTAssertFalse(task.isClosing)
            XCTAssertNil(shell.finishedCloseUndo)
        }
    }

    func testMissingConversationIsRefusedBeforeCloseAndFallsBackToItsDirectoryAfterClose() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let actor = AgentStandIn()
            defer { actor.remove() }
            try UIFlowHarness.git(["update-ref", "refs/remotes/origin/main", "HEAD"], at: harness.repo)
            let task = try finishedTask("Cedar", in: harness.worktree, harness: harness)
            shell.addWorkspace(title: "Reading", cwd: harness.repo)
            waitForQuietFinished([task], in: harness)
            let uuid = UUID().uuidString
            let sessionID = UUID().uuidString.lowercased()
            let transcript = harness.root + "/conversation.jsonl"
            let (pty, _) = try addIdleClaude(actor, uuid: uuid, conversation: sessionID, to: task, harness: harness)
            let old = Date().timeIntervalSince1970 - 2 * 86_400
            var record = AgentSessionRecord(schemaVersion: 1, agent: .claude, sessionID: sessionID,
                startedAt: old, lastStartAt: old, lastActivityAt: old, status: .idle, hasConversation: true)
            record.transcriptPath = transcript
            shell.sessionLedger.importSession(record, spaceID: task.profileID)
            task.lastActivityAt = old
            shell.updateSidebar()
            var refusals: [String] = []
            harness.whileAlertIsUp = { alert in
                let form = alert.accessoryView
                let row = form?.subviews.lazy.compactMap { ($0 as? NSStackView)?.arrangedSubviews.first as? NSButton }.first
                if row?.isEnabled == false { refusals.append(row?.accessibilityHelp() ?? "") }
            }
            confirmFinished(in: harness)
            XCTAssertTrue(refusals.first?.contains("conversation file is missing") == true, refusals.description)
            XCTAssertFalse(task.isClosing)
            XCTAssertNil(shell.finishedCloseUndo)
            harness.whileAlertIsUp = nil
            try Data().write(to: URL(fileURLWithPath: transcript))
            confirmFinished(in: harness)
            let banner = try XCTUnwrap(shell.finishedCloseUndo?.banner)
            try FileManager.default.removeItem(atPath: transcript)
            shell.sideEffects.startRestoredAgent = { _, _ in XCTFail("the missing session cannot be launched") }
            banner.buttons.first?.performClick(nil)
            harness.waitUntil("the unavailable conversation reopened as a shell") {
                shell.workspaces.first { $0 !== task && $0.id == task.id }?.columns.last?.pty?.childCwd?.comparablePath == harness.worktree.comparablePath
            }
            let restored = try XCTUnwrap(shell.workspaces.first { $0.id == task.id })
            XCTAssertTrue(pty.hasExited)
            XCTAssertEqual(restored.columns.last?.agentUUID, uuid)
            XCTAssertNil(restored.columns.last?.deferredAgent)
            XCTAssertEqual(shell.toast?.message, "A saved conversation was unavailable. Its column opened a fresh terminal.")
        }
    }

    func testResumeRejectedByTheCLIOpensAWorkingShellWithAnExplanation() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let actor = AgentStandIn()
            defer { actor.remove() }
            try UIFlowHarness.git(["update-ref", "refs/remotes/origin/main", "HEAD"], at: harness.repo)
            let task = try finishedTask("Cedar", in: harness.worktree, harness: harness)
            shell.addWorkspace(title: "Reading", cwd: harness.repo)
            waitForQuietFinished([task], in: harness)
            let uuid = UUID().uuidString
            let sessionID = UUID().uuidString.lowercased()
            _ = try addIdleClaude(actor, uuid: uuid, conversation: sessionID, to: task, harness: harness)
            task.lastActivityAt = Date().timeIntervalSince1970 - 2 * 86_400
            shell.updateSidebar()
            let output = harness.root + "/resume-output"
            shell.sideEffects.startRestoredAgent = { column, command in
                guard command.hasPrefix("command claude ") else { return XCTFail("expected the Claude resume command") }
                let rejected = "/usr/bin/false" + String(command.dropFirst("command claude".count))
                column.startShell(command: "(" + rejected + ") | tee " + NiruxShellView.shellQuotedArgument(output))
            }
            confirmFinished(in: harness)
            let banner = try XCTUnwrap(shell.finishedCloseUndo?.banner)
            banner.buttons.first?.performClick(nil)
            harness.waitUntil("the CLI refusal produced one line in the reopened terminal") {
                (try? String(contentsOfFile: output, encoding: .utf8)) == "The saved conversation could not be resumed. Opening a fresh terminal.\n"
            }
            let restored = try XCTUnwrap(shell.workspaces.first { $0 !== task && $0.id == task.id })
            let pty = try XCTUnwrap(restored.columns.first { $0.agentUUID == uuid }?.pty)
            let directory = harness.root + "/new-shell-directory"
            pty.sendRaw("pwd -P > " + NiruxShellView.shellQuotedArgument(directory) + "\r")
            harness.waitUntil("the fresh shell runs commands in the saved directory") {
                (try? String(contentsOfFile: directory, encoding: .utf8))?.trimmingCharacters(in: .newlines).comparablePath == harness.worktree.comparablePath
            }
        }
    }

    func testUndoLastsOneMinuteSurvivesClicksAndIsReplacedByTheNextBatch() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            try UIFlowHarness.git(["update-ref", "refs/remotes/origin/main", "HEAD"], at: harness.repo)
            var endings: [@MainActor () -> Void] = []
            let after = shell.sideEffects.afterCommit
            shell.sideEffects.afterCommit = { duration, step in
                if duration == 60 { endings.append(step) } else { after(duration, step) }
            }
            let first = try finishedTask("Cedar", in: harness.worktree, harness: harness)
            shell.addWorkspace(title: "Desk", cwd: harness.repo)
            waitForQuietFinished([first], in: harness)
            confirmFinished(in: harness)
            let offer = try XCTUnwrap(shell.finishedCloseUndo)
            let old = offer.banner
            XCTAssertEqual(old.message, "1 task closed")
            let point = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: harness.window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            shell.dismissBannerOnClick(point)
            shell.presentBanner("Another action", actions: [])
            XCTAssertTrue(old.superview === shell)
            let second = try finishedTask("Fir", in: harness.worktree, harness: harness)
            shell.addWorkspace(title: "Reading", cwd: harness.repo)
            waitForQuietFinished([second], in: harness)
            confirmFinished(in: harness)
            let current = try XCTUnwrap(shell.finishedCloseUndo?.banner)
            XCTAssertNil(old.superview)
            XCTAssertFalse(current === old)
            old.buttons.first?.performClick(nil)
            XCTAssertEqual(endings.count, 2)
            endings.first?()
            XCTAssertTrue(current.superview === shell)
            endings.last?()
            XCTAssertNil(current.superview)
            current.buttons.first?.performClick(nil)
            XCTAssertFalse(shell.workspaces.contains { !$0.isClosing && ($0.id == first.id || $0.id == second.id) })
            XCTAssertNil(shell.finishedCloseUndo)
        }
    }

    func testUndoReopensTheUnaffectedTaskAndExplainsEachChangedCheckout() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            try UIFlowHarness.git(["update-ref", "refs/remotes/origin/main", "HEAD"], at: harness.repo)
            let fir = harness.root + "/fir"
            let elm = harness.root + "/elm"
            try UIFlowHarness.git(["worktree", "add", "-q", "-b", "feat/fir", fir], at: harness.repo)
            try UIFlowHarness.git(["worktree", "add", "-q", "-b", "feat/elm", elm], at: harness.repo)
            let cedar = try finishedTask("Cedar", in: harness.worktree, harness: harness)
            let missing = try finishedTask("Fir", in: fir, harness: harness)
            let switched = try finishedTask("Elm", in: elm, harness: harness)
            shell.addWorkspace(title: "Desk", cwd: harness.repo)
            waitForQuietFinished([cedar, missing, switched], in: harness)
            confirmFinished(in: harness)
            let panel = try XCTUnwrap(shell.finishedCloseUndo?.banner)
            let moved = fir + "-moved"
            try FileManager.default.moveItem(atPath: fir, toPath: moved)
            try UIFlowHarness.git(["switch", "-q", "-c", "feat/other"], at: elm)
            panel.buttons.first?.performClick(nil)
            harness.waitUntil("Cedar reopened and Undo explained both skipped tasks") {
                shell.workspaces.contains { $0 !== cedar && $0.id == cedar.id } && shell.toast?.message.contains("stayed closed") == true
            }
            XCTAssertNil(shell.finishedCloseUndo)
            XCTAssertFalse(shell.workspaces.contains { !$0.isClosing && ($0.id == missing.id || $0.id == switched.id) })
            XCTAssertTrue(shell.toast?.message.contains("“Fir” stayed closed because its folder is gone") == true)
            XCTAssertTrue(shell.toast?.message.contains("“Elm” stayed closed because its folder is now on feat/other.") == true)
            let toast = try XCTUnwrap(shell.toast)
            XCTAssertEqual(toast.message.components(separatedBy: "\n").count, 2)
            let singleLine = ToastView()
            singleLine.show("Cedar", tone: .info)
            XCTAssertGreaterThan(toast.frame.height, singleLine.frame.height)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fir))
            XCTAssertTrue(FileManager.default.fileExists(atPath: moved))
            XCTAssertFalse(try UIFlowHarness.git(["branch", "--list", "feat/fir"], at: harness.repo).isEmpty)
            XCTAssertFalse(try UIFlowHarness.git(["branch", "--list", "feat/elm"], at: harness.repo).isEmpty)
            XCTAssertEqual(GitDetect.context(at: elm)?.branch, "feat/other")
        }
    }
}
