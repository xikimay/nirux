import XCTest
@testable import Nirux

@MainActor
final class SidebarFinishedTests: XCTestCase {
    private func task(
        _ id: String, index: Int, finish: DailyPass.Finish? = nil, parent: String? = nil, isActive: Bool = false
    ) -> WorkspaceInfo {
        var info = WorkspaceInfo(
            id: id, index: index, title: id, profileID: WorkspaceProfile.defaultID, isInactive: false, columnCount: 0,
            focusedColumn: 0, gitBranch: nil, notification: nil, isActive: isActive, columns: [], prInfo: nil, diffStats: nil,
            purpose: nil, nextStep: nil, blocker: nil, phase: .active, lastSummary: nil, lastActivityAt: nil
        )
        info.parentTitle = parent
        info.finish = finish
        return info
    }

    private func cardIndices(_ sidebar: SidebarView) -> [Int] {
        sidebar.hitAreas.compactMap {
            if case .workspace(let index) = $0.region { return index }
            return nil
        }
    }

    private func finishedRow(_ sidebar: SidebarView) -> SidebarSectionToggleView? {
        sidebar.contentDocumentView.subviews.lazy.compactMap { $0 as? SidebarSectionToggleView }
            .first { $0.accessibilityLabel()?.hasPrefix(SidebarView.finishedTitle) == true }
    }

    private func profile(_ id: String, isActive: Bool) -> ProfileInfo {
        ProfileInfo(id: id, name: id, colorHex: "#7AA2F7", isActive: isActive, workspaceCount: 7, taskCount: 7, attention: nil)
    }

    /// A task whose work is over goes under Finished, folded, at the end of Tasks, with its sub-tasks: only when they
    /// are all over, and never the task on screen. Another space folds it again.
    func testFinishedTasksFoldAtTheEndOfTasks() throws {
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 260, height: 1_400))
        sidebar.isExpanded = true
        let merged = DailyPass.Finish.merged(pullRequest: 1)
        let tasks = [
            task("merged", index: 0, finish: merged),
            task("working", index: 1),
            task("parent", index: 2, finish: merged),
            task("open sub-task", index: 3, parent: "parent"),
            task("closed", index: 4, finish: .closedUnmerged(pullRequest: 2)),
            task("its sub-task", index: 5, finish: .resultSent(at: 0), parent: "closed"),
            task("on screen", index: 6, finish: merged, isActive: true)
        ]
        let spaces = [profile("a", isActive: true), profile("b", isActive: false)]
        sidebar.update(profiles: spaces, workspaces: tasks)
        XCTAssertEqual(cardIndices(sidebar), [1, 2, 3, 6])
        let row = try XCTUnwrap(finishedRow(sidebar))
        XCTAssertEqual(row.accessibilityLabel(), "Finished · 3")
        XCTAssertEqual(row.isAccessibilityExpanded(), false)

        // Unfolded, it lists the task on screen too.
        XCTAssertTrue(row.accessibilityPerformPress())
        XCTAssertEqual(cardIndices(sidebar), [1, 2, 3, 0, 4, 5, 6])
        XCTAssertEqual(finishedRow(sidebar)?.isAccessibilityExpanded(), true)
        // The task chosen in it keeps its place.
        let chosen = Array(tasks[0...3]) + [task("closed", index: 4, finish: .closedUnmerged(pullRequest: 2), isActive: true)]
            + [tasks[5], task("on screen", index: 6, finish: merged)]
        sidebar.update(profiles: spaces, workspaces: chosen)
        XCTAssertEqual(cardIndices(sidebar), [1, 2, 3, 0, 4, 5, 6])

        let other = [profile("a", isActive: false), profile("b", isActive: true)]
        sidebar.update(profiles: other, workspaces: tasks)
        XCTAssertEqual(cardIndices(sidebar), [1, 2, 3, 6])

        // Nothing over: no Finished row, and the next one to finish comes folded.
        try XCTUnwrap(finishedRow(sidebar)).accessibilityPerformPress()
        let working = task("working", index: 0)
        sidebar.update(profiles: other, workspaces: [working, task("on screen", index: 1, isActive: true)])
        XCTAssertEqual(cardIndices(sidebar), [0, 1])
        XCTAssertNil(finishedRow(sidebar))
        sidebar.update(profiles: other, workspaces: [working, task("merged", index: 1, finish: merged)])
        XCTAssertEqual(cardIndices(sidebar), [0])
    }
}
