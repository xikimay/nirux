import AppKit
import XCTest
@testable import Nirux

/// A restored layout brings its agent columns back without their agents:
/// each starts when its column shows, gets the focus, or the user asks
/// (see NiruxShellView+LazyRestore.swift). No agent runs here: the launch
/// goes to a recorder.
@MainActor
final class LazyRestoreTests: XCTestCase {
    private struct Launch: Equatable {
        let column: ObjectIdentifier
        let command: String
    }

    private final class Recorder {
        var launches: [Launch] = []
        var commands: [String] { launches.map(\.command) }
    }

    private static let sessionA = "5f0c8a52-6a0e-4d7c-9f0e-2b1f6d1c9a11"
    private static let sessionB = "0b7e3c1d-2a44-4f5e-8c6b-7d9e0f1a2b3c"
    private static let sessionC = "9a8b7c6d-5e4f-4a3b-9c2d-1e0f9a8b7c6d"
    private static let sessionD = "6e5d4c3b-2a19-4f8e-a7d6-c5b4a3928170"
    private static let thread = "3c2b1a09-8f7e-4d6c-9b5a-493827160504"
    private static let sessionE = "2d4f6a8c-1b3e-4c5d-8e7f-90a1b2c3d4e5"
    private static let sessionF = "7b6a5948-3726-4150-9e8d-7c6b5a493827"

    /// One per test: XCTest makes a test case instance per test method.
    private nonisolated let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("nirux-lazy-restore-\(UUID().uuidString)").path

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(atPath: root + "/state", withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: root)
    }

    private static func claude(_ sessionID: String?, title: String? = nil, status: PersistedAgentStatus? = nil,
                               cwd: String, width: Double = 0.5) -> PersistedColumn {
        PersistedColumn(
            widthPreset: width, cwd: cwd, columnType: .claudeCode, webViewURL: nil,
            claudeLaunchMode: .auto, codexLaunchMode: nil,
            claudeSessionID: sessionID, claudeSessionIsUnprompted: sessionID == nil ? true : nil,
            agentUUID: UUID().uuidString, lastAgentTitle: title, lastAgentStatus: status
        )
    }

    private static func codex(_ threadID: String, cwd: String) -> PersistedColumn {
        PersistedColumn(
            widthPreset: 1, cwd: cwd, columnType: .codex, webViewURL: nil,
            claudeLaunchMode: nil, codexLaunchMode: .default, codexSessionID: threadID, agentUUID: UUID().uuidString
        )
    }

    private func workspace(_ title: String, _ columns: [PersistedColumn], focused: Int = 0) -> PersistedWorkspace {
        PersistedWorkspace(id: title, title: title, cwd: root, columns: columns, focusedColumnIndex: focused)
    }

    /// The space's settings file every Claude launch names (ClaudeSpaceSettings).
    private static var settings: String {
        " '--settings=\(ClaudeSpaceSettings.fileURL(spaceID: WorkspaceProfile.defaultID)?.path ?? "")'"
    }

    private static func resume(_ sessionID: String) -> String {
        "command claude --resume '\(sessionID)' --permission-mode auto\(Self.settings)"
    }

    /// Three half-width agents in the workspace on screen (the third only
    /// shows a sliver at the edge), a Codex column and a fresh Claude in
    /// the two others.
    private func layout(resumeOnLaunch: AgentResumeOnLaunch? = nil) -> PersistedState {
        var state = PersistedState(
            workspaces: [
                workspace("a", [
                    Self.claude(Self.sessionA, cwd: root),
                    Self.claude(Self.sessionB, cwd: root),
                    Self.claude(Self.sessionC, title: "✳ Fix the login form", status: .needsAttention, cwd: root)
                ]),
                workspace("b", [Self.codex(Self.thread, cwd: root)]),
                workspace("c", [Self.claude(nil, cwd: root, width: 1)])
            ],
            activeWorkspaceIndex: 0
        )
        var settings = PersistedSettings()
        settings.agentResumeOnLaunch = resumeOnLaunch
        state.settings = settings
        return state
    }

    /// Restores `state` into a shell on throwaway state whose agent
    /// launches go to the recorder.
    private func withRestoredShell(
        _ state: PersistedState, _ body: @MainActor (NiruxShellView, Recorder) throws -> Void
    ) throws {
        try withLaunchedShell(writing: { XCTAssertTrue(Persistence.save(state)) }, body)
    }

    /// Launches a shell as the app does, on the throwaway state `writing`
    /// leaves; its agent launches go to the recorder.
    private func withLaunchedShell(
        writing: () throws -> Void, _ body: @MainActor (NiruxShellView, Recorder) throws -> Void
    ) throws {
        let previous = ProcessInfo.processInfo.environment["NIRUX_STATE_DIR"]
        setenv("NIRUX_STATE_DIR", root + "/state", 1)
        defer {
            if let previous { setenv("NIRUX_STATE_DIR", previous, 1) } else { unsetenv("NIRUX_STATE_DIR") }
        }
        _ = NSApplication.shared
        let recorder = Recorder()
        let shell = NiruxShellView(frame: NSRect(x: 0, y: 0, width: 1400, height: 900), willRestoreState: true)
        shell.stopHeartbeat()
        shell.sideEffects.startRestoredAgent = { column, command in
            recorder.launches.append(Launch(column: ObjectIdentifier(column), command: command))
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1400, height: 900),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = shell
        defer {
            // What the shell deferred (a metadata refresh) runs on the
            // throwaway state.
            settle(shell)
            window.close()
        }
        try writing()
        shell.restoreState()
        settle(shell)
        try body(shell, recorder)
    }

    /// Long enough for the columns on screen to resume: the resume's wait,
    /// then until the resume ran, which a busy machine (classes run side by
    /// side, scripts/run-tests.sh) does late. One still waiting 3 s later
    /// keeps restarting its wait: that fails.
    private func settle(_ shell: NiruxShellView, file: StaticString = #filePath, line: UInt = #line) {
        RunLoop.main.run(until: Date().addingTimeInterval(NiruxShellView.onScreenResumeDelay + 0.15))
        let deadline = Date().addingTimeInterval(3)
        while shell.isOnScreenResumeScheduled, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertFalse(shell.isOnScreenResumeScheduled, "the resume kept waiting", file: file, line: line)
    }

    private func column(_ shell: NiruxShellView, _ workspace: Int, _ column: Int) throws -> ColumnState {
        try XCTUnwrap(shell.workspaces[safe: workspace]?.columns[safe: column])
    }

    // MARK: - When agents resume

    /// Off screen, a workspace whose terminals all sleep stays hidden; one
    /// that holds anything else shows, as before.
    func testOnlyAWorkspaceWhoseTerminalsAllSleepHidesOffScreen() throws {
        try withRestoredShell(layout()) { shell, _ in
            let sleeping = shell.workspaces[1]
            XCTAssertTrue(sleeping.containerView.isHidden)
            sleeping.addColumn(webViewURL: "about:blank")
            shell.relayout(animated: false)
            XCTAssertFalse(sleeping.containerView.isHidden, "a page runs there")
        }
    }

    /// A launch over an empty or unreadable state opens the home task, as a
    /// first launch does.
    func testALaunchWithNothingToRestoreOpensTheHomeTask() throws {
        for contents in [nil, "{ not a state"] as [String?] {
            try withLaunchedShell(writing: {
                if let contents { try contents.write(toFile: root + "/state/state.json", atomically: true, encoding: .utf8) }
            }) { shell, _ in
                XCTAssertEqual(shell.workspaces.map(\.cwd), [NSHomeDirectory()], contents ?? "empty")
                XCTAssertTrue(shell.activeWorkspace === shell.workspaces.first)
                XCTAssertEqual(shell.activeWorkspace?.columns.count, 1)
            }
        }
    }

    /// Search Everywhere searches every restored terminal, a sleeping one
    /// never shown too.
    func testSearchEverywhereSearchesEveryRestoredTerminal() throws {
        try withRestoredShell(layout()) { shell, _ in
            XCTAssertNil(try column(shell, 2, 0).terminalView, "never shown")
            XCTAssertEqual(shell.globalSearchTargets().count, 5)
        }
    }

    /// A task held on Nirux Cloud covers its worker's terminal from launch,
    /// shown or not.
    func testAHeldTasksWorkerIsCoveredBeforeItShows() throws {
        try withRestoredShell(layout()) { shell, _ in
            let worker = try column(shell, 2, 0)
            XCTAssertNil(worker.terminalView, "never shown")
            var online = CloudTask(
                id: "remote", server: URL(fileURLWithPath: root), sessionID: "s1", branch: nil,
                taken: CloudSnapshot.Taken(content: "digest")
            )
            online.workerID = try XCTUnwrap(worker.agentUUID)
            shell.workspaces[2].cloudTask = online
            shell.showCloudStandings()
            XCTAssertNotNil(worker.cloudOverlay)
        }
    }

    /// A space's prompt log, review findings and checklist log lose what is
    /// past their days at launch, whether or not anything reads them.
    func testLaunchTrimsTheSpacesLogs() throws {
        let state = URL(fileURLWithPath: root + "/state")
        let longAgo = Date().timeIntervalSince1970 - 40 * 86_400
        let space = WorkspaceProfile.defaultID
        LoopLog.lines.append(.init(time: longAgo, tool: "Bash", target: "swift build", mode: nil), spaceID: space, stateDirectory: state)
        ReviewFindings.lines.append(
            .init(time: longAgo, workspace: "W", task: "feat/x", round: 1, findings: []), spaceID: space, stateDirectory: state
        )
        ReviewChecklist.reaches.append(.init(time: longAgo, session: "s", kind: .started), spaceID: space, stateDirectory: state, trims: false)
        try withRestoredShell(layout()) { _, _ in
            LoopLog.lines.queue.sync {}
            ReviewFindings.lines.queue.sync {}
            ReviewChecklist.reaches.queue.sync {}
            XCTAssertEqual(LoopLog.lines.load(spaceID: space), [])
            XCTAssertEqual(ReviewFindings.lines.load(spaceID: space), [])
            XCTAssertEqual(ReviewChecklist.reaches.load(spaceID: space), [])
        }
    }

    func testOnlyTheAgentsOnScreenResumeAtLaunch() throws {
        try withRestoredShell(layout()) { shell, recorder in
            XCTAssertEqual(recorder.commands, [Self.resume(Self.sessionA), Self.resume(Self.sessionB)])
            XCTAssertTrue(try column(shell, 0, 2).isAwaitingResume, "an edge sliver doesn't show the agent")
            XCTAssertEqual(shell.deferredAgentCount, 3)

            // Every column keeps its session until its agent runs.
            let saved = shell.persistedState()
            XCTAssertEqual(saved.workspaces.map { $0.columns.map(\.claudeSessionID) }, [
                [Self.sessionA, Self.sessionB, Self.sessionC], [nil], [nil]
            ])
            XCTAssertEqual(saved.workspaces[1].columns[0].codexSessionID, Self.thread)
            XCTAssertEqual(saved.workspaces[2].columns[0].claudeSessionIsUnprompted, true)
            XCTAssertEqual(saved.workspaces[0].columns[2].lastAgentTitle, "✳ Fix the login form")
            XCTAssertEqual(saved.workspaces[0].columns[2].lastAgentStatus, .needsAttention)

            shell.switchToWorkspace(1)
            settle(shell)
            XCTAssertEqual(recorder.commands.last, "command codex resume '\(Self.thread)'")

            shell.switchToWorkspace(0)
            settle(shell)
            XCTAssertEqual(recorder.launches.count, 3, "agents resume once")
            shell.focusColumnByIndex(2)
            settle(shell)
            XCTAssertEqual(recorder.launches.last, Launch(
                column: ObjectIdentifier(try column(shell, 0, 2)), command: Self.resume(Self.sessionC)
            ))
            XCTAssertTrue(try column(shell, 2, 0).isAwaitingResume)
            XCTAssertEqual(shell.deferredAgentCount, 1)
        }
    }

    /// An agent the user keeps has no Resume on its row. After their own
    /// Quit too, one last seen working is the wake loop's, which lets its
    /// turn go on once the week's usage is read, "All at once" or not, and
    /// what one had asked comes back for its row. A task waits for its
    /// Resume. In a space that leaves work at rest after a relaunch, the one
    /// last seen working starts at the launch as the others do, untold.
    func testAKeptAgentAfterTheUsersQuit() throws {
        func state(_ resumeOnLaunch: AgentResumeOnLaunch = .lazily) -> PersistedState {
            var kept = workspace("kept", [Self.claude(Self.sessionA, status: .working, cwd: root), Self.claude(Self.sessionE, status: .working, cwd: root)])
            kept.isResident = true
            var asksWorking = Self.claude(UUID().uuidString, status: .working, cwd: root)
            asksWorking.lastAgentQuestion = "Shall I renew it?"
            var asks = workspace("asks", [asksWorking])
            asks.isResident = true
            var asking = Self.claude(Self.sessionB, status: .needsAttention, cwd: root)
            asking.lastAgentQuestion = "Shall I renew it?"
            var resting = workspace("resting", [asking])
            resting.isResident = true
            var fresh = workspace("fresh", [Self.claude(nil, status: .working, cwd: root)])
            fresh.isResident = true
            var unconfirmed = Self.codex(Self.sessionD, cwd: root)
            (unconfirmed.codexLaunchMode, unconfirmed.lastAgentStatus) = (nil, .working)
            var outside = workspace("outside", [unconfirmed])
            (outside.isResident, outside.startedOutsideNirux) = (true, true)
            var state = PersistedState(workspaces: [
                workspace("shown", [Self.codex(Self.thread, cwd: root)]), kept, resting, fresh, outside, asks,
                workspace("task", [Self.claude(Self.sessionC, status: .working, cwd: root)])
            ], activeWorkspaceIndex: 0)
            state.quitByUser = true
            var settings = PersistedSettings()
            settings.agentResumeOnLaunch = resumeOnLaunch
            state.settings = settings
            return state
        }
        func task(_ title: String, in shell: NiruxShellView) throws -> WorkspaceState {
            try XCTUnwrap(shell.workspaces.first { $0.title == title })
        }
        func agent(_ title: String, in shell: NiruxShellView) throws -> ColumnState {
            try XCTUnwrap(try task(title, in: shell).columns.first)
        }
        try withRestoredShell(state()) { shell, recorder in
            XCTAssertEqual(recorder.commands, ["command codex resume '\(Self.thread)'"], "only the column on screen")
            XCTAssertTrue(shell.pendingLeadNotices.isEmpty)
            let (kept, other) = (try task("kept", in: shell), try task("task", in: shell))
            XCTAssertTrue(shell.cutColumns(of: kept).elementsEqual(kept.columns, by: ===), "both its Claudes")
            XCTAssertTrue(shell.cutColumns(of: try task("asks", in: shell)).isEmpty, "a question waits for the user")
            XCTAssertEqual(shell.sidebarDeferredAgent(of: try XCTUnwrap(kept.columns.first), in: kept)?.tooltip,
                           "Not resumed yet: claude session · last seen working. Resume starts it here.")
            XCTAssertTrue(shell.cutColumns(of: other).isEmpty, "a task's waits for its Resume")
            XCTAssertTrue(shell.cutColumns(of: try task("resting", in: shell)).isEmpty, "it waited for the user")
            XCTAssertTrue(shell.cutColumns(of: try task("fresh", in: shell)).isEmpty, "no conversation to go on with")
            XCTAssertTrue(shell.cutColumns(of: try task("outside", in: shell)).isEmpty, "its Codex mode is the user's to confirm")
            // Selected, it still waits to be told: within a minute, once the week's usage is read.
            shell.switchToWorkspace(try XCTUnwrap(shell.workspaces.firstIndex { $0 === kept }))
            settle(shell)
            let cut = try agent("kept", in: shell)
            XCTAssertTrue(cut.isAwaitingResume)
            XCTAssertEqual(recorder.commands.count, 1)
            cut.layoutWithHeader(width: 600, height: 400)
            XCTAssertEqual(cut.deferredAgentOverlay?.subviews.compactMap { ($0 as? NSTextField)?.stringValue }.first,
                           "Not resumed yet — click to resume", "showing it doesn't")
            let asked = try agent("resting", in: shell)
            XCTAssertEqual(asked.deferredAgent?.asked, "Shall I renew it?")
            XCTAssertEqual(shell.sidebarDeferredAgent(of: asked, in: try task("resting", in: shell))?.asked, "Shall I renew it?")
            XCTAssertEqual(shell.sidebarDeferredAgent(of: asked, in: try task("resting", in: shell))?.choosesMode, false)
            XCTAssertEqual(shell.sidebarDeferredAgent(of: try agent("outside", in: shell), in: try task("outside", in: shell))?.choosesMode, true)
            let saved = shell.persistedState().workspaces.first { $0.title == "resting" }
            XCTAssertEqual(saved?.columns.first?.lastAgentQuestion, "Shall I renew it?", "kept until it resumes")
            // Weighed when its column came back: a task kept since isn't told, nor an agent that is one no more.
            @MainActor func keep(_ workspace: WorkspaceState, _ kept: Bool) throws {
                XCTAssertTrue(shell.workspaceStore.setResident(at: try XCTUnwrap(shell.workspaces.firstIndex { $0 === workspace }), kept))
            }
            try keep(other, true)
            XCTAssertTrue(shell.cutColumns(of: other).isEmpty)
            try keep(kept, false)
            XCTAssertTrue(shell.cutColumns(of: kept).isEmpty)
            try keep(kept, true)
            XCTAssertTrue(shell.cutColumns(of: kept).isEmpty, "let go since: nothing tells it to go on")
            XCTAssertEqual(cut.deferredAgentOverlay?.content, cut.deferredAgent?.notice)
            XCTAssertEqual(cut.deferredAgent?.goesOn, false)
        }
        try withRestoredShell(state(.allAtOnce)) { shell, _ in
            XCTAssertTrue(try task("kept", in: shell).columns.allSatisfy(\.isAwaitingResume), "their turns go on as a wake does")
            XCTAssertTrue(try agent("asks", in: shell).isAwaitingResume)
            XCTAssertTrue(try agent("resting", in: shell).isAwaitingResume, "its question stays on its row")
            XCTAssertFalse(try agent("fresh", in: shell).isAwaitingResume)
            XCTAssertFalse(try agent("task", in: shell).isAwaitingResume)
            XCTAssertTrue(shell.pendingLeadNotices.isEmpty)
        }
        var off = SpaceDefaults()
        off.resumeWorkOnRelaunch = false
        let store = try XCTUnwrap(SpaceDefaultsStore(spaceID: WorkspaceProfile.defaultID, stateDirectory: URL(fileURLWithPath: root + "/state")))
        guard case .success = store.save(off) else { return XCTFail("defaults not saved") }
        try withRestoredShell(state()) { shell, recorder in
            let kept = try task("kept", in: shell)
            XCTAssertTrue(shell.cutColumns(of: kept).isEmpty)
            XCTAssertTrue(recorder.commands.contains(Self.resume(Self.sessionA)), "it starts at the launch as the others do")
            XCTAssertTrue(shell.pendingLeadNotices.isEmpty, "untold")
        }
        // Only a question or a dialog is kept: a finished turn or an error says nothing of it.
        XCTAssertEqual(AgentAttentionReason.askedInReply("Shall I renew it?").asked, "Shall I renew it?")
        XCTAssertEqual(AgentAttentionReason.question(nil).asked, "a question")
        XCTAssertEqual(AgentAttentionReason.permission(tool: "Bash", summary: "ls").asked, "permission · Bash", "a dialog too")
        for other in [AgentAttentionReason.turnFinished, .apiError(kind: "rate_limit", detail: nil), .message("Hello")] {
            XCTAssertNil(other.asked)
        }
    }

    /// A kept agent at rest starts in its conversation at the launch, after
    /// the user's Quit too and whatever its space's switch, with nothing
    /// typed and no wake counted. One that asked the user and one whose
    /// conversation Nirux can't name rest, as a task's agent does.
    func testAKeptAgentAtRestStartsAtLaunch() throws {
        func kept(_ title: String, _ column: PersistedColumn) -> PersistedWorkspace {
            var kept = workspace(title, [column])
            kept.isResident = true
            return kept
        }
        var asking = Self.claude(Self.sessionB, status: .needsAttention, cwd: root)
        asking.lastAgentQuestion = "Shall I renew it?"
        var state = PersistedState(workspaces: [
            workspace("shown", [Self.codex(Self.thread, cwd: root)]),
            kept("rests", Self.claude(Self.sessionA, status: .idle, cwd: root)),
            kept("asks", asking),
            kept("fresh", Self.claude(nil, status: .idle, cwd: root)),
            workspace("task", [Self.claude(Self.sessionC, status: .idle, cwd: root)])
        ], activeWorkspaceIndex: 0)
        state.quitByUser = true
        var off = SpaceDefaults()
        off.resumeWorkOnRelaunch = false
        let store = try XCTUnwrap(SpaceDefaultsStore(spaceID: WorkspaceProfile.defaultID, stateDirectory: URL(fileURLWithPath: root + "/state")))
        guard case .success = store.save(off) else { return XCTFail("defaults not saved") }
        try withRestoredShell(state) { shell, recorder in
            @MainActor func agent(_ title: String) throws -> ColumnState {
                try XCTUnwrap(shell.workspaces.first { $0.title == title }?.columns.first)
            }
            XCTAssertEqual(recorder.commands.sorted(), [Self.resume(Self.sessionA), "command codex resume '\(Self.thread)'"].sorted())
            XCTAssertFalse(try agent("rests").isAwaitingResume)
            XCTAssertTrue(shell.pendingLeadNotices.isEmpty, "nothing typed")
            XCTAssertEqual(shell.workspaces.first { $0.title == "rests" }?.wokeAt, [], "no wake counted")
            for title in ["asks", "fresh", "task"] {
                XCTAssertTrue(try agent(title).isAwaitingResume, title)
            }
        }
    }

    /// A kept Claude that a wake goes to within the hour rests until it,
    /// whose look weighs whether its conversation went cold: its wake or
    /// its watch, unless held (the day's count reached). Its other Claude,
    /// and a Codex, start.
    func testAKeptClaudeRestsUntilAWakeWithinTheHour() throws {
        let now = Date().timeIntervalSince1970
        let (soon, later) = (now + UsageSummary.hourCacheLifetime - 60, now + UsageSummary.hourCacheLifetime + 60)
        func kept(_ title: String, _ columns: [PersistedColumn], wake: TimeInterval? = nil, watch: TimeInterval? = nil) -> PersistedWorkspace {
            var kept = workspace(title, columns)
            kept.isResident = true
            kept.wake = wake.map { AgentWake(at: $0, reason: "renewal", agentUUID: columns[0].agentUUID) }
            kept.watch = watch.map { AgentWake(at: $0, reason: "checks") }
            return kept
        }
        var held = kept("held", [Self.claude(Self.sessionB, status: .idle, cwd: root)], wake: soon)
        held.wokeAt = Array(repeating: now, count: AgentWake.dailyCap)
        let state = PersistedState(workspaces: [
            workspace("shown", [Self.claude(nil, cwd: root, width: 1)]),
            kept("wakes soon", [Self.claude(Self.sessionD, status: .idle, cwd: root)], wake: soon),
            kept("wakes later", [Self.claude(Self.sessionE, status: .idle, cwd: root)], wake: later),
            kept("watches soon", [Self.claude(Self.sessionA, status: .idle, cwd: root)], watch: soon),
            held,
            kept("codex", [Self.codex(Self.thread, cwd: root)], wake: soon),
            kept("two", [Self.claude(Self.sessionC, status: .idle, cwd: root), Self.claude(Self.sessionF, status: .idle, cwd: root)], wake: soon)
        ], activeWorkspaceIndex: 0)
        try withRestoredShell(state) { shell, recorder in
            XCTAssertEqual(
                recorder.commands.filter { $0.contains("resume") }.sorted(),
                [Self.resume(Self.sessionE), Self.resume(Self.sessionB), Self.resume(Self.sessionF), "command codex resume '\(Self.thread)'"].sorted()
            )
            for title in ["wakes soon", "watches soon", "two"] {
                XCTAssertTrue(try XCTUnwrap(shell.workspaces.first { $0.title == title }?.columns.first).isAwaitingResume, title)
            }
        }
    }

    /// As at the launch, a kept agent rests while another column runs its
    /// conversation, and while Nirux Cloud holds its task.
    func testAKeptAgentRestsAtLaunchWhereItCantStartHere() throws {
        var state = layout()
        state.workspaces[1].columns = [Self.claude(Self.sessionD, cwd: root, width: 1)]
        state.workspaces[2].columns = [Self.claude(Self.sessionE, cwd: root, width: 1)]
        try withRestoredShell(state) { shell, recorder in
            let (elsewhere, held) = (shell.workspaces[1], shell.workspaces[2])
            let (runsElsewhere, onCloud) = (try column(shell, 1, 0), try column(shell, 2, 0))
            let active = try XCTUnwrap(shell.activeWorkspace)
            // perl keeps its arguments once running; a shell would exec them away.
            active.addColumn(command: "exec /usr/bin/perl -e 'sleep 30' \(Self.sessionD)")
            let running = try column(shell, 0, active.focusedIndex)
            @MainActor func runsSession() -> Bool {
                let foreground = running.pty?.foregroundProcess(snapshot: ProcessSnapshot())
                return foreground?.name == "perl" && foreground?.arguments.contains(Self.sessionD) == true
            }
            let deadline = Date().addingTimeInterval(5)
            while !runsSession(), Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
            XCTAssertTrue(runsSession(), "the other column's shell didn't start")
            held.cloudTask = CloudTask(
                id: "remote", server: URL(fileURLWithPath: root), sessionID: "s1", branch: nil, taken: CloudSnapshot.Taken(content: "digest")
            )
            for task in [elsewhere, held] {
                XCTAssertTrue(shell.workspaceStore.setResident(at: try XCTUnwrap(shell.workspaces.firstIndex { $0 === task }), true))
            }
            let started = recorder.commands
            shell.resumeAfterLaunch(all: false, afterUncleanExit: false)
            XCTAssertEqual(recorder.commands, started)
            XCTAssertTrue(runsElsewhere.isAwaitingResume, "another column runs its conversation")
            XCTAssertTrue(onCloud.isAwaitingResume, "Nirux Cloud holds its task")
            held.cloudTask = nil
            shell.resumeAfterLaunch(all: false, afterUncleanExit: false)
            XCTAssertEqual(recorder.commands, started + [Self.resume(Self.sessionE)], "a launch with its task back starts it")
        }
    }

    /// After a relaunch (an update at night), the Lead and an agent last
    /// seen working start on their own, wherever they are; an idle one waits
    /// for its column. Those mid-turn are told once to go on, the Lead too.
    /// The space's switch off, they wait, as before, but the kept agent,
    /// which starts untold.
    func testARelaunchResumesTheWorkThatWasGoingOn() throws {
        func state() -> PersistedState {
            let lead = Self.claude(Self.sessionA, status: .working, cwd: root, width: 1)
            var leadSpace = workspace("lead", [lead])
            leadSpace.isLead = true
            leadSpace.leadAgentUUID = lead.agentUUID
            leadSpace.profileID = "side"
            var kept = workspace("kept", [Self.claude(Self.sessionD, status: .working, cwd: root)])
            kept.isResident = true
            var state = PersistedState(workspaces: [
                workspace("shown", [Self.codex(Self.thread, cwd: root)]),
                leadSpace,
                workspace("tasks", [
                    Self.claude(Self.sessionB, status: .working, cwd: root), Self.claude(Self.sessionC, status: .idle, cwd: root)
                ]),
                kept
            ], activeWorkspaceIndex: 0)
            state.workspaceProfiles = [WorkspaceProfile.defaultProfile, WorkspaceProfile(id: "side", name: "side", colorHex: "#E0AF68")]
            return state
        }
        try withRestoredShell(state()) { shell, recorder in
            XCTAssertFalse(try column(shell, 1, 0).isAwaitingResume, "the Lead")
            XCTAssertFalse(try column(shell, 2, 0).isAwaitingResume, "last seen working")
            XCTAssertTrue(try column(shell, 2, 1).isAwaitingResume, "idle, nothing waits for it")
            XCTAssertTrue(try column(shell, 3, 0).isAwaitingResume, "a kept agent's turn goes on as a wake does")
            let lead = "command claude --resume '\(Self.sessionA)' --permission-mode auto "
                + "'--settings=\(ClaudeSpaceSettings.fileURL(spaceID: "side")?.path ?? "")'"
            XCTAssertEqual(Set(recorder.commands), [lead, Self.resume(Self.sessionB), "command codex resume '\(Self.thread)'"])
            let told = shell.pendingLeadNotices.filter { $0.text == "[Nirux Mission] " + RelaunchResume.continueText }
            XCTAssertEqual(told.map(\.agentUUID).sorted(), [try column(shell, 1, 0).agentUUID, try column(shell, 2, 0).agentUUID].compactMap { $0 }.sorted(),
                           "once each, typed when their prompt is free")
            XCTAssertEqual(Set(told.compactMap(\.forSessionID)), [Self.sessionA, Self.sessionB], "for the conversation it resumed")
        }

        // The user quit Nirux: nothing resumes but what shows.
        var quit = state()
        quit.quitByUser = true
        try withRestoredShell(quit) { shell, recorder in
            XCTAssertTrue(try column(shell, 2, 0).isAwaitingResume)
            XCTAssertEqual(recorder.commands, ["command codex resume '\(Self.thread)'"])
            XCTAssertTrue(shell.pendingLeadNotices.isEmpty)
        }
        // All at once: every agent resumes; after an unclean exit those
        // mid-turn are told to go on, after a Quit none is.
        var allAtOnce = state()
        var settings = PersistedSettings()
        settings.agentResumeOnLaunch = .allAtOnce
        allAtOnce.settings = settings
        try withRestoredShell(allAtOnce) { shell, _ in
            XCTAssertFalse(try column(shell, 2, 1).isAwaitingResume)
            XCTAssertEqual(shell.pendingLeadNotices.filter { $0.text.hasSuffix(RelaunchResume.continueText) }.count, 2)
        }
        allAtOnce.quitByUser = true
        try withRestoredShell(allAtOnce) { shell, _ in
            XCTAssertFalse(try column(shell, 2, 1).isAwaitingResume)
            XCTAssertTrue(shell.pendingLeadNotices.isEmpty)
            // Only the user's Quit writes it; any other save leaves it out.
            shell.saveState()
            XCTAssertNil(Persistence.load()?.quitByUser)
            shell.quitsByUser = true
            shell.saveState()
            XCTAssertEqual(Persistence.load()?.quitByUser, true)
        }

        var off = SpaceDefaults()
        off.resumeWorkOnRelaunch = false
        for space in [WorkspaceProfile.defaultID, "side"] {
            let store = try XCTUnwrap(SpaceDefaultsStore(spaceID: space, stateDirectory: URL(fileURLWithPath: root + "/state")))
            guard case .success = store.save(off) else { return XCTFail("defaults not saved") }
        }
        try withRestoredShell(state()) { shell, recorder in
            XCTAssertTrue(try column(shell, 1, 0).isAwaitingResume)
            XCTAssertTrue(try column(shell, 2, 0).isAwaitingResume)
            XCTAssertEqual(recorder.commands.sorted(), ["command codex resume '\(Self.thread)'", Self.resume(Self.sessionD)].sorted(),
                           "the column on screen, and the kept agent as any kept one")
            XCTAssertTrue(shell.pendingLeadNotices.isEmpty)
        }
    }

    /// Moving through workspaces starts only the agents of the one the
    /// user stops at.
    func testPassingThroughAWorkspaceDoesntResumeItsAgents() throws {
        try withRestoredShell(layout()) { shell, recorder in
            shell.switchToWorkspace(1)
            shell.switchToWorkspace(2)
            XCTAssertEqual(recorder.launches.count, 2, "not before the column stayed on screen")
            settle(shell)
            XCTAssertEqual(recorder.commands.last, "command claude --permission-mode auto\(Self.settings)")
            XCTAssertTrue(try column(shell, 1, 0).isAwaitingResume, "the workspace passed through")
        }
    }

    /// A working agent's title spinner refreshes the metadata several
    /// times a second: that must not hold back the column on screen.
    func testBusyAgentsElsewhereDontHoldBackTheColumnOnScreen() throws {
        try withRestoredShell(layout()) { shell, recorder in
            shell.switchToWorkspace(1)
            let deadline = Date().addingTimeInterval(NiruxShellView.onScreenResumeDelay * 3)
            while Date() < deadline {
                shell.refreshMetadata()
                RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            }
            XCTAssertEqual(recorder.commands.last, "command codex resume '\(Self.thread)'")
        }
    }

    /// Typing into a waiting column asks for its agent at once.
    func testTypingIntoAWaitingColumnResumesItAtOnce() throws {
        try withRestoredShell(layout()) { shell, recorder in
            let codex = try column(shell, 1, 0)
            func key(_ characters: String) throws -> NSEvent {
                try XCTUnwrap(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                    characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: 0
                ))
            }
            let shift = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .shift, timestamp: 0, windowNumber: 0, context: nil,
                characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 56
            ))
            XCTAssertTrue(NiruxApp.resumeAwaitingAgentOnTyping(shift, in: codex), "swallowed: no shell to take it")
            XCTAssertEqual(recorder.launches.count, 2, "a modifier alone asks for nothing")
            XCTAssertTrue(NiruxApp.resumeAwaitingAgentOnTyping(try key("a"), in: codex))
            XCTAssertEqual(recorder.commands.last, "command codex resume '\(Self.thread)'")
            XCTAssertFalse(NiruxApp.resumeAwaitingAgentOnTyping(try key("a"), in: codex), "keys go to its shell now")
        }
    }

    func testOnlyAPartWorthShowingCountsAsOnScreen() {
        let shows = { NiruxShellView.showsColumn(left: $0, width: $1, cameraX: 0, viewportWidth: 1_000) }
        XCTAssertTrue(shows(0, 500))
        XCTAssertTrue(shows(880, 500), "120 pt in view")
        XCTAssertFalse(shows(881, 500), "119 pt in view")
        XCTAssertTrue(shows(900, 100), "a narrow column, all in view")
        XCTAssertFalse(shows(901, 100))
        XCTAssertFalse(shows(1_000, 500))
        XCTAssertTrue(NiruxShellView.showsColumn(left: 400, width: 500, cameraX: 780, viewportWidth: 1_000))
        XCTAssertFalse(NiruxShellView.showsColumn(left: 400, width: 500, cameraX: 781, viewportWidth: 1_000))
    }

    /// A task that drives Chrome, saved and restored, resumes its Claude
    /// with Chrome and Code Mode off; another task's doesn't.
    func testAChromeTaskResumesItsClaudeWithChrome() throws {
        var chromeTask = workspace("a", [Self.claude(Self.sessionA, cwd: root)])
        chromeTask.usesChrome = true
        let state = PersistedState(workspaces: [chromeTask, workspace("b", [Self.claude(Self.sessionB, cwd: root)])], activeWorkspaceIndex: 0)
        try withRestoredShell(state) { shell, recorder in
            let chromeResume = "command env CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=0 claude --resume '\(Self.sessionA)' --permission-mode auto --chrome"
                + Self.settings
            XCTAssertEqual(recorder.commands, [chromeResume])
            XCTAssertTrue(shell.resumeAllDeferredAgents())
            XCTAssertEqual(recorder.commands, [chromeResume, Self.resume(Self.sessionB)])
        }
    }

    /// A task's effort, saved and restored, is on its agent's resumed
    /// launch line; another task's has none.
    func testATasksEffortIsOnItsRestoredAgentsLaunchLine() throws {
        var quick = workspace("a", [Self.claude(Self.sessionA, cwd: root)])
        quick.effort = .low
        let state = PersistedState(workspaces: [quick, workspace("b", [Self.claude(Self.sessionB, cwd: root)])], activeWorkspaceIndex: 0)
        try withRestoredShell(state) { shell, recorder in
            let resumed = try XCTUnwrap(recorder.commands.first)
            XCTAssertTrue(resumed.contains("--resume '\(Self.sessionA)'") && resumed.contains(" --effort low"), resumed)
            XCTAssertTrue(shell.resumeAllDeferredAgents())
            XCTAssertEqual(recorder.commands.last, Self.resume(Self.sessionB))
        }
    }

    func testResumeAllAgentsStartsEveryOneLeftOnce() throws {
        try withRestoredShell(layout()) { shell, recorder in
            XCTAssertTrue(shell.resumeAllDeferredAgents())
            XCTAssertEqual(Set(recorder.commands.dropFirst(2)), [
                Self.resume(Self.sessionC),
                "command codex resume '\(Self.thread)'",
                "command claude --permission-mode auto\(Self.settings)"
            ])
            XCTAssertEqual(shell.deferredAgentCount, 0)
            XCTAssertFalse(shell.resumeAllDeferredAgents())
            XCTAssertEqual(recorder.launches.count, 5)
        }
    }

    func testAllAtOnceResumesEveryAgentWithTheWindow() throws {
        try withRestoredShell(layout(resumeOnLaunch: .allAtOnce)) { shell, recorder in
            XCTAssertEqual(recorder.launches.count, 5)
            XCTAssertEqual(shell.deferredAgentCount, 0)
        }
    }

    /// A resumed agent's shell starts at the grid its column is laid out
    /// at, not at the size its new terminal reports first: nothing resizes
    /// it right after.
    func testAResumedAgentStartsAtItsColumnsGrid() throws {
        @MainActor final class Started { var size: (cols: Int, rows: Int)? }
        try withRestoredShell(layout()) { shell, _ in
            shell.sideEffects.startRestoredAgent = { column, _ in column.startShell(command: "true") }
            let waiting = try column(shell, 2, 0)
            let pty = try XCTUnwrap(waiting.pty)
            let started = Started()
            let starting = waiting.onShellStarting
            waiting.onShellStarting = {
                starting?()
                DispatchQueue.main.async { MainActor.assumeIsolated { started.size = pty.lastSize } }
            }
            shell.switchToWorkspace(2)
            waitUntil("the shell, then its terminal's grid") {
                let rows = pty.terminalSession.readViewportText()?.split(separator: "\n", omittingEmptySubsequences: false).count
                return started.size != nil && pty.lastSize.rows == rows
            }
            XCTAssertEqual(started.size?.cols, pty.lastSize.cols)
            XCTAssertEqual(started.size?.rows, pty.lastSize.rows)
        }
    }

    /// A resumed agent's shell starts as soon as its terminal reports the grid its view is laid
    /// out at, at that size.
    func testAResumedAgentStartsOnItsTerminalsLaidOutGrid() throws {
        let launch = DeferredAgentLaunch(launch: .claude(resume: .session(Self.sessionA), mode: .default), title: nil, lastStatus: nil)
        let column = ColumnState(cwd: root, deferredAgent: launch)
        let pty = try XCTUnwrap(column.pty)
        XCTAssertNotNil(column.takeDeferredAgent())
        column.startShell(command: "exit")
        column.terminalDidResize(columns: 123, rows: 45)
        pty.resize(cols: 47, rows: 16)
        XCTAssertNil(pty.shellPID, "a new surface's first report, before its layout reaches it")

        pty.resize(cols: 123, rows: 45)
        XCTAssertNotNil(pty.shellPID)
        XCTAssertEqual(pty.lastSize.cols, 123)
        XCTAssertEqual(pty.lastSize.rows, 45)
    }

    /// Sessions are claimed when the layout is restored, in its order: two
    /// columns holding one session never both resume it, whichever starts
    /// first.
    func testADuplicateSessionResumesOnceWhateverColumnStartsFirst() throws {
        var state = PersistedState(
            workspaces: [
                workspace("a", [Self.claude(Self.sessionA, cwd: root, width: 1)]),
                workspace("b", [Self.claude(Self.sessionA, cwd: root, width: 1)])
            ],
            activeWorkspaceIndex: 1
        )
        state.activeWorkspaceID = "b"
        try withRestoredShell(state) { shell, recorder in
            XCTAssertEqual(recorder.commands, ["command claude --resume --permission-mode auto\(Self.settings)"])
            shell.switchToWorkspace(0)
            settle(shell)
            XCTAssertEqual(recorder.commands.last, Self.resume(Self.sessionA))
        }
    }

    /// A session the user resumed in another column while this one waited
    /// is theirs: this one opens the picker.
    func testASessionResumedElsewhereMeanwhileOpensThePicker() throws {
        var state = layout()
        state.workspaces[1].columns = [Self.claude(Self.sessionD, cwd: root, width: 1)]
        try withRestoredShell(state) { shell, recorder in
            let elsewhere = try XCTUnwrap(shell.activeWorkspace)
            // perl keeps its arguments once running; a shell would exec
            // them away.
            elsewhere.addColumn(command: "exec /usr/bin/perl -e 'sleep 30' \(Self.sessionD)")
            let running = try column(shell, 0, elsewhere.focusedIndex)
            @MainActor func runsSession() -> Bool {
                let foreground = running.pty?.foregroundProcess(snapshot: ProcessSnapshot())
                return foreground?.name == "perl" && foreground?.arguments.contains(Self.sessionD) == true
            }
            let deadline = Date().addingTimeInterval(5)
            while !runsSession(), Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
            XCTAssertTrue(runsSession(), "the other column's shell didn't start")

            XCTAssertTrue(shell.resumeAllDeferredAgents())
            XCTAssertTrue(recorder.commands.contains("command claude --resume --permission-mode auto\(Self.settings)"), "\(recorder.commands)")
            XCTAssertFalse(recorder.commands.contains(Self.resume(Self.sessionD)))
        }
        XCTAssertEqual(
            AgentLaunch.codex(resume: .session(Self.thread), mode: .default)
                .openingElsewhere(["codex", "resume", Self.thread.uppercased()]),
            .codex(resume: .picker, mode: .default)
        )
        XCTAssertEqual(
            AgentLaunch.claude(resume: .session(Self.sessionA), mode: .plan).openingElsewhere([Self.thread]),
            .claude(resume: .session(Self.sessionA), mode: .plan)
        )
    }

    /// The same, for an agent that isn't in front of its terminal (a job
    /// in the background or stopped with ^Z): a stand-in `claude` runs as a
    /// background job of the other column's shell.
    func testASessionRunningBehindAnotherColumnsShellOpensThePicker() throws {
        let agent = root + "/claude"
        try FileManager.default.createSymbolicLink(atPath: agent, withDestinationPath: "/usr/bin/perl")
        var state = layout()
        state.workspaces[1].columns = [Self.claude(Self.sessionD, cwd: root, width: 1)]
        try withRestoredShell(state) { shell, recorder in
            let elsewhere = try XCTUnwrap(shell.activeWorkspace)
            // The shell in front names no session; its background job does.
            elsewhere.addColumn(command: "S=\(Self.sessionD) exec /bin/sh -c '\(agent) -e \"sleep 30\" \"$S\" & wait'")
            let running = try column(shell, 0, elsewhere.focusedIndex)
            @MainActor func runsInBackground() -> Bool {
                let snapshot = ProcessSnapshot()
                guard let shellPID = running.pty?.shellPID,
                      running.pty?.foregroundProcess(snapshot: snapshot)?.name == "sh" else { return false }
                return snapshot.descendantArguments(of: shellPID, named: ["claude"]).contains { $0.contains(Self.sessionD) }
            }
            let deadline = Date().addingTimeInterval(5)
            while !runsInBackground(), Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
            XCTAssertTrue(runsInBackground(), "the stand-in didn't start behind the shell")

            XCTAssertTrue(shell.resumeDeferredAgent(try column(shell, 1, 0), in: shell.workspaces[1]))
            XCTAssertEqual(recorder.commands.last, "command claude --resume --permission-mode auto\(Self.settings)")
        }
    }

    // MARK: - Asking for it

    func testSidebarResumeStartsTheAgentWhereItIs() throws {
        var state = layout()
        state.workspaces[1].columns[0].agentModel = "chosen-model"
        try withRestoredShell(state) { shell, recorder in
            let codex = try column(shell, 1, 0)
            let info = try XCTUnwrap(shell.sidebar.lastInfos.first { $0.index == 1 }?.columns.first)
            XCTAssertEqual(info.agentLabel, "Codex (chosen-model)")
            XCTAssertEqual(info.deferredAgent, SidebarDeferredAgent(
                agent: .codex, summary: "codex session", columnID: codex.id
            ))

            // A click aimed at another column that moved there does nothing.
            let resume = try XCTUnwrap(shell.sidebar.onDeferredAgentResume)
            resume(1, 0, UUID())
            XCTAssertEqual(recorder.launches.count, 2)

            resume(1, 0, codex.id)
            XCTAssertEqual(recorder.launches.last, Launch(
                column: ObjectIdentifier(codex), command: "command codex resume '\(Self.thread)' --model 'chosen-model'"
            ))
            XCTAssertEqual(shell.activeWSIndex, 0, "the workspace on screen stays")
            XCTAssertNil(shell.sidebar.lastInfos.first { $0.index == 1 }?.columns.first?.deferredAgent)
        }
    }

    func testClickingTheNoticeResumes() throws {
        var state = layout()
        state.workspaces[1].columns = [Self.claude(Self.sessionD, title: "Fix the login form", status: .needsAttention,
                                                   cwd: root, width: 1)]
        try withRestoredShell(state) { shell, recorder in
            // Out of view: the notice stays until asked. A click reaches it
            // on screen, once its column is laid out.
            let waiting = try column(shell, 1, 0)
            waiting.layoutWithHeader(width: 600, height: 400)
            let notice = try XCTUnwrap(waiting.deferredAgentOverlay)
            XCTAssertEqual(notice.content, .notResumed(
                processName: "claude", summary: "Fix the login form · last seen waiting for you"
            ))
            XCTAssertEqual(notice.subviews.compactMap { ($0 as? NSTextField)?.stringValue }, [
                "Not resumed yet — click or focus to resume",
                "claude · Fix the login form · last seen waiting for you"
            ])
            let drops = try XCTUnwrap(waiting.view as? DropTargetView)
            XCTAssertFalse(drops.acceptsFileDrops(), "no shell to take a dropped path")
            notice.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            )))
            XCTAssertEqual(recorder.commands.last, Self.resume(Self.sessionD))
            XCTAssertNil(waiting.deferredAgentOverlay)
            XCTAssertNil(notice.superview)
            XCTAssertTrue(drops.acceptsFileDrops())
        }
    }

    /// A folder removed since the restore (a cleaned-up worktree): the
    /// agent resumes in the workspace's, as a restore does. Its environment
    /// is the one of its workspace now.
    func testAnAgentWhoseFolderWentResumesInTheWorkspaceFolder() throws {
        let worktree = root + "/worktree"
        try FileManager.default.createDirectory(atPath: worktree, withIntermediateDirectories: true)
        var state = layout()
        state.workspaces[1].columns = [Self.codex(Self.thread, cwd: worktree)]
        try withRestoredShell(state) { shell, recorder in
            let codex = try column(shell, 1, 0)
            XCTAssertEqual(codex.launchDirectory, worktree)
            try FileManager.default.removeItem(atPath: worktree)
            shell.workspaces[1].profileID = "moved-space"
            XCTAssertTrue(shell.resumeDeferredAgent(codex, in: shell.workspaces[1]))
            XCTAssertEqual(recorder.commands.last, "command codex resume '\(Self.thread)'")
            XCTAssertEqual(codex.launchDirectory, root)
            XCTAssertEqual(codex.launchEnvironment?["NIRUX_PROFILE_ID"], "moved-space")
            XCTAssertEqual(codex.launchEnvironment?["NIRUX_AGENT_UUID"], codex.agentUUID)
        }
    }

    // MARK: - What a waiting column says

    func testSessionTitleComesFromTheAgentsTerminalTitle() {
        let title = DeferredAgentLaunch.sessionTitle(fromTerminalTitle:)
        XCTAssertEqual(title("✳ Fix the login form"), "Fix the login form")
        XCTAssertEqual(title("⠂ Fix the login form"), "Fix the login form", "a spinner frame")
        XCTAssertEqual(title("· Fix\nthe   login form"), "Fix the login form")
        XCTAssertEqual(title("[WIP] login"), "[WIP] login")
        for generic in [nil, "", "✳ Claude Code", "zsh", "-fish", "dash", "nu", "codex", "command claude --resume 'x'", "claude --resume"] {
            XCTAssertNil(title(generic), generic ?? "nil")
        }
        XCTAssertEqual(title(String(repeating: "a", count: 200))?.count, DeferredAgentLaunch.maxTitleLength)
    }

    func testRowAndNoticeSayWhatTheColumnHolds() throws {
        let agent = SidebarDeferredAgent(agent: .claude, summary: "claude session", columnID: UUID())
        let info = ColumnInfo(
            index: 1, processName: nil, abbreviatedCwd: nil, isFocused: false, isWebView: false, webTitle: nil,
            terminalTitle: nil, agentStatus: .idle, isEditor: false, editorFileName: nil, deferredAgent: agent
        )
        XCTAssertEqual(SidebarColumnChip(info).text.string.replacingOccurrences(of: "\u{FFFC}", with: ""), "Resume")
        XCTAssertTrue(SidebarColumnChip(info).toolTip.hasPrefix("claude · paused"))
        let workspace = WorkspaceInfo(
            id: "ws", index: 2, title: "t", profileID: WorkspaceProfile.defaultID, isInactive: false, columnCount: 1,
            focusedColumn: 0, gitBranch: nil, notification: nil, isActive: true, columns: [info], prInfo: nil,
            diffStats: nil, purpose: nil, nextStep: nil, blocker: nil, phase: .active, lastSummary: nil,
            lastActivityAt: nil
        )
        let card = SidebarWorkspaceCardRenderer(workspace: workspace, sidebarWidth: 260, yOffset: 800).render()
        let regions = card.hitAreas.map(\.region)
        let resume = regions.firstIndex {
            if case .deferredAgentResume(2, 1, agent.columnID) = $0 { return true }
            return false
        }
        let cardHit = regions.firstIndex {
            if case .workspace(2) = $0 { return true }
            return false
        }
        let icon = try XCTUnwrap(card.hitAreas.first { if case .column(2, 1) = $0.region { return true }; return false })
        XCTAssertFalse(icon.frame.intersects(card.hitAreas[try XCTUnwrap(resume)].frame), "its icon focuses the column")
        XCTAssertLessThan(try XCTUnwrap(resume), try XCTUnwrap(cardHit), "the button takes the click before its card")
        XCTAssertEqual(Array(card.approvalButtons.keys), [SidebarHoverTarget.deferredResumeButtonKey(columnID: agent.columnID)])

        let pressed = SidebarHitRegion.deferredAgentResume(workspaceIndex: 2, columnIndex: 1, columnID: agent.columnID)
        let other = SidebarHitRegion.deferredAgentResume(workspaceIndex: 2, columnIndex: 1, columnID: UUID())
        func click(_ released: SidebarHitRegion?) -> SidebarDeferredResumeClick? {
            SidebarView.deferredResumeClick(
                pressed: pressed, released: released, clickCount: 1, armedAtPress: true, armedAtRelease: true
            )
        }
        XCTAssertEqual(click(pressed), SidebarDeferredResumeClick(workspaceIndex: 2, columnIndex: 1, columnID: agent.columnID))
        XCTAssertNil(click(other), "released on another column's button")
        XCTAssertNil(click(.column(workspaceIndex: 2, columnIndex: 1)))
    }

    // MARK: - Around a waiting agent

    func testResumeAllAgentsMenuItemOnlyWhileAnAgentWaits() throws {
        try withRestoredShell(layout()) { shell, recorder in
            let app = NiruxApp()
            app.shell = shell
            let item = NSMenuItem(title: "Resume All Sessions", action: #selector(NiruxApp.resumeAllAgents(_:)), keyEquivalent: "")
            XCTAssertTrue(app.validateMenuItem(item))
            app.resumeAllAgents(item)
            XCTAssertEqual(recorder.launches.count, 5)
            XCTAssertFalse(app.validateMenuItem(item))
        }
    }

    /// Closing a paused agent's column asks first, as for a running one:
    /// its session leaves the layout. A worktree clean-up sees it in the
    /// folder it resumes in.
    func testAPausedAgentCountsWhenClosingOrCleaningUp() throws {
        let worktree = root + "/worktree"
        try FileManager.default.createDirectory(atPath: worktree, withIntermediateDirectories: true)
        var state = layout()
        state.workspaces[1].columns = [Self.codex(Self.thread, cwd: worktree)]
        try withRestoredShell(state) { shell, _ in
            let paused = try column(shell, 1, 0).liveAgent(snapshot: ProcessSnapshot())
            XCTAssertEqual(paused, WorkspaceClosePolicy.LiveAgent(agent: .codex, status: .idle, isPaused: true))
            XCTAssertEqual(
                WorkspaceClosePolicy.columnConfirmation(for: paused),
                ["Codex is paused — closing the column ends its session."]
            )
            XCTAssertEqual(
                shell.worktreeCleanupCandidate(path: worktree).foreignAgents, ["Codex (paused) in “b”"]
            )
        }
    }

    func testSavedStateKeepsTheLastAgentStatusAndAnUnknownResumeChoice() throws {
        let column = Self.claude(Self.sessionA, title: "Fix the login form", status: .needsAttention, cwd: "/tmp")
        let decoded = try JSONDecoder().decode(PersistedColumn.self, from: JSONEncoder().encode(column))
        XCTAssertEqual(decoded.lastAgentTitle, "Fix the login form")
        XCTAssertEqual(decoded.lastAgentStatus, .needsAttention)

        let missing = try JSONDecoder().decode(PersistedSettings.self, from: Data("{}".utf8))
        XCTAssertNil(missing.agentResumeOnLaunch)
        let newer = try JSONDecoder().decode(PersistedSettings.self, from: Data(#"{"agentResumeOnLaunch":"onIdle"}"#.utf8))
        XCTAssertNil(newer.agentResumeOnLaunch)
        let written = try XCTUnwrap(String(data: JSONEncoder().encode(newer), encoding: .utf8))
        XCTAssertTrue(written.contains(#""agentResumeOnLaunch":"onIdle""#), "a newer build's choice survives a save")
    }
}
