import XCTest
@testable import Nirux

extension AgentProgramStatus.Scanner {
    mutating func statuses(in chunk: String) -> [AgentProgramStatus] {
        payloads(in: chunk).compactMap(AgentProgramStatus.parse)
    }
}

/// Antigravity's and Codex's status through OSC 7501, as agy 1.5.12 and
/// codex 0.167 sent it when probed.
final class AgentProgramStatusTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000)

    private func status(
        _ state: AgentProgramStatus.State, kind: String? = nil, _ message: String? = nil, agent: CodingAgent = .agy
    ) -> AgentProgramStatus {
        AgentProgramStatus(state: state, kind: kind, message: message, agent: agent)
    }

    // MARK: - Reading

    func testSequencesAreReadForTheAgentsThatSendThem() {
        var scanner = AgentProgramStatus.Scanner()
        let output = "text\u{1b}]7501;state=blocked:kind=permission:app=antigravity:msg=QXBwcm92ZSBCYXNoOiBlY2hvIG5pcnV4LXByb2Jl\u{07}more"
            + "\u{1b}]7501;state=done:app=antigravity:msg=b2s=\u{1b}\\"
            + "\u{1b}]7501;state=working:app=claude-code\u{07}\u{1b}]7501;state=working:id=a1:title=Explore\u{07}\u{1b}]7501;state=working:app=other\u{07}\u{1b}]7501;state=thinking:app=antigravity\u{07}"
            + "\u{1b}]7501;state=done:app=codex\u{1b}\\"
        XCTAssertEqual(scanner.statuses(in: output), [
            status(.blocked, kind: "permission", "Approve Bash: echo nirux-probe"),
            status(.done, "ok"),
            status(.working, agent: .claude),
            status(.done, agent: .codex)
        ])
        XCTAssertFalse(scanner.isWaiting)
        XCTAssertEqual(scanner.payloads(in: "\u{1b}]7501;?\u{07}\u{1b}[c"), [AgentProgramStatus.query])
    }

    func testASequenceCutBetweenTwoReadsIsReadWhole() {
        var scanner = AgentProgramStatus.Scanner()
        XCTAssertEqual(scanner.statuses(in: "\u{1b}]7501;state=blocked:kind=quest"), [])
        XCTAssertTrue(scanner.isWaiting)
        XCTAssertEqual(
            scanner.statuses(in: "ion:app=antigravity:msg=V2hpY2ggY29sb3IgZG8geW91IHByZWZlcj8=\u{07}"),
            [status(.blocked, kind: "question", "Which color do you prefer?")]
        )
        XCTAssertFalse(scanner.isWaiting)
        // Cut in its prefix, even right after the escape.
        XCTAssertEqual(scanner.statuses(in: "out\u{1b}]75"), [])
        XCTAssertEqual(scanner.statuses(in: "01;state=working:app=antigravity\u{07}"), [status(.working)])
        XCTAssertEqual(scanner.statuses(in: "out\u{1b}"), [])
        XCTAssertEqual(scanner.statuses(in: "]7501;state=idle:app=antigravity\u{07}"), [status(.idle)])
        // A long answer: its state, without the rest of its text.
        let long = String(repeating: "QUFB", count: AgentProgramStatus.Scanner.maxCarry)
        XCTAssertEqual(scanner.statuses(in: AgentProgramStatus.prefix + "state=done:app=antigravity:msg=" + long), [])
        XCTAssertEqual(scanner.statuses(in: long + "\u{07}"), [status(.done)])
        XCTAssertFalse(scanner.isWaiting)
    }

    func testEachStateSaysWhyItWaits() {
        XCTAssertEqual(status(.blocked, kind: "permission", "Trust this folder?").attentionReason, .permission(tool: nil, summary: "Trust this folder?"))
        XCTAssertEqual(status(.blocked, kind: "question", "Red or blue?").attentionReason, .question("Red or blue?"))
        XCTAssertEqual(status(.blocked, kind: "auth", "Sign in required").attentionReason, .message("Sign in required"))
        XCTAssertEqual(status(.done, "ok").attentionReason, .turnFinished)
        XCTAssertEqual(status(.error, "quota").attentionReason, .apiError(kind: nil, detail: "quota"))
        XCTAssertNil(status(.working).attentionReason)
        XCTAssertNil(status(.idle).attentionReason)
    }

    func testNiruxTerminalsAskAgyForIt() {
        func environment(inheriting inherited: [String: String]) -> [String: String] {
            WorkspaceState.makeTerminalEnvironment(
                profileID: "p", workspaceID: "w", agentUUID: "a", missionID: nil,
                missionHandoffsEnabled: false, executablePath: nil, launchID: "l", inherited: inherited
            )
        }
        XCTAssertEqual(environment(inheriting: [:])["AGY_CLI_OSC7501"], "on")
        XCTAssertNil(environment(inheriting: ["AGY_CLI_OSC7501": "off"])["AGY_CLI_OSC7501"], "the user's own stays")
    }

    // MARK: - Status

    func testReportedTurnsClearOnlyTheSubmittedDraft() {
        for agent in [CodingAgent.codex, .agy] {
            var machine = AgentStatusMachine()
            let process = ProcessInstance(pid: 7, startedAt: (t0 + 1).timeIntervalSince1970)
            func report(_ state: AgentProgramStatus.State, at offset: TimeInterval, from sender: ProcessInstance? = nil) {
                let value = status(state, agent: agent)
                let at = t0 + offset
                if agent == .codex {
                    machine.noteCodexStatus(value, from: sender ?? process, now: at.timeIntervalSince1970)
                } else {
                    _ = machine.noteProgramStatus(value, from: sender ?? process, isUserFocused: true, now: at)
                }
            }
            func type(_ text: String, at offset: TimeInterval) {
                machine.noteKeystroke(now: t0 + offset, keys: Data(text.utf8))
            }

            type(agent.rawValue + "\r", at: 0)
            XCTAssertTrue(machine.hasDraft)
            report(.idle, at: 2)
            XCTAssertFalse(machine.hasDraft, "the launch command went to the shell")
            type("first prompt\r", at: 3)
            report(.working, at: 4)
            report(.done, at: 5)
            XCTAssertFalse(machine.hasDraft)
            XCTAssertNil(machine.hold)
            for (key, mayHoldText) in [("\u{7F}", false), ("\u{1B}", true)] {
                var pressed = machine
                pressed.noteKeystroke(now: t0 + 5.5, keys: Data(key.utf8))
                XCTAssertEqual(pressed.mayHoldText, mayHoldText, "Esc may put a prompt back")
            }

            type("second prompt\r", at: 6)
            type("next draft", at: 7)
            report(.working, at: 8)
            report(.working, at: 9)
            report(.done, at: 10)
            XCTAssertTrue(machine.hasDraft, "keys after Enter preceded the working report")
            XCTAssertEqual(machine.hold, .draft)

            type("\r", at: 11)
            report(.working, at: 12)
            type("while working", at: 13)
            report(.done, at: 14)
            XCTAssertEqual(machine.hold, .draft)
            let restarted = ProcessInstance(pid: 8, startedAt: (t0 + 15).timeIntervalSince1970)
            type("in the new process", at: 16)
            report(.idle, at: 17, from: restarted)
            XCTAssertTrue(machine.hasDraft)
            XCTAssertEqual(machine.hold, .draft)
        }
    }

    /// Keys typed while its shell loads wait in the terminal for the agent
    /// its launch starts: still a draft once it reports its prompt.
    func testKeysTypedWhileItsShellLoadsAreTheAgentsDraft() {
        for agent in [CodingAgent.codex, .agy] {
            var machine = AgentStatusMachine()
            let process = ProcessInstance(pid: 7, startedAt: (t0 + 2).timeIntervalSince1970)
            machine.noteKeystroke(now: t0, keys: Data("make setup\r".utf8))
            machine.noteKeystroke(now: t0 + 1, keys: Data("Keep the old dates".utf8))
            if agent == .codex {
                machine.noteCodexStatus(status(.idle, agent: agent), from: process, now: (t0 + 3).timeIntervalSince1970)
            } else {
                _ = machine.noteProgramStatus(status(.idle, agent: agent), from: process, isUserFocused: true, now: t0 + 3)
            }
            XCTAssertTrue(machine.hasDraft, "\(agent)")
            XCTAssertEqual(machine.hold, .draft)
        }
    }

    func testAgySaysWhatItDoesAndWhyItWaits() {
        var machine = AgentStatusMachine()
        _ = machine.tick(fgName: "agy", isUserFocused: false, now: t0)
        // Every launch signs in for a moment: nothing to say.
        XCTAssertNil(machine.noteProgramStatus(status(.blocked, kind: "auth", "Sign in required"), isUserFocused: false, now: t0))
        XCTAssertNil(machine.noteProgramStatus(status(.idle), isUserFocused: false, now: t0 + 1))
        XCTAssertEqual(machine.tick(fgName: "agy", isUserFocused: false, now: t0 + 2), .idle)
        XCTAssertNil(machine.noteProgramStatus(status(.working), isUserFocused: false, now: t0 + 3))
        XCTAssertEqual(machine.tick(fgName: "agy", isUserFocused: false, now: t0 + 4), .working)
        let approve = status(.blocked, kind: "permission", "Approve Bash: echo hi")
        XCTAssertEqual(machine.noteProgramStatus(approve, isUserFocused: false, now: t0 + 5), .permission(tool: nil, summary: "Approve Bash: echo hi"))
        XCTAssertNil(machine.noteProgramStatus(approve, isUserFocused: false, now: t0 + 6), "said once")
        // Its dialog waits on the user, seen or not, and ⌘J goes to it.
        XCTAssertEqual(machine.tick(fgName: "agy", isUserFocused: true, now: t0 + 7), .needsAttention)
        XCTAssertEqual(machine.attentionReason, .permission(tool: nil, summary: "Approve Bash: echo hi"))
        let agy = ForegroundProcess(instance: ProcessInstance(pid: 42, startedAt: t0.timeIntervalSince1970), name: "agy", arguments: [])
        XCTAssertEqual(
            machine.blockedWait(now: t0.timeIntervalSince1970 + 7, foreground: agy),
            AgentWait(reason: .permission(tool: nil, summary: "Approve Bash: echo hi"), since: t0.timeIntervalSince1970 + 5)
        )
        _ = machine.noteProgramStatus(status(.working), isUserFocused: false, now: t0 + 8)
        XCTAssertEqual(machine.tick(fgName: "agy", isUserFocused: false, now: t0 + 8.5), .working)
        XCTAssertEqual(machine.noteProgramStatus(status(.done, "ok"), isUserFocused: false, now: t0 + 9), .turnFinished)
        XCTAssertEqual(machine.tick(fgName: "agy", isUserFocused: false, now: t0 + 10), .needsAttention)
        XCTAssertEqual(machine.tick(fgName: "agy", isUserFocused: true, now: t0 + 11), .idle, "seen")
        // A redraw may say it again: still seen.
        XCTAssertNil(machine.noteProgramStatus(status(.done, "ok"), isUserFocused: false, now: t0 + 12))
        XCTAssertEqual(machine.tick(fgName: "agy", isUserFocused: false, now: t0 + 13), .idle, "seen once is enough")
    }

    /// What the user watches ends without an alert, as Claude's does; the
    /// turn's clock runs through its approvals.
    func testAgyInSightNeverAlertsAndItsTurnKeepsItsClock() {
        var machine = AgentStatusMachine()
        _ = machine.tick(fgName: "agy", isUserFocused: true, now: t0)
        _ = machine.noteProgramStatus(status(.working), isUserFocused: true, now: t0 + 1)
        XCTAssertNil(machine.noteProgramStatus(status(.blocked, kind: "permission", "Approve Bash: ls"), isUserFocused: true, now: t0 + 2))
        _ = machine.noteProgramStatus(status(.working), isUserFocused: true, now: t0 + 3)
        XCTAssertEqual(machine.turnStartedAt, t0.timeIntervalSince1970 + 1)
        XCTAssertNil(machine.noteProgramStatus(status(.done, "ok"), isUserFocused: true, now: t0 + 4))
        XCTAssertEqual(machine.tick(fgName: "agy", isUserFocused: true, now: t0 + 5), .idle)
    }

    /// Waiting on its own background task, agy stops its spinner and says
    /// nothing until the task ends: neither its silence nor a redraw reads
    /// as a wait on the user, nor does it once ^Z and fg dropped its status.
    /// Twenty minutes without a word, the row says so. A restarted terminal
    /// forgets its status.
    func testAgyWaitingOnItsBackgroundTaskNeverWaitsOnTheUser() {
        var machine = AgentStatusMachine()
        let agy = ProcessInstance(pid: 42, startedAt: t0.timeIntervalSince1970)
        let shell = ProcessInstance(pid: 41, startedAt: t0.timeIntervalSince1970 - 100)
        func tick(_ name: String, _ process: ProcessInstance, at offset: TimeInterval) -> AgentStatus {
            machine.keepProgramStatus(of: process)
            return machine.tick(fgName: name, isUserFocused: false, now: t0 + offset)
        }
        _ = tick("agy", agy, at: 0)
        machine.noteUserInput(now: t0)
        _ = machine.noteProgramStatus(status(.working), from: agy, isUserFocused: false, now: t0 + 1)
        machine.noteRead(now: t0 + 8)
        XCTAssertEqual(tick("agy", agy, at: 600), .working)
        XCTAssertNil(machine.agyQuietFor(now: t0.timeIntervalSince1970 + 600))
        machine.noteRead(now: t0 + 601)
        XCTAssertEqual(tick("agy", agy, at: 1300), .working)
        XCTAssertNil(machine.attentionReason)
        XCTAssertEqual(machine.agyQuietFor(now: t0.timeIntervalSince1970 + 1300), 1299, "its status's age, not its output's")
        _ = tick("zsh", shell, at: 1311)
        _ = tick("agy", agy, at: 1312)
        machine.noteRead(now: t0 + 1318)
        XCTAssertEqual(tick("agy", agy, at: 1318.5), .working)
        XCTAssertEqual(tick("agy", agy, at: 1330), .idle)
        _ = machine.noteProgramStatus(status(.error, "quota"), from: agy, isUserFocused: false, now: t0 + 1331)
        XCTAssertNil(machine.agyQuietFor(now: t0.timeIntervalSince1970 + 1331))
        let front = ForegroundProcess(instance: agy, name: "agy", arguments: [])
        XCTAssertEqual(machine.blockedWait(now: t0.timeIntervalSince1970 + 1332, foreground: front)?.reason, .apiError(kind: nil, detail: "quota"))
        machine.reset()
        XCTAssertNil(machine.programStatus)
    }

    /// The check is the agy in front's own: one that never reports (its
    /// status turned off, an older build), started after one that did, still
    /// needs the user when it falls silent, maybe at its approval prompt.
    func testAnAgyThatNeverReportsStillNeedsTheUserWhenSilent() {
        var machine = AgentStatusMachine()
        let reporting = ProcessInstance(pid: 42, startedAt: t0.timeIntervalSince1970)
        let shell = ProcessInstance(pid: 41, startedAt: t0.timeIntervalSince1970 - 100)
        let mute = ProcessInstance(pid: 43, startedAt: t0.timeIntervalSince1970 + 20)
        func tick(_ name: String, _ process: ProcessInstance, at offset: TimeInterval) -> AgentStatus {
            machine.keepProgramStatus(of: process)
            return machine.tick(fgName: name, isUserFocused: false, now: t0 + offset)
        }
        _ = tick("agy", reporting, at: 0)
        machine.noteUserInput(now: t0)
        _ = machine.noteProgramStatus(status(.working), from: reporting, isUserFocused: false, now: t0 + 1)
        _ = machine.noteProgramStatus(status(.done, "ok"), from: reporting, isUserFocused: false, now: t0 + 2)
        _ = tick("zsh", shell, at: 10)
        _ = tick("agy", mute, at: 20)
        machine.noteRead(now: t0 + 26)
        XCTAssertEqual(tick("agy", mute, at: 26.5), .working)
        XCTAssertEqual(tick("agy", mute, at: 40), .needsAttention)
    }

    func testASignInThatLastsNeedsTheUser() {
        var machine = AgentStatusMachine()
        _ = machine.tick(fgName: "agy", isUserFocused: false, now: t0)
        _ = machine.noteProgramStatus(status(.blocked, kind: "auth", "Sign in required"), isUserFocused: false, now: t0)
        XCTAssertEqual(machine.tick(fgName: "agy", isUserFocused: false, now: t0 + 2), .idle)
        XCTAssertEqual(machine.tick(fgName: "agy", isUserFocused: false, now: t0 + 6), .needsAttention)
        XCTAssertEqual(machine.attentionReason, .message("Sign in required"))
    }

    /// A wait answered in its terminal goes: what agy does next comes as a
    /// new status, or shows in its output.
    func testAnAnsweredWaitGoes() {
        var machine = AgentStatusMachine()
        _ = machine.tick(fgName: "agy", isUserFocused: false, now: t0)
        _ = machine.noteProgramStatus(status(.blocked, kind: "permission", "Trust this folder?"), isUserFocused: false, now: t0 + 1)
        machine.noteKeystroke(now: t0 + 2, keys: Data("\r".utf8))
        XCTAssertNotEqual(machine.tick(fgName: "agy", isUserFocused: false, now: t0 + 3), .needsAttention)
        let agy = ForegroundProcess(instance: ProcessInstance(pid: 42, startedAt: t0.timeIntervalSince1970), name: "agy", arguments: [])
        XCTAssertNil(machine.blockedWait(now: t0.timeIntervalSince1970 + 3, foreground: agy))
    }

    /// A sign-in that outlasts every launch's moment of it alerts once; a
    /// status is its process's, so an agy started again begins with none.
    func testALastingSignInAlertsOnceAndAStatusIsItsProcesss() {
        var machine = AgentStatusMachine()
        let first = ProcessInstance(pid: 42, startedAt: t0.timeIntervalSince1970)
        _ = machine.tick(fgName: "agy", isUserFocused: false, now: t0)
        let signIn = status(.blocked, kind: "auth", "Sign in required")
        XCTAssertNil(machine.noteProgramStatus(signIn, from: first, isUserFocused: false, now: t0))
        XCTAssertNil(machine.takeLateSignInAlert(isUserFocused: false, now: t0.timeIntervalSince1970 + 2))
        XCTAssertEqual(machine.takeLateSignInAlert(isUserFocused: false, now: t0.timeIntervalSince1970 + 6), .message("Sign in required"))
        XCTAssertNil(machine.takeLateSignInAlert(isUserFocused: false, now: t0.timeIntervalSince1970 + 7), "once")
        machine.keepProgramStatus(of: first)
        XCTAssertNotNil(machine.programStatus)
        machine.keepProgramStatus(of: ProcessInstance(pid: 43, startedAt: t0.timeIntervalSince1970 + 8))
        XCTAssertNil(machine.programStatus)
    }

    /// The trust question comes as agy starts, before the heartbeat sees it
    /// in front: it still alerts, and goes once agy does.
    func testAStatusBeforeTheHeartbeatSeesAgyAlertsAndGoesWithIt() {
        var machine = AgentStatusMachine()
        _ = machine.tick(fgName: "zsh", isUserFocused: false, now: t0)
        let trust = status(.blocked, kind: "permission", "Trust this folder?")
        XCTAssertEqual(machine.noteProgramStatus(trust, isUserFocused: false, now: t0 + 1), .permission(tool: nil, summary: "Trust this folder?"))
        XCTAssertEqual(machine.tick(fgName: "agy", isUserFocused: false, now: t0 + 2), .needsAttention)
        XCTAssertEqual(machine.tick(fgName: "zsh", isUserFocused: false, now: t0 + 3), .idle)
        XCTAssertNil(machine.programStatus)
    }
}
