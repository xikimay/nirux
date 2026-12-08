import AppKit
import XCTest
@testable import Nirux

/// Each Claude turn end writes where its task stands, in a few words, on
/// the task's row: its own Sonnet call, apart from the turn-end verdict.
@MainActor
final class TurnStatusLineTests: XCTestCase {
    // MARK: - The model's answer

    func testAnswerIsItsFirstLine() {
        let read = ClaudeTurnStatusWriter.status(fromAnswer:)
        XCTAssertEqual(read("fix pushed, CI green"), .line("fix pushed, CI green"))
        XCTAssertEqual(read("S: PR #41 merged."), .line("PR #41 merged"), "no label, no final period")
        XCTAssertEqual(read(" \n“tests fail on CI”\nThe tests fail because…"), .line("tests fail on CI"), "the first line only")
        XCTAssertEqual(read("**waits on merge go-ahead**"), .line("waits on merge go-ahead"))
        XCTAssertEqual(read("still thinking..."), .line("still thinking..."))
        XCTAssertEqual(read("-"), .unchanged)
        XCTAssertEqual(read("S: -"), .unchanged)
        XCTAssertEqual(read("—"), .unchanged)
        XCTAssertEqual(read("–"), .unchanged)
        XCTAssertEqual(read(String(repeating: "word ", count: 40)).map { if case .line(let text) = $0 { text.count } else { 0 } },
                       ClaudeTurnStatusWriter.maxLength, "cut")
        XCTAssertNil(read(""))
        XCTAssertNil(read(" \n \"\" "))
    }

    /// Its run: Sonnet, its own prompt, the message on standard input.
    func testRunAsksSonnetWithItsOwnPrompt() async throws {
        let seen = Locked<(arguments: [String], input: String)?>(nil)
        let writer = ClaudeTurnStatusWriter(
            checkSetup: { .ready(BranchReview.ClaudeCLI(path: "/bin/echo")) },
            runProcess: { _, arguments, input in
                seen.value = (arguments, String(decoding: input, as: UTF8.self))
                return BoundedProcess.Outcome(
                    standardOutput: Data([
                        #"{"type":"system","subtype":"init","apiKeySource":"none"}"#,
                        #"{"type":"result","is_error":false,"result":"S: fix pushed, CI green."}"#
                    ].joined(separator: "\n").utf8),
                    standardError: Data(), terminationStatus: 0, stop: nil
                )
            }
        )
        writer.prepare()
        let deadline = Date().addingTimeInterval(10)
        while !writer.knowsSetup, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let status = await writer.status(of: "Pushed the fix; CI is green.", afterWake: false)
        XCTAssertEqual(status, .line("fix pushed, CI green"))
        let run = try XCTUnwrap(seen.value)
        let model = try XCTUnwrap(run.arguments.firstIndex(of: "--model"))
        XCTAssertEqual(run.arguments[model + 1], "claude-sonnet-5-5")
        let prompt = try XCTUnwrap(run.arguments.firstIndex(of: "--system-prompt"))
        XCTAssertEqual(run.arguments[prompt + 1], ClaudeTurnStatusWriter.systemPrompt)
        XCTAssertNotEqual(ClaudeTurnStatusWriter.systemPrompt, ClaudeTurnEndClassifier.systemPrompt)
        XCTAssertEqual(run.input, "<message>\nPushed the fix; CI is green.\n</message>")

        // A kept agent's wake: the same run, asked what it found.
        _ = await writer.status(of: "Both quotes are in.", afterWake: true)
        let wake = try XCTUnwrap(seen.value)
        XCTAssertEqual(wake.arguments[prompt + 1], ClaudeTurnStatusWriter.wakePrompt)
        XCTAssertEqual(wake.arguments[..<(prompt + 1)], run.arguments[..<(prompt + 1)], "nothing else differs")
    }

    // MARK: - At a turn end

    private let t0: TimeInterval = 1_700_000_000

    private func event(
        _ name: AgentHookEvent.Name, at offset: TimeInterval, message: String? = nil, uuid: String?, claudeStartedAt: TimeInterval? = nil
    ) -> AgentHookEvent {
        AgentHookEvent(
            kind: .claude, name: name, agentUUID: uuid, sessionID: "s",
            emitterProcess: claudeStartedAt.map { ProcessInstance(pid: 1, startedAt: $0) }, finalMessage: message, timestamp: t0 + offset
        )
    }

    /// A column whose Claude took a prompt, and the center that routes to
    /// it, watched by the user or not; the clock just after its events.
    private func task(watched: Bool) throws -> (
        center: AgentHookCenter, workspace: WorkspaceState, resolution: AgentHookCenter.Resolution, uuid: String,
        alerts: Locked<[AgentAttentionReason?]>
    ) {
        let workspace = WorkspaceState(title: "ws", cwd: NSTemporaryDirectory())
        let column = try XCTUnwrap(workspace.columns.first)
        let uuid = try XCTUnwrap(column.agentUUID)
        let alerts = Locked<[AgentAttentionReason?]>([])
        // Never the notification center: it aborts a test run.
        column.onAgentAttention = { alerts.value.append($0) }
        let resolution = AgentHookCenter.Resolution(
            workspace: workspace, column: column, columnIndex: 0, isUserFocused: watched, approvalHold: .never
        )
        let center = AgentHookCenter()
        let start = t0
        center.now = { start + 10 }
        center.resolver = { _ in resolution }
        center.apply(event(.sessionStart, at: 0, uuid: uuid), to: resolution)
        center.apply(event(.userPromptSubmit, at: 1, uuid: uuid), to: resolution)
        return (center, workspace, resolution, uuid, alerts)
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
    }

    /// Every turn end of the main thread gets its line: watched or not,
    /// ending on a question or not, with the alert option off.
    func testEveryTurnEndGetsALine() async throws {
        for (watched, message) in [(true, "Pushed the fix."), (false, "Pushed the fix."), (true, "PR #41 is green. Merge it?")] {
            let (center, workspace, resolution, uuid, _) = try task(watched: watched)
            let writer = FakeWriter(.line("fix pushed, CI green"))
            center.turnStatusWriter = writer
            var landed: [WorkspaceState] = []
            center.onTurnStatus = { landed.append($0) }
            center.apply(event(.stop, at: 5, message: message, uuid: uuid), to: resolution)
            try await waitFor { !landed.isEmpty }
            XCTAssertEqual(writer.messages.value, [message])
            XCTAssertEqual(workspace.turnStatusLine, "fix pushed, CI green")
            XCTAssertTrue(landed.first === workspace, "its row and the state file learn it")
        }
    }

    // MARK: - A kept agent's last wake

    private func agent() throws -> (center: AgentHookCenter, workspace: WorkspaceState, resolution: AgentHookCenter.Resolution, uuid: String) {
        let (center, workspace, resolution, uuid, _) = try task(watched: false)
        workspace.isResident = true
        return (center, workspace, resolution, uuid)
    }

    /// The turn a kept agent's wake started is asked what it found, beside
    /// where the task stands: its "Last", new until its row is opened, or
    /// nothing new. The turn after it is asked where the task stands only.
    func testAWakesTurnSaysWhatItsAgentFound() async throws {
        let ends: [(TurnStatus, AgentLast.State, String?)] = [(.line("Both quotes are in"), .unread, "Both quotes are in"), (.unchanged, .nothingNew, nil)]
        for (found, state, words) in ends {
            let (center, workspace, resolution, uuid) = try agent()
            resolution.column.wakeWent(at: t0 + 1)
            let writer = FakeWriter(.line("quotes in, compare next"), found: found)
            center.turnStatusWriter = writer
            var landed = 0
            center.onTurnStatus = { _ in landed += 1 }
            center.apply(event(.stop, at: 5, message: "Both quotes are in.", uuid: uuid), to: resolution)
            XCTAssertNil(resolution.column.wakeTurn, "over")
            try await waitFor { landed == 2 }
            XCTAssertEqual(landed, 2)
            XCTAssertEqual(workspace.last, AgentLast(at: t0 + 1, state: state, words: words))
            XCTAssertEqual(workspace.statusLine, "quotes in, compare next", "its row's line, as any turn's")
            center.apply(event(.userPromptSubmit, at: 6, uuid: uuid), to: resolution)
            center.apply(event(.stop, at: 8, message: "Their phone number is in the file.", uuid: uuid), to: resolution)
            try await waitFor { landed == 3 }
            XCTAssertEqual(landed, 3)
            XCTAssertEqual(writer.runs, [2, 1])
            XCTAssertEqual(workspace.last, AgentLast(at: t0 + 1, state: state, words: words), "the user's turn leaves it")

            // A wake that goes as a turn ends: that turn was the user's.
            center.apply(event(.userPromptSubmit, at: 9, uuid: uuid), to: resolution)
            center.apply(event(.stop, at: 10, message: "Noted.", uuid: uuid), to: resolution)
            resolution.column.wakeWent(at: t0 + 11)
            try await waitFor { landed == 4 }
            XCTAssertEqual(landed, 4)
            XCTAssertEqual(writer.runs, [3, 1])
            XCTAssertEqual(resolution.column.wakeTurn?.wokeAt, t0 + 11, "its own is still to end")
        }
    }

    /// A key in its terminal before the wake's turn ends (the user's Esc,
    /// their prompt, a message Nirux types) makes the turn another's, as
    /// does a Claude started since ending it: its row only tells that it
    /// woke. Not even that once the agent was let go.
    func testAWakesTurnNotItsOwnOnlyTellsItWoke() async throws {
        let (center, workspace, resolution, uuid) = try agent()
        let writer = FakeWriter(.line("phone number filed"), found: .line("Both quotes are in"))
        center.turnStatusWriter = writer
        var landed = 0
        center.onTurnStatus = { _ in landed += 1 }
        resolution.column.wakeWent(at: t0 + 1)
        try XCTUnwrap(resolution.column.pty).sendRaw("x")
        center.apply(event(.stop, at: 5, message: "Their phone number is in the file.", uuid: uuid), to: resolution)
        XCTAssertEqual(workspace.last, AgentLast(at: t0 + 1, state: .unread))
        XCTAssertNil(resolution.column.wakeTurn, "that wake is over all the same")

        workspace.last?.read()
        center.apply(event(.userPromptSubmit, at: 6, uuid: uuid), to: resolution)
        resolution.column.wakeWent(at: t0 + 6)
        center.apply(event(.stop, at: 8, message: "Their phone number is in the file.", uuid: uuid, claudeStartedAt: t0 + 7), to: resolution)
        XCTAssertEqual(workspace.last, AgentLast(at: t0 + 6, state: .unread), "another Claude's turn")
        // (The first's status line was put behind by the second's.)
        try await waitFor { landed == 3 }
        XCTAssertEqual(landed, 3)
        XCTAssertEqual(writer.runs, [1, 0], "neither is asked what a wake found")

        // The Claude that opened on the wake ends its turn: its own.
        center.apply(event(.userPromptSubmit, at: 9, uuid: uuid), to: resolution)
        resolution.column.wakeWent(at: t0 + 9)
        center.apply(event(.stop, at: 11, message: "Both quotes are in.", uuid: uuid, claudeStartedAt: t0 + 9), to: resolution)
        try await waitFor { landed == 5 }
        XCTAssertEqual(landed, 5)
        XCTAssertEqual(workspace.last, AgentLast(at: t0 + 9, state: .unread, words: "Both quotes are in"))

        workspace.isResident = false
        XCTAssertFalse(workspace.wakeTurnEnded(wokeAt: t0 + 12, .line("visa approved")), "let go meanwhile")
        XCTAssertEqual(workspace.last?.at, t0 + 9)
    }

    /// The user's turn ends before the wake's lines come: no status line
    /// for the wake's turn, which still tells what it found, and the
    /// user's turn is asked as any.
    func testAWakesTurnOvertakenStillTellsWhatItFound() async throws {
        let (center, workspace, resolution, uuid) = try agent()
        let writer = FakeWriter(.line("phone number filed"), found: .line("Both quotes are in"))
        center.turnStatusWriter = writer
        var landed = 0
        center.onTurnStatus = { _ in landed += 1 }
        resolution.column.wakeWent(at: t0 + 1)
        center.apply(event(.stop, at: 5, message: "Both quotes are in.", uuid: uuid), to: resolution)
        center.apply(event(.userPromptSubmit, at: 6, uuid: uuid), to: resolution)
        center.apply(event(.stop, at: 8, message: "Their phone number is in the file.", uuid: uuid), to: resolution)
        try await waitFor { landed == 2 }
        XCTAssertEqual(landed, 2)
        XCTAssertEqual(writer.runs, [1, 1])
        XCTAssertEqual(workspace.last, AgentLast(at: t0 + 1, state: .unread, words: "Both quotes are in"))
        XCTAssertEqual(workspace.statusLine, "phone number filed")
    }

    /// The option turned off while the wake's run goes: its row only tells
    /// that it woke.
    func testAWakesRunLandingWithTheOptionOffTellsNoWords() async throws {
        let (center, workspace, resolution, uuid) = try agent()
        center.turnStatusWriter = FakeWriter(.line("quotes in, compare next"), found: .line("Both quotes are in"), delay: 0.2)
        resolution.column.wakeWent(at: t0 + 1)
        center.apply(event(.stop, at: 5, message: "Both quotes are in.", uuid: uuid), to: resolution)
        center.turnStatusWriter = nil
        try await waitFor { workspace.last != nil }
        XCTAssertEqual(workspace.last, AgentLast(at: t0 + 1, state: .unread))
    }

    /// With the status lines off, a wake's turn still ends: something may
    /// be new. Not on a turn that ended before the wake went.
    func testAWakesTurnEndsWithNoLineToo() throws {
        let (center, workspace, resolution, uuid) = try agent()
        resolution.column.wakeWent(at: t0 + 7)
        var landed = 0
        center.onTurnStatus = { _ in landed += 1 }
        center.apply(event(.stop, at: 5, message: "Done.", uuid: uuid), to: resolution)
        XCTAssertNil(workspace.last, "an older turn's end")
        XCTAssertEqual(landed, 0)
        center.apply(event(.userPromptSubmit, at: 7, uuid: uuid), to: resolution)
        center.apply(event(.stop, at: 9, message: "Both quotes are in.", uuid: uuid), to: resolution)
        XCTAssertEqual(workspace.last, AgentLast(at: t0 + 7, state: .unread))
        XCTAssertEqual(landed, 1, "its row and the state file learn it")
        XCTAssertNil(resolution.column.wakeTurn)
        // Its next wake, that one still unread: the row says when it last woke.
        resolution.column.wakeWent(at: t0 + 10)
        center.apply(event(.userPromptSubmit, at: 11, uuid: uuid), to: resolution)
        center.apply(event(.stop, at: 12, message: "Nothing new.", uuid: uuid), to: resolution)
        XCTAssertEqual(workspace.last, AgentLast(at: t0 + 10, state: .unread))
        XCTAssertEqual(landed, 2)
        // News not read yet stays: nothing to learn.
        let news = AgentLast(at: t0 + 10, state: .unread, words: "Both quotes are in")
        workspace.last = news
        resolution.column.wakeWent(at: t0 + 13)
        center.apply(event(.userPromptSubmit, at: 14, uuid: uuid), to: resolution)
        center.apply(event(.stop, at: 15, message: "Nothing new.", uuid: uuid), to: resolution)
        XCTAssertEqual(workspace.last, news)
        XCTAssertEqual(landed, 2)
        // A wake's turn that failed is over too.
        workspace.last = nil
        resolution.column.wakeWent(at: t0 + 16)
        center.apply(event(.userPromptSubmit, at: 17, uuid: uuid), to: resolution)
        center.apply(event(.stopFailure, at: 18, uuid: uuid), to: resolution)
        XCTAssertEqual(workspace.last, AgentLast(at: t0 + 16, state: .unread))
        XCTAssertNil(resolution.column.wakeTurn)
    }

    /// The column reads the message for the verdict only: with the alert
    /// option off, the turn alerts at once, as before.
    func testTheColumnReadsTheMessageForTheVerdictOnly() throws {
        let (center, _, resolution, uuid, alerts) = try task(watched: false)
        center.turnStatusWriter = FakeWriter(.unchanged)
        let outcome = center.apply(event(.stop, at: 5, message: "Pushed the fix.", uuid: uuid), to: resolution)
        XCTAssertNil(outcome.turnEnd, "no verdict waited for")
        XCTAssertEqual(alerts.value, [.turnFinished])

        let (classifying, _, classified, classifiedUUID, classifiedAlerts) = try task(watched: false)
        classifying.turnStatusWriter = FakeWriter(.unchanged)
        classifying.turnEndClassifier = UnansweringClassifier()
        let read = classifying.apply(event(.stop, at: 5, message: "Pushed the fix.", uuid: classifiedUUID), to: classified)
        XCTAssertNotNil(read.turnEnd)
        XCTAssertEqual(classifiedAlerts.value, [], "the verdict decides")
    }

    /// No run for a Stop that isn't the column's last turn end (one older
    /// than the last prompt), for one replayed at launch, for one a later
    /// turn end put behind in the same drain, for the Lead, nor with the
    /// option off.
    func testNoRunForATurnEndBehindReplayedOrTheLeads() async throws {
        let (center, workspace, resolution, uuid, _) = try task(watched: true)
        let writer = FakeWriter(.line("fix pushed"))
        center.turnStatusWriter = writer
        center.apply(event(.stop, at: 0.5, message: "Old.", uuid: uuid), to: resolution)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(writer.messages.value, [], "older than the last prompt")
        let start = t0
        center.now = { start + 5 + AgentHookCenter.turnDoneFreshness }
        center.apply(event(.stop, at: 5, message: "Replayed.", uuid: uuid), to: resolution)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(writer.messages.value, [], "replayed at launch")
        center.now = { start + 10 }
        center.apply(event(.userPromptSubmit, at: 6, uuid: uuid), to: resolution)
        center.apply(event(.stop, at: 7, message: "Behind.", uuid: uuid), to: resolution)
        center.apply(event(.userPromptSubmit, at: 7.5, uuid: uuid), to: resolution)
        center.apply(event(.stop, at: 8, message: "Last.", uuid: uuid), to: resolution)
        try await waitFor { workspace.turnStatusLine != nil }
        XCTAssertEqual(writer.messages.value, ["Last."])

        let (leadCenter, lead, leadResolution, leadUUID, _) = try task(watched: false)
        lead.isLead = true
        leadCenter.turnStatusWriter = writer
        leadCenter.apply(event(.stop, at: 5, message: "Lead.", uuid: leadUUID), to: leadResolution)
        center.turnStatusWriter = nil
        center.apply(event(.userPromptSubmit, at: 8.5, uuid: uuid), to: resolution)
        center.apply(event(.stop, at: 9, message: "Off.", uuid: uuid), to: resolution)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(writer.messages.value, ["Last."], "its row has no status line")
    }

    /// While its run goes, a turn end shows no line from an older turn;
    /// "-" keeps the line it had; no answer (a rest, a full run queue, the
    /// option turned off meanwhile) leaves none until the next turn.
    func testATurnEndShowsItsOwnLineOrNone() async throws {
        let (center, workspace, resolution, uuid, _) = try task(watched: true)
        var landed = 0
        center.onTurnStatus = { _ in landed += 1 }
        center.turnStatusWriter = FakeWriter(.line("tests fail on CI"))
        center.apply(event(.stop, at: 2, message: "Tests fail.", uuid: uuid), to: resolution)
        try await waitFor { landed == 1 }

        center.turnStatusWriter = FakeWriter(.line("fix pushed, CI green"), delay: 0.3)
        center.apply(event(.userPromptSubmit, at: 3, uuid: uuid), to: resolution)
        center.apply(event(.stop, at: 4, message: "Fixed.", uuid: uuid), to: resolution)
        XCTAssertNil(workspace.turnStatusLine, "not the former turn's")
        XCTAssertEqual(workspace.statusLine, "tests fail on CI", "the resting line, meanwhile")
        try await waitFor { landed == 2 }
        XCTAssertEqual(workspace.turnStatusLine, "fix pushed, CI green")

        center.turnStatusWriter = FakeWriter(.unchanged)
        center.apply(event(.userPromptSubmit, at: 5, uuid: uuid), to: resolution)
        center.apply(event(.stop, at: 6, message: "It's the cache.", uuid: uuid), to: resolution)
        try await waitFor { landed == 3 }
        XCTAssertEqual(workspace.turnStatusLine, "fix pushed, CI green")

        center.turnStatusWriter = FakeWriter(nil)
        center.apply(event(.userPromptSubmit, at: 7, uuid: uuid), to: resolution)
        center.apply(event(.stop, at: 8, message: "Merged.", uuid: uuid), to: resolution)
        try await waitFor { landed == 4 }
        XCTAssertNil(workspace.turnStatusLine)
        XCTAssertEqual(workspace.lastSummary, "fix pushed, CI green", "still the panel's last summary")

        center.turnStatusWriter = FakeWriter(.line("PR #41 merged"), delay: 0.3)
        center.apply(event(.userPromptSubmit, at: 9, uuid: uuid), to: resolution)
        center.apply(event(.stop, at: 9.5, message: "Merged.", uuid: uuid), to: resolution)
        center.turnStatusWriter = nil
        try await waitFor { landed == 5 }
        XCTAssertNil(workspace.turnStatusLine)

        // A turn end with no message to read (another account, a headless
        // run): the line from before says nothing of it.
        center.turnStatusWriter = FakeWriter(.line("PR #41 merged"))
        center.apply(event(.userPromptSubmit, at: 10, uuid: uuid), to: resolution)
        center.apply(event(.stop, at: 10.5, message: "Merged.", uuid: uuid), to: resolution)
        try await waitFor { landed == 6 }
        center.apply(event(.userPromptSubmit, at: 11, uuid: uuid), to: resolution)
        center.apply(event(.stop, at: 11.5, uuid: uuid), to: resolution)
        XCTAssertNil(workspace.turnStatusLine)
        XCTAssertNil(workspace.statusLine)
    }

    // MARK: - On the task

    /// The newest turn end's run decides, whatever order the runs end in;
    /// a newer Codex report wins over an older Claude run; the user's own
    /// summary is never replaced, and never said beside a finished turn's
    /// check.
    func testNewestTurnDecidesAndTheUsersSummaryStays() {
        let workspace = WorkspaceState(title: "ws", cwd: NSTemporaryDirectory())
        XCTAssertNil(workspace.statusLine)
        XCTAssertTrue(workspace.awaitTurnStatus(turnEndedAt: 10))
        XCTAssertTrue(workspace.settleTurnStatus(.line("tests fail on CI"), turnEndedAt: 10))
        XCTAssertEqual(workspace.statusLine, "tests fail on CI")
        XCTAssertFalse(workspace.awaitTurnStatus(turnEndedAt: 5), "older than one known")
        XCTAssertTrue(workspace.awaitTurnStatus(turnEndedAt: 12))
        XCTAssertTrue(workspace.awaitTurnStatus(turnEndedAt: 14))
        XCTAssertFalse(workspace.settleTurnStatus(.line("fix in progress"), turnEndedAt: 12), "put behind")
        XCTAssertNil(workspace.turnStatusLine, "the newest turn's is on its way")
        XCTAssertTrue(workspace.settleTurnStatus(.line("fix pushed, CI green"), turnEndedAt: 14))
        XCTAssertEqual(workspace.lastSummary, "fix pushed, CI green", "the context panel's summary")

        XCTAssertTrue(workspace.awaitTurnStatus(turnEndedAt: 20))
        workspace.recordAgentActivity(at: 21, automaticSummary: "Codex: I updated the parser and the tests now pass.")
        XCTAssertNil(workspace.statusLine, "Codex's message as it came")
        XCTAssertFalse(workspace.settleTurnStatus(.line("parser half done"), turnEndedAt: 20), "older than Codex's report")
        XCTAssertTrue(workspace.lastSummary?.hasPrefix("Codex") == true)

        workspace.lastSummary = "Ships Friday\nthen the import side"
        workspace.lastSummaryIsManual = true
        workspace.lastSummaryIsStatus = false
        XCTAssertTrue(workspace.awaitTurnStatus(turnEndedAt: 40))
        XCTAssertTrue(workspace.settleTurnStatus(.line("PR merged"), turnEndedAt: 40))
        XCTAssertEqual(workspace.statusLine, "Ships Friday then the import side", "the user's, on one line")
        XCTAssertNil(workspace.turnStatusLine, "never as a turn's outcome")
    }

    func testLineAndOptionAreKept() throws {
        let workspace = PersistedWorkspace(
            title: "ws", cwd: "/tmp", columns: [], focusedColumnIndex: 0, lastSummary: "PR #41 merged", lastSummaryIsStatus: true
        )
        let decoded = try JSONDecoder().decode(PersistedWorkspace.self, from: JSONEncoder().encode(workspace))
        XCTAssertTrue(decoded.lastSummaryIsStatus)
        XCTAssertEqual(decoded.lastSummary, "PR #41 merged")
        let plain = try JSONEncoder().encode(PersistedWorkspace(title: "ws", cwd: "/tmp", columns: [], focusedColumnIndex: 0))
        XCTAssertFalse(String(decoding: plain, as: UTF8.self).contains("lastSummaryIsStatus"), "written only when true")
        XCTAssertFalse(try JSONDecoder().decode(PersistedWorkspace.self, from: plain).lastSummaryIsStatus)

        func option(in json: String) throws -> Bool {
            try JSONDecoder().decode(PersistedSettings.self, from: Data(json.utf8)).showTurnStatus
        }
        XCTAssertTrue(try option(in: "{}"), "on by default")
        XCTAssertTrue(try JSONDecoder().decode(PersistedSettings.self, from: Data("{}".utf8)).showCatchUp, "the catch-up too")
        XCTAssertFalse(try option(in: #"{"alertOnlyWhenClaudeAsks":false}"#), "whoever kept final messages from a model")
        XCTAssertTrue(try option(in: #"{"alertOnlyWhenClaudeAsks":false,"showTurnStatus":true}"#))
        var settings = PersistedSettings()
        settings.showTurnStatus = false
        XCTAssertFalse(try JSONDecoder().decode(PersistedSettings.self, from: JSONEncoder().encode(settings)).showTurnStatus)
    }

    /// VoiceOver hears what the grey check shows.
    func testFinishedTurnsLineSaysDoneToVoiceOver() throws {
        let column = ColumnInfo(
            index: 0, processName: "claude", abbreviatedCwd: nil, isFocused: false, isWebView: false, webTitle: nil,
            terminalTitle: nil, agentStatus: .needsAttention, isEditor: false, editorFileName: nil, attentionReason: .turnFinished
        )
        var info = WorkspaceInfo(
            id: "ws", index: 0, title: "checkout", profileID: WorkspaceProfile.defaultID, isInactive: false,
            columnCount: 1, focusedColumn: 0, gitBranch: "feat/checkout", notification: nil, isActive: false,
            columns: [column], prInfo: nil, diffStats: nil, purpose: nil, nextStep: nil, blocker: nil,
            phase: .active, lastSummary: nil, lastActivityAt: nil
        )
        info.statusLine = "fix pushed, CI green"
        info.turnStatusLine = "fix pushed, CI green"
        let views = SidebarWorkspaceCardRenderer(workspace: info, sidebarWidth: 260, yOffset: 500).render().views
        let line = try XCTUnwrap(views.compactMap { $0 as? NSTextField }.first { $0.stringValue == "fix pushed, CI green" })
        XCTAssertEqual(line.accessibilityLabel(), "Done: fix pushed, CI green")
    }

    /// The title's tooltip says the last summary when the row doesn't.
    func testTitleTooltipSaysTheSummaryTheRowDoesNot() throws {
        func tooltip(statusLine: String?) throws -> String {
            var info = WorkspaceInfo(
                id: "ws", index: 0, title: "checkout", profileID: WorkspaceProfile.defaultID, isInactive: false,
                columnCount: 0, focusedColumn: 0, gitBranch: "feat/checkout", notification: nil, isActive: false,
                columns: [], prInfo: nil, diffStats: nil, purpose: nil, nextStep: nil, blocker: nil,
                phase: .active, lastSummary: "fix pushed, CI green", lastActivityAt: nil
            )
            info.statusLine = statusLine
            let views = SidebarWorkspaceCardRenderer(workspace: info, sidebarWidth: 260, yOffset: 500).render().views
            return try XCTUnwrap(views.compactMap { $0 as? NSTextField }.first { $0.stringValue == "checkout" }?.toolTip)
        }
        XCTAssertTrue(try tooltip(statusLine: nil).contains("Last: fix pushed, CI green"))
        XCTAssertFalse(try tooltip(statusLine: "fix pushed, CI green").contains("Last:"), "the row says it")
    }
}

/// Answers its status, after a delay if asked, and records what it read.
private final class FakeWriter: TurnStatusWriter, @unchecked Sendable {
    let answer: TurnStatus?
    /// What a wake's turn is said to have found.
    let found: TurnStatus?
    let delay: TimeInterval
    let messages = Locked<[String]>([])
    let afterWake = Locked<[Bool]>([])

    init(_ answer: TurnStatus?, found: TurnStatus? = nil, delay: TimeInterval = 0) {
        self.answer = answer
        self.found = found
        self.delay = delay
    }

    /// How many runs asked for a status line, then how many for what a wake found: the two of a turn go at once.
    var runs: [Int] { [false, true].map { asked in afterWake.value.filter { $0 == asked }.count } }

    func status(of message: String, afterWake: Bool) async -> TurnStatus? {
        messages.change { $0.append(message) }
        self.afterWake.change { $0.append(afterWake) }
        if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
        return afterWake ? found : answer
    }
}

/// A classifier whose verdict never comes.
private final class UnansweringClassifier: TurnEndClassifier, @unchecked Sendable {
    func classify(_ message: String) async -> TurnEndVerdict {
        try? await Task.sleep(for: .seconds(60))
        return .unknown
    }
}

private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) {
        stored = value
    }

    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }

    func change(_ change: (inout Value) -> Void) {
        lock.withLock { change(&stored) }
    }
}
