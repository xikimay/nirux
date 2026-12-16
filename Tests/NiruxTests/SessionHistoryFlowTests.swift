import AppKit
import XCTest
@testable import Nirux
import NiruxCore

/// Past sessions in ⌘P, and Resume, in a real window (see UIFlowHarness):
/// the session history is written to the throwaway state directory, and
/// launches go to the harness's double.
@MainActor
final class SessionHistoryFlowTests: XCTestCase {
    private static let flowID = "6f1c2a3e-0d4b-4e5f-8a9b-1c2d3e4f5a60"
    private static let codexID = "019a4b2c-7d8e-7f90-a1b2-c3d4e5f60718"
    private static let restoredID = "a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d"
    private static let emptyID = "b2c3d4e5-f6a7-4b8c-9d0e-1f2a3b4c5d6e"
    private static let goneID = "c3d4e5f6-a7b8-4c9d-8e0f-2a3b4c5d6e7f"
    private static let siblingID = "d4e5f6a7-b8c9-4d0e-9f1a-3b4c5d6e7f80"
    private static let lostID = "e5f6a7b8-c9d0-4e1f-8a2b-4c5d6e7f8091"
    private static let forgottenID = "f6a7b8c9-d0e1-4f2a-9b3c-5d6e7f8091a2"
    private static let importedGoneID = "0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d"
    private static let importedRepoID = "1b2c3d4e-5f6a-4b7c-9d8e-0f1a2b3c4d5e"
    private static let importedLostID = "2c3d4e5f-6a7b-4c8d-8e9f-1a2b3c4d5e6f"
    private static let importedCodexID = "019a4b2c-7d8e-7f90-a1b2-c3d4e5f6a7b8"
    private static let importedOtherID = "3d4e5f6a-7b8c-4d9e-8f0a-2b3c4d5e6f7a"
    private static let importedTalkID = "4e5f6a7b-8c9d-4e0f-9a1b-3c4d5e6f7a8b"
    private static let seenID = "5f6a7b8c-9d0e-4f1a-8b2c-4d5e6f7a8b9c"

    static func session(
        _ sessionID: String, title: String, folder: String, agent: CodingAgent = .claude,
        workspaceID: String? = nil, checkout: AgentSessionRecord.Checkout? = nil, hoursAgo: Double = 1
    ) -> AgentSessionRecord {
        let lastActivity = Date().timeIntervalSince1970 - hoursAgo * 3600
        var record = AgentSessionRecord(
            schemaVersion: 1, agent: agent, sessionID: sessionID, startedAt: lastActivity - 60, lastStartAt: lastActivity - 60,
            lastActivityAt: lastActivity, endedAt: lastActivity, status: .idle, hasConversation: true
        )
        record.name = title
        record.cwd = folder
        record.workspaceID = workspaceID
        record.checkout = checkout
        return record
    }

    /// Writes the current space's history and has the shell read it again.
    static func seed(_ records: [AgentSessionRecord], in harness: UIFlowHarness) throws {
        let url = try XCTUnwrap(AgentSessionLedger.fileURL(
            spaceID: harness.shell.activeProfileID, stateDirectory: Persistence.stateDirectory
        ))
        XCTAssertTrue(url.path.hasPrefix(harness.stateDirectory))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        let lines = try records.map { String(decoding: try encoder.encode($0), as: UTF8.self) + "\n" }
        try lines.joined().write(to: url, atomically: true, encoding: .utf8)
        harness.shell.sessionLedger = AgentSessionLedger()
    }

    /// Opens ⌘P, types `title` and picks its row with the arrow keys and
    /// Return.
    private func resumeFromPalette(_ title: String, in harness: UIFlowHarness) throws {
        if harness.shell.commandPalette?.isVisible == true { harness.shell.commandPalette?.dismiss() }
        harness.shell.showCommandPalette()
        let palette = try XCTUnwrap(harness.shell.commandPalette)
        harness.type(title, into: try XCTUnwrap(palette.searchField))
        let position = try XCTUnwrap(palette.filteredActions.firstIndex { $0.title == title }, "no row \(title)")
        for _ in 0..<position { harness.press(.down, in: palette.panel) }
        XCTAssertEqual(palette.filteredActions[safe: palette.selectedIndex]?.title, title)
        harness.press(.returnKey, in: palette.panel)
        XCTAssertFalse(palette.isVisible)
    }

    private func headers(_ palette: CommandPalette) -> [String] {
        palette.listLayout.items.compactMap {
            if case .header(let title) = $0 { return title }
            return nil
        }
    }

    /// The rows listed under `header`, in order.
    private func rows(under header: String, in palette: CommandPalette) -> [PaletteAction] {
        let items = palette.listLayout.items
        guard let start = items.firstIndex(of: .header(header)) else { return [] }
        return items[(start + 1)...]
            .prefix { if case .row = $0 { return true } else { return false } }
            .compactMap { if case .row(let row) = $0 { return palette.filteredActions[row] } else { return nil } }
    }

    /// The shell can be alone between startup helpers. A command from the
    /// terminal runs only once this shell has finished starting up.
    private func waitForShellPrompt(_ column: ColumnState, in harness: UIFlowHarness) throws -> Bool {
        let pty = try XCTUnwrap(column.pty)
        let marker = harness.root + "/prompt-" + UUID().uuidString
        pty.sendRaw("printf ready > " + NiruxShellView.shellQuotedArgument(marker) + "\r")
        return harness.waitUntil("its shell alone at its prompt") {
            (try? String(contentsOfFile: marker, encoding: .utf8)) == "ready"
                && NiruxShellView.shellIsAlone(pty, snapshot: harness.shownReading())
        }
    }

    func testStartAgainFocusesTheOtherColumnThatHoldsTheConversation() throws {
        try UIFlowHarness.run { harness in
            let deliver = NiruxNotifier.shared.deliver
            NiruxNotifier.shared.deliver = { _ in }
            defer { NiruxNotifier.shared.deliver = deliver }
            let shell = harness.shell
            let workspace = try XCTUnwrap(shell.activeWorkspace)
            let session = Self.flowID
            let record = Self.session(session, title: "Check export", folder: harness.worktree, workspaceID: workspace.id)
            try Self.seed([record], in: harness)
            let run = ShellSideEffects().runAgentLaunch
            shell.sideEffects.runAgentLaunch = { column, _, agent, setup, jobs, sessionID in
                run(column, "false", agent, setup, jobs, sessionID)
            }
            shell.resumeSession(record, spaceID: shell.activeProfileID)
            harness.waitUntil("the history launch fails") { workspace.columns.last?.shellLaunch?.didNotStart == true }
            let failedIndex = workspace.columns.count - 1
            let failed = workspace.columns[failedIndex]
            let initial = try XCTUnwrap(failed.shellLaunch)
            let workspaceIndex = try XCTUnwrap(shell.workspaces.firstIndex { $0 === workspace })
            guard try waitForShellPrompt(failed, in: harness) else { return }
            shell.startLaunchAgain(workspaceIndex: workspaceIndex, columnIndex: failedIndex)
            harness.waitUntil("the retry fails") { failed.shellLaunch.map { $0.id != initial.id && $0.didNotStart } == true }
            let retry = try XCTUnwrap(failed.shellLaunch)
            XCTAssertEqual(retry.sessionID, session)

            shell.sessionResume.forgetLaunch(in: failed)
            shell.sideEffects.runAgentLaunch = { _, _, _, _, _, _ in }
            shell.resumeSession(record, spaceID: shell.activeProfileID)
            harness.waitUntil("history opens another column") { workspace.columns.count == failedIndex + 2 }
            let other = try XCTUnwrap(workspace.columns.last)
            shell.focusWorkspace(id: workspace.id, column: failedIndex)
            var replays = 0
            shell.sideEffects.runAgentLaunch = { _, _, _, _, _, _ in replays += 1 }
            guard try waitForShellPrompt(failed, in: harness) else { return }
            shell.startLaunchAgain(workspaceIndex: workspaceIndex, columnIndex: failedIndex)
            XCTAssertEqual(replays, 0)
            XCTAssertEqual(shell.toast?.message, "This conversation is open in another column")
            XCTAssertIdentical(workspace.columns[workspace.focusedIndex], other)
        }
    }

    func testPastSessionsResumeInTheirWorkspaceUnlessAColumnHoldsThem() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let workspace = try XCTUnwrap(shell.activeWorkspace)
            let flow = Self.session(
                Self.flowID, title: "feat/flow", folder: harness.worktree, workspaceID: workspace.id,
                checkout: AgentSessionRecord.Checkout(branch: "feat/flow", worktreeRoot: harness.worktree, mainCheckout: harness.repo),
                hoursAgo: 2
            )
            var codex = Self.session(Self.codexID, title: "codex-task", folder: harness.worktree, agent: .codex, workspaceID: workspace.id)
            codex.agentModel = "chosen-model"
            let restored = Self.session(Self.restoredID, title: "restored-task", folder: harness.repo)
            var unprompted = Self.session(Self.emptyID, title: "empty-task", folder: harness.repo)
            unprompted.hasConversation = false
            // Hand-edited: not an id a launch line may hold.
            let forged = Self.session("--dangerously-skip-permissions", title: "forged-task", folder: harness.repo)
            try Self.seed([flow, codex, restored, unprompted, forged], in: harness)
            workspace.addColumn(
                deferredAgent: DeferredAgentLaunch(launch: .claude(resume: .session(Self.restoredID), mode: .default), title: nil, lastStatus: nil),
                agentUUID: UUID().uuidString, cwd: harness.repo
            )
            let restoredColumn = try XCTUnwrap(workspace.columns[safe: workspace.focusedIndex])

            // Ended and prompted sessions no column holds, most recent first.
            harness.shell.showCommandPalette()
            let palette = try XCTUnwrap(shell.commandPalette)
            XCTAssertEqual(headers(palette), [shell.workspaceStore.activeProfile.name, "Sessions", "Actions"])
            let sessions = rows(under: "Sessions", in: palette)
            XCTAssertEqual(sessions.map(\.title), ["codex-task", "feat/flow"])
            XCTAssertFalse(palette.filteredActions.contains { $0.title == "forged-task" })
            XCTAssertEqual(sessions.last?.subtitle, "2 h ago · \(harness.worktree.abbreviatedPath())")
            palette.dismiss()
            shell.resumeSession(forged, spaceID: shell.activeProfileID)
            XCTAssertEqual(shell.toast?.message, "This session’s id can’t be resumed")
            XCTAssertEqual(shell.sessionResume.inFlight, [])

            // A restored column resumes its own session. Before the run loop
            // turns: once on screen, it would resume by itself.
            workspace.focusedIndex = 0
            shell.resumeSession(restored, spaceID: shell.activeProfileID)
            XCTAssertIdentical(workspace.columns[safe: workspace.focusedIndex], restoredColumn)
            XCTAssertEqual(harness.restoredAgentLaunches.count, 1)
            XCTAssertTrue(harness.restoredAgentLaunches[0].hasPrefix("command claude --resume '\(Self.restoredID)'"))
            XCTAssertFalse(restoredColumn.isAwaitingResume)

            // Its folder still has its branch: a new column there, at once.
            let columnCount = workspace.columns.count
            try resumeFromPalette("feat/flow", in: harness)
            harness.waitUntil("the resume") { harness.agentLaunches.count == 1 }
            XCTAssertTrue(harness.agentLaunches[0].hasPrefix("command claude --resume '\(Self.flowID)'"), harness.agentLaunches[0])
            XCTAssertEqual(workspace.columns.count, columnCount + 1)
            XCTAssertIdentical(shell.activeWorkspace, workspace)
            let resumed = try XCTUnwrap(workspace.columns[safe: workspace.focusedIndex])
            XCTAssertEqual(resumed.launchDirectory, harness.worktree)

            // Its agent isn't a process yet: picking it again goes there.
            workspace.focusedIndex = 0
            shell.resumeSession(flow, spaceID: shell.activeProfileID)
            XCTAssertIdentical(workspace.columns[safe: workspace.focusedIndex], resumed)
            XCTAssertEqual(harness.agentLaunches.count, 1)

            // Codex is told the folder, or it would ask.
            shell.resumeSession(codex, spaceID: shell.activeProfileID)
            harness.waitUntil("the Codex resume") { harness.agentLaunches.count == 2 }
            XCTAssertTrue(
                harness.agentLaunches[1].hasPrefix("command codex resume '\(Self.codexID)' -C '\(harness.worktree)' --model 'chosen-model'"),
                harness.agentLaunches[1]
            )
            // Saved with its thread before its first turn, as a restore is.
            let codexColumn = try XCTUnwrap(workspace.columns[safe: workspace.focusedIndex])
            let launched = ForegroundProcess(
                instance: ProcessInstance(pid: 4242, startedAt: 1), name: "codex",
                arguments: ["codex", "resume", Self.codexID, "-C", harness.worktree]
            )
            XCTAssertEqual(codexColumn.persistedCodexSessionID(foregroundProcess: launched), Self.codexID)
        }
    }

    /// A kept agent's conversations go by its name, as it is now, in ⌘P,
    /// in Session History and in what a Resume says, with those it had in
    /// another space before it moved here; its name finds them, and so does
    /// each name they had. A task that isn't kept keeps its own. A space
    /// whose only conversations are those of an agent moved into it has a
    /// history.
    func testAKeptAgentsConversationsGoByItsName() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let folder = harness.home + "/Nirux Tasks/Health"
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            shell.addWorkspace(title: "Health", cwd: folder, taskFolder: folder)
            let health = try XCTUnwrap(shell.activeWorkspace)
            shell.addWorkspace(title: "Work", cwd: harness.worktree)
            var renewal = Self.session(Self.flowID, title: "Wake · renewal", folder: folder, workspaceID: health.id, hoursAgo: 2)
            renewal.workspaceTitle = "Insurance file"
            let transcripts = harness.home + "/.claude/projects/" + ProjectMemory.encodedProjectName(folder)
            try FileManager.default.createDirectory(atPath: transcripts, withIntermediateDirectories: true)
            renewal.transcriptPath = transcripts + "/\(Self.flowID).jsonl"
            try "".write(toFile: try XCTUnwrap(renewal.transcriptPath), atomically: true, encoding: .utf8)
            let work = Self.session(Self.codexID, title: "feat/flow", folder: harness.worktree, agent: .codex, hoursAgo: 3)
            try Self.seed([renewal, work], in: harness)
            // Before it moved here, in another space.
            let before = Self.session(Self.siblingID, title: "first talk", folder: folder, workspaceID: health.id, hoursAgo: 30)
            let elsewhere = try XCTUnwrap(AgentSessionLedger.fileURL(spaceID: "moved-from", stateDirectory: Persistence.stateDirectory))
            try FileManager.default.createDirectory(at: elsewhere.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (String(decoding: try JSONEncoder().encode(before), as: UTF8.self) + "\n").write(to: elsewhere, atomically: true, encoding: .utf8)
            shell.sessionLedger = AgentSessionLedger()
            @MainActor func sessions(_ typed: String = "") throws -> [String] {
                shell.showCommandPalette()
                let palette = try XCTUnwrap(shell.commandPalette)
                defer { palette.dismiss() }
                if !typed.isEmpty { harness.type(typed, into: try XCTUnwrap(palette.searchField)) }
                return rows(under: "Sessions", in: palette).map { "\($0.title) · \($0.subtitle.components(separatedBy: " · ").first ?? "")" }
            }
            XCTAssertEqual(try sessions(), ["Wake · renewal · 2 h ago", "feat/flow · 3 h ago"], "not kept: as they were")

            health.isResident = true
            health.title = "Wellbeing"
            XCTAssertEqual(try sessions(), ["Wellbeing · 2 h ago", "feat/flow · 3 h ago", "Wellbeing · yesterday"])
            XCTAssertEqual(shell.globalSearchSessions().map(\.title), ["Wellbeing"], "searched everywhere")
            shell.showSessionHistory()
            let panel = try XCTUnwrap(shell.sessionHistoryPanel)
            let table = try XCTUnwrap(panel.tableView)
            let shown = panel.items.indices.compactMap { row -> String? in
                guard case .row = panel.items[row] else { return nil }
                return table.view(atColumn: 0, row: row, makeIfNecessary: true)?.subviews
                    .compactMap { $0 as? NSTextField }.first { $0.font == Theme.Font.title }?.stringValue
            }
            XCTAssertEqual(shown, ["Wellbeing", "feat/flow", "Wellbeing"])
            XCTAssertEqual(panel.rows.map(\.record.sessionID), [Self.flowID, Self.codexID, Self.siblingID])
            panel.dismiss()

            // Its name, which nothing else of theirs carries; each name they had.
            XCTAssertEqual(try sessions("wellb"), ["Wellbeing · 2 h ago", "Wellbeing · yesterday"])
            XCTAssertEqual(try sessions("insurance"), ["Wellbeing · 2 h ago"], "the workspace it ran in")
            XCTAssertEqual(try sessions("first talk"), ["Wellbeing · yesterday"], "the name it was launched with")

            // What a Resume says names it too.
            shell.resumeSession(renewal, spaceID: shell.activeProfileID)
            shell.resumeSession(renewal, spaceID: shell.activeProfileID)
            XCTAssertEqual(shell.toast?.message, "Already resuming “Wellbeing”…")
            harness.waitUntil("the resume over") { shell.sessionResume.inFlight.isEmpty }

            // Moved to a space of its own: its conversations make its history.
            let quiet = shell.workspaceStore.createProfile(named: "Quiet", select: false)
            XCTAssertFalse(shell.hasSessionHistory(inSpace: quiet.id))
            shell.moveWorkspaceToSpace(workspaceID: health.id, profileID: quiet.id, refocusing: false)
            XCTAssertEqual(health.profileID, quiet.id)
            XCTAssertTrue(shell.hasSessionHistory(inSpace: quiet.id))
            health.isResident = false
            XCTAssertFalse(shell.hasSessionHistory(inSpace: quiet.id), "not kept: they stay where they ran")
        }
    }

    /// With nothing typed, ⌘P lists the most recent sessions, then a row
    /// that unfolds the others in place.
    func testOlderSessionsFoldBehindOneRow() throws {
        try UIFlowHarness.run { harness in
            let records = (0..<7).map { index in
                Self.session(
                    String(format: "00000000-0000-4000-8000-%012d", index), title: "task-\(index)", folder: harness.repo,
                    hoursAgo: Double(index + 1)
                )
            }
            try Self.seed(records, in: harness)

            harness.shell.showCommandPalette()
            let palette = try XCTUnwrap(harness.shell.commandPalette)
            XCTAssertEqual(
                rows(under: "Sessions", in: palette).map(\.title),
                ["task-0", "task-1", "task-2", "task-3", "task-4", "Show 2 More Sessions"]
            )
            let fold = try XCTUnwrap(palette.filteredActions.firstIndex { $0.title == "Show 2 More Sessions" })
            for _ in 0..<fold { harness.press(.down, in: palette.panel) }
            harness.press(.returnKey, in: palette.panel)

            XCTAssertTrue(palette.isVisible)
            XCTAssertEqual(rows(under: "Sessions", in: palette).map(\.title), (0..<7).map { "task-\($0)" })
            XCTAssertEqual(palette.filteredActions[safe: palette.selectedIndex]?.title, "task-5")
            XCTAssertEqual(harness.agentLaunches, [], "unfolding resumes nothing")
        }
    }

    /// Its worktree was cleaned up, its workspace closed: the worktree
    /// comes back on its branch, without a question, in a new workspace,
    /// where the next session of that worktree resumes too.
    func testACleanedUpWorktreeComesBackInANewWorkspace() throws {
        try UIFlowHarness.run { harness in
            let gone = harness.root + "/repo.feat-gone"
            try UIFlowHarness.git(["worktree", "add", "-q", "-b", "feat/gone", gone], at: harness.repo)
            try UIFlowHarness.git(["worktree", "remove", gone], at: harness.repo)
            let checkout = AgentSessionRecord.Checkout(branch: "feat/gone", worktreeRoot: gone, mainCheckout: harness.repo)
            let sibling = Self.session(
                Self.siblingID, title: "gone-task", folder: gone, workspaceID: "closed-workspace", checkout: checkout, hoursAgo: 3
            )
            try Self.seed([
                Self.session(Self.goneID, title: "gone-task", folder: gone, workspaceID: "closed-workspace", checkout: checkout),
                sibling
            ], in: harness)
            let workspaceCount = harness.shell.workspaces.count
            let product = try XCTUnwrap(ProductRegister.Store(spaceID: harness.shell.activeProfileID))
            let id = UUID()
            try product.update {
                try $0.add(.init(title: "Earlier work"), id: id, at: Date())
                try $0.record(.session(id: "closed-workspace", title: "Original"), on: id, at: Date())
            }

            try resumeFromPalette("gone-task", in: harness)
            harness.waitUntil("the resume") { harness.agentLaunches.count == 1 }
            XCTAssertEqual(harness.alerts, [])
            XCTAssertEqual(GitWorktree.currentBranch(at: gone), "feat/gone")
            XCTAssertEqual(harness.shell.workspaces.count, workspaceCount + 1)
            let workspace = try XCTUnwrap(harness.shell.activeWorkspace)
            XCTAssertEqual(workspace.title, "gone-task")
            XCTAssertEqual(workspace.cwd, gone)
            XCTAssertTrue(harness.agentLaunches[0].hasPrefix("command claude --resume '\(Self.goneID)'"))
            XCTAssertEqual(harness.shell.toast?.message, "The worktree is back at \(gone.abbreviatedPath())")

            harness.shell.resumeSession(sibling, spaceID: harness.shell.activeProfileID)
            harness.waitUntil("the second resume") { harness.agentLaunches.count == 2 }
            XCTAssertEqual(harness.shell.workspaces.count, workspaceCount + 1)
            XCTAssertEqual(workspace.columns.count, 2)
            XCTAssertEqual(try product.load().item(id)?.sessions.map(\.id), ["closed-workspace", workspace.id])
            XCTAssertTrue(harness.agentLaunches[1].hasPrefix("command claude --resume '\(Self.siblingID)'"))
        }
    }

    /// The history has a session running in a column whose agent no longer
    /// shows it (its binding dropped after a `^Z`): the panel lists it as
    /// open there, and Return goes to that column rather than starting it
    /// again.
    func testASessionTheHistoryHasRunningGoesToItsColumn() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let workspace = try XCTUnwrap(shell.activeWorkspace)
            let column = try XCTUnwrap(workspace.columns.first)
            // First, and its refresh with it: with no real agent in the
            // column, a refresh would end the session.
            shell.addColumn()
            XCTAssertNotIdentical(workspace.columns[safe: workspace.focusedIndex], column)
            let now = Date().timeIntervalSince1970
            for (event, source, at) in [(AgentHookEvent.Name.sessionStart, "startup", now - 60), (.userPromptSubmit, nil, now - 30)] {
                shell.sessionLedger.record(AgentSessionObservation(
                    agent: .claude, sessionID: Self.flowID, event: event, source: source, timestamp: at,
                    agentProcess: ProcessInstance(pid: 4242, startedAt: 1), name: "live-task", cwd: harness.repo,
                    transcriptPath: nil, checkout: nil, pullRequest: nil, workspaceID: workspace.id,
                    workspaceTitle: workspace.title, agentUUID: column.agentUUID, columnIndex: 0
                ), spaceID: shell.activeProfileID)
            }

            shell.showSessionHistory()
            let panel = try XCTUnwrap(shell.sessionHistoryPanel)
            XCTAssertEqual(panel.items, [.header("Open"), .row(0)])
            harness.press(.returnKey, in: panel.searchField?.window)
            XCTAssertIdentical(workspace.columns[safe: workspace.focusedIndex], column)
            XCTAssertEqual(harness.agentLaunches, [])
        }
    }

    /// Search Everywhere reads the sessions' Claude transcripts after the
    /// terminals: a no-flicker conversation keeps no scrollback. A match
    /// there resumes its session.
    func testSearchEverywhereFindsASessionByItsTranscript() throws {
        try UIFlowHarness.run { harness in
            let needle = "flow-transcript-needle"
            var record = Self.session(Self.flowID, title: "transcript-task", folder: harness.repo)
            let transcript = harness.root + "/transcript.jsonl"
            let prompt = #"{"type":"user","timestamp":"2026-10-04T10:00:00.000Z","message":{"role":"user","content":"please fix the \#(needle)"}}"#
            try (prompt + "\n").write(toFile: transcript, atomically: true, encoding: .utf8)
            // Written before the session's last event: it runs nowhere else.
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: record.lastActivityAt - 10)], ofItemAtPath: transcript
            )
            record.transcriptPath = transcript
            try Self.seed([record], in: harness)

            harness.shell.showGlobalSearch()
            let panel = try XCTUnwrap(harness.shell.globalSearchPanel)
            let field = try XCTUnwrap(panel.searchField)
            harness.type(needle.uppercased(), into: field)
            harness.waitUntil("the search to end") { !panel.isSearching && !panel.rows.isEmpty }
            XCTAssertEqual(panel.rows.map(\.place), ["transcript-task"])
            XCTAssertEqual(panel.rows.first?.excerpt, "please fix the \(needle)")
            XCTAssertTrue(panel.rows.first?.detail.hasPrefix("you · ") == true, panel.rows.first?.detail ?? "")
            let status = panel.statusLabel?.stringValue ?? ""
            XCTAssertTrue(status.hasSuffix(" · 1 match in 1 of 1 session"), status)

            harness.press(.returnKey, in: field.window)
            XCTAssertFalse(panel.isVisible)
            harness.waitUntil("the resume") { harness.agentLaunches.count == 1 }
            XCTAssertTrue(harness.agentLaunches[0].hasPrefix("command claude --resume '\(Self.flowID)'"))
        }
    }

    /// Two sessions of one cleaned-up worktree, resumed at once: both plan
    /// to bring it back, the second finds it back and resumes there.
    func testTwoResumesOfOneWorktreeBringItBackOnce() throws {
        try UIFlowHarness.run { harness in
            let gone = harness.root + "/repo.feat-gone"
            try UIFlowHarness.git(["worktree", "add", "-q", "-b", "feat/gone", gone], at: harness.repo)
            try UIFlowHarness.git(["worktree", "remove", gone], at: harness.repo)
            let checkout = AgentSessionRecord.Checkout(branch: "feat/gone", worktreeRoot: gone, mainCheckout: harness.repo)
            let first = Self.session(Self.goneID, title: "gone-task", folder: gone, workspaceID: "closed-workspace", checkout: checkout)
            let second = Self.session(Self.siblingID, title: "gone-task", folder: gone, workspaceID: "closed-workspace", checkout: checkout)
            try Self.seed([first, second], in: harness)
            let workspaceCount = harness.shell.workspaces.count

            harness.shell.resumeSession(first, spaceID: harness.shell.activeProfileID)
            harness.shell.resumeSession(second, spaceID: harness.shell.activeProfileID)
            harness.waitUntil("both resumes") { harness.agentLaunches.count == 2 }
            XCTAssertEqual(harness.shell.workspaces.count, workspaceCount + 1)
            XCTAssertEqual(harness.shell.activeWorkspace?.columns.count, 2)
            XCTAssertEqual(harness.alerts, [])
            // One checkout, whole: two `worktree add` at once break it.
            XCTAssertEqual(GitWorktree.currentBranch(at: gone), "feat/gone")
            XCTAssertEqual(try UIFlowHarness.git(["status", "--porcelain"], at: gone), "")
            XCTAssertEqual(harness.shell.toast?.message, "The worktree is back at \(gone.abbreviatedPath())")
        }
    }

    /// A post-checkout hook that fails leaves the worktree behind: it
    /// resumes there, and git's error shows.
    func testAFailingCheckoutHookStillResumes() throws {
        try UIFlowHarness.run { harness in
            let hooks = harness.root + "/hooks"
            try FileManager.default.createDirectory(atPath: hooks, withIntermediateDirectories: true)
            try "#!/bin/sh\necho hook-refused >&2\nexit 3\n".write(toFile: hooks + "/post-checkout", atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hooks + "/post-checkout")
            let gone = harness.root + "/repo.feat-gone"
            try UIFlowHarness.git(["worktree", "add", "-q", "-b", "feat/gone", gone], at: harness.repo)
            try UIFlowHarness.git(["worktree", "remove", gone], at: harness.repo)
            try UIFlowHarness.git(["config", "core.hooksPath", hooks], at: harness.repo)
            let checkout = AgentSessionRecord.Checkout(branch: "feat/gone", worktreeRoot: gone, mainCheckout: harness.repo)
            try Self.seed([Self.session(Self.goneID, title: "gone-task", folder: gone, checkout: checkout)], in: harness)

            try resumeFromPalette("gone-task", in: harness)
            harness.waitUntil("the resume") { harness.agentLaunches.count == 1 }
            XCTAssertEqual(harness.shell.toast?.message, "The worktree is back, but git reported: hook-refused")
            XCTAssertEqual(harness.shell.activeWorkspace?.cwd, gone)
        }
    }

    /// Conversations had outside Nirux come back as tasks, in the space born
    /// from their repository: one from a worktree removed since, which its
    /// branch brings back, and one in the main checkout, in a workspace of
    /// its own beside the one open there. One the history has stays out;
    /// one whose folder and repository are gone can't be checked.
    func testImportedConversationsBecomeTasks() throws {
        try UIFlowHarness.run { harness in
            let gone = harness.root + "/repo.feat-gone"
            try UIFlowHarness.git(["worktree", "add", "-q", "-b", "feat/gone", gone], at: harness.repo)
            try UIFlowHarness.git(["worktree", "remove", gone], at: harness.repo)
            // A worktree no conversation ran in comes as it is.
            let quiet = harness.root + "/repo.quiet"
            try UIFlowHarness.git(["worktree", "add", "-q", "-b", "quiet", quiet], at: harness.repo)
            // One a conversation ran in 10 days ago comes with it; one the
            // history has a session in stays out.
            let talk = harness.root + "/repo.talk", seen = harness.root + "/repo.seen"
            for (path, branch) in [(talk, "talk"), (seen, "seen")] {
                try UIFlowHarness.git(["worktree", "add", "-q", "-b", branch, path], at: harness.repo)
            }
            for file in ["HEAD", "index", "logs/HEAD"] {
                try FileManager.default.setAttributes(
                    [.modificationDate: Date(timeIntervalSinceNow: -240 * 3600)], ofItemAtPath: harness.repo + "/.git/worktrees/repo.talk/" + file
                )
            }
            @MainActor func transcript(_ id: String, _ cwd: String, _ branch: String?, _ title: String, _ hoursAgo: Double, project: String = "-demo") throws {
                var prompt: [String: Any] = ["type": "user", "cwd": cwd, "sessionId": id, "entrypoint": "cli"]
                prompt["gitBranch"] = branch
                let lines = try [prompt, ["type": "ai-title", "aiTitle": title]].map {
                    String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) + "\n"
                }
                let url = URL(fileURLWithPath: harness.home + "/.claude/projects/\(project)/\(id).jsonl")
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try lines.joined().write(to: url, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -hoursAgo * 3600)], ofItemAtPath: url.path)
            }
            try transcript(Self.importedGoneID, gone, "feat/gone", "Gone feature", 1)
            // Started in a package of the repository, still there.
            let package = harness.repo + "/packages/api"
            try FileManager.default.createDirectory(atPath: package, withIntermediateDirectories: true)
            try transcript(Self.importedRepoID, package, nil, "Repo chat", 2)
            // In a folder gone from a repository no space has, on a branch
            // its main checkout isn't on: its Resume asks, and Return cancels.
            let other = harness.root + "/other"
            try FileManager.default.createDirectory(atPath: other, withIntermediateDirectories: true)
            try UIFlowHarness.git(["init", "-q", "-b", "main"], at: other)
            try UIFlowHarness.git(["-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-q", "--allow-empty", "-m", "init"], at: other)
            try transcript(Self.importedOtherID, other + "/scratch", "feat/elsewhere", "Other chat", 2.5)
            try transcript(Self.flowID, harness.repo, nil, "Known chat", 3)
            try transcript(Self.importedLostID, harness.root + "/vanished/sub", nil, "Lost chat", 4)
            let talkFolder = try XCTUnwrap(talk.realPath)
            try transcript(
                Self.importedTalkID, talkFolder, "talk", "Talk chat", 240,
                project: String(talkFolder.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
            )
            // A Codex rollout an hour old: no `codex` that may still hold it.
            let codexDay = Date(timeIntervalSinceNow: -3600)
            let day = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: codexDay)
            let rollout = URL(fileURLWithPath: harness.home + String(
                format: "/.codex/sessions/%04d/%02d/%02d/rollout-%@.jsonl", day.year ?? 0, day.month ?? 0, day.day ?? 0, Self.importedCodexID
            ))
            try FileManager.default.createDirectory(at: rollout.deletingLastPathComponent(), withIntermediateDirectories: true)
            let branch = try XCTUnwrap(GitWorktree.currentBranch(at: harness.repo))
            let meta: [String: Any] = [
                "type": "session_meta",
                "payload": ["id": Self.importedCodexID, "cwd": harness.repo, "source": "cli", "git": ["branch": branch]]
            ]
            try (JSONSerialization.data(withJSONObject: meta) + Data("\n".utf8)).write(to: rollout)
            try FileManager.default.setAttributes([.modificationDate: codexDay.addingTimeInterval(-1800)], ofItemAtPath: rollout.path)
            try Self.seed([
                Self.session(Self.flowID, title: "flow-task", folder: harness.repo, hoursAgo: 3),
                Self.session(Self.seenID, title: "seen-task", folder: seen, hoursAgo: 48)
            ], in: harness)
            let workspacesBefore = Set(harness.shell.workspaces.map(\.id))

            harness.shell.showConversationImport()
            let panel = try XCTUnwrap(harness.shell.conversationImportPanel)
            harness.waitUntil("the list") { panel.isLoaded }
            XCTAssertEqual(panel.sections.map(\.title), ["repo", "other", "No Repository"])
            XCTAssertEqual(
                panel.sections.map { $0.rows.map(\.title) },
                [["Gone feature", branch, "Repo chat", "quiet", "feat/flow", "talk"], ["Other chat"], ["Lost chat"]]
            )
            XCTAssertTrue(panel.sections[0].rows[5].detail.hasPrefix("Worktree · 10 days ago · Claude “Talk chat” · "))
            XCTAssertEqual(panel.sections[2].rows[0].unavailable, "Its folder is gone, and no repository holds it")
            XCTAssertTrue(panel.sections[1].rows[0].detail.contains("folder gone, resumes in the main checkout"))
            XCTAssertTrue(panel.sections[0].rows[0].detail.contains("folder gone, its worktree comes back"))
            XCTAssertEqual(
                panel.checkedIDs, [
                    "claude:\(Self.importedGoneID)", "codex:\(Self.importedCodexID)", "claude:\(Self.importedRepoID)",
                    "claude:\(Self.importedOtherID)"
                ]
            )
            let content = try XCTUnwrap(panel.panel?.contentView)
            for title in ["quiet", "talk"] { try XCTUnwrap(UIFlowHarness.button(titled: title, in: content)).performClick(nil) }
            let open = try XCTUnwrap(UIFlowHarness.button(titled: "Open 6 Tasks", in: content))
            open.performClick(nil)
            XCTAssertNil(harness.shell.conversationImportPanel)

            harness.waitUntil("the four resumes") { harness.agentLaunches.count == 4 }
            harness.waitUntil("the cancelled one") { harness.shell.sessionResume.inFlight.isEmpty }
            XCTAssertEqual(harness.alerts, ["Resume “Other chat”?"])
            XCTAssertFalse(harness.shell.profiles.contains { $0.name == "other" }, "no space left empty")
            XCTAssertNil(harness.shell.sessionLedger.session(agent: .claude, sessionID: Self.importedOtherID), "still in the list")
            XCTAssertEqual(GitWorktree.currentBranch(at: gone), "feat/gone")
            for id in [Self.importedGoneID, Self.importedRepoID, Self.importedTalkID] {
                XCTAssertTrue(harness.agentLaunches.contains { $0.hasPrefix("command claude --resume '\(id)'") }, id)
            }
            XCTAssertTrue(harness.agentLaunches.contains { $0.contains("codex") && $0.contains(Self.importedCodexID) })
            harness.waitUntil("the worktree") { harness.shell.workspaces.count == workspacesBefore.count + 5 }
            let added = harness.shell.workspaces.filter { !workspacesBefore.contains($0.id) }
            XCTAssertEqual(Set(added.map(\.title)), ["Gone feature", branch, "Repo chat", "quiet", "Talk chat"])
            XCTAssertEqual(
                Set(added.map { $0.cwd.realPath ?? $0.cwd }),
                [gone, package.realPath ?? package, harness.repo.realPath ?? harness.repo, quiet.realPath ?? quiet, talkFolder]
            )
            XCTAssertEqual(GitWorktree.currentBranch(at: quiet), "quiet", "nothing moved")
            XCTAssertTrue(added.allSatisfy(\.isImported), "Nirux didn't make their checkouts")
            let reread = try JSONDecoder().decode(PersistedState.self, from: JSONEncoder().encode(harness.shell.persistedState()))
            XCTAssertEqual(Set(reread.workspaces.filter(\.isImported).compactMap(\.id)), Set(added.map(\.id)), "kept across launches")
            let spaceID = try XCTUnwrap(added.first?.profileID)
            XCTAssertEqual(Set(added.map(\.profileID)), [spaceID])
            XCTAssertNotEqual(spaceID, WorkspaceProfile.defaultID)
            XCTAssertEqual(harness.shell.profiles.first { $0.id == spaceID }?.name, "repo")
            let recorded = harness.shell.sessionLedger.sessions(inSpace: spaceID)
            XCTAssertEqual(Set(recorded.map(\.sessionID)), [Self.importedGoneID, Self.importedCodexID, Self.importedRepoID, Self.importedTalkID])
            let checkout = try XCTUnwrap(recorded.first { $0.sessionID == Self.importedGoneID }?.checkout)
            XCTAssertEqual([checkout.branch, checkout.worktreeRoot, checkout.mainCheckout?.realPath], ["feat/gone", gone, harness.repo])
        }
    }

    /// A worktree's own row whose worktree opened meanwhile (⌘N, a Resume
    /// from the history): its conversation joins that workspace as a new
    /// column, and no space is made for it.
    func testAnImportedWorktreeConversationJoinsAWorkspaceOpenThere() throws {
        try UIFlowHarness.run { harness in
            let talk = harness.root + "/repo.talk"
            try UIFlowHarness.git(["worktree", "add", "-q", "-b", "talk", talk], at: harness.repo)
            let transcript = harness.home + "/.claude/projects/-demo/\(Self.importedTalkID).jsonl"
            try FileManager.default.createDirectory(atPath: (transcript as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try Data("{\"type\":\"user\",\"cwd\":\"\(talk)\",\"sessionId\":\"\(Self.importedTalkID)\"}\n".utf8)
                .write(to: URL(fileURLWithPath: transcript))
            let hourAgo = Date(timeIntervalSinceNow: -3600)
            try FileManager.default.setAttributes([.modificationDate: hourAgo], ofItemAtPath: transcript)
            let conversation = FirstRunScan.Conversation(
                agent: .claude, sessionID: Self.importedTalkID, transcriptPath: transcript, folder: talk, folderExists: true,
                branch: "talk", repository: harness.repo, title: "Talk chat", lastActivity: hourAgo
            )
            let record = try XCTUnwrap(AgentSessionRecord.imported(conversation, checkoutRoot: talk))
            harness.shell.addWorkspace(title: "Talk by hand", cwd: talk)
            let open = try XCTUnwrap(harness.shell.workspaceOpen(in: talk))
            let (workspaceCount, spaceCount) = (harness.shell.workspaces.count, harness.shell.profiles.count)

            let worktree = ConversationImport.Worktree(path: talk, repository: harness.repo, branch: "talk", conversation: conversation, lastActivity: nil)
            harness.shell.importConversations([], worktrees: [(worktree: worktree, record: record)])
            harness.waitUntil("the resume") { harness.agentLaunches.count == 1 }
            XCTAssertTrue(harness.agentLaunches.first?.hasPrefix("command claude --resume '\(Self.importedTalkID)'") == true, "\(harness.agentLaunches)")
            XCTAssertEqual(harness.shell.workspaces.count, workspaceCount, "no second workspace")
            XCTAssertEqual(harness.shell.profiles.count, spaceCount, "no space made")
            XCTAssertEqual(open.columns.count, 2)
            XCTAssertFalse(open.isImported, "the user opened it")
        }
    }

    /// Resuming in the main checkout asks first; a session whose
    /// transcript is gone says so.
    func testAResumeElsewhereAsksFirst() throws {
        try UIFlowHarness.run { harness in
            let lost = Self.session(
                Self.lostID, title: "lost-task", folder: harness.root + "/repo.feat-lost",
                checkout: AgentSessionRecord.Checkout(
                    branch: "feat/lost", worktreeRoot: harness.root + "/repo.feat-lost", mainCheckout: harness.repo
                )
            )
            var forgotten = Self.session(Self.forgottenID, title: "forgotten-task", folder: harness.repo)
            forgotten.transcriptPath = harness.root + "/missing.jsonl"
            try Self.seed([lost, forgotten], in: harness)
            let workspaceCount = harness.shell.workspaces.count

            // Return answers Cancel, the first button.
            try resumeFromPalette("lost-task", in: harness)
            harness.waitUntil("the question") { harness.alerts.count == 1 }
            XCTAssertEqual(harness.alerts, ["Resume “lost-task”?"])
            harness.waitUntil("the cancel") { harness.shell.sessionResume.inFlight.isEmpty }
            XCTAssertEqual(harness.agentLaunches, [])

            harness.alertResponses = [.alertSecondButtonReturn]
            try resumeFromPalette("lost-task", in: harness)
            harness.waitUntil("the resume") { harness.agentLaunches.count == 1 }
            XCTAssertEqual(harness.alerts.count, 2)
            // The workspace open on the main checkout takes it.
            XCTAssertEqual(harness.shell.workspaces.count, workspaceCount)
            let workspace = try XCTUnwrap(harness.shell.activeWorkspace)
            XCTAssertEqual(workspace.cwd, harness.repo)
            XCTAssertEqual(workspace.columns[safe: workspace.focusedIndex]?.launchDirectory, harness.repo)
            XCTAssertEqual(workspace.columns.count, 2)

            try resumeFromPalette("forgotten-task", in: harness)
            let message = SessionHistory.message(.transcriptGone, agent: .claude)
            harness.waitUntil("the toast") { harness.shell.toast?.message == message }
            XCTAssertEqual(harness.agentLaunches.count, 1)
        }
    }
}
