import AppKit
import XCTest
@testable import Nirux

/// A close the user asks for goes through, and text left at a prompt holds
/// no task open: the alert and a banner give it back, close_task's answer
/// only says it went.
/// The Claudes are stand-ins that draw their prompt box.
@MainActor
final class CloseAnywayFlowTests: XCTestCase {
    private static let text = "fix the date filter"
    private static let typed = "“\(text)”, left at Claude’s prompt and not sent, "

    private static func screen(prompt: String) -> String {
        let rule = String(repeating: "─", count: 30) + "\r\n"
        return "\u{1B}[2J\u{1B}[H● Done\r\n\r\n" + rule + "❯\u{A0}" + prompt + "\r\n" + rule + "  ⏸ manual mode on"
    }

    /// A task whose Claude got `keys` after its last
    /// hook, and shows `prompt` in its box.
    private func claude(
        _ title: String, keys: [String] = [CloseAnywayFlowTests.text], prompt: String = CloseAnywayFlowTests.text, isWorking: Bool = false,
        at folder: String? = nil, lead: UIFlowHarness.Lead? = nil, id: String = UUID().uuidString, in harness: UIFlowHarness
    ) throws -> WorkspaceState {
        let shell = harness.shell
        shell.addWorkspace(title: title, cwd: folder ?? harness.worktree, profileID: lead?.space, workspaceID: id)
        let task = try XCTUnwrap(shell.workspaces.first { $0.title == title })
        let printer = AgentPrinter(folder: try temporaryFolder("nirux-close-anyway"))
        let agentUUID = UUID().uuidString
        task.addColumn(command: try printer.command(named: "claude", printing: Self.screen(prompt: prompt)), agentUUID: agentUUID, cwd: task.cwd)
        let column = try XCTUnwrap(task.columns.first { $0.agentUUID == agentUUID })
        let pty = try XCTUnwrap(column.pty)
        shell.relayout(animated: false)
        harness.waitUntil("its prompt box") {
            pty.foregroundProcess(snapshot: harness.shownReading()).map { front in
                front.name == "claude" && pty.promptShows(prompt.isEmpty ? nil : prompt, of: front)
            } == true
        }
        let snapshot = ProcessSnapshot()
        let front = try XCTUnwrap(pty.foregroundProcess(snapshot: snapshot))
        for name in [AgentHookEvent.Name.sessionStart, .userPromptSubmit] + (isWorking ? [] : [.stop]) {
            let event = AgentHookEvent(kind: .claude, name: name, agentUUID: agentUUID, sessionID: agentUUID,
                                       emitterProcess: front.instance, timestamp: Date().timeIntervalSince1970)
            _ = column.admitClaudeHook(event, foregroundProcess: front, snapshot: snapshot)
            _ = pty.applyAgentHook(event, isUserFocused: false)
        }
        for key in keys { pty.sendRaw(Data(key.utf8)) }
        XCTAssertTrue(pty.hasPromptDraft, title)
        return task
    }

    /// The banner gives the text back.
    private func copy(
        _ text: String = CloseAnywayFlowTests.text, after message: String = "Closed with text not sent at its prompt.", in harness: UIFlowHarness
    ) throws {
        let banner = try XCTUnwrap(harness.shell.banner)
        XCTAssertEqual(banner.message, message)
        XCTAssertEqual(banner.buttons.map(\.title), [NiruxShellView.copyUnsentTitle])
        let copied = harness.copiedTexts
        banner.buttons.first?.performClick(nil)
        XCTAssertEqual(harness.copiedTexts, copied + [text])
        harness.shell.dismissBanner()
    }

    private func clickClose(_ task: WorkspaceState, in harness: UIFlowHarness) throws {
        let index = try XCTUnwrap(harness.shell.workspaces.firstIndex { $0 === task })
        harness.shell.handleWorkspaceSidebarAction(.close, workspaceIndex: index)
    }

    func testTextLeftAtAPromptHoldsNoTaskOpen() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let lead = try harness.makeLead()
            shell.sideEffects.appIsActive = { false }

            let clicked = try claude("Clicked", lead: lead, in: harness)
            harness.alertResponses = [.alertSecondButtonReturn]
            try clickClose(clicked, in: harness)
            XCTAssertEqual(harness.alertDetails.last?.contains(Self.typed + "goes with it."), true, harness.alertDetails.last ?? "no alert")
            XCTAssertTrue(clicked.isClosing)
            try copy(in: harness)

            // Esc may have put a prompt back; a control key alone, or a letter erased, left nothing.
            for (title, keys, prompt) in [
                ("Typed", [Self.text], Self.text), ("Taken back", ["\u{1B}"], Self.text), ("Cleared", ["\u{15}"], ""), ("Erased", ["x", "\u{7F}"], "")
            ] {
                let task = try claude(title, keys: keys, prompt: prompt, lead: lead, in: harness)
                let answer = try harness.callLeadTool(LeadTools.closeTask, ["task": title], lead: lead)
                XCTAssertFalse(answer.isError, answer.text)
                XCTAssertEqual(answer.text.contains("Text left at Claude’s prompt and not sent went with it"), !prompt.isEmpty, answer.text)
                XCTAssertFalse(answer.text.contains(Self.text), "sent to no model: \(answer.text)")
                XCTAssertEqual(answer.text.contains("prompt"), !prompt.isEmpty, answer.text)
                XCTAssertTrue(task.isClosing, title)
            }
            XCTAssertNil(shell.banner, "nobody is there to see it")
            shell.presentUndo("Wake dropped.") {}
            shell.sideEffects.appIsActive = { true }
            NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
            XCTAssertTrue(shell.showsUndo)
            shell.dismissBanner()
            try copy(Self.text + "\n\n" + Self.text, after: "2 tasks were closed with text not sent at their prompts.", in: harness)
            XCTAssertNil(shell.banner, "seen")
        }
    }

    /// The Lead waits for its turn to end; the user closes it all the same.
    func testAWorkingSessionClosesOnceTheUserConfirms() throws {
        try UIFlowHarness.run { harness in
            let lead = try harness.makeLead()
            harness.shell.sideEffects.appIsActive = { false }
            let task = try claude("Busy", isWorking: true, lead: lead, in: harness)
            let refused = try harness.callLeadTool(LeadTools.closeTask, ["task": "Busy"], lead: lead)
            XCTAssertTrue(refused.isError && refused.text.contains("agent is working"), refused.text)

            try clickClose(task, in: harness)
            XCTAssertFalse(task.isClosing, "cancelled")
            harness.alertResponses = [.alertSecondButtonReturn]
            try clickClose(task, in: harness)
            let details = try XCTUnwrap(harness.alertDetails.last)
            XCTAssertTrue(details.contains("Claude is working — closing the workspace ends its session."), details)
            XCTAssertTrue(details.contains(Self.typed), details)
            XCTAssertTrue(task.isClosing)
        }
    }

    /// Its sessions end, or its panel hides the window, before the workspace closes.
    func testADiscardAndABulkCleanUpGiveTheTextBack() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let discarded = try claude("Discarded", in: harness)
            harness.alertResponses = [.alertSecondButtonReturn]
            shell.discardTask(discarded)
            harness.waitUntil("the discard", timeout: .gitWork) { shell.worktreeCleanupsInFlight.isEmpty }
            XCTAssertTrue(discarded.isClosing, harness.alertDetails.last ?? "no alert")
            try copy(in: harness)

            _ = try harness.stubCleanupTools()
            try UIFlowHarness.git(["remote", "add", "acme", "https://github.com/acme/widgets.git"], at: harness.repo)
            let folder = harness.root + "/repo.feat-merged"
            try harness.mergedWorktree("feat/merged", in: folder, number: 7)
            _ = try claude("Merged", at: folder, in: harness)
            shell.showWorktreeCleanupPanel()
            let panel = try XCTUnwrap(shell.worktreeCleanupPanel)
            harness.waitUntil("its row", timeout: .gitWork) { panel.candidates.contains(where: WorktreeCleanupPanel.isSelectable) }
            harness.alertResponses = [.alertSecondButtonReturn]
            try XCTUnwrap(panel.onCleanUp)(panel.candidates.filter(WorktreeCleanupPanel.isSelectable))
            harness.waitUntil("the run", timeout: 120) { !panel.isRunning && !FileManager.default.fileExists(atPath: folder) }
            XCTAssertNil(shell.banner, "behind the panel")
            panel.dismiss()
            try copy(in: harness)
        }
    }

    /// No Undo without its folder: its text is offered all the same.
    func testAFinishedTaskWithoutItsFolderCloses() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.isSidebarExpanded = true
            shell.sidebar.isExpanded = true
            let old = Date().timeIntervalSince1970 - 2 * 86_400
            let lead = try harness.makeLead()
            let mission = try XCTUnwrap(MissionStore.shared.create(MissionCreationRequest(
                id: UUID().uuidString, parentWorkspaceID: lead.workspace.id, parentAgentUUID: lead.agentUUID,
                childWorkspaceID: UUID().uuidString, childAgentUUID: UUID().uuidString, childAgentKind: "claude",
                branch: harness.worktreeBranch, reportsToLead: true
            ), enabled: true))
            let task = try claude("Cedar", lead: lead, id: mission.childWorkspaceID, in: harness)
            shell.focusWorkspace(id: lead.workspace.id)
            (task.lastFinish, task.lastActivityAt) = (.resultSent(at: old), old)
            try FileManager.default.removeItem(atPath: harness.worktree)
            shell.updateSidebar()
            XCTAssertEqual(shell.sidebar.finishedTaskIDsForClose, [task.id])
            harness.whileAlertIsUp = { alert in
                let box = alert.accessoryView?.subviews.lazy.compactMap { ($0 as? NSStackView)?.arrangedSubviews.first as? NSButton }.first
                XCTAssertEqual(box?.state, .off)
                box?.performClick(nil)
            }
            harness.alertResponses = [.alertSecondButtonReturn]
            shell.closeFinishedTasks()
            harness.waitUntil("the batch", timeout: .gitWork) { !shell.inspectingFinishedTasks }
            XCTAssertTrue(task.isClosing)
            XCTAssertEqual(shell.toast?.message, "“Cedar” closed without Undo: its folder is gone.")
            try copy(in: harness)
        }
    }

    func testTheLastWorkspaceClosesAndAnotherTakesItsPlace() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let last = try XCTUnwrap(shell.activeWorkspace)
            for other in shell.workspaces where other !== last {
                shell.closeWorkspace(at: try XCTUnwrap(shell.workspaces.firstIndex { $0 === other }))
            }
            harness.waitUntil("the last one alone") { shell.workspaces.count == 1 }
            shell.updateSidebar()
            let menu = shell.sidebar.workspaceActionMenu(workspaceIndex: 0, columnIndex: nil)
            XCTAssertEqual(menu.item(withTitle: "Close Workspace")?.isEnabled, true)

            harness.perform(["Close Workspace"], in: menu)
            XCTAssertFalse(last.isClosing, "cancelled")
            XCTAssertEqual(shell.workspaces.count, 1)
            harness.alertResponses = [.alertSecondButtonReturn]
            harness.perform(["Close Workspace"], in: menu)
            XCTAssertEqual(harness.alertDetails.last?.contains("a new one opens in its place"), true)
            XCTAssertTrue(last.isClosing)
            XCTAssertEqual(shell.workspaceStore.remainingWorkspaceCount, 1)
            XCTAssertFalse(shell.activeWorkspace === last)
        }
    }
}
