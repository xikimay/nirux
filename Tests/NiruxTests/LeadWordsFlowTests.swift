import AppKit
import XCTest
@testable import Nirux

/// ⌘N in a space with a Lead: the text goes to it, as the user's.
@MainActor
final class LeadWordsFlowTests: UIFlowTestCase {
    /// The Lead at its prompt, a stand-in running as its `claude`, and another workspace on screen.
    private func openLead(_ harness: UIFlowHarness) throws -> (lead: UIFlowHarness.Lead, column: ColumnState, claude: AgentStandIn) {
        let claude = AgentStandIn()
        addTeardownBlock { claude.remove() }
        harness.shell.sideEffects.runAgentLaunch = { column, _, agent, _, _, _ in claude.launch(in: column, as: agent ?? .claude) }
        let lead = try harness.makeLead()
        let column = try XCTUnwrap(lead.workspace.columns.first), pty = try XCTUnwrap(column.pty)
        column.onAgentAttention = { _ in }
        harness.waitUntil("the Lead's agent") { pty.runningAgent(snapshot: harness.shownReading()) == .claude }
        try column.takeTurn([.sessionStart, .userPromptSubmit, .stop])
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
            shell.closeWorkspace(at: try XCTUnwrap(shell.workspaces.firstIndex { $0 === lead.workspace }), turningLeadOff: true)
            let sheet = try XCTUnwrap(shell.showNewPanel())
            XCTAssertEqual(sheet.descriptionView.string, "Half an idea")
            XCTAssertTrue(sheet.leadButton.isHidden, "no Lead to tell")
            XCTAssertEqual(sheet.headingLabel.stringValue, "New in Tools")
        }
    }

    func testWordsResumeALeadAtRest() throws {
        try UIFlowHarness.run { harness in
            let lead = try harness.makeLead()
            let shell = harness.shell, agentUUID = UUID().uuidString
            lead.workspace.addColumn(
                deferredAgent: DeferredAgentLaunch(
                    launch: .claude(resume: .session(UUID().uuidString), mode: .default), title: nil, lastStatus: .idle, asked: nil, goesOn: false
                ),
                agentUUID: agentUUID, cwd: lead.workspace.cwd
            )
            lead.workspace.leadAgentUUID = agentUUID
            shell.addWorkspace(title: "Checkout page", profileID: lead.space)
            var resumed: [String?] = []
            shell.sideEffects.startRestoredAgent = { column, _, _ in resumed.append(column.agentUUID) }
            try send("Good morning", harness)
            XCTAssertEqual(resumed, [agentUUID])
            XCTAssertEqual(lead.workspace.wordsToGive.map(\.text), ["Good morning"], "typed once it is at its prompt")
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
