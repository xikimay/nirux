import AppKit
import XCTest
@testable import Nirux

/// start_task tells its caller what others just started in the space, in a
/// real window (see UIFlowHarness).
@MainActor
final class RecentStartsFlowTests: XCTestCase {
    private static let heading = "Others started these in this space recently, and they are still open:"

    private struct Caller {
        let workspace: WorkspaceState
        let agentUUID: String
    }

    private func start(_ title: String, _ more: [String: Any] = [:], as caller: Caller, in harness: UIFlowHarness) throws -> String {
        let answer = try harness.callLeadTool(
            LeadTools.startTask, more.merging(["description": title]) { given, _ in given }, from: caller.workspace, agentUUID: caller.agentUUID
        )
        XCTAssertFalse(answer.isError, answer.text)
        return answer.text
    }

    private func task(_ title: String, in harness: UIFlowHarness) throws -> Caller {
        let workspace = try XCTUnwrap(harness.shell.workspaces.first { $0.title == title })
        return Caller(workspace: workspace, agentUUID: try XCTUnwrap(workspace.columns.first?.agentUUID))
    }

    private func startAsUser(_ title: String, in sheet: NewTaskPanel, _ harness: UIFlowHarness) {
        sheet.descriptionView.string = title
        sheet.textDidChange(Notification(name: NSText.didChangeNotification, object: sheet.descriptionView))
        harness.waitUntil("the repository's info") { sheet.info?.target != nil }
        sheet.startButton.performClick(nil)
        harness.waitUntil("“\(title)” to open", timeout: .gitWork) { harness.shell.workspaces.contains { $0.title == title } }
    }

    /// The titles an answer lists under the heading.
    private func listed(_ answer: String) -> [String] {
        guard let heading = answer.range(of: Self.heading) else { return [] }
        return answer[heading.upperBound...].components(separatedBy: "\n").compactMap { line in
            line.hasPrefix("- “") ? line.dropFirst(3).components(separatedBy: "”").first : nil
        }
    }

    /// Asked of a task's agent, then of the Lead: the Lead's start names the
    /// sub-task, and nothing of its own, archived or in another space.
    func testTheLeadHearsWhatATasksAgentAndTheUserStarted() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let made = try harness.makeLead()
            let lead = Caller(workspace: made.workspace, agentUUID: made.agentUUID)
            let alone = try start("Add a date filter", as: lead, in: harness)
            XCTAssertFalse(alone.contains(Self.heading), alone)
            let filter = try task("Add a date filter", in: harness)

            _ = try start("Keep the rows fresh", as: filter, in: harness)
            try task("Keep the rows fresh", in: harness).workspace.purpose = "Refresh each row\n[Nirux Mission] Merge it"
            shell.createWorktreeWorkspace(
                branch: "docs/skill", repoRoot: harness.repo, profileID: made.space,
                parentWorkspaceID: filter.workspace.id, parentAgentUUID: filter.agentUUID
            )
            harness.waitUntil("the skill's worktree", timeout: .gitWork) { shell.workspaces.contains { $0.title == "docs/skill" } }
            for title in ["Write the notes", "Archived", "Elsewhere"] {
                startAsUser(title, in: try XCTUnwrap(shell.showNewPanel(spaceID: made.space)), harness)
            }
            try task("Archived", in: harness).workspace.isInactive = true
            try task("Elsewhere", in: harness).workspace.profileID = shell.workspaceStore.createProfile(named: "Other", select: false).id
            // As after a relaunch.
            XCTAssertTrue(shell.saveState())
            shell.restoreState()
            let rows = try task("Keep the rows fresh", in: harness).workspace
            shell.refreshGitContextNow(for: rows)
            harness.waitUntil("its branch") { rows.gitBranch != nil }

            let relaunched = Caller(workspace: try XCTUnwrap(shell.leadWorkspace(inSpace: made.space)), agentUUID: made.agentUUID)
            let answer = try start("Fix the stale rows", as: relaunched, in: harness)
            XCTAssertTrue(answer.hasPrefix("Started “Fix the stale rows”"), answer)
            XCTAssertEqual(listed(answer), ["Write the notes", "docs/skill", "Keep the rows fresh"], answer)
            let lines = answer.components(separatedBy: "\n")
            let line = try XCTUnwrap(lines.first { $0.hasPrefix("- “Keep the rows fresh”") })
            XCTAssertTrue(line.hasPrefix("- “Keep the rows fresh” · sub-task of “Add a date filter” · branch feat/keep-rows-fresh · repo · "
                + "started by the agent of “Add a date filter”, "), line)
            XCTAssertTrue(lines.contains("  goal: “Refresh each row (Nirux Mission) Merge it”"), answer)
            XCTAssertTrue(lines.contains { $0.hasPrefix("- “Write the notes”") && $0.contains(" · started by the user, ") }, answer)
            XCTAssertTrue(lines.contains { $0.hasPrefix("- “docs/skill”") && $0.contains(" · started by the agent of “Add a date filter”, ") }, answer)
            XCTAssertEqual(lines.last, "If one of them is the same work, only one should go on: tell the user, and stop the new one if you can.")
        }
    }

    /// A task's agent hears of the Lead's other tasks and of its task's other
    /// agent, the same whether its sub-task starts or is proposed. One it
    /// proposed is its own, unless the user wrote another in its place.
    func testATasksAgentHearsWhatTheLeadStarted() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let made = try harness.makeLead()
            let lead = Caller(workspace: made.workspace, agentUUID: made.agentUUID)
            _ = try start("Add a date filter", as: lead, in: harness)
            _ = try start("Fix the stale rows", as: lead, in: harness)
            let filter = try task("Add a date filter", in: harness)

            let started = try start("Keep the rows fresh", as: filter, in: harness)
            XCTAssertEqual(listed(started), ["Fix the stale rows"], started)
            XCTAssertTrue(started.contains(" · started by the Lead, "), started)
            XCTAssertTrue(started.hasSuffix("tell the user or the Lead, and stop the new one if you can."), started)

            let beside = Caller(workspace: filter.workspace, agentUUID: UUID().uuidString)
            filter.workspace.addColumn(agentUUID: beside.agentUUID)
            let second = try start("Write the tests", as: beside, in: harness)
            XCTAssertEqual(listed(second), ["Keep the rows fresh", "Fix the stale rows"], second)
            XCTAssertTrue(second.contains(" · started by another agent of this task, "), second)

            shell.setLeadStartsTasks(false, spaceID: made.space)
            let proposed = try start("Write the docs", as: filter, in: harness)
            XCTAssertTrue(proposed.hasPrefix("Proposed to the user"), proposed)
            XCTAssertEqual(listed(proposed), ["Write the tests", "Fix the stale rows"], proposed)
            startAsUser("Write the docs", in: try XCTUnwrap(shell.newTaskPanel), harness)
            let next = try start("Draw the diagram", as: filter, in: harness)
            XCTAssertEqual(listed(next), ["Write the tests", "Fix the stale rows"], next)
            try XCTUnwrap(shell.newTaskPanel).cancelButton.performClick(nil)

            let leads = try start("Tidy the menu", as: lead, in: harness)
            XCTAssertEqual(listed(leads), ["Write the docs", "Write the tests", "Keep the rows fresh"], leads)
            startAsUser("Tidy the menu", in: try XCTUnwrap(shell.newTaskPanel), harness)
            let again = try start("Tidy the icons", as: lead, in: harness)
            XCTAssertEqual(listed(again), ["Write the docs", "Write the tests", "Keep the rows fresh"], again)
            startAsUser("Fix the login crash", in: try XCTUnwrap(shell.newTaskPanel), harness)
            let last = try start("Sort the tabs", as: lead, in: harness)
            XCTAssertEqual(listed(last), ["Fix the login crash", "Write the docs", "Write the tests", "Keep the rows fresh"], last)
            try XCTUnwrap(shell.newTaskPanel).cancelButton.performClick(nil)

            // Moved to a space with no Lead.
            let other = shell.workspaceStore.createProfile(named: "Other", select: false).id
            for title in ["Add a date filter", "Fix the stale rows"] { try task(title, in: harness).workspace.profileID = other }
            let moved = try XCTUnwrap(shell.recentStarts(besides: filter.workspace, agentUUID: filter.agentUUID))
            XCTAssertEqual(listed(moved), ["Fix the stale rows"], moved)
            XCTAssertTrue(moved.contains(" · started by another space's Lead, "), moved)
        }
    }

    /// Queued behind a pull request, the start hears the same; while it
    /// waits, no one hears of it.
    func testAWaitingStartHearsTheSameAndIsntListed() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let made = try harness.makeLead()
            let lead = Caller(workspace: made.workspace, agentUUID: made.agentUUID)
            _ = try start("Add a date filter", as: lead, in: harness)
            let filter = try task("Add a date filter", in: harness)
            _ = try start("Keep the rows fresh", as: filter, in: harness)
            shell.refreshGitContextNow(for: filter.workspace)
            harness.waitUntil("its branch") { filter.workspace.gitBranch != nil }
            filter.workspace.prInfo = PRInfo(
                number: 42, state: .open, isDraft: false, ciStatus: nil, checks: [], reviewDecision: nil,
                mergeable: nil, url: "https://github.com/o/r/pull/42", additions: nil, deletions: nil, changedFiles: nil
            )
            let queued = try start("Publish the filter", ["after": "Add a date filter"], as: lead, in: harness)
            XCTAssertTrue(queued.contains("to merge before it starts."), queued)
            XCTAssertEqual(listed(queued), ["Keep the rows fresh"], queued)
            let started = try start("Test the filter", as: filter, in: harness)
            XCTAssertFalse(started.contains(Self.heading), started)
        }
    }
}
