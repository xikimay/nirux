import AppKit
import XCTest
@testable import Nirux

/// ⌘N in a space with a Lead: the text goes to it, as the user's.
@MainActor
final class LeadWordsFlowTests: UIFlowTestCase {
    /// The Lead at its prompt, a stand-in running as its agent, and another workspace on screen.
    private func openLead(
        _ harness: UIFlowHarness, codexThread: String? = nil
    ) throws -> (lead: UIFlowHarness.Lead, column: ColumnState, claude: AgentStandIn) {
        let claude = AgentStandIn(), agent = codexThread == nil ? CodingAgent.claude : .codex
        addTeardownBlock { claude.remove() }
        harness.shell.sideEffects.runAgentLaunch = { column, _, _, _, _, _ in
            claude.launch(in: column, as: agent, arguments: codexThread.map { ["resume", $0] } ?? [])
        }
        let lead = try harness.makeLead()
        let column = try XCTUnwrap(lead.workspace.columns.first), pty = try XCTUnwrap(column.pty)
        column.onAgentAttention = { _ in }
        harness.waitUntil("the Lead's agent") { pty.runningAgent(snapshot: harness.shownReading()) == agent }
        if let codexThread {
            harness.recordCodexThread(codexThread, of: lead.workspace, in: column)
            pty.onProgramStatus?(.init(state: .done, kind: nil, message: nil, agent: .codex))
        } else {
            try column.takeTurn([.sessionStart, .userPromptSubmit, .stop])
        }
        harness.shell.addWorkspace(title: "Checkout page", profileID: lead.space)
        XCTAssertEqual(harness.shell.activeWorkspace?.title, "Checkout page")
        return (lead, column, claude)
    }

    private func describe(_ text: String, in sheet: NewTaskPanel) {
        sheet.descriptionView.string = text
        sheet.descriptionView.didChangeText()
    }

    private func send(_ text: String, _ harness: UIFlowHarness) throws {
        let sheet = try XCTUnwrap(harness.shell.showNewPanel())
        describe(text, in: sheet)
        sheet.startButton.performClick(nil)
        XCTAssertNil(harness.shell.newTaskPanel, sheet.errorLabel.stringValue)
    }

    private func waitFor(_ text: String, at claude: AgentStandIn, _ harness: UIFlowHarness) {
        harness.waitUntil("“\(text)” at its prompt") {
            harness.shell.typeMissionMessages()
            return claude.input.contains(text)
        }
    }

    func testReturnTellsTheLead() throws {
        try UIFlowHarness.run { harness in
            let (lead, column, claude) = try openLead(harness)
            let shell = harness.shell
            // The Lead's hook waits for messages: these aren't its to carry.
            let waiter = try MissionWaitHook.mailbox.arm(try XCTUnwrap(column.agentUUID))
            defer { withExtendedLifetime(waiter) {} }
            var sheet = try XCTUnwrap(shell.showNewPanel())
            XCTAssertEqual(sheet.headingLabel.stringValue, "To the Lead of Tools")
            XCTAssertEqual(sheet.onScreenCheckbox.title, "About “Checkout page”")
            XCTAssertTrue(sheet.optionsButton.isHidden)
            harness.waitUntil("the repository's info") { sheet.info != nil }
            describe("!rm -r build", in: sheet)
            sheet.startButton.performClick(nil)
            XCTAssertFalse(sheet.errorLabel.isHidden, "its Claude would run it")
            XCTAssertEqual(lead.workspace.wordsToGive, [])
            describe("The total is wrong on phones", in: sheet)
            XCTAssertEqual(sheet.startButton.title, "Send")
            sheet.startButton.performClick(nil)
            XCTAssertNil(shell.newTaskPanel)
            waitFor("The total is wrong on phones", at: claude, harness)
            XCTAssertTrue(claude.input.contains("(From ⌘N, with “Checkout page” on screen.)"), claude.input)
            XCTAssertFalse(claude.input.contains(MissionPromptText.prefix), "the user's own words")
            XCTAssertEqual(lead.workspace.wordsToGive, [])
            XCTAssertEqual(shell.activeWorkspace?.title, "Checkout page", "the user stays where they were")
            XCTAssertNil(shell.newTaskDrafts[lead.space])

            try column.takeTurn([.userPromptSubmit, .stop])
            XCTAssertEqual(column.pty?.agentLastPromptTyper, .user)
            sheet = try XCTUnwrap(shell.showNewPanel())
            sheet.onScreenCheckbox.performClick(nil)
            describe("Plan the week", in: sheet)
            sheet.startButton.performClick(nil)
            waitFor("Plan the week", at: claude, harness)
            XCTAssertTrue(claude.input.contains("(From ⌘N.)"), claude.input)
        }
    }

    func testWordsWaitForTheEndOfTheLeadsTurn() throws {
        try UIFlowHarness.run { harness in
            let (lead, column, claude) = try openLead(harness)
            let shell = harness.shell
            try column.takeTurn([.userPromptSubmit])
            try send("First idea", harness)
            try send("Second idea", harness)
            XCTAssertEqual(claude.input, "")
            shell.updateSidebar()
            let row = try XCTUnwrap(shell.sidebar.lastInfos.first { $0.id == lead.workspace.id })
            XCTAssertEqual(row.rowSummary.status.text, "Working · your message waits")
            let saved = try JSONEncoder().encode(try XCTUnwrap(shell.persistedState().workspaces.first { $0.id == lead.workspace.id }))
            XCTAssertEqual(try JSONDecoder().decode(PersistedWorkspace.self, from: saved).wordsToGive?.map(\.text), ["First idea", "Second idea"])

            try column.takeTurn([.stop])
            waitFor("First idea", at: claude, harness)
            XCTAssertFalse(claude.input.contains("Second idea"), "one a turn")
            try column.takeTurn([.userPromptSubmit, .stop])
            waitFor("Second idea", at: claude, harness)
            XCTAssertEqual(lead.workspace.wordsToGive, [])
        }
    }

    func testALeadClosedGivesBackWhatItDidNotRead() throws {
        try UIFlowHarness.run { harness in
            let (lead, column, _) = try openLead(harness)
            let shell = harness.shell
            try column.takeTurn([.userPromptSubmit])
            try send("Half an idea", harness)
            var sheet = try XCTUnwrap(shell.showNewPanel())
            describe("Kept", in: sheet)
            sheet.cancelButton.performClick(nil)
            sheet = try XCTUnwrap(shell.showNewPanel())
            XCTAssertEqual(sheet.descriptionView.string, "Kept")
            shell.closeWorkspace(at: try XCTUnwrap(shell.workspaces.firstIndex { $0 === lead.workspace }), turningLeadOff: true)
            describe("", in: sheet)
            sheet.cancelButton.performClick(nil)
            XCTAssertEqual(shell.persistedState().newTaskDrafts, [lead.space: ["Half an idea"]], "a quit keeps it")
            sheet = try XCTUnwrap(shell.showNewPanel())
            XCTAssertEqual(sheet.descriptionView.string, "Half an idea")
            XCTAssertTrue(sheet.leadButton.isHidden, "no Lead to tell")
            XCTAssertEqual(sheet.headingLabel.stringValue, "New in Tools")
            sheet.cancelButton.performClick(nil)
        }
    }

    func testADeletedSpaceLeavesItsWordsToGeneral() throws {
        try UIFlowHarness.run { harness in
            let (lead, column, _) = try openLead(harness)
            let shell = harness.shell
            try column.takeTurn([.userPromptSubmit])
            try send("Half an idea", harness)
            XCTAssertTrue(shell.deleteSpace(profileID: lead.space))
            shell.typeMissionMessages()
            XCTAssertEqual(lead.workspace.wordsToGive, [])
            XCTAssertEqual(shell.newTaskDrafts, [WorkspaceProfile.defaultID: ["Half an idea"]])
        }
    }

    /// The turn they waited for ends on a question: a "yes" said before it is no answer.
    func testAQuestionToTheUserHoldsTheWords() throws {
        try UIFlowHarness.run { harness in
            let (lead, column, claude) = try openLead(harness)
            let shell = harness.shell, pty = try XCTUnwrap(column.pty)
            try column.takeTurn([.userPromptSubmit])
            try send("Yes, and plan the dark mode", harness)
            let process = try XCTUnwrap(pty.foregroundProcess(snapshot: ProcessSnapshot()))
            let end = pty.applyAgentHook(AgentHookEvent(
                kind: .claude, name: .stop, agentUUID: lead.agentUUID, sessionID: lead.agentUUID, emitterProcess: process.instance,
                finalMessage: "Shall I merge #12?", timestamp: Date().timeIntervalSince1970
            ), isUserFocused: false).turnEnd
            _ = pty.applyTurnEndVerdict(.asks(nil), for: try XCTUnwrap(end), isUserFocused: false)
            harness.waitUntil("a free prompt") {
                pty.missionPromptRefusal(runningSince: Date().timeIntervalSince1970, snapshot: ProcessSnapshot()) == nil
            }
            shell.typeMissionMessages()
            XCTAssertTrue(shell.missionWaits.typing.isEmpty)
            XCTAssertEqual(lead.workspace.wordsToGive.count, 1)

            try column.takeTurn([.userPromptSubmit, .stop])
            waitFor("Yes, and plan the dark mode", at: claude, harness)
            XCTAssertTrue(claude.input.contains("(From ⌘N, not an answer to your last message, with “Checkout page” on screen.)"), claude.input)
        }
    }

    func testWhatCodexDoesNotTakeComesBack() throws {
        try UIFlowHarness.run { harness in
            let (lead, _, _) = try openLead(harness, codexThread: UUID().uuidString)
            let shell = harness.shell
            var outcome = CodexQueue.Outcome.refused("busy"), requests: [CodexQueue.Request] = []
            shell.sideEffects.queueCodexMessage = { request, done in
                requests.append(request)
                let outcome = outcome
                DispatchQueue.main.async { done(outcome) }
            }
            @MainActor func settle(_ what: String) {
                harness.waitUntil(what) {
                    shell.typeMissionMessages()
                    return lead.workspace.wordsToGive.isEmpty
                }
            }
            try send("Plan the week", harness)
            settle("three refusals")
            XCTAssertEqual(requests.count, NiruxShellView.missionTypingTries)
            for (next, left) in [(CodexQueue.Outcome.unconfirmed, ["Plan the week"]), (.queued, [])] {
                outcome = next
                let sheet = try XCTUnwrap(shell.showNewPanel())
                XCTAssertEqual(sheet.descriptionView.string, "Plan the week")
                sheet.startButton.performClick(nil)
                settle("\(next)")
                XCTAssertEqual(shell.newTaskDrafts[lead.space] ?? [], left)
            }

            // One started by hand, without a prompt, proves no conversation: nothing could reach it.
            let bare = AgentStandIn(), agentUUID = UUID().uuidString
            addTeardownBlock { bare.remove() }
            lead.workspace.addColumn(command: bare.command(named: "codex"), agentUUID: agentUUID, cwd: lead.workspace.cwd)
            lead.workspace.leadAgentUUID = agentUUID
            let pty = try XCTUnwrap(lead.workspace.columns.first { $0.agentUUID == agentUUID }?.pty)
            harness.waitUntil("the bare codex") { pty.runningAgent(snapshot: harness.shownReading()) == .codex }
            XCTAssertNil(shell.leadTakingWords(inSpace: lead.space))
        }
    }

    func testWordsResumeALeadAtRest() throws {
        try UIFlowHarness.run { harness in
            let lead = try harness.makeLead()
            let shell = harness.shell
            shell.addWorkspace(title: "Checkout page", profileID: lead.space)
            var resumed: [String?] = []
            shell.sideEffects.startRestoredAgent = { column, _, _ in resumed.append(column.agentUUID) }
            @MainActor func rest(asked: String?) -> String {
                let agentUUID = UUID().uuidString
                lead.workspace.addColumn(
                    deferredAgent: DeferredAgentLaunch(
                        launch: .claude(resume: .session(UUID().uuidString), mode: .default), title: nil, lastStatus: .idle, asked: asked, goesOn: false
                    ),
                    agentUUID: agentUUID, cwd: lead.workspace.cwd
                )
                lead.workspace.leadAgentUUID = agentUUID
                return agentUUID
            }
            _ = rest(asked: "Shall I merge #12?")
            try send("Good morning", harness)
            shell.resumeLeadsWithWords()
            XCTAssertEqual(resumed, [], "its question waits on its row")
            let relaunched = rest(asked: nil)
            shell.resumeLeadsWithWords()
            XCTAssertEqual(resumed, [relaunched])
            let next = rest(asked: nil)
            try send("Plan the week", harness)
            XCTAssertEqual(resumed, [relaunched, next])
            XCTAssertEqual(lead.workspace.wordsToGive.map(\.text), ["Good morning", "Plan the week"], "typed once it is at its prompt")
        }
    }

    func testStartDirectlyIsTheTaskSheet() throws {
        try UIFlowHarness.run { harness in
            let (lead, _, _) = try openLead(harness)
            let shell = harness.shell
            var sheet = try XCTUnwrap(shell.showNewPanel())
            describe("Add a date filter", in: sheet)
            sheet.leadButton.performClick(nil)
            XCTAssertEqual(sheet.headingLabel.stringValue, "New in Tools")
            XCTAssertEqual(sheet.startButton.title, "Start")
            XCTAssertFalse(sheet.optionsButton.isHidden)
            XCTAssertTrue(sheet.onScreenCheckbox.isHidden)
            sheet.leadButton.performClick(nil)
            XCTAssertTrue(sheet.tellsLead)
            sheet.leadButton.performClick(nil)
            harness.waitUntil("the repository's info") { sheet.info?.target != nil }
            sheet.startButton.performClick(nil)
            harness.waitUntil("the task", timeout: .gitWork) { shell.workspaces.contains { $0.title == "Add a date filter" } }
            XCTAssertEqual(lead.workspace.wordsToGive, [])

            sheet = try XCTUnwrap(shell.showNewPanel())
            sheet.prefill("Planned work", planLine: "line", product: nil)
            XCTAssertFalse(sheet.tellsLead)
            XCTAssertTrue(sheet.leadButton.isHidden, "a plan line starts its task")
            sheet.cancelButton.performClick(nil)

            shell.workspaceStore.selectWorkspace(at: try XCTUnwrap(shell.workspaces.firstIndex { $0 === lead.workspace }))
            sheet = try XCTUnwrap(shell.showNewPanel())
            XCTAssertFalse(sheet.tellsLead, "the Lead is on screen")
        }
    }
}
