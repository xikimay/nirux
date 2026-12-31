import XCTest
@testable import Nirux

@MainActor
final class SidebarFinishedTests: XCTestCase {
    private func task(
        _ id: String, index: Int, finish: DailyPass.Finish? = nil, parent: String? = nil, isActive: Bool = false,
        columns: [ColumnInfo] = [], notification: AttentionSignal? = nil
    ) -> WorkspaceInfo {
        var info = WorkspaceInfo(
            id: id, index: index, title: id, profileID: WorkspaceProfile.defaultID, isInactive: false, columnCount: columns.count,
            focusedColumn: 0, gitBranch: nil, notification: notification, isActive: isActive, columns: columns, prInfo: nil, diffStats: nil,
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

    private func column(
        _ status: AgentStatus, process: String? = "claude", agent: String? = "Claude", asks: Bool = false, unsaved: Bool = false,
        reason: AgentAttentionReason? = nil
    ) -> ColumnInfo {
        var column = ColumnInfo(
            index: 0, processName: process, abbreviatedCwd: "~/app", isFocused: false, isWebView: false, webTitle: nil,
            terminalTitle: nil, agentStatus: status, isEditor: unsaved, editorFileName: nil, attentionReason: asks ? .question("Which date?") : reason
        )
        column.agentLabel = agent
        column.editorIsDirty = unsaved
        return column
    }

    /// A finished task that asks the user, works, runs a program or is marked unread stays in Tasks. One that holds
    /// work folds, its row saying what it holds, and the Finished row how many do.
    func testWhatKeepsAFinishedTaskOutOrIsSaidOnItsRow() throws {
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 260, height: 1_400))
        sidebar.isExpanded = true
        let merged = DailyPass.Finish.merged(pullRequest: 1)
        var commits = task("commits", index: 4, finish: merged)
        (commits.unpushedCommits, commits.hasUncommittedChanges) = (15, true)
        let unsaved = task("unsaved", index: 5, finish: merged, columns: [column(.idle, process: nil, agent: nil, unsaved: true)])
        sidebar.update(profiles: [], workspaces: [
            task("asks", index: 0, finish: merged, columns: [column(.needsAttention, asks: true)]),
            task("works", index: 1, finish: merged, columns: [column(.working)]),
            task("serves", index: 2, finish: merged, columns: [column(.idle, process: "npm", agent: nil)]),
            task("unread", index: 3, finish: merged, notification: .finished),
            commits, unsaved, task("done", index: 6, finish: merged, columns: [column(.idle)])
        ])
        XCTAssertEqual(cardIndices(sidebar), [0, 1, 2, 3])
        XCTAssertEqual(finishedRow(sidebar)?.accessibilityLabel(), "Finished · 3 · 2 with work left")
        XCTAssertEqual(commits.rowSummary.status.text, "15 commits not pushed · changes not committed")
        XCTAssertEqual(unsaved.rowSummary.status.text, "unsaved edits")
        XCTAssertNil(task("done", index: 6, finish: merged).workLeft)
        // A turn just ended says so first.
        var turnEnded = task("turn", index: 7, finish: merged, columns: [column(.needsAttention, reason: .turnFinished)])
        turnEnded.unpushedCommits = 1
        XCTAssertEqual(turnEnded.rowSummary.status.text, "Done")
    }

    func testClosePreviewChecksOnlyTheTasksThatLoseNothing() throws {
        var held = task("held", index: 0, finish: .merged(pullRequest: 4))
        held.unpushedCommits = 2
        let entries = try [
            XCTUnwrap(FinishedClosePreview.Entry(held)),
            XCTUnwrap(FinishedClosePreview.Entry(task("sent", index: 1, finish: .resultSent(at: 0)),
                agents: [WorkspaceClosePolicy.LiveAgent(agent: .claude, status: .idle)])),
            XCTUnwrap(FinishedClosePreview.Entry(task("blocked", index: 2, finish: .closedUnmerged(pullRequest: 5)),
                warnings: ["on screen"])),
            XCTUnwrap(FinishedClosePreview.Entry(task("online", index: 3, finish: .resultSent(at: 0)), warnings: ["Nirux Cloud holds it"], isLocked: true))
        ]
        XCTAssertEqual(entries.map(\.detail), [
            "Merged #4 · 2 commits not pushed", "Result sent · ends Claude (idle)", "Closed unmerged #5 · on screen",
            "Result sent · Nirux Cloud holds it"
        ])
        var counts: [Int] = []
        let preview = FinishedClosePreview(entries: entries) { counts.append($0) }
        XCTAssertEqual(preview.checkedIDs, ["sent"])
        XCTAssertEqual(preview.view.subviews.compactMap { ($0 as? NSTextField)?.stringValue }, [
            "Result sent", "Pull request merged", "Pull request closed without merging"
        ])
        let isEnabled = { (id: String) in
            (preview.view.subviews.flatMap(\.subviews).first { $0.identifier?.rawValue == "nirux.finishedClose." + id } as? NSButton)?.isEnabled
        }
        XCTAssertEqual(["blocked", "online"].map(isEnabled), [true, false])
        let heldBox = try XCTUnwrap(preview.view.subviews.lazy.flatMap(\.subviews).first { $0.identifier?.rawValue == "nirux.finishedClose.held" } as? NSButton)
        heldBox.performClick(nil)
        XCTAssertEqual(counts, [2])
        XCTAssertEqual(preview.checkedIDs, ["sent", "held"])

        // A long list scrolls, its rows inside it.
        let many = (0..<14).compactMap { FinishedClosePreview.Entry(task("task \($0)", index: $0, finish: .merged(pullRequest: $0))) }
        let scroll = try XCTUnwrap(FinishedClosePreview(entries: many).view as? NSScrollView)
        let list = try XCTUnwrap(scroll.documentView)
        list.layoutSubtreeIfNeeded()
        XCTAssertTrue(list.subviews.allSatisfy { $0.frame.maxX <= list.bounds.maxX }, "\(list.subviews.map(\.frame.maxX)) in \(list.bounds.maxX)")

        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 260, height: 800))
        sidebar.isExpanded = true
        var presses = 0
        sidebar.onCloseFinished = { presses += 1 }
        sidebar.update(profiles: [], workspaces: [task("open", index: 0), held])
        let row = try XCTUnwrap(finishedRow(sidebar))
        let words = try XCTUnwrap(sidebar.finishedCloseButton)
        let closes = { (point: NSPoint) in
            sidebar.hitAreas.first { $0.frame.contains(point) }.map { if case .finishedClose = $0.region { true } else { false } }
        }
        XCTAssertEqual(closes(NSPoint(x: words.frame.midX, y: words.frame.midY)), true)
        XCTAssertEqual(closes(NSPoint(x: row.frame.minX + 30, y: row.frame.midY)), false)
        XCTAssertEqual(row.accessibilityCustomActions()?.first?.handler?(), true)
        XCTAssertEqual(presses, 1)
        XCTAssertFalse(words.refusesFirstResponder)
        words.performClick(nil)
        XCTAssertEqual(presses, 2)
    }

    /// Commits not pushed: none said without a remote, nor once the branch's upstream is gone.
    func testCommitsNotPushedNeedARemoteAndTheirUpstream() throws {
        let repo = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: repo) }
        func commit(_ message: String) throws {
            _ = try UIFlowHarness.git(
                ["-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-q", "--allow-empty", "-m", message], at: repo
            )
        }
        _ = try UIFlowHarness.git(["init", "-q", "-b", "main"], at: repo)
        try commit("first")
        XCTAssertNil(GitDetect.unpushedCommits(at: repo), "no remote")
        _ = try UIFlowHarness.git(["update-ref", "refs/remotes/origin/main", "HEAD"], at: repo)
        try commit("second")
        try commit("third")
        XCTAssertEqual(GitDetect.unpushedCommits(at: repo)?.count, 2)
        for setting in [
            ["remote.origin.url", "/nonexistent"], ["remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*"],
            ["branch.main.remote", "origin"], ["branch.main.merge", "refs/heads/gone"]
        ] { _ = try UIFlowHarness.git(["config"] + setting, at: repo) }
        XCTAssertNil(GitDetect.unpushedCommits(at: repo), "its upstream is gone")
    }

    /// A session planned under a finished task keeps it in Tasks; without it, the task folds, and its row no longer
    /// drags in the plan.
    func testASessionPlannedUnderAFinishedTaskKeepsItInTasks() throws {
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 260, height: 1_400))
        sidebar.isExpanded = true
        var plan = Plan()
        try plan.add(Plan.Line(id: "s", kind: .session, title: "Merged", by: .lead, at: 1, workspaceID: "merged"), to: .top)
        let bare = plan
        try plan.add(Plan.Line(id: "t", kind: .session, title: "Tell the printer", by: .lead, at: 1), to: .under("s"))
        sidebar.plan = plan
        let tasks = [task("working", index: 0), task("merged", index: 1, finish: .merged(pullRequest: 1))]
        sidebar.update(profiles: [], workspaces: tasks)
        XCTAssertEqual(cardIndices(sidebar), [0, 1])
        XCTAssertNil(finishedRow(sidebar))

        sidebar.plan = bare
        sidebar.update(profiles: [], workspaces: tasks)
        XCTAssertEqual(cardIndices(sidebar), [0])
        XCTAssertTrue(try XCTUnwrap(finishedRow(sidebar)).accessibilityPerformPress())
        XCTAssertEqual(cardIndices(sidebar), [0, 1])
        XCTAssertNil(sidebar.planDragItem(at: .workspace(1)))
        XCTAssertNotNil(sidebar.planDragItem(at: .workspace(0)))
    }
}
