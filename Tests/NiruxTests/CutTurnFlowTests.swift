import AppKit
import NiruxCore
import XCTest
@testable import Nirux

/// Turns the Mac's sleep or a lost connection cut go on by themselves
/// (NiruxShellView+CutTurns), their Claudes stand-ins, the wake and the
/// network made up.
@MainActor
final class CutTurnFlowTests: XCTestCase {
    private struct Cut {
        let task: WorkspaceState
        let pty: PtySession
        let claude: AgentStandIn
        let process: ProcessInstance

        @MainActor var wentOn: Bool { pty.agentTurnFailure?.resumeSentAt != nil }

        @MainActor var hold: CutTurnHold? { pty.agentTurnFailure?.hold }

        @MainActor func startTurn() { hear(.userPromptSubmit) }

        @MainActor func endTurn() { hear(.stop) }

        @MainActor func callTool() { hear(.postToolUse) }

        @MainActor func askPermission() { hear(.permissionRequest) }

        /// A turn starts, then fails on a server error.
        @MainActor func failTurn(by cut: TurnCut? = .sleep) {
            startTurn()
            fail(by: cut)
        }

        @MainActor func fail(by cut: TurnCut? = .sleep) { hear(.stopFailure, error: "server_error", cut: cut) }

        @MainActor var continues: Int { claude.input.components(separatedBy: "continue").count - 1 }

        @MainActor private func hear(_ name: AgentHookEvent.Name, error: String? = nil, cut: TurnCut? = nil) {
            var event = AgentHookEvent(
                kind: .claude, name: name, sessionID: "s", emitterProcess: process, errorKind: error, timestamp: Date().timeIntervalSince1970
            )
            (event.cutBySleep, event.lostConnection) = (cut == .sleep, cut == .lostConnection)
            _ = pty.applyAgentHook(event, isUserFocused: false)
        }
    }

    /// The Mac around the shell: awake with a network, unless told otherwise.
    private final class Mac {
        var isScreenOn = true
        var network = NetworkAnswer.answers
        var lookups = 0
        var lookupTime = Duration.zero
        var duringLookup: @MainActor () -> Void = {}
        /// Nil: asleep again before each check.
        var sleptAt: TimeInterval?

        @MainActor init(_ shell: NiruxShellView) {
            shell.sideEffects.isScreenOn = { self.isScreenOn }
            shell.sideEffects.sleptAt = { self.sleptAt ?? Date().timeIntervalSince1970 }
            shell.sideEffects.askNetwork = {
                self.lookups += 1
                try? await Task.sleep(for: self.lookupTime)
                self.duringLookup()
                return self.network
            }
        }
    }

    private func cut(_ title: String, by cause: TurnCut? = .sleep, in harness: UIFlowHarness) throws -> Cut {
        let folder = harness.home + "/Nirux Tasks/" + title
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        harness.shell.addWorkspace(title: title, cwd: folder, profileID: WorkspaceProfile.defaultID, taskFolder: folder)
        let task = try XCTUnwrap(harness.shell.workspaces.first { $0.title == title })
        let claude = AgentStandIn()
        addTeardownBlock { claude.remove() }
        let agentUUID = UUID().uuidString
        task.addColumn(command: claude.command(), agentUUID: agentUUID, cwd: folder)
        let column = try XCTUnwrap(task.columns.first { $0.agentUUID == agentUUID })
        // It would post a system notification, which xctest can't.
        column.onAgentAttention = { _ in }
        let pty = try XCTUnwrap(column.pty)
        pty.offerSettleTime = 0
        harness.waitUntil("its claude") { pty.foregroundProcess(snapshot: harness.shownReading())?.name == "claude" }
        let process = try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot())).instance
        let cut = Cut(task: task, pty: pty, claude: claude, process: process)
        cut.failTurn(by: cause)
        return cut
    }

    private static let step = 1.5 * NiruxShellView.cutTurnSpacing

    /// The nth check since `start`, each past the last one's spacing.
    private func check(_ nth: Double, since start: TimeInterval, _ harness: UIFlowHarness) {
        harness.shell.resumeCutTurns(snapshot: ProcessSnapshot(), now: start + nth * Self.step)
        harness.waitUntil("the check over, its continue sent") {
            !harness.shell.cutTurnPace.isAsking && harness.shell.workspaces.flatMap(\.columns).allSatisfy { column in
                column.pty?.agentTurnFailure.map { $0.resumeSentAt == nil || $0.resumeKeystrokeAt != nil } ?? true
            }
        }
    }

    func testCutTurnsGoOnOnceEachAndOneAtATimeOnceTheMacIsAwake() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let mac = Mac(shell)
            let first = try cut("Taxes", in: harness), second = try cut("Moving", in: harness)
            let failed = try cut("Garden", by: nil, in: harness)
            let start = Date().timeIntervalSince1970

            mac.isScreenOn = false
            check(0, since: start, harness)
            XCTAssertEqual(mac.lookups, 0, "a dark wake")
            XCTAssertEqual([first.hold, second.hold], [.screenOff, .screenOff])
            mac.isScreenOn = true
            mac.network = .offline
            check(1, since: start, harness)
            XCTAssertEqual(mac.lookups, 1)
            XCTAssertFalse(first.wentOn || second.wentOn, "no network yet")
            XCTAssertTrue([first.hold, second.hold].contains(.noNetwork))

            mac.network = .answers
            check(2, since: start, harness)
            XCTAssertEqual([first.wentOn, second.wentOn].filter { $0 }.count, 1)
            shell.resumeCutTurns(snapshot: ProcessSnapshot(), now: start + 2 * Self.step + 1)
            XCTAssertEqual(mac.lookups, 2, "too soon for the next")
            check(3, since: start, harness)
            for cut in [first, second] {
                XCTAssertTrue(cut.wentOn)
                harness.waitUntil("continue typed") { cut.claude.input.contains("continue") }
            }

            check(100, since: start, harness)
            XCTAssertEqual(mac.lookups, 3, "once per cut, and never another server error")
            XCTAssertFalse(failed.wentOn)
            first.failTurn()
            check(101, since: start, harness)
            XCTAssertTrue(first.wentOn, "cut again, it goes on again")
        }
    }

    private func row(_ cut: Cut, _ harness: UIFlowHarness) throws -> String {
        harness.shell.updateSidebar(snapshot: harness.shownReading())
        return try shownRow(cut, harness)
    }

    private func shownRow(_ cut: Cut, _ harness: UIFlowHarness) throws -> String {
        try XCTUnwrap(harness.shell.sidebar.lastInfos.first { $0.id == cut.task.id }).rowSummary.status.text
    }

    func testALostConnectionsTurnGoesOnOnceWhenTheNetworkIsBackAndItsRowSaysSo() throws {
        try UIFlowHarness.run { harness in
            let mac = Mac(harness.shell)
            let cut = try cut("Taxes", by: .lostConnection, in: harness), slept = try self.cut("Moving", in: harness)
            let start = Date().timeIntervalSince1970
            mac.sleptAt = start - 3600
            mac.network = .offline
            check(1, since: start, harness)
            XCTAssertEqual(try shownRow(cut, harness), "Stopped · API error · Goes on once the network is back")
            mac.network = .connected
            for nth in 2...5 { check(Double(nth), since: start, harness) }
            XCTAssertEqual(try row(cut, harness), "Stopped · API error · Goes on once api.anthropic.com resolves", "a router cut off from the Internet")
            XCTAssertTrue(slept.wentOn, "which holds no other")

            // At night, the Mac still awake.
            slept.failTurn()
            mac.isScreenOn = false
            mac.network = .answers
            check(6, since: start, harness)
            XCTAssertTrue(cut.wentOn)
            check(100, since: start, harness)
            XCTAssertEqual(slept.hold, .screenOff)
            harness.waitUntil("continue typed") { cut.continues == 1 }
            cut.startTurn()
            XCTAssertEqual(try row(cut, harness), "Working · went on after a lost connection")
            cut.endTurn()
            check(101, since: start, harness)
            XCTAssertEqual(cut.continues, 1, "it finished")
            cut.startTurn()
            XCTAssertEqual(try row(cut, harness), "Working", "a turn Claude started by itself")
            cut.fail(by: .lostConnection)
            check(102, since: start, harness)
            XCTAssertTrue(cut.wentOn, "a turn Claude started by itself")
        }
    }

    func testALostConnectionWaitsForAScreenOnceTheMacSlept() throws {
        try UIFlowHarness.run { harness in
            let mac = Mac(harness.shell)
            let cut = try cut("Taxes", by: .lostConnection, in: harness), start = Date().timeIntervalSince1970
            (mac.sleptAt, mac.network) = (start - 3600, .offline)
            check(1, since: start, harness)
            // Its turn fails in a dark wake.
            (mac.sleptAt, mac.isScreenOn, mac.network) = (start + 1.5 * Self.step, false, .answers)
            cut.failTurn(by: .lostConnection)
            check(2, since: start, harness)
            XCTAssertEqual(cut.hold, .screenOff)
            mac.isScreenOn = true
            check(3, since: start, harness)
            XCTAssertTrue(cut.wentOn)
        }
    }

    func testATurnThatLosesItsConnectionAgainGoesOnOnlyForANewReason() throws {
        try UIFlowHarness.run { harness in
            let mac = Mac(harness.shell)
            let cut = try cut("Taxes", in: harness), start = Date().timeIntervalSince1970
            mac.sleptAt = start - 3600
            check(0, since: start, harness)
            XCTAssertTrue(cut.wentOn, "after a sleep")
            cut.failTurn(by: .lostConnection)
            check(1, since: start, harness)
            XCTAssertTrue(cut.wentOn, "the first connection it loses")

            mac.network = .offline
            cut.failTurn(by: .lostConnection)
            let queue = open(AgentHookCenter.eventsURL.path, O_RDWR | O_CREAT, 0o600)
            XCTAssertEqual(flock(queue, LOCK_EX), 0)
            check(2, since: start, harness)
            close(queue)
            mac.network = .answers
            check(3, since: start, harness)
            XCTAssertTrue(cut.wentOn, "another outage, seen while a hook was being written")

            cut.startTurn()
            cut.callTool()
            cut.fail(by: .lostConnection)
            check(4, since: start, harness)
            XCTAssertEqual(cut.hold, .cutAgain)
            XCTAssertEqual(try shownRow(cut, harness), "Stopped · API error · Went on once, then stopped again")
            mac.network = .offline
            check(5, since: start, harness)
            mac.network = .answers
            check(6, since: start, harness)
            XCTAssertFalse(cut.wentOn, "the user's for good")

            cut.failTurn(by: .lostConnection)
            check(7, since: start, harness)
            XCTAssertTrue(cut.wentOn, "a turn Nirux hadn't sent on")
            mac.sleptAt = Date().timeIntervalSince1970
            cut.failTurn(by: .lostConnection)
            check(8, since: start, harness)
            XCTAssertTrue(cut.wentOn, "the Mac slept since")

            cut.startTurn()
            cut.pty.sendRaw("go\r")
            cut.startTurn()
            XCTAssertEqual(try row(cut, harness), "Working", "the user's own turn")
            cut.fail(by: .lostConnection)
            check(9, since: start, harness)
            XCTAssertTrue(cut.wentOn, "the user's own turn")
        }
    }

    func testALostConnectionLeavesTheUsersAgentsAlone() throws {
        try UIFlowHarness.run { harness in
            let mac = Mac(harness.shell)
            let stopped = try cut("Taxes", by: .lostConnection, in: harness), typing = try cut("Moving", by: .lostConnection, in: harness)
            let asking = try cut("Garden", by: .lostConnection, in: harness), done = try cut("Health", by: .lostConnection, in: harness)
            stopped.pty.sendRaw("\u{1B}")
            typing.pty.sendRaw("wait")
            asking.askPermission()
            done.startTurn()
            done.endTurn()
            check(1, since: Date().timeIntervalSince1970, harness)
            XCTAssertEqual(mac.lookups, 0)
            XCTAssertEqual([stopped, typing, asking, done].map(\.hold), [.interrupted, .refused(.userTyped), nil, nil])
            XCTAssertFalse([asking, done].contains(where: \.pty.waitsToGoOn))
            for cut in [stopped, typing] {
                XCTAssertEqual(try row(cut, harness), "Stopped · API error · Typed in its prompt: go on from the terminal")
            }
        }
    }

    func testASlowLookupUsesUpNoneOfTheSpacing() throws {
        try UIFlowHarness.run { harness in
            let mac = Mac(harness.shell)
            _ = try cut("Taxes", in: harness)
            let start = Date().timeIntervalSince1970
            mac.lookupTime = .milliseconds(200)
            check(1, since: start, harness)
            XCTAssertGreaterThanOrEqual(harness.shell.cutTurnPace.askedAt, start + Self.step + 0.2)
        }
    }

    func testWhatChangesDuringTheLookupHoldsACutTurn() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell, mac = Mac(shell)
            defer { mac.duringLookup = {} }
            let cut = try cut("Taxes", in: harness)
            let start = Date().timeIntervalSince1970
            mac.duringLookup = { mac.isScreenOn = false }
            check(1, since: start, harness)
            XCTAssertFalse(cut.wentOn, "its lid closed")
            XCTAssertEqual(cut.hold, .screenOff)

            mac.isScreenOn = true
            mac.duringLookup = { cut.pty.sendRaw("wait") }
            check(2, since: start, harness)
            XCTAssertFalse(cut.wentOn, "a draft")
            XCTAssertEqual(cut.hold, .refused(.userTyped))

            cut.pty.sendRaw("\r")
            cut.failTurn()
            mac.duringLookup = { shell.changeSpaceDefaults(spaceID: cut.task.profileID) { $0.resumeWorkOnRelaunch = false } }
            check(3, since: start, harness)
            XCTAssertEqual(mac.lookups, 3)
            XCTAssertFalse(cut.wentOn, "its space's switch")
            XCTAssertEqual(cut.hold, .spaceStays)
        }
    }

    /// Behind a proxy that resolves names itself, the lookup never does.
    func testANetworkThatNeverResolvesHoldsACutTurnForAFewChecksOnly() throws {
        try UIFlowHarness.run { harness in
            let mac = Mac(harness.shell)
            let cut = try cut("Taxes", in: harness)
            let start = Date().timeIntervalSince1970
            mac.sleptAt = start - 60
            mac.network = .connected
            check(1, since: start, harness)
            check(2, since: start, harness)
            mac.network = .offline
            check(3, since: start, harness)
            mac.network = .connected
            check(4, since: start, harness)
            check(5, since: start, harness)
            mac.isScreenOn = false
            check(6, since: start, harness)
            mac.isScreenOn = true
            check(7, since: start, harness)
            check(8, since: start, harness)
            mac.sleptAt = Date().timeIntervalSince1970
            check(9, since: start, harness)
            check(10, since: start, harness)
            XCTAssertFalse(cut.wentOn, "never three in a row")
            check(11, since: start, harness)
            XCTAssertTrue(cut.wentOn)
        }
    }

    func testOneSleepSendsATurnOnOnce() throws {
        try UIFlowHarness.run { harness in
            let mac = Mac(harness.shell)
            let cut = try cut("Taxes", in: harness)
            let start = Date().timeIntervalSince1970
            mac.sleptAt = start - 60
            check(1, since: start, harness)
            XCTAssertTrue(cut.wentOn)

            cut.failTurn()
            check(2, since: start, harness)
            XCTAssertFalse(cut.wentOn, "no sleep since")
            XCTAssertEqual(cut.hold, .sentOnAlready)
            XCTAssertNotNil(cut.pty.agentTurnFailure, "Resume is still offered")
            mac.sleptAt = Date().timeIntervalSince1970
            check(3, since: start, harness)
            XCTAssertTrue(cut.wentOn)

            // Claude started this one by itself.
            mac.sleptAt = nil
            cut.startTurn()
            cut.endTurn()
            cut.fail()
            check(4, since: start, harness)
            XCTAssertTrue(cut.wentOn)
        }
    }

    func testAnEscLeavesACutTurnToTheUser() throws {
        try UIFlowHarness.run { harness in
            _ = Mac(harness.shell)
            let cut = try cut("Taxes", in: harness)
            let start = Date().timeIntervalSince1970
            cut.pty.sendRaw("\u{1B}")
            check(1, since: start, harness)
            XCTAssertFalse(cut.wentOn, "after the failure")
            XCTAssertEqual(cut.hold, .interrupted)

            cut.pty.sendRaw("\r")
            cut.startTurn()
            cut.pty.sendRaw("\u{1B}")
            cut.fail()
            check(2, since: start, harness)
            XCTAssertFalse(cut.wentOn, "before it")

            cut.pty.sendRaw("\r")
            cut.failTurn()
            check(3, since: start, harness)
            XCTAssertTrue(cut.wentOn, "a turn since")
        }
    }

    func testResumeAndTheWakeSendOneContinue() throws {
        try UIFlowHarness.run { harness in
            _ = Mac(harness.shell)
            let cut = try cut("Taxes", in: harness), start = Date().timeIntervalSince1970
            check(1, since: start, harness)
            XCTAssertEqual(cut.pty.startResume(snapshot: ProcessSnapshot(), now: start + Self.step + 1), .alreadySent)

            cut.failTurn()
            XCTAssertNil(cut.pty.startResume(snapshot: ProcessSnapshot(), now: start + 2 * Self.step))
            harness.shell.typeContinue(into: cut.pty, snapshot: ProcessSnapshot(), byItself: false, for: "Taxes")
            check(3, since: start, harness)
            harness.waitUntil("both typed") { cut.claude.input.components(separatedBy: "continue").count >= 3 }
            XCTAssertEqual(cut.claude.input.components(separatedBy: "continue").count, 3)
        }
    }

    func testADraftHoldsACutTurn() throws {
        try UIFlowHarness.run { harness in
            _ = Mac(harness.shell)
            let cut = try cut("Taxes", in: harness)
            let start = Date().timeIntervalSince1970
            cut.pty.sendRaw("wait")
            check(1, since: start, harness)
            XCTAssertFalse(cut.wentOn, "a draft")
            cut.pty.sendRaw("\r")
            cut.failTurn()
            check(2, since: start, harness)
            XCTAssertTrue(cut.wentOn, "sent, then cut")
        }
    }

    func testACutTurnItsSpaceOrItsTaskHeldStaysTheUsers() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            _ = Mac(shell)
            let cut = try cut("Taxes", in: harness)
            let start = Date().timeIntervalSince1970

            shell.changeSpaceDefaults(spaceID: cut.task.profileID) { $0.resumeWorkOnRelaunch = false }
            check(1, since: start, harness)
            shell.changeSpaceDefaults(spaceID: cut.task.profileID) { $0.resumeWorkOnRelaunch = nil }
            check(2, since: start, harness)
            XCTAssertFalse(cut.wentOn, "its space's switch was off")
            XCTAssertEqual(try row(cut, harness), "Stopped · API error · “Resume work on relaunch” was off")

            cut.failTurn()
            cut.task.isInactive = true
            check(3, since: start, harness)
            cut.task.isInactive = false
            check(4, since: start, harness)
            XCTAssertFalse(cut.wentOn, "it was archived")
            XCTAssertEqual(try row(cut, harness), "Stopped · API error · Was archived or on Nirux Cloud")

            cut.failTurn()
            check(5, since: start, harness)
            XCTAssertTrue(cut.wentOn, "a new cut")
        }
    }

    /// Sent on, it could ask other agents, which such a turn may not.
    func testATurnAnotherAgentsMessageStartedStaysTheUsers() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            _ = Mac(shell)
            let cut = try cut("Health", in: harness)
            let start = Date().timeIntervalSince1970
            let column = try XCTUnwrap(cut.task.columns.first { $0.pty === cut.pty })
            cut.task.talkTurn = AgentTalkTurn(startedAt: start - 60, agentUUID: column.agentUUID, inputAt: cut.pty.lastUserInputAt)
            check(0, since: start, harness)
            XCTAssertFalse(cut.wentOn, "its end isn't heard yet")
            shell.agentTurnEnded(in: cut.task, column: column, at: start, failed: true)
            XCTAssertNil(cut.task.talkTurn)
            XCTAssertEqual(cut.hold, .agentMessage)
            check(1, since: start, harness)
            XCTAssertFalse(cut.wentOn)

            cut.failTurn()
            shell.agentTurnEnded(in: cut.task, column: column, at: start, failed: true)
            check(2, since: start, harness)
            XCTAssertTrue(cut.wentOn, "a turn of its own")

            cut.task.talkTurn = AgentTalkTurn(startedAt: start - 60, agentUUID: column.agentUUID, inputAt: cut.pty.lastUserInputAt)
            cut.pty.sendRaw("go\r")
            cut.failTurn()
            shell.agentTurnEnded(in: cut.task, column: column, at: start, failed: true)
            check(3, since: start, harness)
            XCTAssertTrue(cut.wentOn, "the user's, sent since")
        }
    }

    /// The turn stays whoever's it was: a question it ends on goes to the
    /// parent only when the user didn't start it.
    func testGoingOnDoesNotPassForTheUsersWords() throws {
        try UIFlowHarness.run { harness in
            _ = Mac(harness.shell)
            let launched = try cut("Taxes", in: harness), typed = try cut("Moving", in: harness)
            typed.pty.sendRaw("go\r")
            typed.failTurn()
            let sent = try XCTUnwrap(typed.pty.userPromptRead(by: .infinity)?.sentAt)
            let told = try cut("Garden", in: harness)
            told.pty.sendRaw("go\r", typedByNirux: true)
            told.failTurn()
            let cuts = [(launched, AgentStatusMachine.PromptTyper.nobody), (typed, .user), (told, .nirux)]
            for (cut, typer) in cuts { XCTAssertEqual(cut.pty.agentLastPromptTyper, typer) }
            let start = Date().timeIntervalSince1970
            for nth in 1...cuts.count { check(Double(nth), since: start, harness) }
            for (cut, typer) in cuts {
                XCTAssertTrue(cut.wentOn)
                cut.startTurn()
                XCTAssertNil(cut.pty.agentTurnFailure)
                XCTAssertEqual(cut.pty.agentLastPromptTyper, typer)
            }
            XCTAssertEqual(typed.pty.userPromptRead(by: .infinity)?.sentAt, sent, "its answer is still the user's prompt's")
            XCTAssertNil(told.pty.userPromptRead(by: .infinity))
        }
    }

    /// Its transcript says when Claude read `continue`, before the hook does.
    func testAnAnswerGoneOnWithIsStillTheUsersPromptsInItsTranscript() throws {
        try UIFlowHarness.run { harness in
            _ = Mac(harness.shell)
            let cut = try cut("Taxes", in: harness), start = Date().timeIntervalSince1970
            let transcript = harness.home + "/taxes.jsonl"
            XCTAssertTrue(FileManager.default.createFile(atPath: transcript, contents: nil))
            func takePrompt(_ words: String) throws {
                let line = #"{"type":"user","origin":{"kind":"human"},"promptId":"\#(words)","promptSource":"typed","sessionId":"s","timestamp":""#
                    + Date().formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
                    + #"","message":{"role":"user","content":"\#(words)"}}"# + "\n"
                let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: transcript))
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: Data(line.utf8))
                _ = cut.pty.applyAgentHook(AgentHookEvent(
                    kind: .claude, name: .userPromptSubmit, sessionID: "s", emitterProcess: cut.process, promptID: words, transcriptPath: transcript,
                    timestamp: Date().timeIntervalSince1970
                ), isUserFocused: false)
            }
            cut.pty.sendRaw("go\r")
            try takePrompt("go")
            let sent = try XCTUnwrap(cut.pty.userPromptRead(by: .infinity)).sentAt
            cut.fail()
            check(1, since: start, harness)
            XCTAssertTrue(cut.wentOn)
            let typedAt = cut.pty.lastInputAt
            // Its line can be stamped in the millisecond of the Enter, as another's.
            harness.waitUntil("the next moment") { Date().timeIntervalSince1970 > typedAt + 0.002 }
            try takePrompt("continue")
            let read = try XCTUnwrap(cut.pty.userPromptRead(by: .infinity))
            XCTAssertEqual(read.sentAt, sent)
            XCTAssertGreaterThan(read.at, typedAt)
        }
    }

    func testASessionThatMayHaveGoneOnOnAMachineWaitsForTheServersWord() throws {
        for cause in [TurnCut.sleep, .lostConnection] {
            try UIFlowHarness.run { harness in
                let shell = harness.shell
                let mac = Mac(shell)
                let cut = try cut("Taxes", by: cause, in: harness), other = try self.cut("Moving", in: harness)
                let start = Date().timeIntervalSince1970
                let server = try XCTUnwrap(URL(string: "https://nirux.example.com")), key = UUID()
                var journal = CloudJournal(server: server, title: "Taxes", agent: .claude,
                                           line: .init(key: key).after(.launched(keys: UUID())).after(.started(taskID: "task_taxes")))
                journal.copy = .init(number: 1, left: .init(
                    held: .init(session: "s", bytes: 1, digest: Data()), code: .init(commit: nil, head: nil, content: ""), notes: [:]
                ))
                cut.task.cloudJournal = journal
                let copies = shell.cloudJournalCenter.copies

                copies.heardHere[key] = start - 3600
                check(1, since: start, harness)
                XCTAssertFalse(cut.wentOn, "heard before the Mac slept")
                XCTAssertEqual(cut.hold, .cloudSilent)
                XCTAssertTrue(other.wentOn, "it holds no other")
                mac.network = .offline
                check(2, since: start, harness)
                XCTAssertEqual(mac.lookups, cause == .sleep ? 1 : 2, "nothing to ask the network for after a sleep")
                XCTAssertEqual(cut.hold, cause == .sleep ? .cloudSilent : .noNetwork)
                mac.network = .answers
                copies.heardHere[key] = start
                check(3, since: start, harness)
                XCTAssertTrue(cut.wentOn, "still here")

                cut.failTurn(by: cause)
                shell.hearDeparture(of: key)
                check(4, since: start, harness)
                XCTAssertFalse(cut.wentOn)
                XCTAssertFalse(cut.pty.waitsToGoOn, "it goes on there")
            }
        }
    }

    /// Clicked after the wake, it may still fail and leave the task here.
    func testAMoveOnlineOnlyHoldsACutTurn() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            _ = Mac(shell)
            let cut = try cut("Taxes", in: harness)
            let start = Date().timeIntervalSince1970
            shell.cloudMoves[cut.task.id] = .init(direction: .returning, step: "")
            check(1, since: start, harness)
            XCTAssertFalse(cut.wentOn)
            XCTAssertEqual(cut.hold, .taskMoves)
            shell.cloudMoves[cut.task.id] = nil
            check(2, since: start, harness)
            XCTAssertTrue(cut.wentOn)
        }
    }

    func testTheWeekBudgetHoldsACutTurnUntilTheUserLetsItGo() throws {
        for cause in [TurnCut.sleep, .lostConnection] {
            try UIFlowHarness.run { harness in
                let shell = harness.shell
                _ = Mac(shell)
                let cut = try cut("Taxes", by: cause, in: harness)
                let start = Date().timeIntervalSince1970
                shell.taskBudgets = [WorkspaceProfile.defaultID: SpaceDefaults.defaultTaskBudget]
                check(1, since: start, harness)
                XCTAssertFalse(cut.wentOn, "the week's usage isn't read yet")

                let monitor = UsageMonitor(sources: UsageSources(home: harness.home), catalog: { UsageCatalog() })
                monitor.report = UsageReport(sessions: [UsageSession(
                    key: UsageSessionKey(.claude, "spent"),
                    attribution: UsageAttribution(spaceID: WorkspaceProfile.defaultID, taskID: cut.task.id),
                    events: [UsageEvent(timestamp: start - 60, model: "claude-opus-5-5", counts: TokenCounts(input: 30_000_000))]
                )], now: start)
                shell.usageMonitor = monitor
                check(2, since: start, harness)
                XCTAssertFalse(cut.wentOn, "over budget")
                XCTAssertEqual(cut.hold, .budget)
                shell.takeBudgetChoice(.keepGoing, workspaceID: cut.task.id)
                check(3, since: start, harness)
                XCTAssertTrue(cut.wentOn)
            }
        }
    }

    /// A kept agent's counts among its day's wakes, which hold it too.
    func testAKeptAgentsCutTurnGoesOnAsAWakeDoes() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            _ = Mac(shell)
            let cut = try cut("Health", in: harness)
            let start = Date().timeIntervalSince1970
            XCTAssertTrue(shell.workspaceStore.setResident(at: try XCTUnwrap(shell.workspaces.firstIndex { $0 === cut.task }), true))
            let monitor = UsageMonitor(sources: UsageSources(home: harness.home), catalog: { UsageCatalog() })
            monitor.report = UsageReport(sessions: [], now: start)
            shell.usageMonitor = monitor
            // A day's on each side: the check may run past a midnight.
            cut.task.wokeAt = [start, start + 60].flatMap { Array(repeating: $0, count: AgentWake.dailyCap) }
            check(1, since: start, harness)
            XCTAssertFalse(cut.wentOn, "past its day's wakes")
            cut.task.wokeAt = []
            check(2, since: start, harness)
            XCTAssertTrue(cut.wentOn)
            XCTAssertEqual(cut.task.wokeAt.count, 1)
            XCTAssertNotNil(cut.task.columns.first { $0.pty === cut.pty }?.wakeTurn, "its last words are the wake's")
        }
    }
}
