import AppKit
import XCTest
@testable import Nirux

/// A kept agent's wake (NiruxShellView+Wakes), in a real window on
/// throwaway state (see UIFlowHarness), its Claude a stand-in: wake_me
/// notes it, and at its time Nirux types it into its prompt, a free one
/// only, or starts it afresh once it rested past the hour.
@MainActor
final class AgentWakeFlowTests: XCTestCase {
    private struct Kept {
        let task: WorkspaceState
        let pty: PtySession
        let agentUUID: String
        let claude: AgentStandIn
        @MainActor var column: ColumnState? { task.columns.first { $0.agentUUID == agentUUID } }
    }

    /// A task without a repository the user keeps as an agent, in its own
    /// folder.
    private func keptTask(_ harness: UIFlowHarness, title: String = "Health") throws -> WorkspaceState {
        let shell = harness.shell
        let folder = harness.home + "/Nirux Tasks/" + title
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        shell.addWorkspace(title: title, cwd: folder, profileID: WorkspaceProfile.defaultID, taskFolder: folder)
        let task = try XCTUnwrap(shell.workspaces.first { $0.title == title })
        XCTAssertTrue(shell.workspaceStore.setResident(at: try XCTUnwrap(shell.workspaces.firstIndex { $0 === task }), true))
        return task
    }

    /// A kept task's claude, a stand-in whose first turn ended: at a free
    /// prompt, in a conversation named after its column. `launchPrompt`:
    /// what it opened on. The week budget is known (a usage report in).
    private func keptAgent(
        _ harness: UIFlowHarness, in task: WorkspaceState? = nil, launchPrompt: String? = nil, firstTurnEnded: Bool = true,
        session: String? = nil
    ) throws -> Kept {
        let task = try task ?? keptTask(harness)
        let claude = AgentStandIn()
        addTeardownBlock { claude.remove() }
        let agentUUID = UUID().uuidString
        task.addColumn(command: claude.command(launchPrompt: launchPrompt), agentUUID: agentUUID, cwd: task.cwd)
        let column = try XCTUnwrap(task.columns.first { $0.agentUUID == agentUUID })
        // A turn's end would post a system notification, which xctest can't.
        column.onAgentAttention = { _ in }
        let pty = try XCTUnwrap(column.pty)
        harness.waitUntil("its claude") { pty.runningAgent(snapshot: harness.shownReading()) == .claude }
        try endFirstTurn(of: column, session: session ?? agentUUID, ended: firstTurnEnded)
        if harness.shell.usageMonitor == nil { harness.shell.usageMonitor = Self.monitor(harness) }
        return Kept(task: task, pty: pty, agentUUID: agentUUID, claude: claude)
    }

    /// Its claude's hooks: its conversation `session` started, a turn ran
    /// and ended.
    private func endFirstTurn(of column: ColumnState, session: String, source: String = "startup", ended: Bool = true) throws {
        let pty = try XCTUnwrap(column.pty)
        let snapshot = ProcessSnapshot()
        let claude = try XCTUnwrap(pty.foregroundProcess(snapshot: snapshot))
        for name in [AgentHookEvent.Name.sessionStart, .userPromptSubmit, .stop].prefix(ended ? 3 : 2) {
            let event = AgentHookEvent(
                kind: .claude, name: name, agentUUID: column.agentUUID, sessionID: session, emitterProcess: claude.instance,
                source: name == .sessionStart ? source : nil, timestamp: Date().timeIntervalSince1970
            )
            if name == .sessionStart { _ = column.admitClaudeHook(event, foregroundProcess: claude, snapshot: snapshot) }
            _ = pty.applyAgentHook(event, isUserFocused: false)
        }
    }

    /// A usage report of `sessions`: the week budget known.
    private static func monitor(_ harness: UIFlowHarness, _ sessions: [UsageSession] = []) -> UsageMonitor {
        let monitor = UsageMonitor(sources: UsageSources(home: harness.home), catalog: { UsageCatalog() })
        monitor.report = UsageReport(sessions: sessions, now: Date().timeIntervalSince1970)
        return monitor
    }

    /// `task`'s Claude conversation `session` as the usage report reads
    /// it: `context` tokens, its last response at `lastResponse`.
    private static func conversation(_ session: String, of task: WorkspaceState, context: Int, lastResponse: TimeInterval) -> UsageSession {
        UsageSession(
            key: UsageSessionKey(.claude, session), attribution: UsageAttribution(spaceID: task.profileID, taskID: task.id),
            contextTokens: context, events: [UsageEvent(timestamp: lastResponse, model: "claude-opus-5-5", counts: TokenCounts(input: context))]
        )
    }

    private func row(of task: WorkspaceState, in shell: NiruxShellView) throws -> WorkspaceInfo {
        shell.updateSidebar()
        return try XCTUnwrap(shell.sidebar.lastInfos.first { $0.id == task.id })
    }

    /// `time` as an agent writes it: local, to the minute.
    private func local(_ time: TimeInterval) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm"
        return formatter.string(from: Date(timeIntervalSince1970: time))
    }

    /// The same with its offset: one time only, on a night the clocks go back too.
    private func withOffset(_ time: TimeInterval) -> String {
        ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: time))
    }

    /// wake_me notes the next wake; its row says it, its character asleep; a time
    /// refused notes nothing and says why; the wake and its character
    /// outlive a relaunch; let go, the task loses it and can't note another.
    func testAKeptAgentNotesItsNextWake() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let kept = try keptAgent(harness)
            let at = (Date().timeIntervalSince1970 / 60).rounded(.down) * 60 + 3 * 86_400
            let noted = try harness.callLeadTool(
                ResidentTools.wakeMe, ["at": local(at), "reason": "prescription renewal"], from: kept.task, agentUUID: kept.agentUUID
            )
            XCTAssertFalse(noted.isError, noted.text)
            XCTAssertTrue(noted.text.hasPrefix("Noted: Nirux wakes you on "), noted.text)
            XCTAssertEqual(kept.task.wake, AgentWake(at: at, reason: "prescription renewal", agentUUID: kept.agentUUID))
            let asleep = try row(of: kept.task, in: shell)
            XCTAssertTrue(asleep.rowSummary.status.text.hasPrefix("Next: "), asleep.rowSummary.status.text)
            XCTAssertTrue(asleep.rowSummary.status.text.hasSuffix(" · prescription renewal"), asleep.rowSummary.status.text)
            XCTAssertEqual(asleep.characterState, .asleep)

            let replaced = try harness.callLeadTool(
                ResidentTools.wakeMe, ["at": local(at + 86_400), "reason": "check-up"], from: kept.task, agentUUID: kept.agentUUID
            )
            XCTAssertTrue(replaced.text.contains("It replaces your wake of "), replaced.text)
            let past = try harness.callLeadTool(
                ResidentTools.wakeMe, ["at": "2020-01-01T09:00", "reason": "late"], from: kept.task, agentUUID: kept.agentUUID
            )
            XCTAssertTrue(past.isError)
            XCTAssertTrue(past.text.hasPrefix("That time has passed"), past.text)
            XCTAssertEqual(kept.task.wake, AgentWake(at: at + 86_400, reason: "check-up", agentUUID: kept.agentUUID), "nothing noted")

            let character = try XCTUnwrap(kept.task.character)
            shell.saveState()
            shell.restoreState()
            let restored = try XCTUnwrap(shell.workspaces.first { $0.id == kept.task.id })
            XCTAssertEqual(restored.wake, AgentWake(at: at + 86_400, reason: "check-up", agentUUID: kept.agentUUID), "read back at launch")
            XCTAssertEqual(restored.character, character, "its character too")

            // Kept by a build before the characters: it draws its own at launch.
            restored.character = nil
            shell.saveState()
            shell.restoreState()
            let again = try XCTUnwrap(shell.workspaces.first { $0.id == kept.task.id })
            XCTAssertEqual(again.character, character)
            shell.demoteResident(again)
            XCTAssertNil(again.wake, "a task let go has no wake")
        }
    }

    /// What its last wake found is new, a dot beside its name, until the
    /// user has its row open in front of them; a relaunch keeps it.
    func testItsLastWakeIsNewUntilItsRowIsOpened() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.sideEffects.appIsActive = { true }
            shell.isSidebarExpanded = true
            let task = try keptTask(harness)
            shell.switchToWorkspace(try XCTUnwrap(shell.workspaces.firstIndex { $0 !== task }))
            let woke = Date().timeIntervalSince1970 - 3_600
            let news = AgentLast(at: woke, state: .unread, words: "visa approved")
            task.last = news
            XCTAssertEqual(try row(of: task, in: shell).last?.isNew, true)
            XCTAssertTrue(try XCTUnwrap(try row(of: task, in: shell).last).line.hasSuffix(" · visa approved"))

            shell.saveState()
            shell.restoreState()
            let restored = try XCTUnwrap(shell.workspaces.first { $0.id == task.id })
            XCTAssertEqual(try row(of: restored, in: shell).last?.isNew, true, "read back at launch, still new")
            XCTAssertEqual(restored.last, news)

            shell.switchToWorkspace(try XCTUnwrap(shell.workspaces.firstIndex { $0 === restored }))
            XCTAssertEqual(restored.last?.state, .read)
            XCTAssertEqual(try row(of: restored, in: shell).last?.isNew, false)

            // Its next wake's turn ends with its row open and the user in another app: read once they are back.
            shell.sideEffects.appIsActive = { false }
            restored.last = news
            shell.saveState()
            XCTAssertEqual(try row(of: restored, in: shell).last?.isNew, true)
            shell.sideEffects.appIsActive = { true }
            XCTAssertEqual(try row(of: restored, in: shell).last?.isNew, false)
            // Nor with the sidebar folded, its line not on screen.
            shell.isSidebarExpanded = false
            restored.last = news
            XCTAssertEqual(try row(of: restored, in: shell).last?.isNew, true)
            shell.isSidebarExpanded = true
            XCTAssertEqual(try row(of: restored, in: shell).last?.isNew, false)
            // The next one ends with the user in front of its row: read at once, and kept so with no other
            // save, so that a relaunch doesn't bring its dot back.
            restored.last = news
            shell.saveState()
            XCTAssertEqual(try row(of: restored, in: shell).last?.isNew, false)
            XCTAssertEqual(Persistence.load()?.workspaces.first { $0.id == task.id }?.last?.state, .read)

            // A state file whose task isn't kept anymore: its last isn't read back.
            var state = try XCTUnwrap(Persistence.load())
            let record = try XCTUnwrap(state.workspaces.firstIndex { $0.id == task.id })
            XCTAssertNotNil(state.workspaces[record].last)
            state.workspaces[record].isResident = false
            XCTAssertTrue(Persistence.save(state))
            shell.restoreState()
            XCTAssertNil(shell.workspaces.first { $0.id == task.id }?.last)
        }
    }

    /// Cancel Wake says what it dropped, and Undo notes it again as it
    /// was; not over a wake the agent noted since, nor on an agent closed since.
    func testCancelWakeIsUndone() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let arrived = try XCTUnwrap(shell.activeWorkspace)
            let task = try keptTask(harness)
            let wake = AgentWake(at: Date().timeIntervalSince1970 + 3_600, reason: "renewal")
            task.wake = wake
            shell.cancelWake(of: task)
            XCTAssertNil(task.wake)
            let banner = try XCTUnwrap(shell.banner)
            XCTAssertIdentical(banner.superview, shell)
            XCTAssertEqual(banner.message, "“Health” won’t wake on \(AgentWake.stamp(wake.at, timeZone: .current))")
            XCTAssertEqual(banner.buttons.map(\.title), [NiruxShellView.undoTitle])
            // A workspace that opens by itself meanwhile waits for the Undo to go.
            shell.presentSpaceArrival(workspaceID: arrived.id)
            try XCTUnwrap(shell.banner?.buttons.first { $0.title == NiruxShellView.undoTitle }, "the Undo kept its place").performClick(nil)
            XCTAssertEqual(task.wake, wake)
            XCTAssertEqual(shell.banner?.buttons.last?.title, NiruxShellView.anchorToSpaceTitle, "the arrival's, after it")
            shell.dismissBanner()
            XCTAssertNil(shell.banner)

            shell.cancelWake(of: task)
            // Moved to a space while its arrival waited: nothing left to offer.
            shell.presentSpaceArrival(workspaceID: arrived.id)
            shell.createSpace(NewSpacePanel.Draft(name: "Other", colorHex: WorkspaceProfile.palette[1].hex, anchors: []))
            shell.moveWorkspaceToSpace(workspaceID: arrived.id, profileID: shell.activeProfileID)
            XCTAssertNotEqual(arrived.profileID, WorkspaceProfile.defaultID)
            let newer = AgentWake(at: wake.at + 60, reason: "its own")
            task.wake = newer
            try XCTUnwrap(shell.banner?.buttons.first { $0.title == NiruxShellView.undoTitle }).performClick(nil)
            XCTAssertEqual(task.wake, newer)
            XCTAssertEqual(shell.toast?.message, NiruxShellView.nothingUndone(task.title))
            XCTAssertNil(shell.banner)

            // Closed under the banner: nothing to note again.
            shell.cancelWake(of: task)
            shell.closeWorkspace(at: try XCTUnwrap(shell.workspaces.firstIndex { $0 === task }))
            harness.waitUntil("it closed") { !shell.workspaces.contains { $0 === task } }
            try XCTUnwrap(shell.banner).buttons[0].performClick(nil)
            XCTAssertNil(task.wake)
        }
    }

    /// Demote to Task says the wake it drops, and Undo keeps the agent
    /// again as it was: its wake, and its face, unless another took it.
    func testDemoteToTaskIsUndone() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let task = try keptTask(harness)
            let character = try XCTUnwrap(task.character)
            // Renamed since it was kept: its name would now draw another.
            for name in ["Body", "Sleep", "Food", "Teeth"] where shell.workspaceStore.drawnCharacter(of: task) == character { task.title = name }
            XCTAssertNotEqual(shell.workspaceStore.drawnCharacter(of: task), character)
            let wake = AgentWake(at: Date().timeIntervalSince1970 + 3_600, reason: "renewal")
            let last = AgentLast(at: wake.at - 86_400, state: .unread, words: "visa approved")
            (task.wake, task.last) = (wake, last)
            let column = try XCTUnwrap(task.columns.first)
            column.wakeWent(at: last.at)
            shell.demoteResident(task)
            XCTAssertFalse(task.isResident)
            XCTAssertNil(task.wake)
            XCTAssertNil(task.last)
            XCTAssertNil(column.wakeTurn, "a turn still running ends as a task's")
            let dropped = "“\(task.title)” is a task again · its wake on \(AgentWake.stamp(wake.at, timeZone: .current)) is dropped"
            XCTAssertEqual(shell.banner?.message, dropped)
            try XCTUnwrap(shell.banner).buttons[0].performClick(nil)
            XCTAssertTrue(task.isResident)
            XCTAssertEqual(task.wake, wake)
            XCTAssertEqual(task.last, last)
            XCTAssertEqual(task.character, character)
            XCTAssertNil(shell.banner)

            // No wake noted: none is said dropped. Its face taken meanwhile stays the other's.
            task.wake = nil
            shell.demoteResident(task)
            XCTAssertEqual(shell.banner?.message, "“\(task.title)” is a task again")
            let folder = harness.home + "/Nirux Tasks/Taxes"
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            shell.addWorkspace(title: "Taxes", cwd: folder, profileID: WorkspaceProfile.defaultID, taskFolder: folder)
            let taxes = try XCTUnwrap(shell.workspaces.first { $0.title == "Taxes" })
            XCTAssertTrue(shell.workspaceStore.setResident(at: try XCTUnwrap(shell.workspaces.firstIndex { $0 === taxes }), true))
            taxes.character = character
            try XCTUnwrap(shell.banner).buttons[0].performClick(nil)
            XCTAssertTrue(task.isResident)
            XCTAssertNotNil(task.character)
            XCTAssertNotEqual(task.character, character)

            // Archived under the banner: nothing to keep again.
            shell.demoteResident(task)
            task.isInactive = true
            try XCTUnwrap(shell.banner).buttons[0].performClick(nil)
            XCTAssertFalse(task.isResident)
            XCTAssertEqual(shell.toast?.message, NiruxShellView.nothingUndone(task.title))
        }
    }

    /// Demoted, it lists among the tasks, whose order moves it: Undo puts
    /// it back where it was among the agents.
    func testUndoOfDemoteToTaskKeepsItsPlace() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let parent = try XCTUnwrap(shell.activeWorkspace)
            let first = try keptTask(harness)
            let folder = harness.home + "/Nirux Tasks/Taxes"
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            shell.addWorkspace(title: "Taxes", cwd: folder, profileID: WorkspaceProfile.defaultID, taskFolder: folder)
            let taxes = try XCTUnwrap(shell.workspaces.first { $0.title == "Taxes" })
            XCTAssertTrue(shell.workspaceStore.setResident(at: try XCTUnwrap(shell.workspaces.firstIndex { $0 === taxes }), true))
            // A sub-task listed after the agents: its parent's tree takes the demoted one along.
            shell.addWorkspace(title: "child", cwd: harness.home, profileID: WorkspaceProfile.defaultID)
            try XCTUnwrap(shell.workspaces.first { $0.title == "child" }).parentWorkspaceID = parent.id
            let agents = { shell.workspaces.filter(\.isResident).map(\.title) }
            XCTAssertEqual(agents(), ["Health", "Taxes"])
            shell.demoteResident(first)
            try XCTUnwrap(shell.banner).buttons[0].performClick(nil)
            XCTAssertEqual(agents(), ["Health", "Taxes"])
        }
    }

    /// What It Knows… on an agent with no notes says it writes them only
    /// while a terminal of its runs Claude Code, the one that does.
    func testOnlyAClaudeAgentIsSaidToWriteNotes() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let kept = try keptAgent(harness)
            _ = try keptAgent(harness, in: kept.task)
            shell.showWhatItKnows(kept.task)
            harness.waitUntil("its notes") { shell.projectMemoryPanel?.model?.agent == "Health" }
            let model = try XCTUnwrap(shell.projectMemoryPanel?.model)
            XCTAssertEqual(ProjectMemoryPanel.emptyText(model: model, filtered: false), "Health has no notes yet. It writes them as it works.")
            XCTAssertNil(model.notice, "its folder's notes, no repository's")
        }
    }

    private func noteHook(_ name: String, _ fields: [String: Any], session: String, from worker: Kept, in harness: UIFlowHarness) throws {
        let process = try XCTUnwrap(worker.pty.foregroundProcess(snapshot: ProcessSnapshot())).instance
        let env = ["HOME": harness.home, "NIRUX_WORKSPACE_ID": worker.task.id, "NIRUX_AGENT_UUID": worker.agentUUID]
        let payload = fields.merging(["hook_event_name": name, "session_id": session, "cwd": worker.task.cwd]) { _, new in new }
        let event = try XCTUnwrap(AgentHookEvent(kind: .claude, payload: payload, env: env, now: Date().timeIntervalSince1970, emitterProcess: process))
        harness.shell.applyAgentHookEvents([try XCTUnwrap(AgentHookCenter.shared.dispatch(event))])
    }

    func testASharedNoteOpensTheOrdinaryTaskThatWroteIt() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let session = UUID().uuidString
            let writer = try keptAgent(harness, session: session)
            shell.demoteResident(writer.task)
            XCTAssertFalse(writer.task.isResident)
            let space = writer.task.profileID
            let folder = writer.task.cwd
            shell.addWorkspace(title: "Grove", cwd: folder, profileID: space, taskFolder: folder)
            let viewerIndex = try XCTUnwrap(shell.workspaces.firstIndex { $0.title == "Grove" })
            XCTAssertTrue(shell.workspaceStore.setResident(at: viewerIndex, true))
            let viewer = shell.workspaces[viewerIndex]
            let directory = ProjectMemory.locate(folder: folder, home: harness.home, environment: [:]).directory
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appendingPathComponent("shared.md")
            let call: [String: Any] = ["tool_name": "Write", "tool_use_id": "fruit",
                                       "tool_input": ["file_path": file.path, "content": "Fresh pears."]]
            let center = AgentHookCenter.shared
            center.resolver = { [weak shell] in shell?.resolveAgentColumn(uuid: $0) }
            defer { center.resolver = nil }
            try noteHook("UserPromptSubmit", ["prompt": "Count the pears"], session: session, from: writer, in: harness)
            try noteHook("PreToolUse", call, session: session, from: writer, in: harness)
            try "Fresh pears.".write(to: file, atomically: true, encoding: .utf8)
            try noteHook("PostToolUse", call, session: session, from: writer, in: harness)
            let state = Persistence.stateDirectory
            guard harness.waitUntil("the ordinary task’s receipt", {
                ProjectMemory.read(directory: directory, noteSources: state)?.memories.first?.learned?.sessionID == session
            }) else { return }
            shell.showWhatItKnows(viewer)
            harness.waitUntil("the shared note’s source") { shell.projectMemoryPanel?.preview?.conversationButton.isHidden == false }
            let preview = try XCTUnwrap(shell.projectMemoryPanel?.preview)
            XCTAssertTrue(preview.sourceLabel.stringValue.hasSuffix("in a conversation with “Health”"))
            let claude = try XCTUnwrap(writer.pty.foregroundProcess(snapshot: ProcessSnapshot())).instance
            XCTAssertEqual(kill(claude.pid, SIGSTOP), 0)
            defer { kill(claude.pid, SIGCONT) }
            harness.waitUntil("Claude suspended") { ProcessInstance.kernelEntry(pid: claude.pid)?.isStopped == true }
            shell.switchToWorkspace(viewerIndex)
            preview.conversationButton.performClick(nil)
            harness.waitUntil("the ordinary task’s session") { shell.activeWorkspace === writer.task }
            XCTAssertEqual(shell.toast?.message, "Claude is suspended in this terminal")
            shell.showProjectMemory(of: writer.task)
            harness.waitUntil("the ordinary memory preview and any pending resume") {
                preview.sourceLabel.stringValue == "Source: Claude Code memory, shared.md" && shell.sessionResume.inFlight.isEmpty
            }
            XCTAssertTrue(harness.agentLaunches.isEmpty)
            XCTAssertTrue(preview.conversationButton.isHidden)
        }
    }

    func testANotesSourceFollowsItsWriteAndOpensItsSession() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let session = UUID().uuidString
            let kept = try keptAgent(harness, session: session)
            let column = try XCTUnwrap(kept.column)
            let process = try XCTUnwrap(kept.pty.foregroundProcess(snapshot: ProcessSnapshot())).instance
            let env = ["HOME": harness.home, "NIRUX_WORKSPACE_ID": kept.task.id, "NIRUX_AGENT_UUID": kept.agentUUID]
            let directory = ProjectMemory.locate(folder: kept.task.cwd, home: harness.home, environment: env).directory
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appendingPathComponent("orchard.md")
            let state = Persistence.stateDirectory
            let center = AgentHookCenter.shared
            center.resolver = { [weak shell] in shell?.resolveAgentColumn(uuid: $0) }
            defer { center.resolver = nil }

            @MainActor func receive(_ name: String, _ fields: [String: Any]) throws {
                try noteHook(name, fields, session: session, from: kept, in: harness)
            }
            func source(_ name: String = "orchard.md") -> AgentNoteSource? {
                ProjectMemory.read(directory: directory, noteSources: state)?.memories.first { $0.fileName == name }?.learned
            }
            let now = Date().timeIntervalSince1970
            let look = AgentWake(at: now, reason: "orchard deliveries", every: .morning)
            kept.task.watch = look
            shell.checkAgentWakes(now: now)
            let prompt = look.prompt(now: now, timeZone: .current)
            harness.waitUntil("the delivered look") { kept.claude.input.contains(prompt) }
            try receive("UserPromptSubmit", ["prompt": prompt])
            let earlier = directory.appendingPathComponent("prior.md")
            try "From another turn.".write(to: earlier, atomically: true, encoding: .utf8)
            let previous: [String: Any] = ["tool_use_id": "previous", "tool_name": "Write",
                                           "tool_input": ["file_path": earlier.path, "content": "From another turn."]]
            try receive("PreToolUse", previous)
            try receive("PostToolUse", previous)
            let contested = directory.appendingPathComponent("rival.md")
            try "Red".write(to: contested, atomically: true, encoding: .utf8)
            let contestedEdit: [String: Any] = ["tool_use_id": "colors", "tool_name": "Edit",
                                                "tool_input": ["file_path": contested.path, "old_string": "Red", "new_string": "Tan"]]
            try receive("PreToolUse", contestedEdit)
            try "Ash".write(to: contested, atomically: true, encoding: .utf8)
            try receive("PostToolUse", contestedEdit)
            let original = "Three crates."
            try receive("PreToolUse", ["tool_name": "Write", "tool_use_id": "crates"])
            try original.write(to: file, atomically: true, encoding: .utf8)
            try receive("PostToolUse", ["tool_name": "Write", "tool_use_id": "crates", "tool_input": ["file_path": file.path, "content": original]])
            harness.waitUntil("the source of the written note") { source()?.sessionID == session }
            XCTAssertEqual(source()?.context, .look("orchard deliveries"))
            XCTAssertNil(source("rival.md"), "a concurrent writer left different bytes")
            XCTAssertNil(source("prior.md"), "a write whose matching bytes predate its tool call has no receipt")

            shell.showWhatItKnows(kept.task)
            harness.waitUntil("the note and its conversation") { shell.projectMemoryPanel?.preview?.conversationButton.isHidden == false }
            let preview = try XCTUnwrap(shell.projectMemoryPanel?.preview)
            XCTAssertTrue(preview.sourceLabel.stringValue.hasPrefix("Learned today "))
            XCTAssertTrue(preview.sourceLabel.stringValue.hasSuffix("while keeping an eye on “orchard deliveries”"))
            let other = try XCTUnwrap(shell.workspaces.first { $0 !== kept.task })
            shell.switchToWorkspace(try XCTUnwrap(shell.workspaces.firstIndex { $0 === other }))
            preview.conversationButton.performClick(nil)
            harness.waitUntil("the session that wrote the note") {
                shell.activeWorkspace === kept.task && kept.task.columns[safe: kept.task.focusedIndex] === column
            }

            try receive("UserPromptSubmit", ["prompt": "Count them again"])
            let edited = "Five crates."
            let edit: [String: Any] = ["tool_name": "Edit", "tool_use_id": "recount",
                                       "tool_input": ["file_path": file.path, "old_string": "Three", "new_string": "Five"]]
            try receive("PreToolUse", edit)
            try edited.write(to: file, atomically: true, encoding: .utf8)
            XCTAssertNil(source(), "the previous look does not explain an edit")
            try receive("PostToolUse", edit)
            harness.waitUntil("the edit's own conversation") { source()?.sessionID == session }
            XCTAssertNil(source()?.context, "a later prompt cannot inherit the look")
            XCTAssertEqual(source()?.agentName, kept.task.title)

            let asked = AgentQuestion(id: "crates", to: other.id, toName: "Former name", agentUUID: kept.agentUUID,
                                      subject: "Pears", fields: [], askedAt: now, waitsForUser: false)
            let message = AgentWake.talk(.outcome(asked, .answered([.init(name: "crates", value: "eight")])), at: now)
            let peer = NiruxShellView.bannerName(of: other)
            let answer = message.prompt(now: now, timeZone: .current, other: peer)
            shell.type(message, saying: answer, into: column, of: kept.task, to: try XCTUnwrap(kept.pty.foregroundProcess(snapshot: ProcessSnapshot())), now: Date().timeIntervalSince1970)
            harness.waitUntil("the other agent’s answer") { kept.claude.input.contains(answer + "\u{1B}[201~\n") }
            try receive("UserPromptSubmit", ["prompt": answer])
            let reply = "Eight crates."
            try receive("PreToolUse", ["tool_name": "Write", "tool_use_id": "answer"])
            try reply.write(to: file, atomically: true, encoding: .utf8)
            try receive("PostToolUse", ["tool_name": "Write", "tool_use_id": "answer", "tool_input": ["file_path": file.path, "content": reply]])
            harness.waitUntil("the note learned from the answering agent") { source()?.context == .answer(peer) }

            let resumed = UUID().uuidString
            try noteHook("SessionStart", ["source": "resume"], session: resumed, from: kept, in: harness)
            try noteHook("UserPromptSubmit", ["prompt": "Count apples"], session: resumed, from: kept, in: harness)
            XCTAssertEqual(column.lastConfirmedClaudeSessionID(of: process), resumed)
            shell.showWhatItKnows(kept.task)
            harness.waitUntil("the answer's note") { preview.sourceLabel.stringValue.contains("while following up on") }
            preview.conversationButton.performClick(nil)
            harness.waitUntil("the previous conversation resumes in its own column") {
                harness.agentLaunches.contains { $0.hasPrefix("command claude --resume '\(session)'") }
            }
            XCTAssertFalse(kept.task.columns[safe: kept.task.focusedIndex] === column)

            let empty = state.appendingPathComponent("empty-history")
            shell.sessionLedger = AgentSessionLedger(stateDirectory: { empty })
            shell.showWhatItKnows(kept.task)
            harness.waitUntil("the pruned conversation") { preview.sourceLabel.stringValue.hasSuffix("Conversation no longer in Session History") }
            XCTAssertTrue(preview.sourceLabel.stringValue.contains("while following up on"))
            XCTAssertTrue(preview.conversationButton.isHidden)

            try "Written elsewhere.".write(to: file, atomically: true, encoding: .utf8)
            shell.showWhatItKnows(kept.task)
            harness.waitUntil("the changed note") { preview.textView.string == "Written elsewhere." }
            XCTAssertEqual(preview.sourceLabel.stringValue, "Source unknown")
            XCTAssertTrue(preview.conversationButton.isHidden)
        }
    }

    /// Another task's agent is told why it can't: only a kept one wakes.
    func testOnlyAKeptAgentNotesAWake() throws {
        try UIFlowHarness.run { harness in
            let kept = try keptAgent(harness)
            harness.shell.demoteResident(kept.task)
            let refused = try harness.callLeadTool(
                ResidentTools.wakeMe, ["at": local(Date().timeIntervalSince1970 + 86_400), "reason": "r"],
                from: kept.task, agentUUID: kept.agentUUID
            )
            XCTAssertTrue(refused.isError)
            XCTAssertTrue(refused.text.contains("Promote to Agent…"), refused.text)
            XCTAssertNil(kept.task.wake)
        }
    }

    /// Its wake is typed at its time into a free prompt, once; not before,
    /// nor over the user's draft, which its row says it waits for.
    func testAWakeIsTypedAtItsTimeIntoAFreePromptOnly() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let kept = try keptAgent(harness)
            let now = Date().timeIntervalSince1970
            kept.task.wake = AgentWake(at: now + 60, reason: "renewal")
            shell.checkAgentWakes(now: now)
            XCTAssertNotNil(kept.task.wake, "not its time")
            shell.sideEffects.willPressEnter = { $0.promptPatience = 0.3 }
            shell.checkAgentWakes(now: now + 60)
            harness.waitUntil("the wake in its prompt") { kept.claude.input.contains("You asked to wake for: renewal.") }
            XCTAssertTrue(kept.claude.input.hasPrefix("\u{1B}[200~[Nirux] "), kept.claude.input)
            XCTAssertNil(kept.task.wake, "spent")
            harness.waitUntil("the turn it starts is the wake's") { kept.column?.wakeTurn?.wokeAt == now + 60 }
            harness.waitUntil("nobody took it") { shell.toast?.message.contains("took its wake: it may still be in its prompt") == true }
            shell.checkAgentWakes(now: now + 120)
            XCTAssertEqual(kept.claude.input.components(separatedBy: "[Nirux]").count, 2, "once")
        }
    }

    func testAWakeWaitsForTheUsersDraft() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let kept = try keptAgent(harness)
            kept.pty.sendRaw("half a prompt")
            harness.waitUntil("the draft") { kept.pty.hasPromptDraft }
            let now = Date().timeIntervalSince1970
            kept.task.wake = AgentWake(at: now - 1, reason: "renewal")
            shell.checkAgentWakes(now: now)
            XCTAssertEqual(kept.task.wake, AgentWake(at: now - 1, reason: "renewal"), "still noted")
            XCTAssertEqual(try row(of: kept.task, in: shell).rowSummary.status.text, "Wake waits · prompt busy")
            XCTAssertFalse(kept.claude.typed.contains("[Nirux]"), kept.claude.typed)
        }
    }

    /// Right after a turn's end its Claude may still draw an offer: the wake
    /// goes once it would have, with no other turn's end.
    func testAWakeWaitsOutClaudesOffer() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let kept = try keptAgent(harness)
            kept.pty.offerSettleTime = 0.2
            shell.relayout(animated: false)
            try RecordedClaudeScreen.named("narrow 28").show(on: kept.pty)
            let claude = try XCTUnwrap(kept.pty.foregroundProcess(snapshot: ProcessSnapshot())).instance
            for name in [AgentHookEvent.Name.userPromptSubmit, .stop] {
                _ = kept.pty.applyAgentHook(AgentHookEvent(
                    kind: .claude, name: name, agentUUID: kept.agentUUID, sessionID: kept.agentUUID, emitterProcess: claude,
                    timestamp: Date().timeIntervalSince1970
                ), isUserFocused: false)
            }
            kept.task.wake = AgentWake(at: Date().timeIntervalSince1970 - 1, reason: "renewal")
            shell.typeMissionMessages()
            harness.waitUntil("the wake in its prompt") { kept.claude.input.contains("You asked to wake for: renewal.") }
        }
    }

    /// A dialog of its Claude's holds the wake: Enter would answer it.
    func testAWakeWaitsForAClaudeDialog() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let kept = try keptAgent(harness)
            let claude = try XCTUnwrap(kept.pty.foregroundProcess(snapshot: ProcessSnapshot())).instance
            for name in [AgentHookEvent.Name.userPromptSubmit, .permissionRequest] {
                _ = kept.pty.applyAgentHook(AgentHookEvent(
                    kind: .claude, name: name, agentUUID: kept.agentUUID, sessionID: kept.agentUUID, emitterProcess: claude,
                    toolName: name == .permissionRequest ? "Bash" : nil, timestamp: Date().timeIntervalSince1970
                ), isUserFocused: false)
            }
            XCTAssertNotNil(kept.pty.pendingAgentDialog)
            kept.task.wake = AgentWake(at: Date().timeIntervalSince1970 - 1, reason: "renewal")
            shell.checkAgentWakes()
            XCTAssertNotNil(kept.task.wake, "still noted")
            XCTAssertFalse(kept.claude.typed.contains("[Nirux]"), kept.claude.typed)
        }
    }

    /// Its last turn asked the user something: the wake waits for the
    /// answer, never on top of the question.
    func testAQuestionToTheUserHoldsTheWake() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let kept = try keptAgent(harness)
            let claude = try XCTUnwrap(kept.pty.foregroundProcess(snapshot: ProcessSnapshot()))
            var turnEnd: TurnEndRequest?
            for name in [AgentHookEvent.Name.userPromptSubmit, .stop] {
                turnEnd = kept.pty.applyAgentHook(AgentHookEvent(
                    kind: .claude, name: name, agentUUID: kept.agentUUID, sessionID: kept.agentUUID, emitterProcess: claude.instance,
                    finalMessage: name == .stop ? "Shall I renew it?" : nil, timestamp: Date().timeIntervalSince1970
                ), isUserFocused: false).turnEnd
            }
            _ = kept.pty.applyTurnEndVerdict(.asks(nil), for: try XCTUnwrap(turnEnd), isUserFocused: false)
            XCTAssertNotNil(kept.pty.agentQuestion(foreground: claude))
            kept.task.wake = AgentWake(at: Date().timeIntervalSince1970 - 1, reason: "renewal")
            shell.checkAgentWakes()
            XCTAssertNotNil(kept.task.wake, "still noted")
            XCTAssertFalse(kept.claude.typed.contains("[Nirux]"), kept.claude.typed)

            // Saved with its column, read or not: its row still asks after a relaunch.
            @MainActor func savedQuestion() -> String? {
                shell.persistedState().workspaces.first { $0.id == kept.task.id }?.columns.first { $0.agentUUID == kept.agentUUID }?.lastAgentQuestion
            }
            XCTAssertEqual(savedQuestion(), "Shall I renew it?")
            kept.pty.clearAgentAttention()
            XCTAssertNil(kept.pty.agentAttentionReason)
            XCTAssertEqual(savedQuestion(), "Shall I renew it?")
            // A dialog's question, open at the quit, the same.
            for name in [AgentHookEvent.Name.userPromptSubmit, .permissionRequest] {
                let tool = name == .permissionRequest ? "AskUserQuestion" : nil
                _ = kept.pty.applyAgentHook(AgentHookEvent(
                    kind: .claude, name: name, agentUUID: kept.agentUUID, sessionID: kept.agentUUID, emitterProcess: claude.instance,
                    toolName: tool, toolSummary: tool.map { _ in "Which plan?" }, toolKey: tool, timestamp: Date().timeIntervalSince1970
                ), isUserFocused: false)
            }
            XCTAssertEqual(savedQuestion(), "Which plan?")
        }
    }

    /// Until the first usage report, its week budget is unknown: no wake
    /// goes by itself.
    func testNoWakeGoesBeforeTheFirstUsageReport() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let kept = try keptAgent(harness)
            shell.usageMonitor = UsageMonitor(sources: UsageSources(home: harness.home), catalog: { UsageCatalog() })
            kept.task.wake = AgentWake(at: Date().timeIntervalSince1970 - 1, reason: "renewal")
            shell.checkAgentWakes()
            XCTAssertNotNil(kept.task.wake, "budget unknown")
            shell.usageMonitor = Self.monitor(harness)
            shell.checkAgentWakes()
            harness.waitUntil("the wake in its prompt") { kept.claude.input.contains("You asked to wake for: renewal.") }
        }
    }

    /// No kept agent, or a wake a day away: the minute's check reads no
    /// process, transcript or setting.
    func testNothingIsReadWhileNoWakeIsDue() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            var snapshots = 0
            func check() {
                shell.checkAgentWakes(snapshot: {
                    snapshots += 1
                    return ProcessSnapshot()
                })
            }
            check()
            let kept = try keptAgent(harness)
            check()
            kept.task.wake = AgentWake(at: Date().timeIntervalSince1970 + 86_400, reason: "renewal")
            check()
            XCTAssertEqual(snapshots, 0)
            kept.task.wake = AgentWake(at: Date().timeIntervalSince1970 - 1, reason: "renewal")
            check()
            XCTAssertEqual(snapshots, 1, "its time came")
        }
    }

    /// A start Nirux took for failed (its 12 seconds passed) did open on
    /// the wake: the wake went in, and isn't tried again.
    func testAStartThatAnsweredLateTookItsWake() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let now = Date().timeIntervalSince1970
            let wake = AgentWake(at: now - 20 * 60, reason: "renewal", failure: .init(at: now - 16 * 60, why: "Nirux couldn’t confirm claude started."))
            let kept = try keptAgent(harness, launchPrompt: "Handover. " + wake.prompt(now: now - 17 * 60, timeZone: .current))
            kept.task.wake = wake
            shell.checkAgentWakes(now: now)
            XCTAssertNil(kept.task.wake, "spent")
            XCTAssertEqual(kept.task.wokeAt, [now], "counted")
            XCTAssertFalse(kept.claude.typed.contains("[Nirux]"), "not typed again")
            XCTAssertEqual(harness.terminalRestarts, [], "nor started again")
            // The turn it opened on ended unseen: its row tells it woke, at the time it opened.
            let opened = try XCTUnwrap(kept.pty.foregroundProcess(snapshot: ProcessSnapshot())).instance.startedAt
            XCTAssertEqual(kept.task.last, AgentLast(at: opened, state: .unread))
            XCTAssertNil(kept.column?.wakeTurn, "the next turn to end is another's")
        }
    }

    /// Found while the turn it opened on still runs: that turn's end tells
    /// what the wake found.
    func testAStartFoundLateTellsWhatItsTurnFinds() throws {
        try startFoundLate(after: nil)
    }

    /// Once someone typed in its terminal the turn may be theirs: its row
    /// only says that it woke.
    func testAStartFoundLateAndTypedInOnlyTellsItWoke() throws {
        try startFoundLate { $0.sendRaw("x") }
    }

    private func startFoundLate(after touch: ((PtySession) -> Void)?) throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            AgentHookCenter.shared.resolver = { [weak shell] in shell?.resolveAgentColumn(uuid: $0) }
            addTeardownBlock { @MainActor in AgentHookCenter.shared.resolver = nil }
            let now = Date().timeIntervalSince1970
            let wake = AgentWake(at: now - 20 * 60, reason: "renewal", failure: .init(at: now - 16 * 60, why: "Nirux couldn’t confirm claude started."))
            let kept = try keptAgent(harness, launchPrompt: "Handover. " + wake.prompt(now: now - 17 * 60, timeZone: .current), firstTurnEnded: false)
            let column = try XCTUnwrap(kept.column)
            let typedIn = touch != nil
            touch?(kept.pty)
            kept.task.wake = wake
            shell.checkAgentWakes(now: now)
            XCTAssertNil(kept.task.wake, "spent")
            let opened = try XCTUnwrap(kept.pty.foregroundProcess(snapshot: ProcessSnapshot())).instance.startedAt
            XCTAssertEqual(column.wakeTurn?.wokeAt, typedIn ? nil : opened)
            XCTAssertEqual(kept.task.last, typedIn ? AgentLast(at: opened, state: .unread) : nil, "its turn still runs")
            try hook(.stop, of: column, in: shell)
            XCTAssertEqual(kept.task.last, AgentLast(at: opened, state: .unread))
        }
    }

    /// Its Claude, opened on a wake Nirux took for failed, notes its next
    /// one before Nirux looks again: the wake it replaces went, and counts.
    func testAWakeReplacedByTheClaudeItOpenedCounts() throws {
        try UIFlowHarness.run { harness in
            let now = Date().timeIntervalSince1970
            let wake = AgentWake(at: now - 5 * 60, reason: "renewal", failure: .init(at: now - 60, why: "Nirux couldn’t confirm claude started."))
            let kept = try keptAgent(harness, launchPrompt: "Handover. " + wake.prompt(now: now - 2 * 60, timeZone: .current), firstTurnEnded: false)
            let opened = try XCTUnwrap(kept.pty.foregroundProcess(snapshot: ProcessSnapshot())).instance.startedAt
            kept.task.wake = wake
            for days in [2.0, 3] {
                let noted = try harness.callLeadTool(
                    ResidentTools.wakeMe, ["at": withOffset(now + days * 86_400), "reason": "check-up"], from: kept.task, agentUUID: kept.agentUUID
                )
                XCTAssertFalse(noted.isError, noted.text)
                XCTAssertEqual(kept.task.wokeAt.count, 1, "the one it opened on, not the next it replaces")
                XCTAssertEqual(kept.column?.wakeTurn?.wokeAt, opened, "the turn that notes it is that wake's")
            }
        }
    }

    /// Two Claudes in the task: the wake goes to the one that noted it.
    func testAWakeGoesToTheColumnThatNotedIt() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let first = try keptAgent(harness)
            let second = try keptAgent(harness, in: first.task)
            let noted = try harness.callLeadTool(
                ResidentTools.wakeMe, ["at": local(Date().timeIntervalSince1970 + 3_600), "reason": "renewal"],
                from: first.task, agentUUID: second.agentUUID
            )
            XCTAssertFalse(noted.isError, noted.text)
            shell.checkAgentWakes(now: Date().timeIntervalSince1970 + 3_660)
            harness.waitUntil("the wake in its prompt") { second.claude.input.contains("You asked to wake for: renewal.") }
            XCTAssertFalse(first.claude.typed.contains("[Nirux]"))
        }
    }

    /// Gone cold in a terminal beside the task's worker, a Claude wakes in
    /// its conversation: a new one starts only in the worker.
    func testAColdClaudeBesideTheWorkerWakesInItsConversation() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let first = try keptAgent(harness)
            let second = try keptAgent(harness, in: first.task)
            let now = Date().timeIntervalSince1970
            shell.usageMonitor = Self.monitor(harness, [Self.conversation(second.agentUUID, of: second.task, context: 300_000, lastResponse: now)])
            second.task.wake = AgentWake(at: now - 60, reason: "renewal", agentUUID: second.agentUUID)
            shell.checkAgentWakes(now: now + 2 * UsageSummary.hourCacheLifetime)
            harness.waitUntil("the wake in its prompt") { second.claude.input.contains("for: renewal.") }
            XCTAssertEqual(harness.terminalRestarts, [])
        }
    }

    /// The Claude that noted it gone from its terminal (a shell there now),
    /// the wake goes to the task's worker, and nothing restarts.
    func testAWakeWhoseClaudeIsGoneGoesToTheTasksWorker() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let kept = try keptAgent(harness)
            let other = try XCTUnwrap(kept.task.columns.first { $0.agentUUID != kept.agentUUID })
            let pty = try XCTUnwrap(other.pty)
            harness.waitUntil("its shell in front") {
                guard let shellPID = pty.shellPID else { return false }
                return pty.foregroundProcess(snapshot: harness.shownReading())?.instance.pid == shellPID
            }
            kept.task.wake = AgentWake(at: Date().timeIntervalSince1970 - 60, reason: "renewal", agentUUID: try XCTUnwrap(other.agentUUID))
            shell.checkAgentWakes()
            harness.waitUntil("the wake in the worker's prompt") { kept.claude.input.contains("for: renewal.") }
            XCTAssertEqual(harness.terminalRestarts, [])
        }
    }

    /// Its terminal is the user's shell: a wake never launches Claude over
    /// it (that would hang up the user's jobs); its row says so, and Wake
    /// Now under it, the user's choice, starts it.
    func testAWakeNeverHangsUpTheUsersShell() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let task = try keptTask(harness)
            shell.usageMonitor = Self.monitor(harness)
            let pty = try XCTUnwrap(task.columns.first?.pty)
            harness.waitUntil("its shell in front") {
                guard let shellPID = pty.shellPID else { return false }
                return pty.foregroundProcess(snapshot: harness.shownReading())?.instance.pid == shellPID
            }
            task.wake = AgentWake(at: Date().timeIntervalSince1970 - 1, reason: "renewal")
            shell.checkAgentWakes()
            XCTAssertEqual(harness.terminalRestarts, [])
            XCTAssertNotNil(task.wake)
            let row = try row(of: task, in: shell)
            XCTAssertEqual(row.rowSummary.status.text, "Wake is due · Claude is closed")
            XCTAssertEqual(row.choice(.wake)?.title, NiruxShellView.wakeNowTitle)
            XCTAssertNotEqual(row.characterState, .asleep)
            // Its day's wakes spent: Wake Now still, never a Continue that would start Claude here unnamed.
            task.wokeAt = Array(repeating: Date().timeIntervalSince1970, count: AgentWake.dailyCap)
            shell.isSidebarExpanded = true
            shell.sidebar.isExpanded = true
            let spent = try self.row(of: task, in: shell)
            XCTAssertEqual(spent.rowSummary.status.text, "Wake is due · Claude is closed")
            XCTAssertEqual(spent.choice(.wake)?.title, NiruxShellView.wakeNowTitle)

            let claude = AgentStandIn()
            defer { claude.remove() }
            harness.restartedAgent = claude.command()
            let button = SidebarHitRegion.offer(workspaceIndex: spent.index, workspaceID: task.id, action: .wake)
            harness.waitUntil("Wake Now, armed, pressed") { shell.sidebar.pressApprovalButton(button) }
            harness.waitUntil("claude started") { harness.terminalRestarts.last?.contains("The user wakes you now.") == true }
            harness.waitUntil("the wake spent") { task.wake == nil }
        }
    }

    /// A Mission's task with two terminals, the one that noted its wake
    /// closed: the wake is its worker's, which is at the user's shell. Its
    /// row reads that column, as the wake does: no Continue, which would
    /// start Claude over the shell.
    func testARowReadsTheColumnItsWakeGoesTo() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            shell.usageMonitor = Self.monitor(harness)
            let folder = harness.home + "/Nirux Tasks/Watch"
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            let workspaceID = UUID().uuidString
            let mission = try XCTUnwrap(MissionStore.shared.create(MissionCreationRequest(
                id: UUID().uuidString, parentWorkspaceID: UUID().uuidString, parentAgentUUID: UUID().uuidString,
                childWorkspaceID: workspaceID, childAgentUUID: UUID().uuidString, childAgentKind: "claude", branch: "watch"
            ), enabled: true))
            shell.addWorkspace(
                title: "Watch", cwd: folder, profileID: WorkspaceProfile.defaultID, workspaceID: workspaceID,
                initialAgentUUID: mission.childAgentUUID, missionID: mission.id, taskFolder: folder
            )
            let task = try XCTUnwrap(shell.workspaces.first { $0.id == workspaceID })
            XCTAssertTrue(shell.workspaceStore.setResident(at: try XCTUnwrap(shell.workspaces.firstIndex { $0 === task }), true))
            let pty = try XCTUnwrap(task.columns.first?.pty)
            task.addColumn(cwd: folder)
            harness.waitUntil("its worker's shell in front") {
                guard let shellPID = pty.shellPID else { return false }
                return pty.foregroundProcess(snapshot: harness.shownReading())?.instance.pid == shellPID
            }
            let now = Date().timeIntervalSince1970
            task.wokeAt = Array(repeating: now, count: AgentWake.dailyCap)
            task.wake = AgentWake(at: now - 1, reason: "renewal", agentUUID: UUID().uuidString)
            let row = try row(of: task, in: shell)
            XCTAssertEqual(row.rowSummary.status.text, "Wake is due · Claude is closed")
            XCTAssertEqual(row.choice(.wake)?.title, NiruxShellView.wakeNowTitle)
        }
    }

    /// Nirux relaunched: its Claude waits to be resumed. Warm, the wake
    /// resumes its conversation, then goes in at its free prompt.
    func testAPausedAgentResumesItsConversationThenWakes() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let (task, column) = try pausedAgent(harness, session: "s1")
            shell.usageMonitor = Self.monitor(harness, [Self.conversation("s1", of: task, context: 40_000, lastResponse: Date().timeIntervalSince1970 - 600)])
            let claude = AgentStandIn()
            defer { claude.remove() }
            var launches: [String] = []
            shell.sideEffects.startRestoredAgent = { [weak column] started, command, _ in
                launches.append(command)
                if started === column { started.startShell(command: claude.command()) }
            }
            task.wake = AgentWake(at: Date().timeIntervalSince1970 - 60, reason: "renewal", agentUUID: column.agentUUID)
            shell.checkAgentWakes()
            XCTAssertEqual(launches.count, 1)
            XCTAssertTrue(launches.first?.contains("--resume 's1'") == true, launches.joined())
            XCTAssertEqual(harness.terminalRestarts, [], "no new conversation")
            XCTAssertNotNil(task.wake, "it goes in at its prompt")

            let pty = try XCTUnwrap(column.pty)
            harness.waitUntil("its claude") { pty.runningAgent(snapshot: harness.shownReading()) == .claude }
            column.onAgentAttention = { _ in }
            _ = try endFirstTurn(of: column, session: "s1", source: "resume")
            shell.checkAgentWakes()
            harness.waitUntil("the wake in its prompt") { claude.input.contains("for: renewal.") }
        }
    }

    /// What it had asked before the relaunch stays on its row: its wake waits
    /// for the user to open it, as behind a question it asks while running.
    func testAQuestionFromBeforeARelaunchHoldsTheWake() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let (task, column) = try pausedAgent(harness, session: "s1", asked: "Shall I renew it?")
            shell.usageMonitor = Self.monitor(harness)
            task.wake = AgentWake(at: Date().timeIntervalSince1970 - 60, reason: "renewal", agentUUID: column.agentUUID)
            shell.checkAgentWakes()
            XCTAssertEqual(harness.restoredAgentLaunches, [])
            XCTAssertTrue(column.isAwaitingResume)
            XCTAssertEqual(try row(of: task, in: shell).rowSummary.status.text, "Needs you · Shall I renew it?")
            shell.wakeNow(task)
            XCTAssertEqual(harness.restoredAgentLaunches, [])
            XCTAssertEqual(shell.toast?.message, "“Health” wakes once it rests: it is working, or its prompt holds a draft, a dialog or a question.")
        }
    }

    /// A turn that ended before the relaunch, saved as waiting on the user
    /// as a question is, holds nothing: its wake goes.
    func testAFinishedTurnFromBeforeARelaunchHoldsNothing() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let (task, column) = try pausedAgent(harness, session: "s1", lastStatus: .needsAttention)
            shell.usageMonitor = Self.monitor(harness)
            task.wake = AgentWake(at: Date().timeIntervalSince1970 - 60, reason: "renewal", agentUUID: column.agentUUID)
            XCTAssertNotEqual(try row(of: task, in: shell).rowSummary.status.text, "Needs you · a question")
            shell.checkAgentWakes()
            XCTAssertEqual(harness.restoredAgentLaunches.count, 1, "its wake resumed it")
        }
    }

    /// Resume All Sessions lets a cut turn go on, as Wake Now does, but not
    /// while Nirux Cloud holds its task.
    func testResumeAllLetsATurnTheQuitCutGoOn() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let (task, column) = try pausedAgent(harness, session: "s1", cut: true)
            shell.cloudMoves[task.id] = .init(direction: .returning, step: "Fetching")
            XCTAssertFalse(shell.resumeAllDeferredAgents())
            XCTAssertTrue(column.isAwaitingResume, "Nirux Cloud holds it")
            shell.cloudMoves[task.id] = nil
            XCTAssertTrue(shell.resumeAllDeferredAgents())
            XCTAssertFalse(column.isAwaitingResume)
            XCTAssertEqual(shell.pendingLeadNotices.map(\.text), ["[Nirux Mission] " + RelaunchResume.continueText])
            XCTAssertEqual(task.wokeAt, [], "the user's press")
        }
    }

    /// Nirux quit in the middle of its turn: once the week's usage is read,
    /// its conversation resumes and it is told once to go on, counted in its
    /// day as a wake is.
    func testATurnTheQuitCutGoesOnAsAWakeDoes() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let (task, column) = try pausedAgent(harness, session: "s1", cut: true)
            let second = UUID().uuidString
            task.addColumn(
                deferredAgent: DeferredAgentLaunch(launch: .claude(resume: .session("s2"), mode: .default), title: nil, lastStatus: .working, goesOn: true),
                agentUUID: second, cwd: task.cwd
            )
            task.columns.last?.onAgentAttention = { _ in }
            let now = Date().timeIntervalSince1970
            shell.checkAgentWakes(now: now)
            XCTAssertEqual(harness.restoredAgentLaunches, [], "the week's usage isn't read yet")
            XCTAssertEqual(
                harness.paletteCommands().first { $0.title == NiruxShellView.wakeNowTitle }?.subtitle, "Let “Health” go on now", "⌘P lets it go"
            )
            shell.usageMonitor = Self.monitor(harness)
            shell.resumingTasks.insert(task.id)
            shell.checkAgentWakes(now: now)
            XCTAssertEqual(harness.restoredAgentLaunches, [], "its task switches CLI")
            shell.resumingTasks.remove(task.id)
            for gone: ReferenceWritableKeyPath<WorkspaceState, Bool> in [\.isClosing, \.isInactive] {
                task[keyPath: gone] = true
                shell.checkAgentWakes(now: now)
                XCTAssertEqual(harness.restoredAgentLaunches, [], "its task closes, or is archived")
                task[keyPath: gone] = false
            }
            shell.checkAgentWakes(now: now)
            XCTAssertEqual(harness.restoredAgentLaunches.count, 2, "both its Claudes")
            XCTAssertTrue(harness.restoredAgentLaunches.first?.contains("--resume 's1'") == true, harness.restoredAgentLaunches.joined())
            XCTAssertEqual(shell.pendingLeadNotices.map(\.text), Array(repeating: "[Nirux Mission] " + RelaunchResume.continueText, count: 2))
            XCTAssertEqual(shell.pendingLeadNotices.map(\.agentUUID), [try XCTUnwrap(column.agentUUID), second])
            XCTAssertEqual(shell.pendingLeadNotices.map(\.forSessionID), ["s1", "s2"], "for the conversation each resumed")
            XCTAssertEqual(task.wokeAt, [now], "one go-on")
            shell.checkAgentWakes(now: now)
            XCTAssertEqual(shell.pendingLeadNotices.count, 2, "once")
        }
    }

    /// Past its space's week budget, the cut turn waits as a wake does: its
    /// row says so, and its budget's Continue lets it go.
    func testTheWeekBudgetHoldsATurnTheQuitCut() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let (task, column) = try pausedAgent(harness, session: "s1", cut: true)
            let now = Date().timeIntervalSince1970
            let monitor = UsageMonitor(sources: UsageSources(home: harness.home), catalog: { UsageCatalog() })
            monitor.report = UsageReport(sessions: [UsageSession(
                key: UsageSessionKey(.claude, "spent"),
                attribution: UsageAttribution(spaceID: WorkspaceProfile.defaultID, taskID: task.id),
                events: [UsageEvent(timestamp: now - 60, model: "claude-opus-5-5", counts: TokenCounts(input: 30_000_000))]
            )], now: now)
            shell.usageMonitor = monitor
            shell.taskBudgets = [WorkspaceProfile.defaultID: SpaceDefaults.defaultTaskBudget]
            shell.checkAgentWakes(now: now)
            XCTAssertTrue(column.isAwaitingResume, "held")
            let held = try row(of: task, in: shell)
            XCTAssertEqual(held.rowSummary.status.text, "Needs you · over budget")
            XCTAssertEqual(held.rowSummary.mark, .needsYou)
            XCTAssertNotNil(held.choice(.budget(.keepGoing)))

            shell.takeBudgetChoice(.keepGoing, workspaceID: task.id)
            shell.checkAgentWakes(now: now)
            XCTAssertFalse(column.isAwaitingResume)
            XCTAssertEqual(shell.pendingLeadNotices.map(\.text), ["[Nirux Mission] " + RelaunchResume.continueText])
            XCTAssertEqual(task.wokeAt, [now])
        }
    }

    /// Past the day's wakes too: its row says so, and Continue under it
    /// lets the cut turn go, uncounted.
    func testTheDaysWakesHoldATurnTheQuitCut() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let (task, column) = try pausedAgent(harness, session: "s1", cut: true)
            let now = Date().timeIntervalSince1970
            shell.usageMonitor = Self.monitor(harness)
            // The row reads the clock, maybe past a midnight by then: a day's on each side.
            let woke = [now, now + 60].flatMap { Array(repeating: $0, count: AgentWake.dailyCap) }
            task.wokeAt = woke
            shell.checkAgentWakes(now: now)
            XCTAssertTrue(column.isAwaitingResume, "held")
            shell.isSidebarExpanded = true
            shell.sidebar.isExpanded = true
            let held = try row(of: task, in: shell)
            XCTAssertEqual(held.rowSummary.status.text, "Needs you · \(AgentWake.dailyCap) wakes today")
            XCTAssertEqual(held.rowSummary.mark, .needsYou)
            XCTAssertEqual(held.choice(.wake)?.title, SidebarWakeOffer.pastDailyCap.button)
            // Its menu lets it go; Cancel Wake is for a wake it noted.
            @MainActor func menu() throws -> [String] {
                shell.sidebar.workspaceActionMenu(workspaceIndex: try row(of: task, in: shell).index, columnIndex: nil).items.map(\.title)
            }
            XCTAssertTrue(try menu().contains(NiruxShellView.wakeNowTitle))
            XCTAssertFalse(try menu().contains(NiruxShellView.cancelWakeTitle))
            XCTAssertTrue(harness.paletteCommandTitles().contains(NiruxShellView.wakeNowTitle), "⌘P too")
            XCTAssertFalse(harness.paletteCommandTitles().contains(NiruxShellView.cancelWakeTitle))
            task.wake = AgentWake(at: now + 3_600, reason: "renewal")
            XCTAssertTrue(try menu().contains(NiruxShellView.cancelWakeTitle))
            XCTAssertEqual(harness.paletteCommands().first { $0.title == NiruxShellView.wakeNowTitle }?.subtitle, "Let “Health” go on now",
                           "it lets the held turn go first")
            XCTAssertEqual(try row(of: task, in: shell).rowSummary.status.text, "Needs you · \(AgentWake.dailyCap) wakes today", "before its next wake")
            task.wake = nil

            let button = SidebarHitRegion.offer(workspaceIndex: held.index, workspaceID: task.id, action: .wake)
            harness.waitUntil("Continue, armed, pressed") { shell.sidebar.pressApprovalButton(button) }
            harness.waitUntil("its conversation resumed") { !column.isAwaitingResume }
            XCTAssertEqual(shell.pendingLeadNotices.map(\.text), ["[Nirux Mission] " + RelaunchResume.continueText])
            XCTAssertEqual(task.wokeAt, woke, "the user's own isn't counted")
        }
    }

    /// Its conversation open in another terminal, or its task on Nirux
    /// Cloud, nothing goes; in another terminal, it rests as a task's does.
    func testATurnTheQuitCutRestsWhileAnotherTerminalRunsItsConversation() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let (task, column) = try pausedAgent(harness, session: "s1", cut: true)
            shell.cloudMoves[task.id] = .init(direction: .returning, step: "Fetching")
            task.wake = AgentWake(at: Date().timeIntervalSince1970 + 3_600, reason: "renewal")
            shell.wakeNow(task)
            XCTAssertFalse(shell.cutColumns(of: task).isEmpty, "Nirux Cloud holds it")
            XCTAssertEqual(
                shell.toast?.message,
                "Nirux can't resume “Health” now: its task is on Nirux Cloud or switching CLI, or its conversation couldn't start."
            )
            XCTAssertEqual(task.wake?.byUser, false, "the press was for the cut turn")
            task.wake = nil
            shell.cloudMoves[task.id] = nil
            column.layoutWithHeader(width: 600, height: 400)
            let notice = ShellExitedOverlay.Content.notResumed(processName: "claude", summary: "claude session · last seen working", goesOn: true)
            XCTAssertEqual(column.deferredAgentOverlay?.content, notice)
            _ = try keptAgent(harness, in: task, session: "s1")
            shell.wakeNow(task)
            XCTAssertEqual(shell.toast?.message, "“Health” rests: another terminal runs its conversation.")
            shell.checkAgentWakes(now: Date().timeIntervalSince1970)
            XCTAssertTrue(column.isAwaitingResume)
            XCTAssertTrue(shell.cutColumns(of: task).isEmpty)
            XCTAssertEqual(column.deferredAgentOverlay?.content, .notResumed(processName: "claude", summary: "claude session · last seen working"))
            XCTAssertEqual(harness.restoredAgentLaunches, [])
            XCTAssertTrue(shell.pendingLeadNotices.isEmpty)
        }
    }

    /// Paused and cold as the Lead's rule reads it (an hour at rest with a
    /// heavy context, its space allowing): a new conversation opens on the
    /// wake.
    func testAPausedAgentGoneColdWakesInANewConversation() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let (task, column) = try pausedAgent(harness, session: "s1")
            let now = Date().timeIntervalSince1970
            shell.usageMonitor = Self.monitor(harness, [Self.conversation("s1", of: task, context: 300_000, lastResponse: now - 7_200)])
            var launches: [String] = []
            shell.sideEffects.startRestoredAgent = { _, command, _ in launches.append(command) }
            let fresh = AgentStandIn()
            defer { fresh.remove() }
            harness.restartedAgent = fresh.command()
            task.wake = AgentWake(at: now - 60, reason: "renewal", agentUUID: column.agentUUID)
            shell.checkAgentWakes(now: now)
            harness.waitUntil("the fresh claude's launch") { harness.terminalRestarts.contains { $0.contains("You asked to wake") } }
            XCTAssertEqual(launches, [], "its old conversation stays closed")
            harness.waitUntil("the wake spent") { task.wake == nil }
            let opened = try XCTUnwrap(column.pty?.foregroundProcess(snapshot: ProcessSnapshot())).instance.startedAt
            XCTAssertEqual(column.wakeTurn?.wokeAt, opened)

            // The turn its new Claude opened on ends, nobody at its terminal: its row tells it woke.
            AgentHookCenter.shared.resolver = { [weak shell] in shell?.resolveAgentColumn(uuid: $0) }
            addTeardownBlock { @MainActor in AgentHookCenter.shared.resolver = nil }
            harness.waitUntil("its new claude") { column.pty?.runningAgent(snapshot: harness.shownReading()) == .claude }
            for name in [AgentHookEvent.Name.sessionStart, .userPromptSubmit, .stop] { try hook(name, of: column, in: shell) }
            XCTAssertNil(column.wakeTurn)
            XCTAssertEqual(task.last, AgentLast(at: opened, state: .unread))
        }
    }

    /// A hook event of `column`'s Claude, through the app's drain; a turn's end `saying` its last message.
    private func hook(
        _ name: AgentHookEvent.Name, of column: ColumnState, in shell: NiruxShellView, saying message: String? = nil,
        at timestamp: TimeInterval = Date().timeIntervalSince1970
    ) throws {
        let agentUUID = try XCTUnwrap(column.agentUUID)
        let claude = try XCTUnwrap(column.pty?.foregroundProcess(snapshot: ProcessSnapshot()))
        let applied = AgentHookCenter.shared.dispatch(AgentHookEvent(
            kind: .claude, name: name, agentUUID: agentUUID, sessionID: agentUUID, emitterProcess: claude.instance,
            source: name == .sessionStart ? "startup" : nil, finalMessage: message, timestamp: timestamp
        ))
        shell.applyAgentHookEvents([try XCTUnwrap(applied)])
    }

    // MARK: - Whose turn ends

    /// A wake typed into a kept agent's prompt, the status lines on: the
    /// turn it starts runs. `writer` says what a wake found.
    private func typedWake(_ harness: UIFlowHarness) throws -> (kept: Kept, column: ColumnState, writer: WakeWriter, wokeAt: TimeInterval) {
        let shell = harness.shell
        let writer = WakeWriter()
        AgentHookCenter.shared.resolver = { [weak shell] in shell?.resolveAgentColumn(uuid: $0) }
        AgentHookCenter.shared.turnStatusWriter = writer
        addTeardownBlock { @MainActor in (AgentHookCenter.shared.resolver, AgentHookCenter.shared.turnStatusWriter) = (nil, nil) }
        let kept = try keptAgent(harness)
        let column = try XCTUnwrap(kept.column)
        let now = Date().timeIntervalSince1970
        kept.task.wake = AgentWake(at: now - 1, reason: "renewal")
        shell.checkAgentWakes(now: now)
        harness.waitUntil("the turn it starts is the wake's") { column.wakeTurn?.wokeAt == now }
        try hook(.userPromptSubmit, of: column, in: shell)
        return (kept, column, writer, now)
    }

    /// Typed at its time, the status lines on: its turn's end tells what it
    /// found, whatever another conversation's hook took in meanwhile, or
    /// its own before it woke or after its turn ended, and though Claude
    /// ignored an Esc of Nirux's.
    func testATypedWakesTurnTellsWhatItFound() throws {
        try UIFlowHarness.run { harness in
            let (kept, column, writer, wokeAt) = try typedWake(harness)
            let mailbox = MissionWaitHook.mailbox
            let endedAt = Date().timeIntervalSince1970 + 2
            let claims = [("other", UUID().uuidString, endedAt - 1), ("before", kept.agentUUID, wokeAt - 1), ("after", kept.agentUUID, endedAt + 1)]
            for (id, conversation, claimedAt) in claims {
                XCTAssertTrue(try mailbox.post(.init(id: id, text: "Where do you stand?", postedAt: wokeAt - 2, transcriptOffset: nil), to: conversation))
                XCTAssertEqual(try mailbox.claim(conversation, at: claimedAt).map(\.id), [id])
            }
            let front = try XCTUnwrap(kept.pty.foregroundProcess(snapshot: harness.shownReading()))
            kept.pty.noteInterruptIgnored(promptAt: try XCTUnwrap(kept.pty.sendInterrupt(keepingInFront: front.instance)))
            try hook(.stop, of: column, in: harness.shell, saying: "Both quotes are in.", at: endedAt)
            let found = AgentLast(at: wokeAt, state: .unread, words: "Both quotes are in")
            harness.waitUntil("what it found") { kept.task.last == found }
            XCTAssertEqual(kept.task.last, found)
            XCTAssertEqual(writer.wakeRuns, 1)
        }
    }

    /// Nirux's own Esc stops its turn, with no Stop and no key: its row says
    /// at once that it woke, and the turn that ends next isn't the wake's.
    func testAWakesTurnNiruxStoppedOnlyTellsItWoke() throws {
        try UIFlowHarness.run { harness in
            let (kept, column, writer, wokeAt) = try typedWake(harness)
            let sentAt = Date()
            let front = try XCTUnwrap(kept.pty.foregroundProcess(snapshot: harness.shownReading()))
            let promptAt = try XCTUnwrap(kept.pty.sendInterrupt(keepingInFront: front.instance))
            let shown = Date(timeInterval: 1, since: sentAt).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
            let transcript = harness.root + "/kept.jsonl"
            try (#"{"type":"user","timestamp":"\#(shown)","message":{"role":"user","content":"[Request interrupted by user]"}}"# + "\n")
                .write(toFile: transcript, atomically: true, encoding: .utf8)
            harness.shell.followInterrupt(
                .init(column: column, pty: kept.pty, transcript: transcript, offset: 0, sentAt: sentAt, promptAt: promptAt)
            ) { _, _ in }
            harness.waitUntil("its row says that it woke") { kept.task.last == AgentLast(at: wokeAt, state: .unread) }
            XCTAssertNil(column.wakeTurn)
            // A message a hook brings starts the next turn, with no key.
            try hook(.userPromptSubmit, of: column, in: harness.shell)
            try hook(.stop, of: column, in: harness.shell, saying: "Told the Lead where it stands.")
            XCTAssertEqual(kept.task.last, AgentLast(at: wokeAt, state: .unread))
            XCTAssertEqual(writer.wakeRuns, 0)
        }
    }

    /// A message its waiter hook took in during its turn came with no key:
    /// its last words may answer that one.
    func testAWakesTurnThatTookAMessageOnlyTellsItWoke() throws {
        try UIFlowHarness.run { harness in
            let (kept, column, writer, wokeAt) = try typedWake(harness)
            let mailbox = MissionWaitHook.mailbox
            XCTAssertTrue(try mailbox.post(.init(id: "tell", text: "Where do you stand?", postedAt: wokeAt, transcriptOffset: nil), to: kept.agentUUID))
            let endedAt = Date().timeIntervalSince1970 + 2
            XCTAssertEqual(try mailbox.claim(kept.agentUUID, at: endedAt - 1).map(\.id), ["tell"])
            try hook(.stop, of: column, in: harness.shell, saying: "Told the Lead where it stands.", at: endedAt)
            XCTAssertEqual(kept.task.last, AgentLast(at: wokeAt, state: .unread))
            XCTAssertEqual(writer.wakeRuns, 0)
        }
    }

    /// Its Enter never went (a key meanwhile): no turn is the wake's, and
    /// its row says at once that it woke.
    func testAWakeLeftInItsPromptOnlyTellsItWoke() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let kept = try keptAgent(harness)
            let column = try XCTUnwrap(kept.column)
            let claude = try XCTUnwrap(kept.pty.foregroundProcess(snapshot: ProcessSnapshot()))
            shell.sideEffects.willPressEnter = { $0.sendRaw("x") }
            let now = Date().timeIntervalSince1970
            let wake = AgentWake(at: now - 1, reason: "renewal")
            kept.task.wake = wake
            shell.type(wake, saying: "Renew it", into: column, of: kept.task, to: claude, now: now)
            harness.waitUntil("its row says it woke") { kept.task.last == AgentLast(at: now, state: .unread) }
            XCTAssertEqual(kept.task.last, AgentLast(at: now, state: .unread))
            XCTAssertNil(column.wakeTurn)
            XCTAssertEqual(kept.task.wokeAt, [now])
        }
    }

    /// A kept task whose Claude waits to be resumed in conversation
    /// `session`, as after a relaunch.
    private func pausedAgent(
        _ harness: UIFlowHarness, session: String, cut: Bool = false, asked: String? = nil, lastStatus: PersistedAgentStatus? = nil
    ) throws -> (WorkspaceState, ColumnState) {
        let task = try keptTask(harness)
        let agentUUID = UUID().uuidString
        task.addColumn(
            deferredAgent: DeferredAgentLaunch(
                launch: .claude(resume: .session(session), mode: .default), title: nil, lastStatus: lastStatus ?? (cut ? .working : .idle), asked: asked,
                goesOn: cut
            ),
            agentUUID: agentUUID, cwd: task.cwd
        )
        let column = try XCTUnwrap(task.columns.first { $0.agentUUID == agentUUID })
        // A turn's end would post a system notification, which xctest can't.
        column.onAgentAttention = { _ in }
        return (task, column)
    }

    /// Its time comes during a turn: the wake waits, and goes once that
    /// turn ends, through the app's hook drain, before the minute's check.
    func testAWakeDueDuringATurnGoesAtItsEnd() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            AgentHookCenter.shared.resolver = { [weak shell] in shell?.resolveAgentColumn(uuid: $0) }
            addTeardownBlock { @MainActor in AgentHookCenter.shared.resolver = nil }
            let kept = try keptAgent(harness)
            let column = try XCTUnwrap(kept.column)
            @MainActor func hook(_ name: AgentHookEvent.Name) throws { try self.hook(name, of: column, in: shell) }
            try hook(.sessionStart)
            try hook(.userPromptSubmit)
            kept.task.wake = AgentWake(at: Date().timeIntervalSince1970 - 1, reason: "renewal")
            shell.checkAgentWakes()
            XCTAssertNotNil(kept.task.wake, "it works")
            try hook(.stop)
            harness.waitUntil("the wake in its prompt") { kept.claude.input.contains("You asked to wake for: renewal.") }

            // The turn the wake starts ends, the status lines off: its row says it woke, and something may be new.
            harness.waitUntil("the turn it starts is the wake's") { kept.column?.wakeTurn != nil }
            try hook(.userPromptSubmit)
            try hook(.stop)
            XCTAssertNil(kept.column?.wakeTurn)
            XCTAssertEqual(kept.task.last?.state, .unread)
            let last = try XCTUnwrap(try row(of: kept.task, in: shell).last)
            XCTAssertTrue(last.line.hasPrefix("Last: today "), last.line)
            XCTAssertFalse(last.line.contains(" · "), "no words: \(last.line)")
        }
    }

    /// Nirux closed or the Mac asleep at its time: the wake is typed once
    /// on return, saying so.
    func testAMissedWakeIsCaughtUpOnce() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let kept = try keptAgent(harness)
            let now = Date().timeIntervalSince1970
            kept.task.wake = AgentWake(at: now - 1_800, reason: "renewal")
            shell.checkAgentWakes(now: now)
            harness.waitUntil("the wake in its prompt") { kept.claude.input.contains("Your wake waited: it is ") }
            XCTAssertNil(kept.task.wake)
            shell.checkAgentWakes(now: now + 60)
            XCTAssertEqual(kept.claude.input.components(separatedBy: "[Nirux]").count, 2, "once")
        }
    }

    /// Past its space's week budget, the wake waits and its row says so;
    /// Wake Now goes all the same, and Cancel Wake drops it.
    func testTheWeekBudgetHoldsAWakeButWakeNowGoes() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let kept = try keptAgent(harness)
            let now = Date().timeIntervalSince1970
            let monitor = UsageMonitor(sources: UsageSources(home: harness.home), catalog: { UsageCatalog() })
            monitor.report = UsageReport(sessions: [UsageSession(
                key: UsageSessionKey(.claude, "spent"),
                attribution: UsageAttribution(spaceID: WorkspaceProfile.defaultID, taskID: kept.task.id),
                events: [UsageEvent(timestamp: now - 60, model: "claude-opus-5-5", counts: TokenCounts(input: 30_000_000))]
            )], now: now)
            shell.usageMonitor = monitor
            shell.taskBudgets = [WorkspaceProfile.defaultID: SpaceDefaults.defaultTaskBudget]
            XCTAssertTrue(shell.isOverBudget(kept.task))
            kept.task.wake = AgentWake(at: now - 1, reason: "renewal")
            shell.checkAgentWakes(now: now)
            XCTAssertNotNil(kept.task.wake, "held")
            // Amber: only the user lets it go, with its budget's Continue under its row.
            let held = try row(of: kept.task, in: shell)
            XCTAssertEqual(held.rowSummary.status.text, "Needs you · over budget")
            XCTAssertEqual(held.rowSummary.mark, .needsYou)
            XCTAssertEqual(held.characterState, .asking)
            XCTAssertNotNil(held.choice(.budget(.keepGoing)))
            XCTAssertFalse(kept.claude.typed.contains("[Nirux]"))

            shell.wakeNow(kept.task)
            harness.waitUntil("the wake in its prompt") { kept.claude.input.contains("[Nirux] The user wakes you now.") }
            XCTAssertNil(kept.task.wake)
            kept.task.wake = AgentWake(at: now + 3_600, reason: "renewal")
            shell.cancelWake(of: kept.task)
            XCTAssertNil(kept.task.wake)
            // Its budget's Continue lets the next ones go.
            XCTAssertEqual(shell.wakeHold(of: kept.task, now: now), .overBudget)
            shell.takeBudgetChoice(.keepGoing, workspaceID: kept.task.id)
            XCTAssertNil(shell.wakeHold(of: kept.task, now: now))
        }
    }

    /// Its pull request rides a merge train, here one another Nirux runs:
    /// its due wake waits, its row says so, and it goes once the train ends.
    func testAWakeWaitsForItsPullRequestsMergeTrain() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let kept = try keptAgent(harness)
            let now = Date().timeIntervalSince1970
            kept.task.prInfo = Self.pullRequest(.open)
            guard shell.mergeQueueLockFolder.path.hasPrefix(harness.root + "/") else { return XCTFail("the Mac's own locks") }
            let queue = shell.mergeQueue(projectID: kept.task.profileID, repository: MQ.widgets)
            var engine = MergeQueue.Engine(settings: MQ.settings(), entries: [MQ.entry(4, head: MQ.sha("a"))])
            _ = engine.handle(.start, now: 0)
            MergeQueue.SavedQueue(engine: engine, dryRun: false, savedAt: Date()).save(to: try XCTUnwrap(queue.files?.state))
            let lock = try XCTUnwrap(MergeQueueLock.acquire(repository: MQ.widgets, folder: shell.mergeQueueLockFolder))
            var released = false
            defer { if !released { lock.release() } }
            queue.reloadSaved()
            XCTAssertTrue(queue.runsElsewhere)

            kept.task.wake = AgentWake(at: now - 1, reason: "renewal")
            XCTAssertEqual(shell.wake(kept.task, now: now, snapshot: ProcessSnapshot()), .hold)
            XCTAssertNotNil(kept.task.wake)
            shell.isSidebarExpanded = true
            shell.sidebar.isExpanded = true
            let held = try row(of: kept.task, in: shell)
            XCTAssertEqual(held.rowSummary.status.text, "Waits for the merge train")
            XCTAssertNotEqual(held.rowSummary.mark, .needsYou, "it ends by itself")
            XCTAssertFalse(kept.claude.typed.contains("[Nirux]"))
            kept.task.prInfo = Self.pullRequest(.merged)
            XCTAssertEqual(shell.wakeHold(of: kept.task, now: now), .mergeTrain, "the train can still be checking the merge")
            kept.task.prInfo = Self.pullRequest(.open)

            lock.release()
            released = true
            queue.reloadSaved()
            XCTAssertFalse(queue.runsElsewhere)
            shell.checkAgentWakes(now: now)
            harness.waitUntil("the wake in its prompt") { kept.claude.input.contains("for: renewal.") }
            XCTAssertNil(kept.task.wake)
        }
    }

    /// Its pull request merged: its next wake tells it, once, to start its
    /// next change on a new branch; kept across a relaunch.
    func testItsNextWakeSaysItsPullRequestMergedOnce() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let kept = try keptAgent(harness)
            let now = Date().timeIntervalSince1970
            kept.task.prInfo = Self.pullRequest(.merged)
            kept.task.wake = AgentWake(at: now - 1, reason: "renewal")
            shell.checkAgentWakes(now: now)
            let note = "Your pull request #4 merged: start your next change on a new branch from the freshly fetched base, not on this one."
            harness.waitUntil("the wake, then the note, in its prompt") { kept.claude.input.contains("wake_me. " + note) }
            harness.waitUntil("told") { kept.task.mergeTold == 4 }
            XCTAssertNil(shell.mergedNote(of: kept.task), "once")
            XCTAssertEqual(shell.persistedState().workspaces.first { $0.id == kept.task.id }?.mergeTold, 4)
            shell.saveState()
            shell.restoreState()
            XCTAssertEqual(shell.workspaces.first { $0.id == kept.task.id }?.mergeTold, 4, "across a relaunch")
        }
    }

    private static func pullRequest(_ state: GitHub.PullRequestState) -> PRInfo {
        PRInfo(
            number: 4, state: state, isDraft: false, ciStatus: nil, checks: [], reviewDecision: nil, mergeable: nil,
            url: "https://github.com/\(MQ.widgets.ownerAndName)/pull/4", additions: nil, deletions: nil, changedFiles: nil
        )
    }

    /// Its day's last wake goes and counts; the next one waits, its prompt
    /// free or not.
    func testTheDaysLastWakeGoesAndTheNextWaits() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let kept = try keptAgent(harness)
            let now = Date().timeIntervalSince1970
            kept.task.wokeAt = Array(repeating: now, count: AgentWake.dailyCap - 1)
            kept.task.wake = AgentWake(at: now - 1, reason: "the last")
            shell.checkAgentWakes(now: now)
            harness.waitUntil("the last in its prompt, counted") {
                kept.claude.input.contains("for: the last.") && kept.task.wokeAt.count == AgentWake.dailyCap
            }
            XCTAssertNil(kept.task.wake)

            kept.task.wake = AgentWake(at: now - 1, reason: "one more")
            XCTAssertEqual(shell.wake(kept.task, now: now, snapshot: ProcessSnapshot()), .hold)
            XCTAssertNotNil(kept.task.wake)
            XCTAssertEqual(kept.task.wokeAt.count, AgentWake.dailyCap)
        }
    }

    /// Past the day's wakes its row says so, and Continue on its card lets
    /// the wake go as Wake Now does, uncounted; the count outlives a
    /// relaunch and starts again another day.
    func testContinueLetsAWakePastTheDaysGo() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let kept = try keptAgent(harness)
            let now = Date().timeIntervalSince1970
            // The row reads the clock, maybe past a midnight by then: a day's on each side.
            let woke = [now, now + 60].flatMap { Array(repeating: $0, count: AgentWake.dailyCap) }
            kept.task.wokeAt = woke
            kept.task.wake = AgentWake(at: now - 1, reason: "renewal")
            shell.checkAgentWakes(now: now)
            XCTAssertNotNil(kept.task.wake, "held")
            shell.isSidebarExpanded = true
            shell.sidebar.isExpanded = true
            let held = try row(of: kept.task, in: shell)
            XCTAssertEqual(held.rowSummary.status.text, "Needs you · \(AgentWake.dailyCap) wakes today")
            XCTAssertEqual(held.rowSummary.mark, .needsYou)
            XCTAssertEqual(held.choice(.wake)?.title, SidebarWakeOffer.pastDailyCap.button)
            XCTAssertFalse(kept.claude.typed.contains("[Nirux]"))

            let button = SidebarHitRegion.offer(workspaceIndex: held.index, workspaceID: kept.task.id, action: .wake)
            harness.waitUntil("Continue, armed, pressed") { shell.sidebar.pressApprovalButton(button) }
            harness.waitUntil("the wake in its prompt") { kept.claude.input.contains("[Nirux] The user wakes you now.") }
            XCTAssertNil(kept.task.wake)
            XCTAssertEqual(kept.task.wokeAt, woke, "the user's own isn't counted")

            shell.saveState()
            shell.restoreState()
            let restored = try XCTUnwrap(shell.workspaces.first { $0.id == kept.task.id })
            XCTAssertEqual(restored.wokeAt, woke, "read back at launch")
            XCTAssertEqual(shell.wakeHold(of: restored, now: now), .dailyCap)
            XCTAssertNil(shell.wakeHold(of: restored, now: now + 2 * 86_400), "another day")
        }
    }

    /// wake_me tells an agent that had its day's wakes that this one waits;
    /// one for another day doesn't.
    func testWakeMeSaysAWakePastTheDaysWaits() throws {
        try UIFlowHarness.run { harness in
            let kept = try keptAgent(harness)
            let soon = (Date().timeIntervalSince1970 / 60).rounded(.down) * 60 + 20 * 60
            // On the wake's own day, whichever side of midnight it falls.
            kept.task.wokeAt = Array(repeating: soon, count: AgentWake.dailyCap)
            let held = try harness.callLeadTool(
                ResidentTools.wakeMe, ["at": withOffset(soon), "reason": "renewal"], from: kept.task, agentUUID: kept.agentUUID
            )
            XCTAssertTrue(held.text.hasSuffix("the wake waits until the user lets it go, or for midnight."), held.text)
            let later = try harness.callLeadTool(
                ResidentTools.wakeMe, ["at": withOffset(soon + 2 * 86_400), "reason": "renewal"], from: kept.task, agentUUID: kept.agentUUID
            )
            XCTAssertFalse(later.isError, later.text)
            XCTAssertFalse(later.text.contains("the wake waits"), later.text)
        }
    }

    /// Rested past Claude's hour-long cache with a heavy context, as the
    /// Lead's rule reads cold, it wakes in a new conversation that opens on
    /// the wake.
    func testAColdAgentWakesInANewConversation() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let kept = try keptAgent(harness)
            let fresh = AgentStandIn()
            defer { fresh.remove() }
            harness.restartedAgent = fresh.command()
            let now = Date().timeIntervalSince1970
            shell.usageMonitor = Self.monitor(harness, [Self.conversation(kept.agentUUID, of: kept.task, context: 300_000, lastResponse: now)])
            kept.task.wake = AgentWake(at: now - 60, reason: "renewal")
            shell.checkAgentWakes(now: now + 2 * UsageSummary.hourCacheLifetime)
            harness.waitUntil("the fresh claude's launch") { harness.terminalRestarts.contains { $0.contains("You asked to wake") } }
            let launch = try XCTUnwrap(harness.terminalRestarts.last)
            XCTAssertTrue(launch.contains("for: renewal."), launch)
            XCTAssertFalse(launch.contains("Continue the existing Nirux task"), "the wake opens it")
            harness.waitUntil("the wake spent") { kept.task.wake == nil }
            XCTAssertEqual(kept.task.wokeAt.count, 1, "counted")
            XCTAssertFalse(kept.claude.typed.contains("[Nirux]"), "not typed into the old conversation")
        }
    }

    /// Rested two hours with a light context: not cold as the Lead's rule
    /// reads it, the wake goes on in its conversation.
    func testAnAgentAtRestWithALightContextWakesInItsConversation() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let kept = try keptAgent(harness)
            let now = Date().timeIntervalSince1970
            shell.usageMonitor = Self.monitor(harness, [Self.conversation(kept.agentUUID, of: kept.task, context: 40_000, lastResponse: now)])
            kept.task.wake = AgentWake(at: now - 60, reason: "renewal")
            shell.checkAgentWakes(now: now + 2 * UsageSummary.hourCacheLifetime)
            harness.waitUntil("the wake in its prompt") { kept.claude.input.contains("for: renewal.") }
            XCTAssertEqual(harness.terminalRestarts, [])
        }
    }

    // MARK: Keep an Eye On…

    /// Promote to Agent…'s card says it wakes when something is due only
    /// where Claude Code runs: Nirux wakes no other agent.
    func testThePromoteCardPromisesWakesWhereClaudeRuns() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let kept = try keptAgent(harness)
            shell.demoteResident(kept.task)
            shell.requestResidentPromotion(of: kept.task)
            let card = try XCTUnwrap(shell.promoteCard)
            XCTAssertTrue(card.noteLabel.stringValue.contains(" It wakes when something is due. "), card.noteLabel.stringValue)
            card.cancel()
        }
    }

    /// Keep an Eye On… on its row: what and how often, in a sheet; its row
    /// then says it, asleep until the look. At its time the look is typed
    /// as a wake is, before a later wake of its own, and the next look is
    /// noted; a relaunch keeps it.
    func testKeepAnEyeOnNotesALookThatComesBack() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let kept = try keptAgent(harness)
            @MainActor func menu() throws -> NSMenu {
                shell.updateSidebar()
                return shell.sidebar.workspaceActionMenu(workspaceIndex: try row(of: kept.task, in: shell).index, columnIndex: nil)
            }
            harness.perform([NiruxShellView.keepAnEyeTitle], in: try menu())
            let sheet = try XCTUnwrap(shell.keepAnEyeSheet)
            XCTAssertIdentical(harness.window.attachedSheet, sheet.window)
            XCTAssertEqual(sheet.titleLabel.stringValue, "What should “Health” keep an eye on?")
            XCTAssertEqual(sheet.keepButton?.isEnabled, false, "nothing said yet")
            harness.type(String(repeating: "a", count: AgentWake.maxReasonLength + 1), into: sheet.whatField)
            XCTAssertEqual(sheet.keepButton?.isEnabled, false)
            XCTAssertEqual(sheet.statusLabel.stringValue, "At most \(AgentWake.maxReasonLength) characters: it shows on its row.")
            harness.type("new quotes", into: sheet.whatField)
            XCTAssertEqual(sheet.statusLabel.stringValue, "")
            sheet.rhythmControl.selectedSegment = 2
            let before = Date().timeIntervalSince1970
            try XCTUnwrap(sheet.keepButton).performClick(nil)
            XCTAssertFalse(sheet.isOpen, sheet.statusLabel.stringValue)
            let look = try XCTUnwrap(kept.task.watch)
            XCTAssertEqual(look.reason, "new quotes")
            XCTAssertEqual(look.every, .hour)
            XCTAssertEqual(look.agentUUID, kept.agentUUID, "its Claude's")
            XCTAssertTrue(look.at > before && look.at <= Date().timeIntervalSince1970 + 3_600, "the next hour")
            XCTAssertEqual(Calendar.current.component(.minute, from: Date(timeIntervalSince1970: look.at)), 0)
            let rhythm = try XCTUnwrap(look.rhythm(timeZone: .current, locale: .current))
            XCTAssertEqual(shell.toast?.message, "“Health” keeps an eye on “new quotes”, \(rhythm).")
            let asleep = try row(of: kept.task, in: shell)
            XCTAssertEqual(asleep.watch, "Keeps an eye on: new quotes")
            XCTAssertTrue(asleep.rowSummary.status.text.hasSuffix(" · every hour"), asleep.rowSummary.status.text)
            XCTAssertEqual(asleep.characterState, .asleep)
            let titles = try menu().items.map(\.title)
            XCTAssertTrue(titles.contains(NiruxShellView.stopKeepingAnEyeTitle))
            XCTAssertFalse(titles.contains(NiruxShellView.keepAnEyeTitle))
            XCTAssertTrue(titles.contains(NiruxShellView.wakeNowTitle))
            XCTAssertFalse(titles.contains(NiruxShellView.cancelWakeTitle), "no wake of its own to cancel")

            kept.task.wake = AgentWake(at: look.at + 600, reason: "renewal")
            XCTAssertTrue(try row(of: kept.task, in: shell).rowSummary.status.text.hasSuffix(" · every hour"), "the first of the two")
            // Its own, earlier, failed and waits to try again: it holds back no look.
            let own = AgentWake(at: look.at - 300, reason: "renewal", failure: .init(at: look.at - 60, why: "Nirux couldn’t confirm claude started."))
            kept.task.wake = own
            shell.checkAgentWakes(now: look.at - 60)
            XCTAssertEqual(kept.task.watch, look, "not its time")
            shell.checkAgentWakes(now: look.at)
            harness.waitUntil("the look in its prompt") { kept.claude.input.contains("The user has you keep an eye, every hour, on: new quotes.") }
            XCTAssertEqual(kept.task.watch, look.again(after: look.at, timeZone: .current), "the next one noted")
            XCTAssertGreaterThan(kept.task.watch?.at ?? 0, look.at)
            XCTAssertEqual(kept.task.wake, own, "its own waits to try again")
            harness.waitUntil("the turn it starts is the look's") { kept.column?.wakeTurn?.wokeAt == look.at }
            XCTAssertEqual(kept.task.wokeAt, [], "the user's: not counted")

            let next = kept.task.watch
            shell.saveState()
            shell.restoreState()
            XCTAssertEqual(try XCTUnwrap(shell.workspaces.first { $0.id == kept.task.id }).watch, next, "read back at launch")
        }
    }

    /// A start Nirux took for failed did open on the look: it went, and
    /// the next is noted.
    func testAStartThatAnsweredLateTookItsLook() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let now = Date().timeIntervalSince1970
            let look = AgentWake(
                at: now - 20 * 60, reason: "new quotes", failure: .init(at: now - 16 * 60, why: "Nirux couldn’t confirm claude started."), every: .hour
            )
            let kept = try keptAgent(harness, launchPrompt: "Handover. " + look.prompt(now: now - 17 * 60, timeZone: .current))
            kept.task.watch = look
            shell.checkAgentWakes(now: now)
            XCTAssertEqual(kept.task.watch, look.again(after: now, timeZone: .current), "the next one noted")
            XCTAssertEqual(kept.task.wokeAt, [], "the user's: not counted")
            XCTAssertFalse(kept.claude.typed.contains("[Nirux]"), "not typed again")
            XCTAssertEqual(harness.terminalRestarts, [], "nor started again")
        }
    }

    /// Stop Keeping an Eye, and Demote to Task, drop its look with a banner
    /// offering Undo, which notes it again unless another was noted since;
    /// Cancel Wake drops its own wake only. Closing it says the look ends.
    func testALookIsStoppedApartFromItsOwnWake() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let task = try keptTask(harness)
            let now = Date().timeIntervalSince1970
            let look = AgentWake(at: now + 3_600, reason: "new quotes", every: .morning)
            (task.wake, task.watch) = (AgentWake(at: now + 7_200, reason: "renewal"), look)
            shell.cancelWake(of: task)
            XCTAssertNil(task.wake)
            XCTAssertEqual(task.watch, look)
            shell.dismissBanner()
            // One look at a time, and only while it is kept: the sheet says why not.
            XCTAssertEqual(shell.keepAnEye(task, on: "the garden", every: .hour, now: now), "“Health” keeps an eye on something already.")
            XCTAssertEqual(task.watch, look)

            shell.stopKeepingAnEye(task)
            XCTAssertNil(task.watch)
            XCTAssertEqual(shell.banner?.message, "“Health” stops keeping an eye")
            try XCTUnwrap(shell.banner).buttons[0].performClick(nil)
            XCTAssertEqual(task.watch, look)
            shell.stopKeepingAnEye(task)
            let newer = AgentWake(at: now + 60, reason: "the garden", every: .hour)
            task.watch = newer
            try XCTUnwrap(shell.banner).buttons[0].performClick(nil)
            XCTAssertEqual(task.watch, newer)
            XCTAssertEqual(shell.toast?.message, NiruxShellView.nothingUndone(task.title))

            task.watch = look
            shell.demoteResident(task)
            XCTAssertNil(task.watch, "a task let go keeps an eye on nothing")
            XCTAssertEqual(shell.banner?.message, "“Health” is a task again · it stops keeping an eye")
            try XCTUnwrap(shell.banner).buttons[0].performClick(nil)
            XCTAssertEqual(task.watch, look)
            shell.demoteResident(task)
            XCTAssertEqual(shell.keepAnEye(task, on: "the garden", every: .hour, now: now), "“Health” isn't kept anymore.")
            XCTAssertNil(task.watch)
            XCTAssertEqual(
                NiruxShellView.closedAgentDetails(wake: nil, watch: look),
                ["It stops keeping an eye on “new quotes”.", "Its conversations stay in Session History."]
            )
        }
    }

    /// Wake Now on a look, its terminal at its shell, starts Claude on it;
    /// the next look stays at its rhythm.
    func testWakeNowSendsALook() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let task = try keptTask(harness)
            let look = try XCTUnwrap(AgentWake.look(on: "new quotes", every: .morning, now: Date().timeIntervalSince1970, timeZone: .current))
            task.watch = look
            let subtitle = try XCTUnwrap(shell.wakePaletteActions(task).first?.subtitle)
            XCTAssertTrue(subtitle.hasPrefix("“Health” looks now, then on "), subtitle)
            let claude = AgentStandIn()
            defer { claude.remove() }
            harness.restartedAgent = claude.command()
            harness.waitUntil("its shell in front") {
                guard let pty = task.columns.first?.pty, let shellPID = pty.shellPID else { return false }
                return pty.foregroundProcess(snapshot: harness.shownReading())?.instance.pid == shellPID
            }
            shell.wakeNow(task)
            harness.waitUntil("claude started on it") {
                harness.terminalRestarts.last?.contains("The user wakes you now. The user has you keep an eye, every morning, on: new quotes.") == true
            }
            harness.waitUntil("its next look noted") { task.watch.map { !$0.byUser && $0.at >= look.at } == true }
            XCTAssertEqual(task.watch?.reason, "new quotes")
        }
    }

    func testAnAgentNiruxCannotWakeTakesNoLook() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let task = try keptTask(harness)
            shell.requestWatch(for: task)
            XCTAssertNil(shell.keepAnEyeSheet)
            XCTAssertEqual(shell.toast?.message, "Open Claude Code, Codex or Antigravity in “Health” first: its looks go to it.")
            let grok = AgentStandIn()
            addTeardownBlock { grok.remove() }
            task.addColumn(command: grok.command(named: "grok"), agentUUID: UUID().uuidString, cwd: task.cwd)
            let pty = try XCTUnwrap(task.columns.last?.pty)
            harness.waitUntil("its Grok") { pty.runningAgent(snapshot: harness.shownReading()) == .grok }
            shell.requestWatch(for: task)
            XCTAssertNil(shell.keepAnEyeSheet)
            XCTAssertNil(harness.window.attachedSheet)
            XCTAssertEqual(shell.toast?.message, "Nirux cannot wake \(CodingAgent.grok.productName) in “Health”.")
            let ran = try XCTUnwrap(task.columns.last?.agentUUID)
            task.watch = AgentWake(at: Date().timeIntervalSince1970 - 60, reason: "new quotes", agentUUID: ran, every: .hour)
            XCTAssertEqual(try row(of: task, in: shell).rowSummary.status.text, "Wake waits · \(CodingAgent.grok.productName) runs there")
        }
    }

    /// Beside another agent's terminal, its looks go to its one Claude
    /// Code; with two, Keep an Eye On… says why not.
    func testALookGoesToItsOneClaude() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let kept = try keptAgent(harness)
            let agy = AgentStandIn()
            addTeardownBlock { agy.remove() }
            kept.task.addColumn(command: agy.command(named: "agy"), agentUUID: UUID().uuidString, cwd: kept.task.cwd)
            let agyPTY = try XCTUnwrap(kept.task.columns.last?.pty)
            harness.waitUntil("its Antigravity") { agyPTY.runningAgent(snapshot: harness.shownReading()) == .agy }
            XCTAssertNil(shell.keepAnEye(kept.task, on: "new quotes", every: .hour, now: Date().timeIntervalSince1970))
            let look = try XCTUnwrap(kept.task.watch)
            XCTAssertEqual(look.agentUUID, kept.agentUUID)
            shell.checkAgentWakes(now: look.at)
            harness.waitUntil("the look in its Claude's prompt") { kept.claude.input.contains("on: new quotes.") }
            XCTAssertFalse(agy.typed.contains("[Nirux]"), "nor in Antigravity’s")

            shell.stopKeepingAnEye(kept.task)
            shell.dismissBanner()
            let second = AgentStandIn()
            addTeardownBlock { second.remove() }
            kept.task.addColumn(command: second.command(), agentUUID: UUID().uuidString, cwd: kept.task.cwd)
            let secondPTY = try XCTUnwrap(kept.task.columns.last?.pty)
            harness.waitUntil("a second claude") { secondPTY.runningAgent(snapshot: harness.shownReading()) == .claude }
            shell.requestWatch(for: kept.task)
            XCTAssertNil(shell.keepAnEyeSheet)
            XCTAssertEqual(shell.toast?.message, "“Health” has several terminals that can take a look: close all but one, so its looks go to one.")
        }
    }

    func testCodexLookKeepsItsColumnAndWaitsForItsThread() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let task = try keptTask(harness)
            let agent = AgentStandIn()
            defer { agent.remove() }
            let uuid = UUID().uuidString
            task.addColumn(command: agent.command(named: "codex", launchPrompt: "Read the schedule."), agentUUID: uuid, cwd: task.cwd)
            let column = try XCTUnwrap(task.columns.last)
            let pty = try XCTUnwrap(column.pty)
            harness.waitUntil("Codex in its column") { pty.runningAgent(snapshot: harness.shownReading()) == .codex }
            let folder = ProjectMemory.locate(folder: task.cwd, home: harness.home, environment: [:]).directory
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try "Claude’s note".write(to: folder.appendingPathComponent("cedar.md"), atomically: true, encoding: .utf8)
            shell.showWhatItKnows(task)
            harness.waitUntil("Codex memory explanation") { shell.projectMemoryPanel?.model?.agentCLI == .codex }
            let memory = try XCTUnwrap(shell.projectMemoryPanel?.model)
            XCTAssertNil(memory.knowledge.memory)
            XCTAssertEqual(memory.notice, "Codex keeps no notes in Claude Code’s memory folder.")
            let panel = try XCTUnwrap(shell.projectMemoryPanel)
            panel.showAddSheet()
            XCTAssertEqual(panel.addSheet?.scopePopup.itemTitles, [ProjectMemory.Scope.always.title])
            panel.addSheet?.cancel()
            let now = Date().timeIntervalSince1970
            let codex = try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot()))
            shell.usageMonitor = Self.monitor(harness)
            XCTAssertNil(shell.keepAnEye(task, on: "the schedule", every: .hour, now: now))
            let look = try XCTUnwrap(task.watch)
            XCTAssertEqual(look.cli, .codex)
            XCTAssertEqual(look.agentUUID, uuid)
            var requests: [CodexQueue.Request] = []
            shell.sideEffects.queueCodexMessage = { request, done in requests.append(request); done(.queued) }
            let report = { (state: AgentProgramStatus.State) in
                pty.onProgramStatus?(AgentProgramStatus(state: state, kind: nil, message: nil, agent: .codex))
            }
            report(.idle)
            shell.checkAgentWakes(now: look.at)
            XCTAssertTrue(requests.isEmpty)
            report(.working)
            let session = UUID().uuidString
            _ = column.captureCodexSession(sessionID: session, soleInputDigest: CodexLaunch.promptDigest("Read the schedule."),
                                           emitterProcess: codex.instance, snapshot: ProcessSnapshot())
            report(.idle)
            shell.checkAgentWakes(now: look.at)
            XCTAssertTrue(requests.isEmpty, "the running thread must also be recorded for this task")
            harness.recordCodexThread(session, of: task, in: column)
            report(.working)
            let beside = try keptAgent(harness, in: task)
            shell.checkAgentWakes(now: look.at)
            XCTAssertTrue(requests.isEmpty)
            report(.done)
            shell.missionWaits.codexQueuing.insert(column.id)
            shell.checkAgentWakes(now: look.at)
            XCTAssertTrue(requests.isEmpty, "a Mission handoff owns the queue")
            shell.missionWaits.codexQueuing.remove(column.id)
            task.prInfo = Self.pullRequest(.open)
            let lock = try XCTUnwrap(MergeQueueLock.acquire(repository: MQ.widgets, folder: shell.mergeQueueLockFolder))
            XCTAssertEqual(shell.wake(task, now: look.at, snapshot: ProcessSnapshot()), .hold)
            XCTAssertTrue(requests.isEmpty)
            lock.release()
            shell.usageMonitor = Self.monitor(harness, [Self.conversation("spent", of: task, context: 30_000_000, lastResponse: now)])
            shell.taskBudgets = [task.profileID: SpaceDefaults.defaultTaskBudget]
            XCTAssertEqual(shell.wake(task, now: look.at, snapshot: ProcessSnapshot()), .hold)
            XCTAssertTrue(requests.isEmpty)
            shell.usageMonitor = Self.monitor(harness)
            task.wokeAt = Array(repeating: look.at, count: AgentWake.dailyCap)
            shell.checkAgentWakes(now: look.at)
            XCTAssertTrue(requests.isEmpty)
            shell.wakeNow(task)
            let request = try XCTUnwrap(requests.first)
            XCTAssertEqual(request.thread, session)
            XCTAssertTrue(request.message.contains("The user wakes you now."))
            XCTAssertTrue(request.message.contains("on: the schedule."))
            XCTAssertEqual(task.watch?.cli, .codex)
            XCTAssertEqual(task.watch?.agentUUID, uuid)
            XCTAssertEqual(task.wokeAt.count, AgentWake.dailyCap)
            XCTAssertTrue(beside.claude.typed.isEmpty)
            XCTAssertTrue(agent.typed.isEmpty)
            shell.stopKeepingAnEye(task)
            XCTAssertNotNil(shell.keepAnEye(task, on: "the schedule", every: .hour, now: now), "two eligible terminals")
        }
    }

    func testCodexWakeRetriesRefusalButNeverAnUnconfirmedHandoff() throws {
        try UIFlowHarness.run { harness in
            let task = try keptTask(harness)
            let shell = harness.shell
            let agent = AgentStandIn()
            defer { agent.remove() }
            let id = UUID().uuidString
            let thread = UUID().uuidString
            task.addColumn(command: agent.command(named: "codex", arguments: ["resume", thread]), agentUUID: id, cwd: task.cwd)
            let column = try XCTUnwrap(task.columns.last)
            let pty = try XCTUnwrap(column.pty)
            harness.waitUntil("resumed Codex") { pty.runningAgent(snapshot: harness.shownReading()) == .codex }
            pty.onProgramStatus?(.init(state: .idle, kind: nil, message: nil, agent: .codex))
            let due = Date().timeIntervalSince1970 + 3600
            harness.recordCodexThread(thread, of: task, in: column)
            let noted = try harness.callLeadTool(ResidentTools.wakeMe, ["at": local(due), "reason": "check cedar"], from: task, agentUUID: id, callerThreadID: thread)
            XCTAssertFalse(noted.isError, noted.text)
            XCTAssertEqual(task.wake?.cli, .codex)
            // Its original terminal is gone. The resumed worker takes the wake.
            task.wake?.agentUUID = UUID().uuidString
            shell.usageMonitor = Self.monitor(harness)
            var requests: [CodexQueue.Request] = []
            var finish: (@MainActor @Sendable (CodexQueue.Outcome) -> Void)?
            shell.sideEffects.queueCodexMessage = { request, done in requests.append(request); finish = done }
            shell.checkAgentWakes(now: due)
            shell.checkAgentWakes(now: due)
            XCTAssertEqual(requests.map(\.thread), [thread])
            try XCTUnwrap(finish)(.refused("thread busy"))
            XCTAssertEqual(task.wake?.failure?.why, "thread busy")
            XCTAssertTrue(task.wokeAt.isEmpty)
            shell.checkAgentWakes(now: due + 1)
            XCTAssertEqual(requests.count, 1)
            shell.checkAgentWakes(now: due + AgentWake.retryAfter + 1)
            try XCTUnwrap(finish)(.unconfirmed)
            XCTAssertNil(task.wake)
            XCTAssertEqual(task.wokeAt.count, 1)
            XCTAssertTrue(shell.toast?.message.contains("may have queued") == true)
            shell.checkAgentWakes(now: due + 2 * AgentWake.retryAfter)
            XCTAssertEqual(requests.count, 2)
            XCTAssertTrue(agent.typed.isEmpty)
        }
    }

    /// Codex's queue starts nothing where an Esc of Nirux's stopped it.
    func testACodexWakeWaitsForTheTurnAfterAnEsc() throws {
        try UIFlowHarness.run { harness in
            let task = try keptTask(harness)
            let folder = URL(fileURLWithPath: harness.root + "/codex")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let printer = AgentPrinter(folder: folder)
            let (id, thread) = (UUID().uuidString, UUID().uuidString)
            task.addColumn(command: try printer.command(named: "codex", arguments: "resume \(thread)"), agentUUID: id, cwd: task.cwd)
            let column = try XCTUnwrap(task.columns.last)
            let pty = try XCTUnwrap(column.pty)
            harness.waitUntil("resumed Codex") { pty.runningAgent(snapshot: harness.shownReading()) == .codex }
            let front = try XCTUnwrap(pty.foregroundProcess(snapshot: harness.shownReading()))
            @MainActor func says(_ state: String) throws {
                let before = pty.saidChanges
                try printer.say(AgentPrinter.status("state=\(state):app=codex"))
                harness.waitUntil(state) { pty.saidChanges > before }
            }
            try says("working")
            harness.recordCodexThread(thread, of: task, in: column)
            let due = Date().timeIntervalSince1970 + 3600
            let noted = try harness.callLeadTool(ResidentTools.wakeMe, ["at": local(due), "reason": "check cedar"], from: task, agentUUID: id, callerThreadID: thread)
            XCTAssertFalse(noted.isError, noted.text)
            harness.shell.usageMonitor = Self.monitor(harness)
            var queued = 0
            harness.shell.sideEffects.queueCodexMessage = { _, _ in queued += 1 }
            XCTAssertTrue(pty.pressEsc(keepingInFront: front.instance))
            try says("idle")
            harness.waitUntil("at rest") { pty.codexQueueRefusal(runningSince: due, snapshot: ProcessSnapshot()) == nil }
            harness.shell.checkAgentWakes(now: due)
            XCTAssertEqual(queued, 0)
            try says("working")
            try says("done")
            harness.waitUntil("its turn over") { pty.codexQueueRefusal(runningSince: due, snapshot: ProcessSnapshot()) == nil }
            harness.shell.checkAgentWakes(now: due + 1)
            XCTAssertEqual(queued, 1)
        }
    }

    func testCodexWakeWaitsWhenTheFallbackWorkerRunsClaude() throws {
        try UIFlowHarness.run { harness in
            let kept = try keptAgent(harness)
            let shell = harness.shell
            let now = Date().timeIntervalSince1970
            let wake = AgentWake(at: now, reason: "check cedar", agentUUID: UUID().uuidString, cli: .codex)
            kept.task.wake = wake
            XCTAssertNil(shell.wake(kept.task, now: now, snapshot: ProcessSnapshot()))
            XCTAssertEqual(shell.wakeState(wake, of: kept.task, now: now, snapshot: ProcessSnapshot()), .blocked(why: "Claude Code runs there"))
            XCTAssertEqual(kept.task.wake, wake)
            XCTAssertTrue(kept.claude.typed.isEmpty)
            XCTAssertTrue(harness.terminalRestarts.isEmpty)
        }
    }

    func testWakeFromANewCodexThreadWaitsForThatThread() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let task = try keptTask(harness)
            let agent = AgentStandIn()
            defer { agent.remove() }
            let original = UUID().uuidString, caller = UUID().uuidString, uuid = UUID().uuidString
            task.addColumn(command: agent.command(named: "codex", arguments: ["resume", original]), agentUUID: uuid, cwd: task.cwd)
            let column = try XCTUnwrap(task.columns.last)
            let pty = try XCTUnwrap(column.pty)
            harness.waitUntil("the original Codex thread") { pty.runningAgent(snapshot: harness.shownReading()) == .codex }
            pty.onProgramStatus?(.init(state: .idle, kind: nil, message: nil, agent: .codex))
            shell.usageMonitor = Self.monitor(harness)
            var requests: [CodexQueue.Request] = []
            shell.sideEffects.queueCodexMessage = { request, done in requests.append(request); done(.queued) }
            let due = Date().timeIntervalSince1970 + 3600
            let arguments = ["at": local(due), "reason": "check the schedule"]
            let unidentified = try harness.callLeadTool(ResidentTools.wakeMe, arguments, from: task, agentUUID: uuid)
            XCTAssertTrue(unidentified.isError)
            XCTAssertNil(task.wake)
            let foreign = try XCTUnwrap(shell.workspaces.first { $0 !== task })
            let other = try XCTUnwrap(foreign.columns.first)
            harness.recordCodexThread(caller, of: foreign, in: other)
            let wrong = try harness.callLeadTool(ResidentTools.wakeMe, arguments, from: task, agentUUID: uuid, callerThreadID: caller)
            XCTAssertTrue(wrong.isError)
            XCTAssertTrue(wrong.text.contains("no record"))
            XCTAssertNil(task.wake)
            harness.recordCodexThread(caller, of: task, in: column)
            let noted = try harness.callResidentMCPTool(ResidentTools.wakeMe, arguments, from: task, agentUUID: uuid, thread: caller)
            XCTAssertFalse(noted.isError, noted.text)
            let wake = try XCTUnwrap(task.wake)
            XCTAssertEqual(wake.callerThread, .session(caller))
            shell.checkAgentWakes(now: due)
            XCTAssertTrue(requests.isEmpty)
            XCTAssertEqual(task.wake, wake)
            XCTAssertEqual(shell.wakeState(wake, of: task, now: due, snapshot: ProcessSnapshot()),
                           .blocked(why: "resume the Codex thread that requested this wake"))

            let resumed = AgentStandIn()
            defer { resumed.remove() }
            task.addColumn(command: resumed.command(named: "codex", arguments: ["resume", caller]), cwd: task.cwd)
            let second = try XCTUnwrap(task.columns.last?.pty)
            harness.waitUntil("the caller resumed beside the original terminal") { second.runningAgent(snapshot: harness.shownReading()) == .codex }
            second.onProgramStatus?(.init(state: .idle, kind: nil, message: nil, agent: .codex))
            shell.checkAgentWakes(now: due)
            XCTAssertEqual(requests.map(\.thread), [caller])
            XCTAssertNil(task.wake)
        }
    }

    func testABlockedLookLeavesTheNextCodexWakeDeliverable() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let task = try keptTask(harness)
            let agent = AgentStandIn()
            defer { agent.remove() }
            let thread = UUID().uuidString, uuid = UUID().uuidString
            task.addColumn(command: agent.command(named: "codex", arguments: ["resume", thread]), agentUUID: uuid, cwd: task.cwd)
            let pty = try XCTUnwrap(task.columns.last?.pty)
            harness.waitUntil("the Codex worker") { pty.runningAgent(snapshot: harness.shownReading()) == .codex }
            pty.onProgramStatus?(.init(state: .done, kind: nil, message: nil, agent: .codex))
            let now = Date().timeIntervalSince1970
            let look = AgentWake(at: now - 60, reason: "old schedule", agentUUID: uuid, every: .hour)
            task.watch = look
            harness.recordCodexThread(thread, of: task, in: try XCTUnwrap(task.columns.last))
            task.wake = AgentWake(at: now, reason: "new schedule", agentUUID: uuid, cli: .codex)
            var requests: [CodexQueue.Request] = []
            shell.sideEffects.queueCodexMessage = { request, done in requests.append(request); done(.queued) }
            task.watch?.byUser = true
            shell.checkAgentWakes(now: now)
            XCTAssertTrue(requests.isEmpty, "the automatic wake waits for the first usage report")
            task.watch = look
            shell.usageMonitor = Self.monitor(harness)
            shell.checkAgentWakes(now: now)
            XCTAssertEqual(requests.map(\.thread), [thread])
            XCTAssertNil(task.wake)
            XCTAssertEqual(task.watch, look)
            XCTAssertEqual(shell.wakeState(look, of: task, now: now, snapshot: ProcessSnapshot()), .blocked(why: "Codex runs there"))
        }
    }

    func testPausedCodexResumesItsThreadForAWake() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let task = try keptTask(harness)
            let id = UUID().uuidString
            let session = UUID().uuidString
            task.addColumn(deferredAgent: DeferredAgentLaunch(launch: .codex(resume: .session(session), mode: .default),
                                                              title: nil, lastStatus: .idle), agentUUID: id, cwd: task.cwd)
            let now = Date().timeIntervalSince1970
            shell.usageMonitor = Self.monitor(harness, [Self.conversation(session, of: task, context: 300_000, lastResponse: now - 7_200)])
            harness.recordCodexThread(session, of: task, in: try XCTUnwrap(task.columns.last))
            task.wake = AgentWake(at: now, reason: "check cedar", agentUUID: id, cli: .codex)
            XCTAssertEqual(shell.wake(task, now: now, snapshot: ProcessSnapshot()), .resume)
            XCTAssertTrue(harness.restoredAgentLaunches.contains { $0.contains(session) })
            XCTAssertTrue(harness.terminalRestarts.isEmpty)
            XCTAssertNotNil(task.wake)
        }
    }

    func testWakeNowQueuesAPeerQuestionAfterTheNewCodexThreadIsRecorded() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let asker = try keptTask(harness, title: "Pine")
            let recipient = try keptTask(harness, title: "Elm")
            let column = try XCTUnwrap(recipient.columns.first)
            let pty = try XCTUnwrap(column.pty)
            harness.waitUntil("recipient shell") { pty.shellPID != nil && pty.foregroundProcess(snapshot: harness.shownReading())?.instance.pid == pty.shellPID }
            let now = Date().timeIntervalSince1970
            var question = AgentQuestion(id: UUID().uuidString, to: recipient.id, toName: recipient.title, agentUUID: asker.columns.first?.agentUUID,
                                         subject: "Library hours", fields: [], askedAt: now, waitsForUser: false)
            question.recipientCLI = .codex
            asker.asking = question
            recipient.message = .talk(.question(question, from: asker.id), at: now, agentUUID: column.agentUUID, cli: .codex)
            let thread = UUID().uuidString, agent = AgentStandIn()
            defer { agent.remove() }
            harness.restartedAgent = agent.command(named: "codex", arguments: ["resume", thread])
            var requests: [CodexQueue.Request] = []
            shell.sideEffects.queueCodexMessage = { request, done in requests.append(request); done(.queued) }
            shell.wakeNow(recipient)
            harness.waitUntil("Codex ready to receive its first question") {
                column.pty?.runningAgent(snapshot: harness.shownReading()) == .codex && !shell.resumingTasks.contains(recipient.id)
            }
            XCTAssertFalse(try XCTUnwrap(harness.terminalRestarts.last).contains(question.subject))
            column.pty?.onProgramStatus?(.init(state: .idle, kind: nil, message: nil, agent: .codex))
            shell.checkAgentWakes()
            XCTAssertTrue(requests.isEmpty)
            XCTAssertNil(asker.asking?.wentAt)
            harness.recordCodexThread(thread, of: recipient, in: column)
            shell.checkAgentWakes()
            XCTAssertEqual(requests.map(\.thread), [thread])
            XCTAssertTrue(requests.first?.message.contains(question.subject) == true)
            XCTAssertEqual(asker.asking?.deliveredThreadID, thread)
        }
    }

    func testAMissingAskingThreadKeepsItsReplyOutOfAFreshConversation() throws {
        try UIFlowHarness.run { harness in
            let task = try keptTask(harness)
            let column = try XCTUnwrap(task.columns.first)
            let pty = try XCTUnwrap(column.pty)
            harness.waitUntil("asker shell") { pty.shellPID != nil && pty.foregroundProcess(snapshot: harness.shownReading())?.instance.pid == pty.shellPID }
            let now = Date().timeIntervalSince1970, thread = UUID().uuidString
            harness.recordCodexThread(thread, of: task, in: column)
            var question = AgentQuestion(id: UUID().uuidString, to: "Elm", toName: "Elm", agentUUID: column.agentUUID,
                                         subject: "Library hours", fields: [], askedAt: now, waitsForUser: false)
            question.askingCLI = .codex
            question.askingThreadID = thread
            task.asking = question
            harness.shell.endQuestion(of: task, .answered([.init(name: "hour", value: "nine")]), now: now, check: false)
            harness.shell.wakeNow(task)
            harness.waitUntil("the missing conversation was checked") { !harness.shell.resumingTasks.contains(task.id) }
            XCTAssertEqual(task.message?.callerThread, .session(thread))
            XCTAssertTrue(task.message?.failure?.why.contains("missing") == true)
            XCTAssertTrue(harness.terminalRestarts.isEmpty)
        }
    }

    /// A session a machine went on with can come back under another thread.
    func testWhatWaitsForACodexThreadFollowsIt() throws {
        try UIFlowHarness.run { harness in
            let task = try keptTask(harness), now = Date().timeIntervalSince1970
            let slots: [ReferenceWritableKeyPath<WorkspaceState, AgentWake?>] = [\.wake, \.watch, \.message]
            @MainActor func note(_ threads: [String]) {
                for (slot, thread) in zip(slots, threads) {
                    task[keyPath: slot] = AgentWake(at: now + 3_600, reason: "look again", cli: .codex)
                    task[keyPath: slot]?.callerThread = .session(thread)
                }
                var question = AgentQuestion(id: "hours", to: "Elm", toName: "Elm", agentUUID: nil, subject: "Library hours", fields: [], askedAt: now, waitsForUser: false)
                (question.askingThreadID, question.deliveredThreadID) = (threads[0], threads[0])
                task.asking = question
            }
            @MainActor func waits() -> [AgentWake.CallerThread?] {
                slots.map { task[keyPath: $0]?.callerThread } + [task.asking?.askingThreadID, task.asking?.deliveredThreadID].map { $0.map(AgentWake.CallerThread.session) }
            }
            note(["A", "a", "a"])
            harness.shell.followCodexThread("a", to: "b")
            XCTAssertEqual(waits(), Array(repeating: .session("b"), count: 5))
            note(["c", "c", "c"])
            harness.shell.followCodexThread("a", to: "b")
            XCTAssertEqual(waits(), Array(repeating: .session("c"), count: 5))
        }
    }

    func testWakeNowLeavesAnUnverifiedSavedThreadAtTheShell() throws {
        try UIFlowHarness.run { harness in
            let task = try keptTask(harness)
            let column = try XCTUnwrap(task.columns.first)
            let other = try XCTUnwrap(harness.shell.workspaces.first { $0 !== task })
            let otherColumn = try XCTUnwrap(other.columns.first)
            let id = UUID().uuidString
            harness.recordCodexThread(id, of: other, in: otherColumn)
            task.wake = AgentWake(at: 1, reason: "check cedar", agentUUID: column.agentUUID, cli: .codex)
            task.wake?.callerThread = .session(id)
            let pty = try XCTUnwrap(column.pty)
            harness.waitUntil("worker shell") { pty.shellPID != nil && pty.foregroundProcess(snapshot: harness.shownReading())?.instance.pid == pty.shellPID }
            harness.shell.wakeNow(task)
            let wake = try XCTUnwrap(task.wake)
            XCTAssertEqual(harness.shell.wakeState(wake, of: task, now: 2, snapshot: ProcessSnapshot()), .blocked(why: "Codex thread is not recorded for this task"))
            XCTAssertFalse(harness.shell.resumingTasks.contains(task.id))
            XCTAssertTrue(harness.terminalRestarts.isEmpty)
        }
    }

    func testResidentToolsNameUnknownArguments() throws {
        try UIFlowHarness.run { harness in
            let kept = try keptAgent(harness)
            for (name, args, unknown) in [
                (ResidentTools.wakeMe, ["at": local(Date().timeIntervalSince1970 + 3600), "reason": "check cedar", "to": "Elm"] as [String: Any], "to"),
                (ResidentTools.askAgent, ["to": "Elm", "subject": "hours", "when": "today"], "when"),
                (ResidentTools.answerAgent, ["fields": [["name": "hour", "value": "nine", "when": "today"]]], "fields.when")
            ] {
                let why = "Unknown arguments for \(name): \(unknown)."
                XCTAssertEqual(LeadTools.problem(tool: name, arguments: args, subtask: true), why)
                let result = try harness.callLeadTool(name, args, from: kept.task, agentUUID: kept.agentUUID)
                XCTAssertTrue(result.isError)
                XCTAssertEqual(result.text, why)
            }
            XCTAssertNil(kept.task.wake)
            XCTAssertNil(kept.task.asking)
        }
    }

    func testWakeNowResumesTheRecordedCodexThreadBeforeQueuing() throws {
        try UIFlowHarness.run { harness in
            let task = try keptTask(harness)
            let shell = harness.shell
            let column = try XCTUnwrap(task.columns.first)
            let pty = try XCTUnwrap(column.pty)
            harness.waitUntil("worker shell") { pty.shellPID != nil && pty.foregroundProcess(snapshot: harness.shownReading())?.instance.pid == pty.shellPID }
            let now = Date().timeIntervalSince1970
            let session = UUID().uuidString.lowercased()
            let rollout = URL(fileURLWithPath: harness.home).appendingPathComponent("rollout-" + session + ".jsonl")
            try Data().write(to: rollout)
            shell.sessionLedger.record(AgentSessionObservation(
                agent: .codex, sessionID: session, event: .stop, source: nil, timestamp: now,
                agentProcess: try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot())).instance, name: nil, cwd: task.cwd,
                transcriptPath: rollout.path, checkout: nil, pullRequest: nil, workspaceID: task.id, workspaceTitle: task.title,
                agentUUID: column.agentUUID, columnIndex: 0
            ), spaceID: task.profileID)
            task.wake = AgentWake(at: now + 3600, reason: "check cedar", agentUUID: column.agentUUID, cli: .codex)
            let agent = AgentStandIn()
            defer { agent.remove() }
            harness.restartedAgent = agent.command(named: "codex", arguments: ["resume", session])
            var requests: [CodexQueue.Request] = []
            shell.sideEffects.queueCodexMessage = { request, done in requests.append(request); done(.queued) }
            shell.wakeNow(task)
            harness.waitUntil("the worker resumed") {
                column.pty?.runningAgent(snapshot: harness.shownReading()) == .codex && !shell.resumingTasks.contains(task.id)
            }
            let launch = try XCTUnwrap(harness.terminalRestarts.last)
            XCTAssertTrue(launch.contains("resume") && launch.contains(session), launch)
            XCTAssertFalse(launch.contains("The user wakes you now."), launch)
            XCTAssertNotNil(task.wake)
            column.pty?.onProgramStatus?(.init(state: .idle, kind: nil, message: nil, agent: .codex))
            shell.checkAgentWakes()
            XCTAssertEqual(requests.map(\.thread), [session])
            XCTAssertTrue(requests.first?.message.contains("check cedar") == true)
            XCTAssertNil(task.wake)
            XCTAssertEqual(harness.terminalRestarts.count, 1)
        }
    }

    func testWakeNowStartsAClosedCodexInItsWorker() throws {
        for session in [nil, UUID().uuidString] {
            try checkFreshCodexWake(thread: session)
        }
    }

    // MARK: Antigravity

    /// A kept agent's Antigravity, at its free prompt in `conversation`.
    /// `opening`: a fresh one, on that prompt.
    private func keptAntigravity(_ harness: UIFlowHarness, in conversation: String?, opening: String? = nil) throws -> Kept {
        let task = try keptTask(harness), agy = AgentStandIn(), uuid = UUID().uuidString
        addTeardownBlock { agy.remove() }
        let arguments = conversation.map { ["--conversation", $0] } ?? opening.map { ["-i", $0] } ?? []
        task.addColumn(command: agy.command(named: "agy", arguments: arguments), agentUUID: uuid, cwd: task.cwd)
        let column = try XCTUnwrap(task.columns.last), pty = try XCTUnwrap(column.pty)
        column.onAgentAttention = { _ in }
        harness.waitUntil("its Antigravity") { pty.runningAgent(snapshot: harness.shownReading()) == .agy }
        say(.idle, in: pty)
        harness.shell.usageMonitor = Self.monitor(harness)
        return Kept(task: task, pty: pty, agentUUID: uuid, claude: agy)
    }

    private func say(_ state: AgentProgramStatus.State, in pty: PtySession, kind: String? = nil, message: String? = nil) {
        pty.onProgramStatus?(.init(state: state, kind: kind, message: message, agent: .agy))
    }

    private func newID() -> String { UUID().uuidString.lowercased() }

    /// What `kept`'s agy reports in its hooks, waiting to be read.
    private func queueStopHook(_ conversation: String, at time: TimeInterval, from kept: Kept) throws {
        let agy = try XCTUnwrap(kept.pty.foregroundProcess(snapshot: ProcessSnapshot())).instance
        let event = AgentHookEvent(kind: .agy, payload: [
            "hookEventName": "Stop", "conversationId": conversation, "rootConversationId": conversation, "cwd": kept.task.cwd
        ], env: ["NIRUX_AGENT_UUID": kept.agentUUID], now: time, emitterProcess: agy)
        XCTAssertNil(QueueFile.append(try JSONEncoder().encode(XCTUnwrap(event)) + Data("\n".utf8), to: AgentHookCenter.eventsURL))
    }

    /// Its wake waits out a turn, a dialog and a draft, then goes in once, and
    /// its row says when it woke, without words.
    func testAnAntigravityAgentWakesAtItsFreePrompt() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let id = newID(), kept = try keptAntigravity(harness, in: id)
            let later = Date().timeIntervalSince1970 + 3_600
            let noted = try harness.callResidentMCPTool(
                ResidentTools.wakeMe, ["at": local(later), "reason": "renewal"], from: kept.task, agentUUID: kept.agentUUID, thread: id, by: .agy
            )
            XCTAssertFalse(noted.isError, noted.text)
            XCTAssertEqual(kept.task.wake?.cli, .agy)
            XCTAssertEqual(kept.task.wake?.callerThread, .session(id))
            kept.task.wake?.at = Date().timeIntervalSince1970 - 1

            @MainActor func waits(_ why: String) {
                shell.checkAgentWakes()
                XCTAssertNotNil(kept.task.wake, why)
                XCTAssertFalse(kept.claude.typed.contains("[Nirux]"), why)
            }
            kept.pty.sendRaw("Hello\r")
            say(.working, in: kept.pty)
            waits("mid-turn")
            say(.blocked, in: kept.pty, kind: "permission")
            waits("over a dialog")
            kept.pty.sendRaw("half a prompt")
            say(.working, in: kept.pty)
            kept.pty.sendRaw("half a prompt")
            try harness.endAgyTurn(of: XCTUnwrap(kept.column), in: id)
            waits("over a draft")
            XCTAssertEqual(try row(of: kept.task, in: shell).rowSummary.status.text, "Wake waits · prompt busy")

            kept.pty.sendRaw("\r")
            say(.working, in: kept.pty)
            try harness.endAgyTurn(of: XCTUnwrap(kept.column), in: id)
            harness.waitUntil("the wake in its prompt") { kept.claude.input.contains("You asked to wake for: renewal.") }
            XCTAssertNil(kept.task.wake)
            harness.waitUntil("the turn it starts is the wake's") { kept.column?.wakeTurn != nil }
            let wokeAt = try XCTUnwrap(kept.column?.wakeTurn).wokeAt
            say(.done, in: kept.pty, message: "Hello")
            XCTAssertNil(kept.task.last, "the turn before it says again that it ended")
            say(.working, in: kept.pty)
            say(.done, in: kept.pty)
            XCTAssertEqual(kept.task.last, AgentLast(at: wokeAt, state: .unread))
            say(.done, in: kept.pty, message: "Done")
            shell.checkAgentWakes()
            XCTAssertEqual(kept.claude.input.components(separatedBy: "[Nirux]").count, 2, "once")
        }
    }

    /// After /new or /resume, its wake waits for the conversation that noted
    /// it. A turn's end no hook named yet, or ever (a `!command`), doesn't
    /// tell which one is on screen: the wake waits for that too.
    func testAnAntigravityWakeWaitsForTheConversationThatNotedIt() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let (id, other) = (newID(), newID()), kept = try keptAntigravity(harness, in: id)
            AgentHookCenter.shared.resolver = { [weak shell] in shell?.resolveAgentColumn(uuid: $0) }
            AgentHookCenter.shared.onEventsApplied = { [weak shell] in shell?.applyAgentHookEvents($0) }
            addTeardownBlock { @MainActor in (AgentHookCenter.shared.resolver, AgentHookCenter.shared.onEventsApplied) = (nil, nil) }
            var wake = AgentWake(at: Date().timeIntervalSince1970 - 1, reason: "renewal", agentUUID: kept.agentUUID, cli: .agy)
            wake.callerThread = .session(id)
            @MainActor func waits(_ why: String) {
                XCTAssertEqual(kept.task.wake, wake)
                XCTAssertEqual(shell.wakeState(wake, of: kept.task, now: Date().timeIntervalSince1970, snapshot: ProcessSnapshot()), .blocked(why: why))
                XCTAssertFalse(kept.claude.typed.contains("[Nirux]"))
            }
            /// The user takes `conversation` up, and a turn runs in it; `late`: its hook is written after its terminal says so.
            @MainActor func resume(_ conversation: String, late: Bool = false) throws {
                kept.pty.sendRaw("/resume\r")
                kept.task.wake = wake
                shell.checkAgentWakes()
                XCTAssertEqual(kept.task.wake, wake, "no turn ran since /resume")
                kept.pty.sendRaw("Go on\r")
                say(.working, in: kept.pty)
                let stopped = Date().timeIntervalSince1970
                if !late { try queueStopHook(conversation, at: stopped, from: kept) }
                say(.done, in: kept.pty)
                shell.checkAgentWakes()
                guard late else { return }
                waits("send Antigravity a message, so Nirux sees which conversation it shows")
                try queueStopHook(conversation, at: stopped, from: kept)
                shell.checkAgentWakes()
            }
            for late in [true, false] {
                try resume(other, late: late)
                waits("resume the Antigravity conversation that requested this wake")
            }
            try resume(id, late: true)
            harness.waitUntil("the wake in its prompt") { kept.claude.input.contains("You asked to wake for: renewal.") }
        }
    }

    /// After a relaunch its paused conversation resumes, unless another
    /// terminal runs it, and the wake goes in once its prompt is free.
    func testAPausedAntigravityResumesItsConversationForAWake() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let id = newID(), task = try keptTask(harness, title: "Garden"), uuid = UUID().uuidString, now = Date().timeIntervalSince1970
            task.addColumn(
                deferredAgent: DeferredAgentLaunch(launch: .agy(resume: .session(id), mode: .auto), title: nil, lastStatus: .idle),
                agentUUID: uuid, cwd: task.cwd
            )
            // Its task is selected: nothing resumes the paused one on sight.
            let elsewhere = try keptAntigravity(harness, in: id)
            var wake = AgentWake(at: now, reason: "check cedar", agentUUID: uuid, cli: .agy)
            wake.callerThread = .session(id)
            task.wake = wake
            XCTAssertEqual(shell.wake(task, now: now, snapshot: ProcessSnapshot()), .wait)
            XCTAssertTrue(harness.restoredAgentLaunches.isEmpty)
            let agy = try XCTUnwrap(elsewhere.pty.foregroundProcess(snapshot: ProcessSnapshot())).instance
            XCTAssertEqual(kill(agy.pid, SIGTERM), 0)
            harness.waitUntil("it left the other terminal") { !harness.shownReading().contains(agy) }
            shell.checkAgentWakes(now: now)
            harness.waitUntil("its conversation resumed") { harness.restoredAgentLaunches.contains { $0.contains(id) } }
            XCTAssertEqual(task.wake, wake, "until its prompt is free")
        }
    }

    /// With its hooks off, agy still names its conversation in a call, but
    /// Nirux never knows the one on screen: no wake waits for it.
    func testAnAntigravityWithItsHooksOffTakesItsWake() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let kept = try keptAntigravity(harness, in: nil)
            let arguments = try JSONSerialization.data(withJSONObject: ["at": local(Date().timeIntervalSince1970 + 3_600), "reason": "renewal"])
            shell.handleLeadRequest(LeadChannel.Request(
                id: newID(), tool: ResidentTools.wakeMe, arguments: String(decoding: arguments, as: UTF8.self), workspaceID: kept.task.id,
                agentUUID: kept.agentUUID, createdAt: Date().timeIntervalSince1970, callerThreadID: newID(), spaceID: nil
            )) { XCTAssertFalse($1, $0) }
            kept.task.wake?.at = Date().timeIntervalSince1970 - 1
            say(.working, in: kept.pty)
            say(.done, in: kept.pty)
            shell.checkAgentWakes()
            harness.waitUntil("the wake in its prompt") { kept.claude.input.contains("You asked to wake for: renewal.") }
        }
    }

    /// A fresh one, opened on the wake as its conversation was gone, and
    /// taken for failed: the wake went.
    func testAnAntigravityFoundOpenedOnTheWakeHasIt() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let now = Date().timeIntervalSince1970
            var wake = AgentWake(at: now - 20 * 60, reason: "renewal", cli: .agy, failure: .init(at: now - 16 * 60, why: "Nirux couldn’t confirm agy started."))
            wake.callerThread = .session(newID())
            let kept = try keptAntigravity(harness, in: nil, opening: wake.prompt(now: now - 17 * 60, timeZone: .current))
            kept.task.wake = wake
            shell.checkAgentWakes(now: now)
            XCTAssertNil(kept.task.wake)
            XCTAssertEqual(kept.task.wokeAt, [now], "counted")
            XCTAssertFalse(kept.claude.typed.contains("[Nirux]"), "not typed again")
        }
    }

    /// A kept task whose agy, in `conversation`, ran a turn and left its shell in front.
    private func closedAntigravity(_ harness: UIFlowHarness, in conversation: String) throws -> (task: WorkspaceState, column: ColumnState) {
        let task = try keptTask(harness), column = try XCTUnwrap(task.columns.first), pty = try XCTUnwrap(column.pty)
        harness.shell.usageMonitor = Self.monitor(harness)
        column.onAgentAttention = { _ in }
        @MainActor func waitForShell() {
            harness.waitUntil("its shell in front") {
                guard let shellPID = pty.shellPID else { return false }
                return pty.foregroundProcess(snapshot: harness.shownReading())?.instance.pid == shellPID
            }
        }
        waitForShell()
        let agy = AgentStandIn()
        addTeardownBlock { agy.remove() }
        // Not a launch Nirux follows: one that ends this soon "didn't start".
        column.runAsShellCommand("(" + agy.command(named: "agy", arguments: ["--conversation", conversation]) + ")", waitingFor: .allDescendants)
        let asked = Date()
        var isPrinted = false
        harness.waitUntil("its Antigravity") {
            if !isPrinted, Date().timeIntervalSince(asked) > 25 {
                isPrinted = true
                let ps = Process()
                ps.executableURL = URL(fileURLWithPath: "/bin/ps")
                ps.arguments = ["-axo", "pid,ppid,pgid,tpgid,stat,etime,command"]
                print("STALL shell \(String(describing: pty.shellPID)) exited \(pty.hasExited) front \(String(describing: pty.foregroundProcess(snapshot: ProcessSnapshot())))")
                print("STALL screen \(pty.terminalSession.pendingOutputByteCount)")
                try? ps.run()
                ps.waitUntilExit()
            }
            return pty.runningAgent(snapshot: harness.shownReading()) == .agy
        }
        let front = try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot()))
        say(.working, in: pty)
        try harness.endAgyTurn(of: column, in: conversation)
        XCTAssertEqual(kill(front.instance.pid, SIGTERM), 0)
        waitForShell()
        return (task, column)
    }

    /// Back at its shell when Nirux quit, its terminal keeps its last
    /// conversation, until another agent runs there.
    func testATerminalKeepsItsLastAntigravityConversationThroughARestart() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let id = newID(), closed = try closedAntigravity(harness, in: id)
            var state = shell.persistedState()
            state.workspaces = state.workspaces.filter { $0.id == closed.task.id }
            XCTAssertEqual(state.workspaces.first?.columns.first?.columnType, .terminal)
            XCTAssertTrue(Persistence.save(state))
            shell.restoreState()
            let task = try XCTUnwrap(shell.workspaces.last { $0.id == closed.task.id }), column = try XCTUnwrap(task.columns.first)
            XCTAssertFalse(column === closed.column)
            XCTAssertEqual(column.lastAgyConversation, id)
            XCTAssertEqual(shell.lastCLI(of: column, in: task), .agy)
            harness.recordSession("later", of: task)
            XCTAssertEqual(shell.lastCLI(of: column, in: task), .claude)
            XCTAssertNil(shell.persistedColumn(column, in: task, snapshot: ProcessSnapshot()).agySessionID)
        }
    }

    /// With its hooks off Nirux saved no conversation: agy goes on in its
    /// folder's last one, as Resume does.
    func testAPausedAntigravityWithItsHooksOffResumesForItsWake() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let task = try keptTask(harness, title: "Garden"), uuid = UUID().uuidString, now = Date().timeIntervalSince1970
            // Selected in its place: nothing resumes the paused one on sight.
            _ = try keptTask(harness)
            task.addColumn(
                deferredAgent: DeferredAgentLaunch(launch: .agy(resume: .picker, mode: .auto), title: nil, lastStatus: .idle),
                agentUUID: uuid, cwd: task.cwd
            )
            shell.usageMonitor = Self.monitor(harness)
            task.wake = AgentWake(at: now - 1, reason: "renewal", agentUUID: uuid, cli: .agy)
            shell.checkAgentWakes(now: now)
            harness.waitUntil("its conversation resumed") { harness.restoredAgentLaunches.contains { $0.contains("--continue") } }
        }
    }

    /// Wake Now at the shell opens Antigravity in the conversation of its
    /// wake, or a look's last one, and types it there; a fresh one opens on
    /// the wake where that conversation's file is gone.
    func testWakeNowOpensAntigravityInItsConversation() throws {
        for (isLook, hasFile) in [(false, true), (true, true), (false, false)] {
            try UIFlowHarness.run { harness in
                let shell = harness.shell
                let id = newID(), (task, column) = try closedAntigravity(harness, in: id)
                if hasFile {
                    let file = AgyConversation.folder(home: harness.home).appendingPathComponent(id + ".db")
                    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try Data().write(to: file)
                }
                let now = Date().timeIntervalSince1970
                if isLook {
                    task.watch = AgentWake.look(on: "cedar", every: .hour, now: now, timeZone: .current, agentUUID: column.agentUUID, cli: .agy)
                } else {
                    task.wake = AgentWake(at: now - 1, reason: "check cedar", agentUUID: column.agentUUID, cli: .agy)
                    task.wake?.callerThread = .session(id)
                    XCTAssertEqual(try row(of: task, in: shell).rowSummary.status.text, "Wake is due · Antigravity is closed")
                }
                let agy = AgentStandIn()
                defer { agy.remove() }
                harness.restartedAgent = agy.command(named: "agy", arguments: ["--conversation", id])
                shell.wakeNow(task)
                harness.waitUntil("its Antigravity again") {
                    column.pty?.runningAgent(snapshot: harness.shownReading()) == .agy && !shell.resumingTasks.contains(task.id)
                }
                let launch = try XCTUnwrap(harness.terminalRestarts.last)
                XCTAssertEqual(launch.contains("--conversation") && launch.contains(id), hasFile, launch)
                XCTAssertEqual(launch.contains("The user wakes you now."), !hasFile, launch)
                guard hasFile else { return XCTAssertNil(task.wake) }
                XCTAssertNotNil(task.nextWake, "until its prompt is free")
                say(.idle, in: try XCTUnwrap(column.pty))
                harness.waitUntil("it in its prompt") { agy.input.contains("The user wakes you now.") }
                XCTAssertEqual(task.nextWake?.byUser, isLook ? false : nil)
            }
        }
    }

    func testAntigravityTakesALook() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let kept = try keptAntigravity(harness, in: newID())
            XCTAssertNil(shell.keepAnEye(kept.task, on: "new quotes", every: .hour, now: Date().timeIntervalSince1970))
            let look = try XCTUnwrap(kept.task.watch)
            XCTAssertEqual(look.cli, .agy)
            shell.checkAgentWakes(now: look.at)
            harness.waitUntil("the look in its prompt") { kept.claude.input.contains("on: new quotes.") }
            XCTAssertTrue(kept.task.watch.map { $0.at > look.at } == true, "the next one")
        }
    }

    private func checkFreshCodexWake(thread: String?) throws {
        try UIFlowHarness.run { harness in
            let task = try keptTask(harness)
            let shell = harness.shell
            let column = try XCTUnwrap(task.columns.first)
            let pty = try XCTUnwrap(column.pty)
            harness.waitUntil("worker shell") {
                guard let pid = pty.shellPID else { return false }
                return pty.foregroundProcess(snapshot: harness.shownReading())?.instance.pid == pid
            }
            let now = Date().timeIntervalSince1970
            var wake = AgentWake(at: now, reason: "check cedar", agentUUID: column.agentUUID, cli: .codex)
            if let thread { harness.recordCodexThread(thread, of: task, in: column) }
            wake.callerThread = thread.map(AgentWake.CallerThread.session)
            task.wake = wake
            XCTAssertEqual(shell.wake(task, now: now, snapshot: ProcessSnapshot()), .waitForAgent)
            XCTAssertEqual(try row(of: task, in: shell).rowSummary.status.text, "Wake is due · Codex is closed")
            let agent = AgentStandIn()
            defer { agent.remove() }
            harness.restartedAgent = agent.command(named: "codex")
            shell.wakeNow(task)
            harness.waitUntil("fresh Codex wake") { task.wake == nil }
            let launch = try XCTUnwrap(harness.terminalRestarts.last)
            XCTAssertTrue(launch.contains("codex"), launch)
            XCTAssertTrue(launch.contains("The user wakes you now."), launch)
            XCTAssertTrue(task.wokeAt.isEmpty)
        }
    }
}


/// Says what a wake found, and counts the runs that ask it.
private final class WakeWriter: TurnStatusWriter, @unchecked Sendable {
    private let lock = NSLock()
    private var asked = 0
    var wakeRuns: Int { lock.withLock { asked } }

    func status(of message: String, afterWake: Bool) async -> TurnStatus? {
        guard afterWake else { return nil }
        lock.withLock { asked += 1 }
        return .line("Both quotes are in")
    }
}
