import AppKit
import XCTest
@testable import Nirux

/// The lines Nirux types at an agent's prompt, their Claude a stand-in that
/// draws its box. A phone's messages have their own (`DirectMidTurnFlowTests`).
@MainActor
final class TypedLineFlowTests: XCTestCase {
    @MainActor
    private struct Agent {
        let harness: UIFlowHarness
        let uuid: String
        let pty: PtySession
        let front: ForegroundProcess
        let printer: AgentPrinter
        var shell: NiruxShellView { harness.shell }

        func hear(_ name: AgentHookEvent.Name, error: String? = nil) {
            _ = pty.applyAgentHook(AgentHookEvent(
                kind: .claude, name: name, sessionID: "s", emitterProcess: front.instance, errorKind: error,
                timestamp: Date().timeIntervalSince1970
            ), isUserFocused: false)
        }

        /// A paste of `text` and its Enters, all it received.
        func received(_ text: String, enters: Int) -> Bool {
            printer.received == "\u{1B}[200~\(text)\u{1B}[201~" + String(repeating: "\n", count: enters)
        }
    }

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    /// Claude at rest after a turn, at its empty prompt.
    private func withClaude(_ body: (Agent) throws -> Void) throws {
        let printer = AgentPrinter(folder: try temporaryFolder("nirux-typed-line"))
        let command = try printer.command(named: "claude", printing: WorkingClaude.screen())
        try UIFlowHarness.run { harness in
            let started = try harness.callLeadTool(
                LeadTools.startTask, ["description": "Reader", "repo": LeadTools.noRepository], lead: try harness.makeLead()
            )
            XCTAssertFalse(started.isError, started.text)
            let column = try XCTUnwrap(harness.shell.workspaces.first { $0.title == "Reader" }?.columns.first)
            let uuid = try XCTUnwrap(column.agentUUID)
            let pty = try XCTUnwrap(column.pty)
            column.onAgentAttention = { _ in }
            column.launch("exec /bin/zsh -fic " + "(\(command)); source /dev/stdin".shellQuoted, agent: .claude)
            harness.waitUntil("its claude") { pty.runningAgent(snapshot: harness.shownReading()) == .claude }
            let front = try XCTUnwrap(pty.foregroundProcess(snapshot: harness.shownReading()))
            let agent = Agent(harness: harness, uuid: uuid, pty: pty, front: front, printer: printer)
            harness.waitUntil("its empty prompt") { pty.promptShows(nil, of: front) }
            agent.hear(.sessionStart)
            agent.hear(.userPromptSubmit)
            agent.hear(.stop)
            try body(agent)
        }
    }

    /// Claude drops the Enter of a line with a picture. A command runs no
    /// prompt hook: its empty prompt says that it went.
    func testADroppedEnterIsPressedAgain() throws {
        for text in ["Look at /tmp/page.png", "/compact"] {
            try withClaude { agent in
                (agent.shell.missionWaits.enterPatience, agent.pty.promptPatience, agent.pty.commandPatience) = (0.5, 60, 0.6)
                try agent.printer.answer(paste: WorkingClaude.screen(text))
                guard case .sent = agent.shell.sendTypedPrompt(agentUUID: agent.uuid, prompt: text) else { return XCTFail("refused") }
                agent.harness.waitUntil("a second Enter") { agent.received(text, enters: 2) }
                XCTAssertTrue(agent.pty.hasPromptDraft, text)
                if text != "/compact" { agent.hear(.userPromptSubmit) }
                try agent.printer.say(WorkingClaude.screen())
                agent.harness.waitUntil("taken") { !agent.pty.hasPromptDraft }
                XCTAssertTrue(agent.received(text, enters: 2), text)
                XCTAssertNil(agent.shell.toast, text)
            }
        }
    }

    /// A skill is a command whose prompt hook runs, after its prompt is empty.
    func testASkillsPromptStaysNiruxs() throws {
        try withClaude { agent in
            (agent.pty.commandPatience, agent.pty.promptPatience) = (60, 60)
            let text = "/receiving-code-review Address this feedback"
            try agent.printer.answer(paste: WorkingClaude.screen(text), enter: WorkingClaude.screen())
            agent.shell.typeLine(text, into: agent.pty, of: agent.front, typedByNirux: true, what: "a line", for: "Reader")
            agent.harness.waitUntil("sent") { agent.received(text, enters: 1) && agent.pty.promptShows(nil, of: agent.front) }
            let enteredAt = agent.pty.lastInputAt
            XCTAssertNil(agent.pty.enterThatSent(text, provesByBox: true, since: enteredAt, by: agent.front), "no hook yet")
            agent.hear(.userPromptSubmit)
            XCTAssertEqual(agent.pty.enterThatSent(text, provesByBox: true, since: enteredAt, by: agent.front), enteredAt)
            XCTAssertEqual(agent.pty.agentLastPromptTyper, .nirux)
        }
    }

    func testALineNobodyTakesIsSaid() throws {
        let senders: [(what: String, send: @MainActor (Agent) -> Void)] = [
            ("your message", { _ = $0.shell.sendTypedPrompt(agentUUID: $0.uuid, prompt: "Look at this") }),
            ("your answer", { agent in
                agent.harness.waitUntil("a quiet prompt") {
                    agent.pty.acceptsQuickAnswer(to: agent.pty.agentLastTurnEndedAt, foreground: agent.front)
                }
                XCTAssertTrue(agent.shell.answerTurnQuestion(
                    agentUUID: agent.uuid, turnEndedAt: agent.pty.agentLastTurnEndedAt, answer: "Look at this"
                ))
            }),
            ("“continue”", { agent in
                agent.hear(.userPromptSubmit)
                agent.hear(.stopFailure, error: "overloaded")
                guard let place = agent.shell.liveColumn(where: { $0.agentUUID == agent.uuid }), let failure = agent.pty.agentTurnFailure,
                      let index = agent.shell.workspaces.firstIndex(where: { $0 === place.workspace }) else { return XCTFail("no failed turn") }
                agent.shell.resumeFailedAgent(workspaceIndex: index, columnIndex: place.columnIndex, failedAt: failure.failedAt)
            }),
        ]
        for (what, send) in senders {
            try withClaude { agent in
                (agent.shell.missionWaits.enterPatience, agent.pty.promptPatience) = (0.02, 60)
                agent.shell.sideEffects.willPressEnter = { $0.promptPatience = 0.3 }
                let text = what == "“continue”" ? "continue" : "Look at this"
                try agent.printer.answer(paste: WorkingClaude.screen(text))
                send(agent)
                agent.harness.waitUntil("said: \(what)") {
                    agent.shell.toast?.message == "Nothing says that “Reader” took \(what): it may still be in its prompt, unsent."
                }
                XCTAssertTrue(agent.printer.received.hasPrefix("\u{1B}[200~\(text)\u{1B}[201~\n"), what)
            }
        }
    }

    /// At work, with words of the user's in its prompt: they aren't sent with Nirux's.
    func testALineAfterADraftIsLeftToTheUser() throws {
        try withClaude { agent in
            agent.pty.promptPatience = 0.3
            agent.hear(.userPromptSubmit)
            try agent.printer.answer(paste: WorkingClaude.screen("Wait, Look at this"))
            guard case .sent = agent.shell.sendTypedPrompt(agentUUID: agent.uuid, prompt: "Look at this") else { return XCTFail("refused") }
            agent.harness.waitUntil("said") { agent.shell.toast != nil }
            XCTAssertEqual(agent.shell.toast?.message.contains("your message"), true, agent.shell.toast?.message ?? "")
            XCTAssertTrue(agent.received("Look at this", enters: 0))
        }
    }

    /// Words and an Enter of the user's, before Nirux's: it may have gone with
    /// them, and the turn is theirs. Still in its box, it didn't go.
    func testALineTheUserSendsIsTheirs() throws {
        for (isDropped, notice) in [
            (false, "Enter was pressed at the prompt of “Reader” before Nirux sent a line: look there whether it went."),
            (true, "All of a line for “Reader” is in its prompt, unsent: something else came up there, or Nirux couldn't read it. Press Enter there to send it."),
        ] {
            try withClaude { agent in
                (agent.shell.missionWaits.enterPatience, agent.pty.promptPatience) = (60, 60)
                agent.shell.typeLine("Look at this", into: agent.pty, of: agent.front, typedByNirux: true, what: "a line", for: "Reader") {
                    XCTFail("sent by Nirux")
                }
                agent.harness.waitUntil("pasted") { agent.received("Look at this", enters: 0) && !agent.pty.isPasting }
                agent.pty.sendRaw(" please\r")
                if isDropped { agent.pty.terminalSession.receive(WorkingClaude.screen("Look at this")) }
                agent.harness.waitUntil("said") { agent.shell.toast != nil }
                XCTAssertEqual(agent.shell.toast?.message, notice)
            }
        }
    }

    /// An Enter of the user's first, and Claude drops it: its sender hears of
    /// the one Nirux presses again at once, and that nothing took it.
    func testALineAfterTheUsersDroppedEnterIsSentOnce() throws {
        try withClaude { agent in
            agent.shell.missionWaits.enterPatience = 60
            var heard: [String] = []
            agent.shell.typeMissionPrompt("Look at this", into: agent.pty, of: agent.front) {
                heard.append("\($0)")
            } unanswered: {
                heard.append("unanswered")
            }
            agent.harness.waitUntil("pasted") { agent.received("Look at this", enters: 0) && !agent.pty.isPasting }
            agent.pty.sendRaw("\r")
            agent.pty.terminalSession.receive(WorkingClaude.screen("Look at this"))
            agent.shell.missionWaits.enterPatience = 0.5
            agent.harness.waitUntil("sent") { !heard.isEmpty }
            XCTAssertEqual(heard, ["sent"])
            agent.harness.waitUntil("over") { heard.last == "unanswered" }
            XCTAssertEqual(heard, ["sent", "unanswered"])
        }
    }

    func testALineNotTypedIsSaid() throws {
        try withClaude { agent in
            let gone = ForegroundProcess(instance: .init(pid: .max, startedAt: 1), name: "claude", arguments: ["claude"])
            agent.shell.typeLine("Look at this", into: agent.pty, of: gone, what: "your message", for: "Reader")
            agent.harness.waitUntil("said") { agent.shell.toast != nil }
            XCTAssertEqual(agent.shell.toast?.message, "None of your message reached “Reader”: its agent left, or stopped reading.")
            XCTAssertEqual(agent.printer.received, "")
        }
    }
}
