import AppKit
import NiruxCore
import XCTest
@testable import Nirux

/// A space whose Board and merge queue run in a real window, on a scripted GitHub: what its flow tests share.
class MergeQueueBoardTestCase: XCTestCase {
    private(set) var root: String!

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("nirux-merge-queue-board-flow-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        root = try XCTUnwrap(base.path.realPath)
    }

    override func tearDown() {
        MergeQueueController.waitForFiles()
        if let root { try? FileManager.default.removeItem(atPath: root) }
        super.tearDown()
    }

    static let a = MQ.sha("a")
    static let b = MQ.sha("b")

    /// What the board reads: #12 on the login worktree, #14 with no worktree.
    static let boardPullRequests = """
    [
      {"number": 12, "state": "OPEN", "headRefName": "feat/login", "headRefOid": "\(a)",
       "headRepository": {"name": "widgets"}, "headRepositoryOwner": {"login": "acme"}, "baseRefName": "main",
       "isDraft": false, "mergeable": "MERGEABLE", "url": "https://github.com/acme/widgets/pull/12",
       "statusCheckRollup": []},
      {"number": 14, "state": "OPEN", "headRefName": "feat/api", "headRefOid": "\(b)",
       "headRepository": {"name": "widgets"}, "headRepositoryOwner": {"login": "acme"}, "baseRefName": "main",
       "isDraft": false, "mergeable": "MERGEABLE", "url": "https://github.com/acme/widgets/pull/14",
       "statusCheckRollup": []}
    ]
    """

    // MARK: - A space

    /// A shell in a window with the board of a project whose repository is
    /// acme/widgets, a workspace in its main checkout and one in the login
    /// worktree, the board read.
    @MainActor
    func withBoard(
        world: MergeQueueFlowTests.GitHubWorld = .init(pullRequests: [:]),
        queueClient injectedClient: (any MergeQueueGitHub)? = nil,
        boardClient: ProjectBoardFlowTests.FakeGitHub? = nil,
        isDryRun: Bool = true,
        saved: MergeQueue.SavedQueue? = nil,
        previousJournal: [MergeQueue.Journal.Line] = [],
        _ body: (NiruxShellView, ProjectBoardController) throws -> Void
    ) throws {
        let stateDirectory = root + "/state"
        try FileManager.default.createDirectory(atPath: stateDirectory, withIntermediateDirectories: true)
        useStateFolder(stateDirectory)
        let queueClient = GitHubCLIQueueClient(gh: world.run, git: MQ.git)
        let shell = makeShell(
            queueClient: injectedClient
                ?? (isDryRun ? DryRunQueueClient(wrapped: queueClient, reason: "NIRUX_STATE_DIR is set") : queueClient),
            boardClient: boardClient ?? ProjectBoardFlowTests.FakeGitHub(
                openPullRequests: Self.boardPullRequests, runs: ProjectBoardGitHubTests.postMergeRuns
            )
        )
        let window = show(shell)
        defer { close(shell, window) }
        let space = shell.workspaceStore.createProfile(named: "Board")
        shell.setTeam(true, spaceID: space.id)
        if saved != nil || !previousJournal.isEmpty {
            let files = try XCTUnwrap(MergeQueue.Files(projectID: space.id, repository: MQ.widgets,
                                                       stateDirectory: URL(fileURLWithPath: stateDirectory), dryRun: isDryRun))
            saved?.save(to: files.state)
            MergeQueue.Journal(url: files.journal.appendingPathExtension("1")).append(previousJournal)
        }
        let repo = root + "/widgets"
        try BoardConfigSuggestionsTests.makeRepository(at: repo, remote: "https://github.com/acme/widgets.git")
        let login = root + "/widgets.feat-login"
        try BoardConfigSuggestionsTests.git(["worktree", "add", "-q", "-b", "feat/login", login], at: repo)
        let store = try XCTUnwrap(BoardConfigStore(spaceID: space.id))
        let config = BoardConfig(
            repository: "acme/widgets", baseBranch: "main", requiredChecks: ["test"], postMergeWorkflow: .workflow("nightly.yml")
        )
        if case .failure(let error) = store.save(config) { XCTFail(error.message) }
        shell.addWorkspace(title: "widgets", cwd: repo, profileID: space.id)
        shell.addWorkspace(title: "login", cwd: login, profileID: space.id)
        shell.switchToWorkspace(try XCTUnwrap(shell.workspaces.firstIndex { $0.title == "widgets" }))
        shell.openProjectBoard()
        let board = try XCTUnwrap(shell.projectBoardLocation(projectID: space.id)?.board)
        // Git commands run one after another: a loaded runner takes seconds to start each one.
        waitUntil("the worktrees listed", timeout: .gitWork) { board.local != nil }
        waitUntil("the lines") {
            board.view.stages.content?.sections.first?.lines.withoutTask.flatMap(\.lines).contains { $0.pullRequest == "#14" } == true
        }
        // #14 has no worktree: under "Pull requests without a task", folded.
        let section = try XCTUnwrap(board.view.stages.content?.sections.first?.id)
        try BoardStagesClicks.click(try XCTUnwrap(board.view.stages.foldButton(section: section)))
        try body(shell, board)
    }

    @MainActor
    private func makeShell(
        queueClient: (any MergeQueueGitHub)?, boardClient: any ProjectBoardGitHub, lockFolder: String = "/locks", willRestoreState: Bool = false
    ) -> NiruxShellView {
        _ = NSApplication.shared
        let shell = NiruxShellView(frame: NSRect(x: 0, y: 0, width: 1600, height: 900), willRestoreState: willRestoreState)
        shell.stopHeartbeat()
        shell.projectBoardClient = boardClient
        shell.mergeQueueClient = queueClient
        shell.mergeQueueLockFolder = URL(fileURLWithPath: root + lockFolder)
        return shell
    }

    @MainActor
    private func show(_ shell: NiruxShellView) -> NSWindow {
        let window = NSWindow(contentRect: shell.frame, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = shell
        return window
    }

    @MainActor
    private func close(_ shell: NiruxShellView, _ window: NSWindow) {
        for queue in shell.mergeQueues.values { queue.stop() }
        shell.mergeQueueConfirmation?.dismiss()
        window.close()
    }

    /// A new shell on the files `shell` wrote, its Board back and read, and the space's queue there.
    @MainActor
    func relaunch(
        _ shell: NiruxShellView, lockFolder: String = "/locks", _ body: (NiruxShellView, MergeQueueController) throws -> Void
    ) throws {
        let projectID = try XCTUnwrap(shell.projectBoardLocations.first).board.projectID
        shell.saveState(snapshot: ProcessSnapshot())
        MergeQueueController.waitForFiles()
        let relaunched = makeShell(queueClient: shell.mergeQueueClient, boardClient: shell.projectBoardClient, lockFolder: lockFolder,
                                   willRestoreState: true)
        let window = show(relaunched)
        defer { close(relaunched, window) }
        relaunched.restoreState()
        let board = try XCTUnwrap(relaunched.projectBoardLocation(projectID: projectID)?.board)
        waitUntil("the Board's settings") { board.loaded != nil }
        try body(relaunched, relaunched.mergeQueue(projectID: projectID, repository: MQ.widgets))
    }

    /// The space's tasks on feat/login (#12) and feat/api (#14), both pushed, reviewed and green, beside a Lead whose own switch is on.
    @MainActor
    func withTasks(
        allowed: Bool = true, leadStarts: Bool = true, _ body: (NiruxShellView, ProjectBoardController, MergeQueueController, FakeQueueClient) throws -> Void
    ) throws {
        let client = FakeQueueClient()
        try withBoard(queueClient: client) { shell, board in
            let folder = root + "/widgets.feat-api"
            try BoardConfigSuggestionsTests.git(["worktree", "add", "-q", "-b", "feat/api", folder], at: root + "/widgets")
            try BoardConfigSuggestionsTests.git(["commit", "-q", "--allow-empty", "-m", "api"], at: folder)
            shell.addWorkspace(title: "api", cwd: folder, profileID: board.projectID)
            var ready = MQ.World()
            for (number, title) in [(12, "login"), (14, "api")] {
                let task = try XCTUnwrap(shell.workspaces.first { $0.title == title })
                let head = try BoardConfigSuggestionsTests.git(["rev-parse", "HEAD"], at: task.cwd).trimmingCharacters(in: .whitespacesAndNewlines)
                Self.addReady([number: head], branches: [number: "feat/\(title)"], to: &ready)
                Self.review(task, on: "feat/\(title)", at: head)
            }
            ready.unscriptedComposition = .notFetched("offline")
            client.update { $0 = ready }
            try XCTUnwrap(shell.workspaces.first { $0.title == "widgets" }).isLead = true
            shell.changeSpaceDefaults(spaceID: board.projectID) {
                $0.leadStartsMergeQueue = leadStarts ? true : nil
                $0.tasksQueuePullRequests = allowed ? true : nil
            }
            try body(shell, board, shell.mergeQueue(projectID: board.projectID, repository: MQ.widgets), client)
        }
    }

    @MainActor
    static func review(_ task: WorkspaceState, on branch: String, at head: String) {
        for pass in BoardStages.Rules().requiredReviews { task.reviewRuns[pass] = ReviewRun(head: head, at: 1, branch: branch, finishedHeads: [head]) }
    }

    /// One more commit on the task's branch, pushed: its head.
    @MainActor
    func push(_ title: String, number: Int, in shell: NiruxShellView, to client: FakeQueueClient) throws -> String {
        let task = try XCTUnwrap(shell.workspaces.first { $0.title == title })
        try BoardConfigSuggestionsTests.git(["commit", "-q", "--allow-empty", "-m", "more"], at: task.cwd)
        let head = try BoardConfigSuggestionsTests.git(["rev-parse", "HEAD"], at: task.cwd).trimmingCharacters(in: .whitespacesAndNewlines)
        client.update { Self.addReady([number: head], branches: [number: "feat/\(title)"], to: &$0) }
        return head
    }

    /// The button must be what its window hit-tests under the pointer, as
    /// AppKit finds it for a real click; then `performClick`, since a
    /// button's own tracking never ends in a window that isn't shown.
    @MainActor
    func click(_ button: NSButton) throws {
        let window = try XCTUnwrap(button.window)
        let contentView = try XCTUnwrap(window.contentView)
        let frameView = try XCTUnwrap(contentView.superview)
        let location = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
        let hitView = try XCTUnwrap(frameView.hitTest(location))
        XCTAssertTrue(hitView === button, "\(hitView) is under the pointer, not \(button.title)")
        XCTAssertTrue(button.isEnabled, "\(button.title) is disabled")
        (hitView as? NSButton)?.performClick(nil)
    }

    // MARK: - Its agents and the user

    @MainActor
    func callQueueTool(
        _ arguments: String, tool: String = LeadTools.queueMerge, shell: NiruxShellView, duringRead: () throws -> Void = {}
    ) throws -> (text: String, isError: Bool) {
        let lead = try XCTUnwrap(shell.workspaces.first { $0.title == "widgets" })
        lead.isLead = true
        let request = LeadChannel.Request(id: UUID().uuidString, tool: tool, arguments: arguments,
                                          workspaceID: lead.id, agentUUID: try XCTUnwrap(lead.columns.compactMap(\.agentUUID).first),
                                          createdAt: Date().timeIntervalSince1970)
        var result: (String, Bool)?
        shell.handleLeadRequest(request) { result = ($0, $1) }
        try duringRead()
        waitUntil("\(tool) answered") { result != nil }
        return try XCTUnwrap(result)
    }

    @MainActor
    func queueOwn(_ title: String, by agentUUID: String? = nil, shell: NiruxShellView) throws -> (text: String, isError: Bool) {
        let task = try XCTUnwrap(shell.workspaces.first { $0.title == title })
        // As `git push -u` leaves it.
        try BoardConfigSuggestionsTests.git(["config", "branch.feat/\(title).remote", "origin"], at: task.cwd)
        let request = LeadChannel.Request(id: UUID().uuidString, tool: TaskTools.queuePullRequest, arguments: "{}", workspaceID: task.id,
                                          agentUUID: try XCTUnwrap(agentUUID ?? task.columns.compactMap(\.agentUUID).first),
                                          createdAt: Date().timeIntervalSince1970)
        var result: (String, Bool)?
        shell.handleLeadRequest(request) { result = ($0, $1) }
        waitUntil("queue_pull_request answered") { result != nil }
        return try XCTUnwrap(result)
    }

    /// The pass of a status refresh, `minutes` from now.
    @MainActor
    func passTaskQueues(_ shell: NiruxShellView, in minutes: Double) {
        shell.runTaskQueues(now: Date().timeIntervalSince1970 + minutes * 60)
        waitUntil("the pass") { shell.pendingQueuePreflights.isEmpty }
    }

    @MainActor
    func notices(to title: String, in shell: NiruxShellView) -> [String] {
        let id = shell.workspaces.first { $0.title == title }?.id
        return shell.pendingLeadNotices.filter { $0.workspaceID == id }.map(\.text)
    }

    @MainActor
    func ask(_ numbers: String, _ more: String = "", in shell: NiruxShellView) throws -> String {
        let asked = try callQueueTool(#"{"prs":[\#(numbers)]\#(more)}"#, shell: shell)
        XCTAssertFalse(asked.isError, asked.text)
        XCTAssertNil(shell.mergeQueueConfirmation)
        return asked.text
    }

    @MainActor
    func card(in shell: NiruxShellView, file: StaticString = #filePath, line: UInt = #line) throws -> AskCard {
        XCTAssertEqual(shell.askRequests.count, 1, file: file, line: line)
        let kind = try XCTUnwrap(shell.askRequests.first?.kind, file: file, line: line)
        guard case .ask(_, let card) = kind else { throw CocoaError(.featureUnsupported) }
        return card
    }

    @MainActor
    func answer(_ answer: AskAnswer, in shell: NiruxShellView) throws {
        shell.answerRequest(try XCTUnwrap(shell.askRequests.first), .ask(answer), button: NSView())
    }

    /// The task of `title` read its pull request on GitHub.
    @MainActor
    func read(
        _ title: String, _ number: Int, head: String, state: GitHub.PullRequestState = .open, at time: TimeInterval, in shell: NiruxShellView
    ) throws {
        let task = try XCTUnwrap(shell.workspaces.first { $0.title == title })
        shell.refreshGitContextNow(for: task)
        waitUntil("its branch") { task.gitContext?.branch != nil }
        _ = task.applyPullRequestInfo(PRInfo(
            number: number, state: state, isDraft: false, ciStatus: nil, checks: [], reviewDecision: nil, mergeable: nil,
            url: "https://github.com/acme/widgets/pull/\(number)", additions: nil, deletions: nil, changedFiles: nil, headRefOid: head
        ), for: try XCTUnwrap(task.gitContext), readStartedAt: time)
    }

    /// The user types `words` to the agent of `title`, whose turn ended on
    /// `question` after each task read its own pull request.
    @MainActor
    func say(
        _ words: String, to title: String, asked question: String, onceRead heads: [String: (number: Int, head: String)] = [:],
        in shell: NiruxShellView
    ) throws {
        let now = Date().timeIntervalSince1970
        for (task, version) in heads { try read(task, version.number, head: version.head, at: now - 60, in: shell) }
        let workspace = try XCTUnwrap(shell.workspaces.first { $0.title == title })
        try BoardConfigSuggestionsTests.git(["config", "branch.main.remote", "origin"], at: workspace.cwd)
        shell.refreshGitContextNow(for: workspace)
        waitUntil("its repository") { workspace.gitContext?.upstreamRepository != nil }
        let pty = try XCTUnwrap(workspace.columns.first?.pty)
        try XCTUnwrap(pty.onUserMessage)(PtySession.UserMessage(
            at: Date().timeIntervalSince1970, text: words, question: .init(text: question, since: now, isYesNo: true)
        ))
    }

    // MARK: - Trains

    /// Pull requests a Lead may queue in a train without a sheet, by number,
    /// at these heads on the base's tip.
    static func addReady(_ heads: [Int: String], branches: [Int: String] = [:], to world: inout MQ.World) {
        for (number, head) in heads {
            world.pullRequests[number] = MQ.pullRequest(number, head: head, branch: branches[number], diffBase: world.mainTip, baseTip: world.mainTip)
            world.details[number] = MergeQueue.PullRequestDetails(title: "Change \(number)", files: ["Sources/\(number).swift"],
                hasMoreFiles: false, head: head, baseBranch: "main", allPathsKnown: true,
                changedFiles: 1, number: number, diffBase: world.mainTip, baseTip: world.mainTip)
            world.checks[head] = MQ.checks(MQ.checkRun(id: number))
        }
        world.baseRuns = [MQ.run(1, head: a)]
    }

    /// #12 and #14, ready, on a GitHub that lands trains.
    @MainActor
    struct Trains {
        let shell: NiruxShellView, board: ProjectBoardController, queue: MergeQueueController, client: TrainClient
        let waits = HeldWaits(), time = MergeQueueFlowTests.VirtualClock()

        /// The queue's waits end one after the other until then.
        func go(until state: String, file: StaticString = #filePath, line: UInt = #line, _ isThere: () -> Bool) {
            waitUntil(state, file: file, line: line) {
                if isThere() { return true }
                waits.end()
                return false
            }
        }

        func toTheEnd(file: StaticString = #filePath, line: UInt = #line) {
            go(until: "the queue ended", file: file, line: line) { queue.engine != nil && !queue.isRunning }
        }

        /// A train of both, its checks still running.
        func toItsChecks(_ start: () throws -> Void) rethrows {
            client.update { $0.world.defaultChecks = MQ.checks(MQ.checkRun(id: 9, status: "IN_PROGRESS", conclusion: nil)) }
            try start()
            go(until: "the train’s checks") { queue.engine?.train?.step == .waitingForChecks }
        }

        func checksPass() { client.update { $0.world.defaultChecks = MQ.checks(MQ.checkRun(id: 9)) } }

        var merged: [Int] { [12, 14].filter { client.world.pullRequests[$0]?.state == .merged } }
        var trains: Int { client.mutations.filter { if case .publishTrain = $0 { true } else { false } }.count }

        /// Whether each merge the log has rests on a setting.
        var bySetting: [Int: Bool] {
            AgreementLog.shared.lines.load(spaceID: board.projectID).reduce(into: [:]) { found, line in
                if case .intent(let intent) = line { found[intent.pullRequest.number] = intent.isBySetting == true }
            }
        }

        func allow(_ isAllowed: Bool = true) {
            shell.changeSpaceDefaults(spaceID: board.projectID) { $0.leadStartsMergeQueue = isAllowed ? true : nil }
        }

        func refuse(_ number: Int, head: String) throws { try MergeQueueBoardTestCase.refuse(number, head: head, in: shell, spaceID: board.projectID) }

        /// As a quit leaves the train: to resume, and no yes of this run remembered.
        func interrupt() {
            queue.stop(quitting: true)
            go(until: "it stopped") { !queue.isRunning }
            shell.mergeAsks = MergeAsks()
        }
    }

    /// The user's no to one, in the asks of a space, whatever queue has it.
    @MainActor
    static func refuse(_ number: Int, head: String, in shell: NiruxShellView, spaceID: String) throws {
        try shell.changeAsks(inSpace: spaceID) { book in
            _ = book.note(isYes: false, to: [MergeVersion(number: number, head: head).line], of: NiruxShellView.mergeSubject(MQ.widgets),
                          by: .init(workspaceID: "elsewhere", agentUUID: ""), id: UUID().uuidString, at: Date().timeIntervalSince1970)
        }
    }

    @MainActor
    func withTrains(open: String = boardPullRequests, _ body: (Trains) throws -> Void) throws {
        var world = MQ.World()
        Self.addReady([12: Self.a, 14: Self.b], to: &world)
        world.defaultChecks = MQ.checks(MQ.checkRun(id: 9))
        let client = TrainClient(TrainGitHub(world: world))
        let boardClient = ProjectBoardFlowTests.FakeGitHub(openPullRequests: open, runs: ProjectBoardGitHubTests.postMergeRuns)
        try withBoard(queueClient: client, boardClient: boardClient) { shell, board in
            let queue = shell.mergeQueue(projectID: board.projectID, repository: MQ.widgets)
            let trains = Trains(shell: shell, board: board, queue: queue, client: client)
            queue.clock = trains.waits.clock(trains.time)
            try body(trains)
        }
    }
}
