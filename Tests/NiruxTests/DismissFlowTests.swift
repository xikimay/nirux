import AppKit
import XCTest
@testable import Nirux

/// Dismiss on what a row says needs the user, in a real window: the row and
/// the count at the top stop saying it, nobody is answered nor told, and
/// only a new one asks again.
@MainActor
final class DismissFlowTests: XCTestCase {
    private func info(of workspace: WorkspaceState, in harness: UIFlowHarness) throws -> WorkspaceInfo {
        harness.shell.updateSidebar()
        return try XCTUnwrap(harness.shell.sidebar.lastInfos.first { $0.id == workspace.id })
    }

    private func menu(of workspace: WorkspaceState, in harness: UIFlowHarness) throws -> NSMenu {
        let index = try XCTUnwrap(harness.shell.workspaces.firstIndex { $0 === workspace })
        return harness.shell.sidebar.workspaceActionMenu(workspaceIndex: index, columnIndex: nil)
    }

    private func pressDismiss(under question: MissionEvent, in harness: UIFlowHarness, line: UInt = #line) {
        let sidebar = harness.shell.sidebar
        harness.waitUntil("Dismiss on its row, pressed", line: line) {
            harness.shell.updateSidebar()
            return sidebar.hitAreas.contains {
                guard case .missionAnswer(_, _, question.id, .dismiss) = $0.region else { return false }
                return sidebar.pressApprovalButton($0.region)
            }
        }
    }

    func testAQuestionPutAsideWaitsForItsAnswerAcrossARelaunch() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell, store = MissionStore.shared
            let lead = try harness.makeLead()
            let (task, mission) = try harness.addTask("Export CSV", of: lead)
            shell.focusWorkspace(id: lead.workspace.id)
            if !shell.isSidebarExpanded { harness.runPaletteCommand("Show/Hide Sidebar") }
            harness.waitUntil("the sidebar to expand") { shell.sidebar.isExpanded }
            @MainActor func handOver() throws -> (text: String, isError: Bool) {
                try harness.callLeadTool(LeadTools.askUser, ["task": "Export CSV", "why": "Only the user knows."], lead: lead)
            }
            @MainActor func waitingQuestion() throws -> String? {
                let row = try info(of: task, in: harness)
                let asked = shell.requestsState.requests.filter { $0.taskID == task.id }
                XCTAssertEqual(asked.count, row.rowSummary.mark == .needsYou ? 1 : 0, "the count says what the row does")
                return row.columns.first?.missionQuestion.flatMap { $0.handOff == nil ? nil : $0.text }
            }
            @MainActor func saved(_ question: MissionEvent) -> MissionEvent? {
                store.missions.flatMap(\.events).first { $0.id == question.id }
            }

            let first = try ask("Keep the old date= parameter?", from: mission, kind: .decision, recommending: "Yes")
            XCTAssertFalse(try handOver().isError)
            XCTAssertEqual(try waitingQuestion(), first.message)
            let column = try XCTUnwrap(task.columns.first)
            XCTAssertTrue(task.endsTurnQuietly(column))
            pressDismiss(under: first, in: harness)
            XCTAssertNil(try waitingQuestion())
            XCTAssertFalse(task.endsTurnQuietly(column), "what it says next is news")
            XCTAssertNil(task.notification)
            XCTAssertNil(store.response(to: first.id))
            XCTAssertNil(saved(first)?.parentConsumedAt)
            XCTAssertTrue(shell.pendingLeadNotices.isEmpty, "the Lead isn't told an answer that wasn't given")
            let listed = try harness.callLeadTool(LeadTools.listTasks, lead: lead).text
            XCTAssertTrue(listed.contains("asks the user (you handed it over; the user put it aside, unanswered)"), listed)
            let again = try handOver()
            XCTAssertTrue(again.isError)
            XCTAssertTrue(again.text.contains("already put “Export CSV”’s question aside"), again.text)

            XCTAssertEqual(try info(of: task, in: harness).columns.first?.missionQuestion?.hasMovedOn, false)
            try column.takeTurn([.stop])
            XCTAssertEqual(try info(of: task, in: harness).columns.first?.missionQuestion?.hasMovedOn, true)

            XCTAssertTrue(store.load(), "a relaunch reads the ledger again")
            XCTAssertNil(try waitingQuestion())

            let second = try ask("Comma or semicolon?", from: mission)
            XCTAssertFalse(try handOver().isError)
            XCTAssertEqual(try waitingQuestion(), second.message, "a new question asks")
            XCTAssertNotNil(try menu(of: task, in: harness).item(withTitle: SidebarView.dismissQuestionTitle))
            let request = try XCTUnwrap(shell.requestsState.requests.first { $0.taskID == task.id })
            shell.answerRequest(request, .mission(.dismiss), button: NSView())
            XCTAssertNil(try waitingQuestion())
            XCTAssertNil(try menu(of: task, in: harness).item(withTitle: SidebarView.dismissQuestionTitle))

            shell.focusWorkspace(id: task.id)
            try harness.withApp {
                let reply = try openReply(to: task, in: harness)
                _ = try ask("Which encoding?", from: mission)
                shell.updateSidebar()
                XCTAssertTrue(reply.popover.isShown, "a newer question doesn't close what the user writes")
                harness.press("y", keyCode: 0x10, [])
                harness.press("\r", keyCode: 0x24, [.command])
                XCTAssertEqual(store.response(to: first.id)?.message, "y", "answered from the open row")
                harness.waitUntil("the popover to close") { !reply.popover.isShown }
            }

            shell.focusWorkspace(id: lead.workspace.id)
            let third = try XCTUnwrap(store.missions.flatMap(\.events).first { $0.message == "Which encoding?" })
            XCTAssertFalse(try handOver().isError)
            XCTAssertEqual(try waitingQuestion(), third.message)
            shell.handleWorkspaceSidebarAction(.markInactive, workspaceIndex: try XCTUnwrap(shell.workspaces.firstIndex { $0 === task }))
            XCTAssertTrue(task.isInactive)
            XCTAssertNotNil(saved(third)?.dismissedAt, "an archived task asks nothing")
            XCTAssertNil(store.response(to: third.id))
            XCTAssertEqual(try info(of: task, in: harness).columns.first?.missionQuestion?.isAnswered, true, "the first one's answer is on its way")
        }
    }

    /// Put aside, a stop still holds the next rounds; the pull request's next stop asks.
    func testAStoppedFollowUpIsPutAsideUntilItStopsAgain() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let lead = try harness.makeLead()
            let started = try harness.callLeadTool(LeadTools.startTask, ["description": "Check export"], lead: lead)
            XCTAssertFalse(started.isError, started.text)
            let task = try XCTUnwrap(shell.workspaces.first { $0.title == "Check export" })
            var pullRequest = PRInfo(
                number: 9, state: .open, isDraft: false, ciStatus: "FAILURE", checks: [], reviewDecision: nil, mergeable: nil,
                url: "https://github.com/acme/repo/pull/9", additions: nil, deletions: nil, changedFiles: nil
            )
            pullRequest.headRefOid = "abc"
            task.prInfo = pullRequest
            let now = Date().timeIntervalSince1970
            for time in [now, now + 1] {
                let stop = PRFollowUp.Stop(kind: .ci, cause: .rounds, head: "abc", at: time)
                shell.prFollowUpCenter.file.update { $0.pullRequests[pullRequest.url] = PRFollowUp.Entry(stop: stop) }
                XCTAssertEqual(try info(of: task, in: harness).rowSummary.mark, .needsYou)
                harness.perform([SidebarView.dismissFollowUpTitle], in: try menu(of: task, in: harness))
                let row = try info(of: task, in: harness)
                XCTAssertNil(row.followUp)
                XCTAssertNotEqual(row.rowSummary.mark, .needsYou)
                let kept = shell.prFollowUpCenter.file.value.pullRequests[pullRequest.url]?.stop
                XCTAssertEqual(kept?.at, time)
                XCTAssertNotNil(kept?.seenAt)
            }
        }
    }
}
