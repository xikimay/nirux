import AppKit
import XCTest
@testable import Nirux

@MainActor
final class SessionPullRequestsTests: XCTestCase {
    private typealias Pulls = SessionPullRequests
    private let date = Date(timeIntervalSince1970: 10_000)
    private let sha = String(repeating: "a", count: 40)

    private func info(_ number: Int, _ repository: String = "acme/mac", ci: String = "SUCCESS") -> PRInfo {
        PRInfo(number: number, state: .open, isDraft: false, ciStatus: ci, checks: [], reviewDecision: nil,
               mergeable: nil, url: "https://github.com/\(repository)/pull/\(number)", additions: nil, deletions: nil,
               changedFiles: nil, headRefOid: sha)
    }

    private func task(_ id: String, with pull: PRInfo, tests: ProductEvidence.Tests = [.init("Tests", .failed)]) throws -> Pulls.Task {
        var register = ProductRegister()
        let task = UUID()
        try register.add(.init(title: "Offline search"), id: task, at: date)
        try register.record(.session(id: id, title: "Search"), on: task, at: date)
        try register.record(.session(id: "other", title: "Sync"), on: task, at: date)
        try register.settle(task, [.init(number: pull.number, url: pull.url, state: .open, head: pull.headRefOid, tests: tests)], at: date)
        return Pulls.Task(try XCTUnwrap(register.item(task)))
    }

    private func list(_ count: Int) throws -> Pulls {
        let current = info(1224)
        let history = (0..<max(0, count - 2)).map { offset in
            AgentSessionRecord.PullRequest(number: 1200 + offset, url: info(1200 + offset).url, state: "MERGED")
        }
        let key = try XCTUnwrap(Pulls.Key(current.url))
        let live = Pulls.Reading(key: key, status: .passed, date: date, head: sha, branch: "feat/search", source: "GitHub")
        return Pulls(session: "here", tasks: count >= 2 ? [try task("here", with: info(1225, "acme/ios"))] : [],
                     history: ["here": history], saved: [], live: count > 0 ? ["here": live] : [:])
    }

    func testCountsDistinctPullsAndKeepsTaskFailureInThePanel() throws {
        for count in [0, 1, 3, 8] {
            let pulls = try list(count)
            XCTAssertEqual(pulls.count, count)
            guard count > 1 else { XCTAssertNil(pulls.summary(at: date)); continue }
            let summary = try XCTUnwrap(pulls.summary(at: date))
            XCTAssertEqual(summary, .init(count: count, references: ["P-1"], taskIssues: [
                .init(reference: "P-1", status: .failed, cached: false)
            ], currentIssue: nil, otherIssue: nil))
            XCTAssertEqual(pulls.groups.map(\.title), ["P-1 · Offline search", "This session"])
            XCTAssertEqual(pulls.observed.count, count - 1)
            XCTAssertFalse(pulls.observed.contains(pulls.groups[0].pulls[0].key))
            XCTAssertEqual(pulls.current?.number, 1224)
            XCTAssertEqual(pulls.summary(at: date.addingTimeInterval(600))?.taskIssues.first?.cached, true)
        }
    }

    func testRepositoryIdentityScopeAndNewHeadReplaceOldCI() throws {
        let local = info(7, "one/mac")
        let foreign = info(7, "two/mac")
        let product = try task("here", with: foreign)
        let history = ["here": [NiruxShellView.sessionPullRequest(local), NiruxShellView.sessionPullRequest(info(7, "One/Mac"))],
                       "unrelated": [NiruxShellView.sessionPullRequest(info(8))]]
        let alone = Pulls(session: "here", tasks: [try task("elsewhere", with: foreign)], history: history, saved: [], live: [:])
        XCTAssertEqual(alone.count, 1)
        XCTAssertEqual(alone.summary(at: date)?.references, [])
        let combined = Pulls(session: "here", tasks: [product], history: history, saved: [], live: [:])
        XCTAssertEqual(combined.count, 2)
        XCTAssertEqual(combined.groups.first?.pulls.first?.key.repositoryName, "two/mac")
        let key = try XCTUnwrap(Pulls.Key(foreign.url))
        let new = Pulls.Reading(key: key, status: .pending, date: date.addingTimeInterval(10),
                                head: String(repeating: "b", count: 40), source: "GitHub")
        let refreshed = Pulls(session: "here", tasks: [product], history: history, saved: [], live: ["other": new])
        XCTAssertEqual(refreshed.count, 2)
        XCTAssertEqual(refreshed.groups.first?.pulls.first?.status, .pending)
        XCTAssertFalse(refreshed.observed.contains(key))
    }

    private func rollup(_ conclusions: [String], number: Int = 7, head: String? = nil) throws -> PRInfo {
        let jobs = conclusions.enumerated().map { index, conclusion in
            ["__typename": "CheckRun", "workflowName": "Tests", "name": index == 0 ? "test (selected)" : "riders",
             "status": "COMPLETED", "conclusion": conclusion]
        }
        return try XCTUnwrap(PRDetect.pullRequestInfo(from: [
            "number": number, "url": info(number).url, "state": "OPEN", "headRefOid": head ?? sha, "statusCheckRollup": jobs
        ]))
    }

    func testGitHubAndProductDistinguishCancelledAndUninformativeChecks() throws {
        for (conclusions, aggregate, label) in [
            (["SKIPPED"], "SUCCESS", "Open"),
            (["NEUTRAL"], "SUCCESS", "Open"),
            (["SKIPPED", "NEUTRAL"], "SUCCESS", "Open"),
            (["CANCELLED"], "FAILURE", "CI cancelled"),
            (["CANCELLED", "SKIPPED"], "FAILURE", "CI cancelled"),
            (["CANCELLED", "FAILURE"], "FAILURE", "CI failed"),
            (["SUCCESS", "SKIPPED"], "SUCCESS", "CI passed")
        ] {
            let pull = try rollup(conclusions)
            XCTAssertEqual(pull.ciStatus, aggregate)
            XCTAssertEqual(Pulls.Status.status(pull).label, label, conclusions.description)
            let runs = conclusions.enumerated().map { index, conclusion in
                MergeQueue.CommitChecks.CheckRun(id: index + 1, name: index == 0 ? "test (selected)" : "riders", workflow: "Tests",
                                                 workflowID: 1, app: "github-actions", workflowRunID: 101, status: "COMPLETED",
                                                 conclusion: conclusion)
            }
            let product = try task("here", with: pull, tests: ProductEvidence.tests(.init(runs: runs)))
            XCTAssertEqual(product.pulls.first?.status.label, label, conclusions.description)
        }
    }

    func testFailureOutranksCancellationAfterRestore() throws {
        let saved = try [rollup(["CANCELLED"], number: 1), rollup(["FAILURE"], number: 2)].compactMap {
            Pulls.Observation($0, space: "one", branch: "feat/search", date: date, linked: false)
        }
        let restored = try JSONDecoder().decode([Pulls.Observation].self, from: JSONEncoder().encode(saved))
        let list = Pulls(session: "here", tasks: [], history: [:], saved: restored, live: [:])
        XCTAssertEqual(list.groups.first?.pulls.map(\.status), [.failed, .cancelled])
        XCTAssertEqual(list.summary(at: date)?.otherIssue?.status, .failed)
    }

    func testSkippedAndNeutralChecksCannotReplaceAFailureOrCarryItToANewHead() throws {
        let failed = try rollup(["FAILURE"])
        let product = try task("here", with: failed)
        for head in [sha, String(repeating: "b", count: 40)] {
            let workspace = WorkspaceState(cwd: "/tmp/fake", createDefaultColumn: false)
            let context = GitContext(branch: "feat/search", identity: .init(repositoryRoot: workspace.cwd, head: head))
            workspace.updateGitContext(context)
            workspace.applyPullRequestInfo(failed, for: context, readStartedAt: date.timeIntervalSince1970)
            let later = date.addingTimeInterval(600)
            workspace.applyPullRequestInfo(try rollup(["SKIPPED", "NEUTRAL"], head: head), for: context, readStartedAt: later.timeIntervalSince1970)
            let live = try XCTUnwrap(workspace.currentPull)
            let expected: Pulls.Status = head == sha ? .failed : .open
            let combined = Pulls(session: "here", tasks: [product], history: [:], saved: [], live: ["here": live])
            XCTAssertEqual(combined.groups.first?.pulls.first?.status, expected)
            let restored = Pulls(session: "here", tasks: [], history: [:], saved: workspace.sessionPulls, live: [:])
            XCTAssertEqual(restored.groups.first?.pulls.first?.status, expected)
            XCTAssertEqual(restored.summary(at: later)?.otherIssue?.cached == true, head == sha)
        }
    }

    func testProductKeepsTheFailedRevisionDateUntilAnotherVerdictOrHead() throws {
        let id = UUID()
        var register = ProductRegister()
        try register.add(.init(title: "Search"), id: id, at: date)
        try register.record(.session(id: "here", title: "Search"), on: id, at: date)
        let next = String(repeating: "b", count: 40)
        let readings: [(String, ProductTask.TestRun.Result, Pulls.Status, Int)] = [
            (sha, .failed, .failed, 0), (sha, .neutral, .failed, 0), (sha, .skipped, .failed, 0),
            (sha, .passed, .passed, 3), (sha, .failed, .failed, 4), (next, .skipped, .open, 5)
        ]
        for (index, reading) in readings.enumerated() {
            let (head, result, status, at) = reading
            try register.settle(id, [.init(number: 7, url: info(7).url, state: .open, head: head, tests: [.init("Tests", result)])],
                                at: date.addingTimeInterval(Double(index)))
            let pull = try XCTUnwrap(Pulls.Task(try XCTUnwrap(register.item(id))).pulls.first)
            XCTAssertEqual(pull.status, status)
            XCTAssertEqual(pull.date, date.addingTimeInterval(Double(at)))
        }
    }

    func testOnlyChecksOfTheSameRevisionFillInAMissingRollup() throws {
        let pull = info(7)
        let product = try task("here", with: pull)
        let key = try XCTUnwrap(Pulls.Key(pull.url))
        for head in [sha, String(repeating: "b", count: 40)] {
            let recent = Pulls.Reading(key: key, status: .open, date: date.addingTimeInterval(600), head: head, source: "GitHub")
            let pulls = Pulls(session: "here", tasks: [product], history: [:], saved: [], live: ["here": recent])
            let reading = try XCTUnwrap(pulls.groups.first?.pulls.first)
            XCTAssertEqual(reading.status, head == sha ? .failed : .open)
            XCTAssertEqual(reading.isCached(at: date.addingTimeInterval(600)), head == sha)
        }
    }

    func testAReadInFlightAndThePreviousSpaceCannotPopulateTheNewSpace() throws {
        let workspace = WorkspaceState(cwd: "/tmp/fake", profileID: "one", createDefaultColumn: false)
        let context = GitContext(branch: "feat/search", identity: .init(repositoryRoot: workspace.cwd, head: sha))
        workspace.updateGitContext(context)
        workspace.applyPullRequestInfo(info(1), for: context)
        let request = try XCTUnwrap(workspace.beginPullRequestObservation(for: context))
        workspace.profileID = "two"
        XCTAssertFalse(workspace.applyPullRequestInfo(info(2), for: context, observation: request))
        XCTAssertNil(workspace.currentPull)
        XCTAssertEqual(workspace.sessionPulls.map(\.space), ["one"])
    }

    func testSidebarFollowsProductLinksAndTheirRemovalWithoutChangingTheCurrentPull() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let workspace = try XCTUnwrap(shell.activeWorkspace)
            let space = workspace.profileID
            let current = info(1224)
            workspace.prInfo = current
            var register = ProductRegister()
            let task = UUID()
            try register.add(.init(title: "Offline search"), id: task, at: date)
            try register.record(.session(id: workspace.id, title: workspace.title), on: task, at: date)
            try register.settle(task, [.init(number: 1225, url: info(1225, "acme/ios").url, state: .open,
                                             head: sha, tests: [.init("Tests", .failed)])], at: date)
            shell.indexPullRequests(register, in: "other")
            shell.updateSidebar(at: date)
            XCTAssertNil(shell.sidebar.lastInfos.first { $0.id == workspace.id }?.pullSummary)
            shell.indexPullRequests(register, in: space)
            shell.updateSidebar(at: date)
            let row = try XCTUnwrap(shell.sidebar.lastInfos.first { $0.id == workspace.id })
            XCTAssertEqual(row.pullSummary?.references, ["P-1"])
            XCTAssertEqual(row.pullSummary?.count, 2)
            XCTAssertEqual(row.prInfo, current)
            shell.indexPullRequests(ProductRegister(), in: space)
            shell.updateSidebar(at: date)
            XCTAssertNil(shell.sidebar.lastInfos.first { $0.id == workspace.id }?.pullSummary)
        }
    }

    func testProductWarningOutlivesTheLastSessionAndOpensOnlyItsTask() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let workspace = try XCTUnwrap(shell.activeWorkspace)
            var register = ProductRegister()
            for n in 1...2 {
                let task = UUID()
                try register.add(.init(title: "Item \(n)"), id: task, at: self.date)
                try register.record(.session(id: "closed", title: "Closed session"), on: task, at: self.date)
                try register.settle(task, [.init(number: n, url: self.info(n).url, state: .open, head: self.sha,
                                                 tests: [.init("Tests", .failed)])], at: self.date)
            }
            shell.indexPullRequests(register, in: workspace.profileID)
            shell.updateSidebar(at: self.date)
            XCTAssertEqual(Set(shell.sidebar.productWarnings.map(\.reference)), ["P-1", "P-2"])
            shell.sidebar.onOpenProductPulls?("P-2")
            let panel = try XCTUnwrap(harness.window.childWindows?.compactMap { $0 as? SessionPullRequestsPanel }.first)
            defer { panel.close() }
            XCTAssertEqual(panel.title, "P-2 · Item 2")
            XCTAssertEqual(panel.table.numberOfRows, 2, "one group with one PR")
            XCTAssertTrue(panel.address.isHidden)
            XCTAssertIdentical(shell.activeWorkspace, workspace)
        }
    }

    func testChangingBranchesRetainsTheLastObservationAcrossRestoreAndReadFailure() throws {
        let workspace = WorkspaceState(cwd: "/tmp/fake", profileID: "one", createDefaultColumn: false)
        for number in [1, 2] {
            let context = GitContext(branch: "feat/\(number)", identity: .init(repositoryRoot: workspace.cwd, head: sha))
            workspace.updateGitContext(context)
            workspace.applyPullRequestInfo(info(number, ci: number == 1 ? "FAILURE" : "SUCCESS"),
                                           for: context, readStartedAt: date.timeIntervalSince1970)
        }
        let current = try XCTUnwrap(workspace.gitContext)
        let observation = try XCTUnwrap(workspace.beginPullRequestObservation(for: current))
        workspace.finishPullRequestObservation(observation)
        XCTAssertTrue(try XCTUnwrap(workspace.currentPull).isCached(at: date))
        XCTAssertEqual(workspace.prInfo?.number, 2)
        let persisted = PersistedWorkspace(title: "Example", cwd: workspace.cwd, columns: [], focusedColumnIndex: 0,
                                            sessionPulls: workspace.sessionPulls)
        let restored = try JSONDecoder().decode(PersistedWorkspace.self, from: JSONEncoder().encode(persisted))
        let pulls = Pulls(session: workspace.id, tasks: [], history: [:], saved: try XCTUnwrap(restored.sessionPulls), live: [:])
        XCTAssertEqual(pulls.count, 2)
        XCTAssertEqual(pulls.groups.first?.pulls.first?.key.number, 1)
        XCTAssertNil(pulls.current)
        let context = GitContext(branch: "feat/2", identity: .init(repositoryRoot: workspace.cwd, head: String(repeating: "b", count: 40)))
        workspace.updateGitContext(context)
        workspace.applyPullRequestInfo(try rollup(["SUCCESS"], number: 2), for: context)
        XCTAssertEqual(workspace.currentPull?.status, .stale)
    }

    private func answer(_ info: PRInfo) -> GitHub.CLI.Runner {
        let data = Data("""
        {"number":\(info.number),"state":"OPEN","url":"\(info.url)","headRefOid":"\(info.headRefOid ?? "")","headRefName":"feat/search"}
        """.utf8)
        return { call in
            guard call.arguments.prefix(2) == ["pr", "view"], call.folder == nil else { return .failure(.ghMissing) }
            return .success(.init(status: 0, standardOutput: data, standardError: Data()))
        }
    }

    func testExplicitLinkRequiresTheSameRepositoryNumberAndRevision() throws {
        let pull = info(7)
        let key = try XCTUnwrap(Pulls.Key(pull.url))
        for bad in ["7", "#7", "Offline search", "http://github.com/o/r/pull/7", pull.url + "/files",
                    "https://user@github.com/o/r/pull/7", "https://github.com/o/../pull/7", pull.url + "?token=1"] {
            XCTAssertNil(Pulls.Key(bad))
        }
        var missing = pull
        missing.headRefOid = nil
        for wrong in [info(7, "other/mac"), info(8), missing] {
            XCTAssertNil(Pulls.verify(key, space: "one", date: date, read: answer(wrong)))
        }
        XCTAssertNil(Pulls.verify(key, space: "one", date: date, read: { _ in .failure(.ghMissing) }))
        let linked = try XCTUnwrap(Pulls.verify(key, space: "one", date: date, read: answer(pull)))
        XCTAssertTrue(linked.linked)
        let workspace = WorkspaceState(cwd: "/tmp/fake", profileID: "two", createDefaultColumn: false)
        workspace.remember(linked)
        XCTAssertTrue(workspace.sessionPulls.isEmpty)
    }

    func testLinkAndUnlinkDoNotChangeCheckoutOrTheGitActionTarget() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let workspace = try XCTUnwrap(shell.activeWorkspace)
            let current = workspace.prInfo
            let pull = info(42)
            shell.showSessionPullRequests(workspace, read: answer(pull))
            let panel = try XCTUnwrap(harness.window.childWindows?.compactMap { $0 as? SessionPullRequestsPanel }.first)
            defer { panel.close() }
            panel.address.stringValue = "#42"
            panel.linkAddress()
            XCTAssertTrue(panel.message.stringValue.contains("full GitHub"))
            XCTAssertTrue(workspace.sessionPulls.isEmpty)
            panel.address.stringValue = pull.url
            panel.linkAddress()
            harness.waitUntil("the verified link was saved") { workspace.sessionPulls.first?.url == pull.url }
            XCTAssertEqual(shell.persistedState().workspaces.first { $0.id == workspace.id }?.sessionPulls, workspace.sessionPulls)
            XCTAssertEqual(workspace.prInfo, current)
            XCTAssertIdentical(shell.activeWorkspace, workspace)
            let content = try XCTUnwrap(panel.contentView)
            let button = try XCTUnwrap(UIFlowHarness.descendant(of: content, as: NSButton.self) { $0.title == "Unlink" })
            XCTAssertFalse(button.isHidden)
            button.performClick(nil)
            XCTAssertTrue(workspace.sessionPulls.isEmpty)
        }
    }
}

extension SessionPullRequestsTests {
    private func cards(_ count: Int) throws -> [WorkspaceInfo] {
        let demo = try list(3).summary(at: date)
        let many = try list(8).summary(at: date)
        var column = ColumnInfo(index: 0, processName: "claude", abbreviatedCwd: nil, isFocused: false, isWebView: false,
                                webTitle: nil, terminalTitle: nil, agentStatus: .needsAttention, isEditor: false, editorFileName: nil,
                                attentionReason: .permission(tool: "Bash", summary: "swift test"))
        var request = AgentPermissionRequest(toolName: "Bash", summary: "swift test", key: "key", agentID: nil, sessionID: "s", requestedAt: 0)
        request.approval = PermissionApprovalTicket(requestID: "r", deadline: 100, text: "swift test")
        column.permissionApproval = SidebarPermissionApproval(request, now: 1)
        let titles = ["Offline search", "Index attachments", "Keyboard shortcuts", "Sync preferences", "Recent files"]
        return (0..<count).map { index in
            let columns = index == 1 ? [column] : []
            var card = WorkspaceInfo(id: "w\(index)", index: index, title: titles[safe: index] ?? "Task \(index)",
                                     profileID: WorkspaceProfile.defaultID, isInactive: false, columnCount: columns.count,
                                     focusedColumn: 0, gitBranch: "feat/search", notification: nil, isActive: index == 0,
                                     columns: columns, prInfo: index < 2 ? info(1224) : nil, diffStats: nil, purpose: nil,
                                     nextStep: nil, blocker: nil, phase: .active, lastSummary: nil, lastActivityAt: nil)
            card.pullSummary = index == 0 ? demo : index == 1 ? many : nil
            return card
        }
    }

    private func sidebar(_ cards: [WorkspaceInfo], width: CGFloat) -> (SidebarView, NSWindow) {
        _ = NSApplication.shared
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: width, height: 480))
        let window = NSWindow(contentRect: sidebar.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = sidebar
        sidebar.isExpanded = true
        sidebar.update(profiles: [], workspaces: cards)
        sidebar.layoutSubtreeIfNeeded()
        return (sidebar, window)
    }

    private func click(_ frame: NSRect, in sidebar: SidebarView) throws {
        let window = try XCTUnwrap(sidebar.window)
        let point = sidebar.contentDocumentView.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil)
        sidebar.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0
        )))
    }

    func testTheOpenRowLinksThePullRequestItsChecksAndTheList() throws {
        let card = try XCTUnwrap(cards(1).first)
        XCTAssertEqual(SidebarCardLayout(workspace: card, sidebarWidth: 240, now: date).sentence?.text.string, "Ready to merge · #1224")

        let (sidebar, window) = sidebar([card], width: 240)
        defer { window.close() }
        var urls: [String] = []
        var opened: [Int] = []
        sidebar.workspaceIndexForID = { $0 == card.id ? card.index : nil }
        sidebar.onWorkspaceURLClicked = { index, url in
            XCTAssertEqual(index, card.index)
            urls.append(url)
        }
        sidebar.onWorkspaceAction = { action, index in
            if case .sessionPullRequests = action { opened.append(index) }
        }
        sidebar.onWorkspaceClicked = { _ in XCTFail("Reading the list must preserve focus") }
        for area in sidebar.hitAreas {
            if case .link = area.region { try click(area.frame, in: sidebar) }
        }
        let url = try XCTUnwrap(card.prInfo?.url)
        XCTAssertEqual(urls, [url, url + "/checks"])
        XCTAssertEqual(opened, [card.index])
    }

    func testPartialVisibilityAndRequestsNeverMoveTheList() throws {
        let (sidebar, window) = sidebar(try cards(36), width: 240)
        defer { window.close() }
        let shortcuts = sidebar.shortcuts
        let scroll = sidebar.contentScrollView
        let clip = scroll.contentView
        let active = try XCTUnwrap(sidebar.builtRows().first(where: { $0.id == "w0" })?.frame)
        XCTAssertTrue(shortcuts.activeButton.isHidden)
        let order = sidebar.builtRows().map(\.id)
        clip.scroll(to: NSPoint(x: 0, y: active.maxY - clip.bounds.height - 1))
        scroll.reflectScrolledClipView(clip)
        XCTAssertFalse(shortcuts.activeButton.isHidden)
        let position = sidebar.contentDocumentView.convert(active, to: sidebar)
        let request = WaitingRequest(taskID: "w1", columnID: UUID(), taskTitle: "Index", icon: StateIcon(.needsYou(.command)),
                                     waited: nil, kind: .permission(try XCTUnwrap(RequestCardViewTests.approval("npm test"))))
        shortcuts.show([request])
        XCTAssertEqual(shortcuts.requestButton.accessibilityLabel(), "1 request")
        XCTAssertEqual(sidebar.contentDocumentView.convert(active, to: sidebar), position)
        shortcuts.requestButton.performClick(nil)
        XCTAssertFalse(shortcuts.list.isHidden)
        shortcuts.show([])
        XCTAssertTrue(shortcuts.list.isHidden)
        XCTAssertTrue(shortcuts.requestButton.isHidden)
        XCTAssertEqual(sidebar.contentDocumentView.convert(active, to: sidebar), position)
        XCTAssertTrue(window.makeFirstResponder(shortcuts.activeButton))
        shortcuts.activeButton.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49
        )))
        XCTAssertTrue(scroll.documentVisibleRect.contains(active))
        XCTAssertTrue(shortcuts.activeButton.isHidden)
        XCTAssertEqual(sidebar.builtRows().map(\.id), order)
    }

    func testProductKeepsOneWarningPerTaskAndOnlyTheOwnerRepeatsIt() throws {
        var register = ProductRegister()
        let pull = info(1224, ci: "FAILURE")
        let current = Pulls.Reading(key: try XCTUnwrap(Pulls.Key(pull.url)), status: .failed, date: date, head: sha, source: "GitHub")
        let profile = ProfileInfo(id: "p", name: "Space", colorHex: "#33aa33", isActive: true, workspaceCount: 2, taskCount: 2, attention: nil)
        let (sidebar, window) = sidebar([], width: 240)
        defer { window.close() }
        sidebar.onOpenProduct = { XCTFail("The warning opens the PR list") }
        var opened: [String] = []
        sidebar.onOpenProductPulls = { opened.append($0) }
        var tasks: [Pulls.Task] = []
        for n in 1...3 {
            let id = UUID()
            try register.add(.init(title: "Item \(n)"), id: id, at: date)
            for session in ["w0", "w1"] { try register.record(.session(id: session, title: session), on: id, at: date) }
            try register.settle(id, [.init(number: pull.number, url: pull.url, state: .open, head: sha, tests: [.init("Tests", .failed)])], at: date)
            tasks.append(Pulls.Task(try XCTUnwrap(register.item(id))))
            for owns in [true, false] {
                var rows = try cards(2)
                for i in rows.indices {
                    rows[i].pullSummary = Pulls(session: rows[i].id, tasks: tasks, history: [:], saved: [],
                                                live: owns ? ["w1": current] : [:]).summary(at: date)
                }
                let warnings = SidebarPullWarnings.rows(tasks, infos: rows, at: date)
                sidebar.productWarnings = warnings
                sidebar.update(profiles: [profile], workspaces: rows)
                XCTAssertEqual(warnings.count, n)
                let badge = try XCTUnwrap(sidebar.contentDocumentView.subviews.compactMap { $0 as? SidebarButton }.first)
                XCTAssertEqual(badge.title, n == 1 ? "P-1 · CI failed" : "\(n) pull requests")
                XCTAssertLessThan(badge.attributedTitle.size().width, badge.frame.width)
                let links = sidebar.contentDocumentView.subviews.compactMap { ($0 as? NSTextField)?.stringValue }.filter { $0.hasPrefix("P-") }
                XCTAssertEqual(links, [n == 1 ? "P-1 ›" : "P-1 +\(n - 1) ›"], "the open row's, which doesn't say it again")
                opened.removeAll()
                if n == 1 { badge.performClick(nil) }
                else {
                    let menu = sidebar.pullWarningMenu(warnings)
                    XCTAssertEqual(menu.items.count, n)
                    menu.performActionForItem(at: n - 1)
                }
                XCTAssertEqual(opened, ["P-\(n)"])
            }
        }
    }

    func testCompactAndDenseRowsKeepApprovalTargetsAndRouteOneClickByID() throws {
        for width: CGFloat in [240, 260, 360] {
            for count in [9, 36] {
                let (sidebar, window) = sidebar(try cards(count), width: width)
                defer { window.close() }
                let approvals = sidebar.hitAreas.filter { if case .permissionDecision = $0.region { return true }; return false }
                XCTAssertEqual(approvals.count, 2)
                let links = sidebar.hitAreas.filter { area in
                    guard case .link(let url, _) = area.region else { return false }
                    return url.hasPrefix(SidebarView.sessionPullsPrefix)
                }
                XCTAssertEqual(links.count, 1, "the open row's")
                let link = try XCTUnwrap(links.first)
                XCTAssertFalse(approvals.contains { $0.frame.intersects(link.frame) })
                guard case .link(_, let label) = link.region else { return XCTFail("No summary") }
                XCTAssertEqual(label.stringValue, "P-1 ›")
                let control = try XCTUnwrap(sidebar.contentDocumentView.subviews.first {
                    $0.accessibilityRole() == .link && $0.frame == link.frame
                })
                XCTAssertTrue(control.accessibilityLabel()?.contains("P-1, 3 PRs") == true)
                XCTAssertLessThanOrEqual(label.fittingSize.width, label.frame.width)
                var opened: [Int] = []
                sidebar.workspaceIndexForID = { $0 == "w0" ? 7 : nil }
                sidebar.onWorkspaceAction = { action, index in
                    if case .sessionPullRequests = action { opened.append(index) }
                }
                sidebar.onWorkspaceClicked = { _ in XCTFail("Reading the list must preserve focus") }
                try click(link.frame, in: sidebar)
                XCTAssertEqual(opened, [7])
                XCTAssertTrue(control.accessibilityPerformPress())
                XCTAssertTrue(window.makeFirstResponder(control))
                control.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                    context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49
                )))
                XCTAssertEqual(opened, [7, 7, 7])
            }
        }
    }

    func testSiblingsAndBoardNumbersDoNotNameAnotherBranchOnTheRow() throws {
        let product = try task("here", with: info(1225), tests: [.init("Tests", .pending)])
        let pulls = Pulls(session: "here", tasks: [product], history: ["other": [NiruxShellView.sessionPullRequest(info(99))]],
                          saved: [], live: [:])
        var card = try XCTUnwrap(cards(3).last)
        card.boardProgress = SidebarBoardProgress(station: .checks, number: 99)
        let before = SidebarCardLayout(workspace: card, sidebarWidth: 240, now: date)
        card.pullSummary = pulls.summary(at: date)
        let row = SidebarCardLayout(workspace: card, sidebarWidth: 240, now: date)
        XCTAssertNil(row.sentence)
        XCTAssertEqual(row.height, before.height)
        card.pullSummary = Pulls.Summary(
            count: 2, references: ["P-1"], taskIssues: [], currentIssue: nil, otherIssue: .init(reference: "#99", status: .failed, cached: false)
        )
        let rendered = SidebarWorkspaceCardRenderer(workspace: card, sidebarWidth: 240, yOffset: 500).render()
        let links = rendered.hitAreas.compactMap { if case .link(let url, let label) = $0.region { (url, label.stringValue) } else { nil } }
        XCTAssertEqual(links.map(\.0), [SidebarView.sessionPullsPrefix + card.id], "the trouble no Product row says")
        XCTAssertEqual(links.map(\.1), ["Other PR · CI failed ›"], "not P-1's")
        let both = Pulls.Summary(
            count: 2, references: [], taskIssues: [], currentIssue: .init(reference: nil, status: .cancelled, cached: false),
            otherIssue: .init(reference: nil, status: .failed, cached: false)
        )
        XCTAssertEqual(both.detail, "2 PRs, Current PR · CI cancelled, Other PR · CI failed")
        XCTAssertEqual(pulls.count, 2)
        XCTAssertNil(pulls.current)
    }

    func testKeyboardOpensOnlyTheSelectedURL() throws {
        let panel = SessionPullRequestsPanel(title: "Offline search", branch: "Current · acme/mac · feat/search", pulls: try list(8), at: date)
        var opened: [URL] = []
        panel.onOpen = { opened.append($0) }
        XCTAssertEqual(panel.table.numberOfRows, 10)
        XCTAssertTrue(panel.makeFirstResponder(panel.table))
        let down = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                 windowNumber: panel.windowNumber, context: nil, characters: "\u{f701}",
                                                 charactersIgnoringModifiers: "\u{f701}", isARepeat: false, keyCode: 125))
        panel.table.keyDown(with: down)
        XCTAssertEqual(panel.table.selectedRow, 3)
        let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                  windowNumber: panel.windowNumber, context: nil, characters: "\r",
                                                  charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        XCTAssertTrue(panel.performKeyEquivalent(with: enter))
        XCTAssertEqual(opened.map(\.absoluteString), [info(1224).url])
    }
}

extension SessionPullRequestsTests {
    func testNativeCaptures() throws {
        guard let directory = ProcessInfo.processInfo.environment["NIRUX_SESSION_PR_CAPTURES"] else { return }
        func capture(_ view: NSView, _ name: String) throws {
            view.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
            let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
        }
        let rows = try cards(36)
        for width: CGFloat in [240, 260, 360] {
            for before in [true, false] {
                var demo = rows
                if before { for index in demo.indices { demo[index].pullSummary = nil } }
                let (sidebar, window) = sidebar(demo, width: width)
                defer { window.close() }
                try capture(sidebar, (before ? "before" : "after") + "-\(Int(width))")
            }
        }
        for count in [0, 1, 3, 8] {
            let panel = SessionPullRequestsPanel(title: "Offline search", branch: "Current · acme/mac · feat/search", pulls: try list(count), at: date)
            defer { panel.close() }
            try capture(try XCTUnwrap(panel.contentView?.superview), "detail-\(count)")
        }
    }
}
