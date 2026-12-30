import NiruxCore
import XCTest
@testable import Nirux

/// The tasks Nirux starts and cleans up, in the list ⌘P opens (docs/design/agreements.md).
@MainActor
final class OwnActsFlowTests: XCTestCase {
    private func subtitle(of title: String, in harness: UIFlowHarness, file: StaticString = #filePath, line: UInt = #line) throws -> String {
        harness.shell.sideEffects.readMerges = { _, _ in ([], nil) }
        harness.runPaletteCommand(NiruxShellView.agreementsTitle, file: file, line: line)
        func row() -> PaletteAction? { harness.shell.commandPalette?.filteredActions.first { $0.title == title } }
        harness.waitUntil("“\(title)” in the list", file: file, line: line) { row() != nil }
        return try XCTUnwrap(row(), file: file, line: line).subtitle
    }

    private func sayYes(to question: String, lead: UIFlowHarness.Lead, in harness: UIFlowHarness) {
        let now = Date().timeIntervalSince1970
        harness.shell.noteUserMessage(
            .init(at: now, text: "yes", question: .init(text: question, since: now, isYesNo: TurnEndText.isYesNoQuestion(question))),
            toAgent: lead.agentUUID, in: lead.workspace
        )
    }

    /// As if Nirux had noted every message for two days.
    private func noteSinceTwoDays(_ harness: UIFlowHarness) {
        for space in harness.shell.profiles.map(\.id) {
            AgreementLog.shared.write([.began(at: Date().timeIntervalSince1970 - 2 * 86_400)], spaceID: space)
        }
    }

    private func call(_ tool: String, _ arguments: [String: Any], lead: UIFlowHarness.Lead, in harness: UIFlowHarness) throws -> String {
        let result = try harness.callLeadTool(tool, arguments, lead: lead)
        XCTAssertFalse(result.isError, result.text)
        return result.text
    }

    func testTheUsersYesIsFoundForWhatTheLeadStartsAndCleansUp() throws {
        try UIFlowHarness.run { harness in
            _ = try harness.stubCleanupTools()
            let lead = try harness.makeLead()
            noteSinceTwoDays(harness)
            sayYes(to: "Shall I start “Dim the lamp”?", lead: lead, in: harness)
            _ = try call(LeadTools.startTask, ["description": "Dim the lamp", "repo": "none"], lead: lead, in: harness)
            let started = try subtitle(of: "Started “Dim the lamp”", in: harness)
            XCTAssertTrue(started.hasPrefix("You agreed ") && started.contains(" · started "), started)

            sayYes(to: "Shall I clean up “Dim the lamp”?", lead: lead, in: harness)
            _ = try call(LeadTools.closeTask, ["task": "Dim the lamp"], lead: lead, in: harness)
            let cleanedUp = try subtitle(of: "Cleaned up “Dim the lamp”", in: harness)
            XCTAssertTrue(cleanedUp.hasPrefix("You agreed ") && cleanedUp.contains(" · cleaned up "), cleanedUp)

            _ = try call(LeadTools.startTask, ["description": "Warm the shade", "repo": "none"], lead: lead, in: harness)
            let unasked = try subtitle(of: "Started “Warm the shade”", in: harness)
            XCTAssertTrue(unasked.hasPrefix("Your yes at ") && unasked.contains(" was for something else"), unasked)
        }
    }

    /// Nirux takes feat/lamp-2 when feat/lamp is there, and cuts a long title.
    func testATaskIsFoundByTheNamesItWasAskedFor() throws {
        try UIFlowHarness.run { harness in
            let lead = try harness.makeLead()
            try UIFlowHarness.git(["branch", "feat/lamp"], at: harness.repo)
            sayYes(to: "Shall I start feat/lamp?", lead: lead, in: harness)
            _ = try call(LeadTools.startTask, ["description": "Dim the lamp", "branch": "feat/lamp"], lead: lead, in: harness)
            XCTAssertTrue(try subtitle(of: "Started “Dim the lamp”", in: harness).hasPrefix("You agreed "))

            // "when": no yes or no question to the Yes button.
            let long = "Dim every lamp of the house when the last guest has gone to sleep"
            sayYes(to: "Shall I start “\(long)”?", lead: lead, in: harness)
            _ = try call(LeadTools.startTask, ["description": long, "repo": "none"], lead: lead, in: harness)
            let title = try XCTUnwrap(NewTask.workspaceTitle(description: long))
            XCTAssertTrue(try subtitle(of: "Started “\(title)”", in: harness).hasPrefix("You agreed "))
        }
    }

    func testReturnSaysWhenNothingIsLeftToOpen() throws {
        try UIFlowHarness.run { harness in
            OwnAct(kind: .start, title: "Lamp", names: [], workspaceID: "gone", spaceID: harness.shell.activeProfileID, call: nil).note()
            _ = try subtitle(of: "Started “Lamp”", in: harness)
            harness.shell.commandPalette?.filteredActions.first?.action()
            harness.waitUntil("the toast") { harness.shell.toast?.message == "Nothing left to open: that task is closed." }
        }
    }

    func testTheRowPickedStaysWhenAnotherHasItsTitle() throws {
        try UIFlowHarness.run { harness in
            harness.runPaletteCommand(NiruxShellView.agreementsTitle)
            let palette = try XCTUnwrap(harness.shell.commandPalette)
            harness.waitUntil("the list") { palette.filteredActions.first?.title.hasPrefix("No GitHub repository") == true }
            func rows(_ times: String...) -> [PaletteAction] {
                times.map { PaletteAction(icon: .symbol("circle"), title: "Started “Lamp”", subtitle: $0, shortcut: nil) {} }
            }
            palette.refresh(rows("14:10", "14:02"), showing: palette.showings)
            palette.selectedIndex = 1
            palette.refresh(rows("14:20", "14:10", "14:02"), showing: palette.showings)
            XCTAssertEqual(palette.selectedIndex, 2)
        }
    }

    func testACleanupNoWorkspaceHadOpenIsItsRepositorysSpaces() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            _ = try harness.stubCleanupTools()
            try UIFlowHarness.git(["remote", "add", "acme", "https://github.com/acme/widgets.git"], at: harness.repo)
            let folder = harness.root + "/repo.feat-merged"
            try harness.mergedWorktree("feat/merged", in: folder, number: 7)
            let repository = SpaceAnchor(kind: .gitRepository(commonDir: harness.repo + "/.git"), name: "repo", isDefault: true)
            let lamps = shell.workspaceStore.createProfile(named: "Lamps", anchors: [repository], select: false).id
            shell.sideEffects.runModal = { _ in .alertSecondButtonReturn }
            shell.requestWorktreeCleanup(path: folder)
            harness.waitUntil("the clean-up", timeout: 120) { shell.worktreeCleanupsInFlight.isEmpty }
            XCTAssertNotEqual(shell.activeProfileID, lamps)
            shell.selectProfile(lamps)
            XCTAssertTrue(try subtitle(of: "Cleaned up “feat/merged”", in: harness).hasPrefix("You cleaned it up yourself · "))
        }
    }

    func testTheUsersClicksAreTheirs() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            _ = try harness.stubCleanupTools()
            var isOpen = false
            shell.startTask(
                .init(
                    description: "Dim the lamp", template: nil, agent: .claude, model: nil, projectID: shell.activeProfileID,
                    place: .folder(parent: harness.root, name: "Dim the lamp", makesParent: false), fetchesFirst: false
                ),
                completion: { _ in }, opened: { _, _ in isOpen = true }
            )
            harness.waitUntil("the task") { isOpen }
            let started = try subtitle(of: "Started “Dim the lamp”", in: harness)
            XCTAssertTrue(started.hasPrefix("You started it yourself · started "), started)

            for (branch, isOutside) in [("feat/link", true), ("feat/skill", false)] {
                shell.createWorktreeWorkspace(branch: branch, repoRoot: harness.repo, agent: nil, startedOutsideNirux: isOutside)
                harness.waitUntil(branch, timeout: .gitWork) { shell.workspaces.contains { $0.title == branch } }
                let words = try subtitle(of: "Started “\(branch)”", in: harness)
                XCTAssertTrue(words.hasPrefix(isOutside ? "You started it yourself · " : "You wrote to "), words)
            }

            try UIFlowHarness.git(["remote", "add", "acme", "https://github.com/acme/widgets.git"], at: harness.repo)
            let folder = harness.root + "/repo.feat-merged"
            try harness.mergedWorktree("feat/merged", in: folder, number: 7)
            shell.sideEffects.runModal = { _ in .alertSecondButtonReturn }
            shell.requestWorktreeCleanup(path: folder)
            harness.waitUntil("the clean-up", timeout: 120) { shell.worktreeCleanupsInFlight.isEmpty }
            let cleanedUp = try subtitle(of: "Cleaned up “feat/merged”", in: harness)
            XCTAssertTrue(cleanedUp.hasPrefix("You cleaned it up yourself · cleaned up "), cleanedUp)
        }
    }

    func testNoWordIsSaidOnlyWhenNiruxNotedEveryone() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let lead = try harness.makeLead()
            _ = try call(LeadTools.startTask, ["description": "Dim the lamp", "repo": "none"], lead: lead, in: harness)
            XCTAssertTrue(try subtitle(of: "Started “Dim the lamp”", in: harness).hasPrefix("Nirux can’t tell whether you asked for it · "))

            noteSinceTwoDays(harness)
            _ = try call(LeadTools.startTask, ["description": "Warm the shade", "repo": "none"], lead: lead, in: harness)
            XCTAssertTrue(try subtitle(of: "Started “Warm the shade”", in: harness).hasPrefix("No word from you in the day before · "))

            // The user may have planned it, or checked the line it waits for.
            shell.changeSpaceDefaults(spaceID: lead.space) { $0.dayPlan = true }
            let added = try call(PlanTools.addToPlan, ["kind": "todo", "title": "Choose the bulb"], lead: lead, in: harness)
            let bulb = try XCTUnwrap(added.split(separator: " ").dropFirst().first.map(String.init))
            _ = try call(PlanTools.addToPlan, ["kind": "session", "title": "Order the bulb", "after": bulb], lead: lead, in: harness)
            _ = try call(PlanTools.checkPlanLine, ["line": bulb], lead: lead, in: harness)
            harness.waitUntil("the planned session", timeout: .gitWork) { shell.workspaces.contains { $0.title == "Order the bulb" } }
            XCTAssertTrue(try subtitle(of: "Started “Order the bulb”", in: harness).hasPrefix("Nirux can’t tell whether you asked for it · "))
            _ = try call(PlanTools.addToPlan, ["kind": "session", "title": "Clean the lens"], lead: lead, in: harness)
            let lens = try XCTUnwrap(Plan.Store(spaceID: lead.space)?.load().plan.lines.first { $0.title == "Clean the lens" }?.id)
            _ = try call(LeadTools.startTask, ["description": "Clean the lens", "repo": "none", "plan_line": lens], lead: lead, in: harness)
            XCTAssertTrue(try subtitle(of: "Started “Clean the lens”", in: harness).hasPrefix("Nirux can’t tell whether you asked for it · "))
        }
    }

    func testACleanupIsListedOnceItEndedOrNiruxQuitDuringIt() throws {
        try UIFlowHarness.run { harness in
            let space = harness.shell.activeProfileID
            func cleanup(_ title: String) -> OwnAct {
                OwnAct(kind: .cleanup, title: title, names: [], workspaceID: nil, spaceID: space, call: nil)
            }
            func titles() -> [String] {
                AgreementLog.shared.judge([], read: [], isWhole: true, spaceID: space, others: [], at: Date().timeIntervalSince1970).judged.map(\.title)
            }
            cleanup("Lamp").noting({ XCTAssertEqual(titles(), []) }, isDone: { _ in true })
            XCTAssertEqual(titles(), ["Cleaned up “Lamp”"])
            cleanup("Shade").noting({}, isDone: { _ in false })
            XCTAssertEqual(titles(), ["Cleaned up “Lamp”"], "nothing was removed")

            let cut = Agreement.Act(
                id: "cut", kind: .cleanup, title: "Bulb", names: [], workspaceID: nil, call: nil, at: Date().timeIntervalSince1970, state: .underway
            )
            // As the Nirux before this one left it.
            AgreementLog.shared.lines.append(.act(cut), spaceID: space)
            XCTAssertTrue(try subtitle(of: "Cleanup of “Bulb”", in: harness).contains(" · Nirux quit during it, at "))
        }
    }
}
