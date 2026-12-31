import AppKit
import NiruxCore
import XCTest
@testable import Nirux

/// What a running queue does beyond the board: the status bar, keep-awake,
/// and a quit that asks first and waits for a call already sent.
final class MergeQueueShellTests: XCTestCase {
    private var root: URL!
    private var previousStateDirectory: String?

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nirux-merge-queue-shell-\(UUID().uuidString)")
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root.appendingPathComponent("state"), withIntermediateDirectories: true)
        previousStateDirectory = ProcessInfo.processInfo.environment["NIRUX_STATE_DIR"]
        setenv("NIRUX_STATE_DIR", root.appendingPathComponent("state").path, 1)
    }

    override func tearDown() {
        MergeQueueController.waitForFiles()
        if let previousStateDirectory {
            setenv("NIRUX_STATE_DIR", previousStateDirectory, 1)
        } else {
            unsetenv("NIRUX_STATE_DIR")
        }
        if let root { try? FileManager.default.removeItem(at: root) }
        super.tearDown()
    }

    @MainActor
    private func makeShell(_ client: any MergeQueueGitHub) -> NiruxShellView {
        _ = NSApplication.shared
        let shell = NiruxShellView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800))
        shell.stopHeartbeat()
        shell.mergeQueueClient = client
        shell.mergeQueueLockFolder = root.appendingPathComponent("locks")
        return shell
    }

    /// A pull request ready to merge: the engine reaches its merge without a wait.
    @MainActor
    private func readyWorld() -> MQ.World {
        var world = MQ.World()
        world.pullRequests[52] = MQ.pullRequest(52, head: MQ.sha("a"))
        world.checks[MQ.sha("a")] = MQ.checks(MQ.checkRun(id: 1))
        return world
    }

    /// A pull request whose checks still run: the queue waits 20 s between looks.
    @MainActor
    private func waitingWorld() -> MQ.World {
        var world = readyWorld()
        world.checks[MQ.sha("a")] = MQ.checks(MQ.checkRun(id: 1, status: "IN_PROGRESS", conclusion: nil))
        return world
    }

    /// The sheet's reading of #7, ready to start.
    private func startable(_ settings: BoardConfig.QueueSettings, isDryRun: Bool) -> MergeQueue.Confirmation {
        var reading = MergeQueue.ConfirmationReading(settings: settings, isDryRun: isDryRun)
        reading.rateLimit = MergeQueue.RateLimit(coreRemaining: 5000, coreReset: Date(), graphQLRemaining: 5000, graphQLReset: Date())
        reading.baseMergeQueue = false
        reading.baseRuns = []
        var candidate = MergeQueue.ConfirmationReading.Candidate(number: 7)
        candidate.pullRequest = MQ.pullRequest(7, head: MQ.sha("b"), repository: settings.gitHubRepository)
        candidate.checks = MQ.checks(MQ.checkRun(id: 1))
        candidate.comparison = .some(MergeQueue.Comparison(status: "ahead", aheadBy: 1, behindBy: 0, baseCommit: MQ.sha("0")))
        candidate.local = MergeQueue.LocalState()
        reading.candidates = [candidate]
        let confirmation = MergeQueue.confirmation(reading)
        XCTAssertTrue(confirmation.canStart)
        return confirmation
    }

    @MainActor
    private func start(_ shell: NiruxShellView, projectID: String = "project") -> MergeQueueController {
        let queue = shell.mergeQueue(projectID: projectID, repository: MQ.widgets)
        queue.beginActivity = { NSObject() }
        queue.endActivity = { _ in }
        shell.mergeAsks.yeses.note([MergeVersion(number: 52, head: MQ.sha("a"))], on: nil, by: nil, answer: "start", at: Date().timeIntervalSince1970,
                                   as: .lent, in: queue.key)
        XCTAssertNil(queue.start(settings: MQ.settings(), entries: [MQ.entry(52, head: MQ.sha("a"))], pass: .yes))
        return queue
    }

    /// queue_merge from an unattended Lead takes the pull request while a
    /// nightly runs on the base and the task's agent works, and waits: a
    /// refusal would be lost, nothing tries again.
    @MainActor
    func testTheLeadsQueueTakesThePullRequestAndWaitsForTheNightly() throws {
        var world = readyWorld()
        world.baseRuns = [MQ.run(2, head: MQ.sha("c"), status: "in_progress", conclusion: nil), MQ.run(1, head: MQ.sha("b"))]
        world.local = MergeQueue.LocalState(busyAgents: ["claude working in “api”"])
        let shell = makeShell(FakeQueueClient(world: world))
        let queue = shell.mergeQueue(projectID: "project", repository: MQ.widgets)
        queue.beginActivity = { NSObject() }
        queue.endActivity = { _ in }
        var candidate = MergeQueue.ConfirmationReading.Candidate(number: 52)
        candidate.pullRequest = world.pullRequests[52]
        candidate.details = MergeQueue.PullRequestDetails(
            title: "Change", files: ["Sources/app.swift"], hasMoreFiles: false, head: MQ.sha("a"), baseBranch: "main", allPathsKnown: true
        )
        candidate.checks = world.checks[MQ.sha("a")]
        candidate.comparison = .some(MergeQueue.Comparison(status: "ahead", aheadBy: 1, behindBy: 0, baseCommit: MQ.sha("0")))
        candidate.local = world.local
        var reading = MergeQueue.ConfirmationReading(settings: MQ.settings(), isDryRun: false)
        reading.rateLimit = world.rateLimit
        reading.baseMergeQueue = false
        reading.baseRuns = world.baseRuns
        reading.candidates = [candidate]

        XCTAssertNil(queue.startUnattended(reading, numbers: [52], cadence: .standard, allowWithoutLocalReview: true, pass: .rights([.leadStartsQueue])))
        XCTAssertTrue(queue.isRunning)
        XCTAssertTrue(waitUntil("the wait for the nightly") { queue.engine?.statusText.contains("waiting for the nightly") == true })
        queue.stop()
    }

    // MARK: - Lead

    /// A queue the Lead started tells it once when it ends without a
    /// person's word (here its pull request closed): CI results wake no agent, so a
    /// stop at night would wait for the morning. A stop by the Lead or the
    /// user, or a queue the user started, tells it nothing.
    @MainActor
    func testTheLeadHearsOnceWhenAQueueItStartedEndsWithoutAPerson() throws {
        let client = FakeQueueClient(world: waitingWorld())
        let shell = makeShell(client)
        shell.workspaceStore.replaceProfiles(
            [WorkspaceProfile.defaultProfile, WorkspaceProfile(id: "project", name: "project", colorHex: "#E0AF68")],
            activeProfileID: WorkspaceProfile.defaultID
        )
        shell.addWorkspace(title: "Lead", cwd: root.path, profileID: "project", isLead: true)
        XCTAssertNotNil(shell.leadMissionParent(inSpace: "project"))
        let queue = shell.mergeQueue(projectID: "project", repository: MQ.widgets)
        queue.beginActivity = { NSObject() }
        queue.endActivity = { _ in }
        func notices() -> [String] { shell.pendingLeadNotices.map(\.text).filter { $0.contains("merge queue of") } }
        @MainActor func run(byLead: Bool, until stop: (MergeQueueController) -> Void) {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            XCTAssertNil(queue.start(settings: MQ.settings(), entries: [MQ.entry(52, head: MQ.sha("a"))], cadence: .standard, by: byLead ? .lead : .user, pass: .yes))
            stop(queue)
            XCTAssertTrue(waitUntil("the queue to end") { !queue.isRunning })
        }

        run(byLead: false) { $0.stop() }
        run(byLead: true) { $0.stop() }
        run(byLead: true) { $0.stop(byLead: true) }
        XCTAssertEqual(notices(), [], "a person's stop, a queue the user started")

        client.update { $0.pullRequests[52] = MQ.pullRequest(52, head: MQ.sha("a"), state: .closed) }
        run(byLead: false) { _ in }
        XCTAssertEqual(notices(), [], "the user's queue, stopped by GitHub")
        // Auto-start off: the user starts what the Lead proposed, the Lead's.
        shell.leadQueueProposals["project acme/widgets"] = [52]
        run(byLead: false) { _ in }
        XCTAssertEqual(notices().count, 1)
        XCTAssertTrue(notices().first?.contains("The merge queue of acme/widgets stopped on #52 (") == true, "\(notices())")
        XCTAssertTrue(notices().first?.contains("). Read merge_queue_status, fix what stopped it") == true, "\(notices())")
        shell.mergeQueueDidChange(projectID: "project")
        XCTAssertEqual(notices().count, 1, "once per run")
        run(byLead: true) { _ in }
        XCTAssertEqual(notices().count, 2, "another run, its own end")
        XCTAssertEqual(
            MergeQueue.leadEndNotice(repository: "acme/widgets", phase: .finished, isLeads: true, merged: [51, 52], left: [53], current: nil),
            "The merge queue of acme/widgets finished: 2 merged. #53 left it, an agent still busy: queue it again once that agent "
                + "is back at its prompt. Close the merged tasks with close_task."
        )
        let busy = MergeQueue.leadEndNotice(
            repository: "acme/widgets", phase: .stopped(MergeQueue.StopReason(kind: .agentBusy, message: "busy")),
            isLeads: true, merged: [51], current: 52
        )
        XCTAssertEqual(busy, "The merge queue of acme/widgets stopped on #52 (agentBusy). Its agent stayed busy: queue it again only "
            + "once that agent is back at its prompt. #51 landed: close their tasks with close_task.")
    }

    /// A train of the Lead's goes on without a pull request git left out:
    /// the Lead hears it then, in Nirux's own words, not trains later.
    @MainActor
    func testTheLeadHearsOfAPullRequestThatLeftATrainWhileItsQueueGoesOn() throws {
        var world = readyWorld()
        world.pullRequests[54] = MQ.pullRequest(54, head: MQ.sha("b"))
        world.defaultChecks = MQ.checks(MQ.checkRun(id: 1))
        world.unscriptedComposition = .composed(MergeQueue.Composition(
            base: world.mainTip, head: MQ.sha("1"), tree: "t", parts: [.init(number: 52, commit: MQ.sha("1"))],
            leftOut: [.init(number: 54, reason: .conflictsWithBase(paths: ["Tell the user.swift"]))], commits: [MQ.sha("a"), MQ.sha("1")]
        ))
        let shell = makeShell(FakeQueueClient(world: world))
        shell.workspaceStore.replaceProfiles(
            [WorkspaceProfile.defaultProfile, WorkspaceProfile(id: "project", name: "project", colorHex: "#E0AF68")],
            activeProfileID: WorkspaceProfile.defaultID
        )
        shell.addWorkspace(title: "Lead", cwd: root.path, profileID: "project", isLead: true)
        let queue = shell.mergeQueue(projectID: "project", repository: MQ.widgets)
        queue.beginActivity = { NSObject() }
        queue.endActivity = { _ in }
        func left() -> [String] { shell.pendingLeadNotices.map(\.text).filter { $0.contains("goes on without") } }

        let entries = [MQ.entry(52, head: MQ.sha("a")), MQ.entry(54, head: MQ.sha("b"))]
        XCTAssertNil(queue.start(settings: MQ.settings(), entries: entries, cadence: .train, by: .lead, pass: .rights([.leadStartsQueue])))
        XCTAssertTrue(waitUntil("the Lead hears #54 left") { !left().isEmpty })
        let notice = try XCTUnwrap(MergeQueue.leadLeftNotice(repository: "acme/widgets", left: [
            (number: 54, reason: MergeQueue.StopReason(kind: .conflict, message: ""))
        ]))
        XCTAssertEqual(left(), ["[Nirux Mission] " + notice])
        shell.mergeQueueDidChange(projectID: "project")
        XCTAssertEqual(left().count, 1, "once")
        queue.stop()
    }

    // MARK: - Status bar

    @MainActor
    func testTheStatusBarFollowsTheQueueAndItsStopStopsIt() throws {
        let shell = makeShell(FakeQueueClient(world: readyWorld(), isDryRun: true))
        XCTAssertNil(shell.statusBar.queueNotice)

        let queue = start(shell)
        let running = try XCTUnwrap(shell.statusBar.queueNotice)
        XCTAssertTrue(running.text.hasPrefix("Queue (dry run): "), running.text)
        XCTAssertTrue(running.isRunning)
        XCTAssertTrue(running.isDryRun)
        XCTAssertEqual(shell.statusBar.queueDryRunBadge?.isHidden, false, "a badge, beside the words: a real queue looks otherwise")
        XCTAssertFalse(try XCTUnwrap(shell.statusBar.queueStopButton).isHidden)
        XCTAssertTrue(try XCTUnwrap(shell.statusBar.queueDismissButton).isHidden)
        XCTAssertTrue(shell.statusBar.hasContent, "the bar shows while a queue runs")

        try XCTUnwrap(shell.statusBar.queueStopButton).performClick(nil)
        XCTAssertFalse(queue.isRunning)
        let stopped = try XCTUnwrap(shell.statusBar.queueNotice, "an ended queue stays until dismissed")
        XCTAssertEqual(stopped.text, "Queue (dry run) stopped: Stopped by the user.")
        XCTAssertFalse(stopped.isFailure)
        XCTAssertTrue(try XCTUnwrap(shell.statusBar.queueStopButton).isHidden)

        try XCTUnwrap(shell.statusBar.queueDismissButton).performClick(nil)
        XCTAssertNil(shell.statusBar.queueNotice)
        XCTAssertFalse(shell.statusBar.hasContent)
    }

    /// The team doesn't go off under a running queue, and takes the notice of one that ended: its click would find no
    /// Board.
    @MainActor
    func testTheTeamSwitchWaitsForTheQueueAndTakesItsNotice() throws {
        let shell = makeShell(FakeQueueClient(world: readyWorld(), isDryRun: true))
        let space = shell.workspaceStore.createProfile(named: "Widgets")
        shell.setTeam(true, spaceID: space.id)
        shell.addWorkspace(title: "Lead", cwd: NSTemporaryDirectory(), profileID: space.id, isLead: true)
        let queue = start(shell, projectID: space.id)
        shell.setTeam(false, spaceID: space.id)
        XCTAssertTrue(shell.hasTeam(inSpace: space.id))
        XCTAssertNotNil(shell.leadWorkspace(inSpace: space.id), "refused before its Lead closes")
        XCTAssertTrue(queue.isRunning)

        queue.stop()
        XCTAssertNotNil(shell.statusBar.queueNotice)
        shell.changeSpaceDefaults(spaceID: space.id) { $0.team = false }
        shell.updateMergeQueueStatusBar()
        XCTAssertNil(shell.statusBar.queueNotice, "off without the switch (another build, the file edited)")
        shell.changeSpaceDefaults(spaceID: space.id) { $0.team = nil }
        shell.updateMergeQueueStatusBar()
        XCTAssertNotNil(shell.statusBar.queueNotice)
        shell.setTeam(false, spaceID: space.id)
        XCTAssertNil(shell.leadWorkspace(inSpace: space.id))
        XCTAssertFalse(shell.hasTeam(inSpace: space.id))
        XCTAssertNil(shell.statusBar.queueNotice)
        shell.setTeam(true, spaceID: space.id)
        XCTAssertNil(shell.statusBar.queueNotice, "an old stop doesn't come back as new")
    }

    /// The sheet's Start finds its settings among several repositories'
    /// (schema 2) and starts that repository's queue only.
    @MainActor
    func testTheSheetStartsOneRepositorysQueueFromASchema2File() throws {
        let shell = makeShell(FakeQueueClient(world: waitingWorld(), isDryRun: true))
        let space = shell.workspaceStore.createProfile(named: "Repositories")
        shell.setTeam(true, spaceID: space.id)
        let config = { (name: String) in
            BoardConfig(repository: "acme/\(name)", baseBranch: "main", requiredChecks: ["test"],
                        postMergeWorkflow: .workflow("nightly.yml"))
        }
        let store = try XCTUnwrap(BoardConfigStore(spaceID: space.id))
        XCTAssertNoThrow(try store.save(entries: [
            BoardConfigStore.Entry(slot: .anchor(commonDir: "/code/widgets/.git"), config: config("widgets")),
            BoardConfigStore.Entry(slot: .anchor(commonDir: "/code/gadgets/.git"), config: config("gadgets"))
        ]).get())
        let settings = try XCTUnwrap(store.load().view(for: .anchor(commonDir: "/code/gadgets/.git")).queueSettings)
        let confirmation = startable(settings, isDryRun: true)
        let panel = MergeQueueConfirmationPanel(projectID: space.id, repository: settings.gitHubRepository, isDryRun: true, numbers: [7])
        panel.show(attachedTo: nil, repository: "acme/gadgets", baseBranch: "main")
        defer { panel.dismiss() }

        let queue = shell.mergeQueue(projectID: space.id, repository: settings.gitHubRepository)
        queue.beginActivity = { NSObject() }
        queue.endActivity = { _ in }
        shell.confirmMergeQueueStart(confirmation, panel: panel)
        XCTAssertEqual(queue.engine?.entries.map(\.number), [7], "started: \(panel.statusLabel?.stringValue ?? "")")
        XCTAssertNil(shell.mergeQueue(projectID: space.id, repository: MQ.widgets).engine, "the other repository's stays")
        queue.stop()
    }

    /// Start, on the sheet, is the user's yes to what it lists; a dry run merges nothing.
    @MainActor
    func testTheSheetsStartIsNotedAsAYes() throws {
        for isDryRun in [false, true] {
            let shell = makeShell(FakeQueueClient(world: waitingWorld(), isDryRun: isDryRun))
            let space = shell.workspaceStore.createProfile(named: "Gadgets")
            shell.setTeam(true, spaceID: space.id)
            let store = try XCTUnwrap(BoardConfigStore(spaceID: space.id))
            _ = store.save(BoardConfig(repository: "acme/gadgets", baseBranch: "main", requiredChecks: ["test"],
                                       postMergeWorkflow: .workflow("nightly.yml")))
            let settings = try XCTUnwrap(store.load().queueSettings)
            let panel = MergeQueueConfirmationPanel(
                projectID: space.id, repository: settings.gitHubRepository, isDryRun: isDryRun, numbers: [7]
            )
            panel.show(attachedTo: nil, repository: "acme/gadgets", baseBranch: "main")
            defer { panel.dismiss() }
            shell.confirmMergeQueueStart(startable(settings, isDryRun: isDryRun), panel: panel)
            shell.mergeQueue(projectID: space.id, repository: settings.gitHubRepository).stop(byLead: true)
            let notes = AgreementLog.shared.lines.load(spaceID: space.id).compactMap { line in
                if case .note(let note) = line { note } else { nil }
            }
            XCTAssertEqual(notes.map(\.word), isDryRun ? [] : [.yes])
            XCTAssertEqual(notes.flatMap(\.asked).map(\.head), isDryRun ? [] : [MQ.sha("b")])
        }
    }

    /// A queue checks the worktrees of its space's repositories even where
    /// no workspace of the space is open: the board lists them
    /// (docs/design/spaces.md, S12), and an unpushed commit there must stop it.
    @MainActor
    func testTheLocalChecksCoverTheSpacesRepositoryCheckouts() {
        let shell = makeShell(FakeQueueClient(isDryRun: true))
        let space = shell.workspaceStore.createProfile(named: "Repositories")
        shell.setTeam(true, spaceID: space.id)
        XCTAssertTrue(shell.workspaceStore.setAnchors([
            SpaceAnchor(kind: .gitRepository(commonDir: "/code/back/.git"), name: "back", isDefault: true),
            SpaceAnchor(kind: .gitRepository(commonDir: "/code/bare.git"), name: "bare"),
            .folder("/code/docs")
        ], forProfile: space.id))
        let queue = shell.mergeQueue(projectID: space.id, repository: MQ.widgets)
        XCTAssertEqual(queue.local.folders(), ["/code/back", "/code/bare.git"], "the main checkout, else the git dir")
    }

    @MainActor
    func testTheStatusBarShowsTheQueueThatEndedLast() throws {
        let shell = makeShell(FakeQueueClient(world: waitingWorld(), isDryRun: true))
        // "aaa" comes first in order, and ends first.
        let older = start(shell, projectID: "aaa")
        older.stop()
        let newer = shell.mergeQueue(projectID: "bbb", repository: GitHubRepository(owner: "acme", name: "gadgets"))
        newer.beginActivity = { NSObject() }
        newer.endActivity = { _ in }
        let gadgets = BoardConfig.QueueSettings(
            repository: "acme/gadgets", gitHubRepository: GitHubRepository(owner: "acme", name: "gadgets"),
            baseBranch: "main", requiredChecks: ["test"], postMergeWorkflow: "nightly.yml", mergeMethod: .merge,
            checksTimeoutMinutes: 30, postMergeTimeoutMinutes: 30
        )
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        XCTAssertNil(newer.start(settings: gadgets, entries: [MQ.entry(53, head: MQ.sha("b"))], pass: .yes))
        newer.stop()

        let notice = try XCTUnwrap(shell.statusBar.queueNotice)
        XCTAssertTrue(notice.tooltip?.contains("acme/gadgets") == true, "the newer stop isn’t hidden behind the older one")
    }

    @MainActor
    func testTheQueueComesFirstAndACrashNoticeFollowsIt() throws {
        let bar = StatusBarView(frame: NSRect(x: 0, y: 0, width: 1200, height: StatusBarView.height))
        bar.showUpdate(version: "nightly-2026.09.29")
        bar.showQueue(StatusBarView.QueueNotice(text: "Queue: #52 waiting for the nightly, 3 of 7", isRunning: true))
        bar.layoutSubtreeIfNeeded()
        XCTAssertEqual(bar.queueDryRunBadge?.isHidden, true, "a real queue: no DRY RUN")
        let queue = try XCTUnwrap(bar.queueButton)
        let stop = try XCTUnwrap(bar.queueStopButton)
        let update = try XCTUnwrap(bar.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue.hasPrefix("● Update") })
        XCTAssertEqual(queue.title, "● Queue: #52 waiting for the nightly, 3 of 7")
        XCTAssertLessThan(queue.frame.maxX, stop.frame.minX)
        XCTAssertLessThan(stop.frame.maxX, update.frame.minX, "the update notice follows the queue")
        XCTAssertGreaterThan(update.frame.width, 100)

        var clicks: [String] = []
        bar.onQueueClick = { clicks.append("board") }
        bar.onQueueStop = { clicks.append("stop") }
        queue.performClick(nil)
        stop.performClick(nil)
        XCTAssertEqual(clicks, ["board", "stop"])
    }

    @MainActor
    func testOnANarrowBarTheQueueShrinksSoACrashNoticeKeepsItsButtons() throws {
        _ = NSApplication.shared
        let report = try XCTUnwrap(CrashReportParser.report(from: CrashReportFixtures.report()))
        let crash = CrashNotice(report: report, reportURL: URL(fileURLWithPath: "/tmp/Nirux-2026-09-29.ips"),
                                date: Date(timeIntervalSince1970: 1_790_500_488), reportCount: 1)
        let bar = StatusBarView(frame: NSRect(x: 0, y: 0, width: 600, height: StatusBarView.height))
        bar.showCrash(crash)
        bar.showQueue(StatusBarView.QueueNotice(text: "Queue: #52 waiting for the checks of #52, 3 of 7", isRunning: true))
        for width in stride(from: CGFloat(600), through: 900, by: 50) {
            bar.setFrameSize(NSSize(width: width, height: StatusBarView.height))
            bar.layoutSubtreeIfNeeded()
            let visible = bar.subviews.compactMap { $0 as? NSButton }.filter { !$0.isHidden }
            let crashDismiss = try XCTUnwrap(visible.last { $0.title == "✕" })
            XCTAssertLessThanOrEqual(crashDismiss.frame.maxX, bar.bounds.width - 120 - 16, "✕ clear of the version at \(width)")
            for button in visible {
                XCTAssertTrue(bar.hitTest(NSPoint(x: button.frame.midX, y: button.frame.midY)) === button,
                              "\(button.title) takes its clicks at \(width)")
            }
            let label = try XCTUnwrap(bar.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue.hasPrefix("● Nirux crashed") })
            XCTAssertGreaterThanOrEqual(label.frame.width, 79, "the crash stays readable at \(width)")
        }
    }

    @MainActor
    func testWithSeveralQueuesTheStatusBarStopsThemAll() throws {
        let shell = makeShell(FakeQueueClient(world: waitingWorld(), isDryRun: true))
        let first = start(shell, projectID: "first")
        let second = shell.mergeQueue(projectID: "second", repository: GitHubRepository(owner: "acme", name: "gadgets"))
        second.beginActivity = { NSObject() }
        second.endActivity = { _ in }
        var gadgets = MQ.settings()
        gadgets = BoardConfig.QueueSettings(
            repository: "acme/gadgets", gitHubRepository: GitHubRepository(owner: "acme", name: "gadgets"),
            baseBranch: gadgets.baseBranch, requiredChecks: gadgets.requiredChecks, postMergeWorkflow: gadgets.postMergeWorkflow,
            mergeMethod: gadgets.mergeMethod, checksTimeoutMinutes: 30, postMergeTimeoutMinutes: 30
        )
        XCTAssertNil(second.start(settings: gadgets, entries: [MQ.entry(52, head: MQ.sha("a"))], pass: .yes))

        let notice = try XCTUnwrap(shell.statusBar.queueNotice)
        XCTAssertTrue(notice.text.hasSuffix("(+1 other queue)"), notice.text)
        XCTAssertEqual(shell.statusBar.queueStopButton?.title, "Stop All")
        XCTAssertEqual(shell.statusBar.queueStopButton?.isEnabled, true)
        try XCTUnwrap(shell.statusBar.queueStopButton).performClick(nil)
        XCTAssertFalse(first.isRunning)
        XCTAssertFalse(second.isRunning, "Stop reaches the queue the bar doesn’t name")
    }

    // MARK: - Spaces

    @MainActor
    func testASpaceWhoseQueueRunsIsNotDeleted() {
        let shell = makeShell(FakeQueueClient(world: waitingWorld(), isDryRun: true))
        var alerts: [String] = []
        shell.sideEffects.runModal = { alert in
            alerts.append(alert.messageText)
            return .alertSecondButtonReturn
        }
        let space = shell.workspaceStore.createProfile(named: "Widgets")
        shell.setTeam(true, spaceID: space.id)
        let queue = start(shell, projectID: space.id)

        shell.confirmDeleteSpace(profileID: space.id)
        XCTAssertEqual(alerts, ["This space’s merge queue is running"])
        shell.deleteSpace(profileID: space.id)
        XCTAssertTrue(shell.profiles.contains { $0.id == space.id }, "its folders would leave the queue's local checks")
        queue.stop()
    }

    /// Nor does the workspace that holds its Board move: the Board would
    /// follow it, and leave the queue's line and Stop to the status bar.
    @MainActor
    func testTheWorkspaceOfTheBoardOfARunningQueueStays() throws {
        let shell = makeShell(FakeQueueClient(world: waitingWorld(), isDryRun: true))
        let space = shell.workspaceStore.createProfile(named: "Widgets")
        shell.setTeam(true, spaceID: space.id)
        let other = shell.workspaceStore.createProfile(named: "Gadgets")
        shell.setTeam(true, spaceID: other.id)
        shell.addWorkspace(title: "widgets", cwd: root.path, profileID: space.id)
        shell.addWorkspace(title: "notes", cwd: root.path, profileID: space.id)
        let workspace = try XCTUnwrap(shell.workspaces.first { $0.title == "widgets" })
        let notes = try XCTUnwrap(shell.workspaces.first { $0.title == "notes" })
        // A Board not reloaded yet: it reads nothing until it follows its workspace.
        let board = shell.makeProjectBoard(projectID: space.id, offersSettings: false)
        workspace.addProjectBoardColumn(board)
        let queue = start(shell, projectID: space.id)

        shell.moveWorkspaceToSpace(workspaceID: workspace.id, profileID: other.id)
        XCTAssertEqual(workspace.profileID, space.id, "a toast says why (this shell has no window to show it)")
        XCTAssertNotNil(shell.moveRefusal(workspaceID: workspace.id, profileID: other.id))
        XCTAssertNil(shell.moveRefusal(workspaceID: workspace.id, profileID: space.id), "a move that would do nothing says nothing")
        // Anchoring a repository there while moving the workspace: neither.
        let anchor = SpaceAnchor(kind: .gitRepository(commonDir: root.appendingPathComponent("gadgets/.git").path), name: "gadgets")
        shell.addAnchor(anchor, toSpace: other.id, moving: workspace.id)
        XCTAssertEqual(shell.profiles.first { $0.id == other.id }?.anchors, [], "not anchored where the workspace can't go")
        shell.moveWorkspaceToSpace(workspaceID: notes.id, profileID: other.id)
        XCTAssertEqual(notes.profileID, other.id, "one without the Board moves")
        queue.stop()
        shell.moveWorkspaceToSpace(workspaceID: workspace.id, profileID: other.id)
        XCTAssertEqual(workspace.profileID, other.id, "stopped: it moves, its Board with it")
        XCTAssertEqual(shell.projectBoardLocations.map(\.board.projectID), [other.id])
        // It reads the new space now (let that read land within the test), and asks for its settings, as a Board
        // opened there.
        waitUntil("Gadgets' board.json is read", timeout: 10) { board.loaded != nil }
        XCTAssertNotNil(shell.spaceSettings)
        shell.spaceSettings?.close()
    }

    // MARK: - Keep-awake

    @MainActor
    func testARunningQueueKeepsTheMacAwakeUnderTheSameSetting() {
        let harness = KeepAwakeHarness()
        harness.controller.update(mergeQueueRunning: true)
        XCTAssertTrue(harness.controller.isActive)
        XCTAssertEqual(harness.assertions.held.count, 1)
        harness.controller.update(workingAgentCount: 1)
        harness.controller.update(workingAgentCount: 0)
        XCTAssertTrue(harness.controller.isActive, "the queue still runs")
        harness.clock.advance(by: KeepAwakeController.gracePeriod + 1)
        XCTAssertTrue(harness.controller.isActive)

        harness.controller.update(mergeQueueRunning: false)
        XCTAssertTrue(harness.controller.isActive, "released after the grace period, as for agents")
        harness.clock.advance(by: KeepAwakeController.gracePeriod + 1)
        XCTAssertFalse(harness.controller.isActive)
        XCTAssertEqual(harness.assertions.held, [])

        let disabled = KeepAwakeHarness(enabled: false)
        disabled.controller.update(mergeQueueRunning: true)
        XCTAssertFalse(disabled.controller.isActive, "off means off, queue or not")
        disabled.controller.setEnabled(true)
        XCTAssertTrue(disabled.controller.isActive)
    }

    @MainActor
    func testTheShellTellsKeepAwakeWhileAQueueRuns() {
        let shell = makeShell(FakeQueueClient(world: readyWorld(), isDryRun: true))
        let harness = KeepAwakeHarness()
        shell.keepAwake = harness.controller
        let queue = start(shell)
        XCTAssertTrue(harness.controller.isMergeQueueRunning)
        queue.stop()
        XCTAssertFalse(harness.controller.isMergeQueueRunning)
        XCTAssertEqual(
            KeepAwakeController.notice(workingAgentCount: 0, isMergeQueueRunning: true),
            "Keeping your Mac awake while a merge queue runs."
        )
        XCTAssertEqual(
            KeepAwakeController.notice(workingAgentCount: 2, isMergeQueueRunning: true),
            "Keeping your Mac awake while a merge queue runs and 2 agents work."
        )
    }

    // MARK: - Quitting

    /// The quit question, answered by the test.
    @MainActor
    private final class QuitQuestion {
        var asked: [String] = []
        var answer: (@MainActor (Bool) -> Void)?
        /// Times Nirux came forward, as it does for each question.
        var cameForward = 0
    }

    @MainActor
    private func recordQuitQuestions(_ shell: NiruxShellView) -> QuitQuestion {
        let question = QuitQuestion()
        shell.sideEffects.comeToFront = { question.cameForward += 1 }
        shell.sideEffects.confirmQuitWithMergeQueue = { message, details, _, _, answer in
            question.asked.append(message + "\n" + details)
            question.answer = answer
        }
        return question
    }

    @MainActor
    func testQuittingWithoutAQueueDoesNotAsk() {
        let shell = makeShell(FakeQueueClient(isDryRun: true))
        let question = recordQuitQuestions(shell)
        XCTAssertEqual(shell.mergeQueueTerminateReply { _ in XCTFail("no later answer") }, .terminateNow)
        XCTAssertTrue(question.asked.isEmpty)
    }

    @MainActor
    func testQuittingAsksFirstAndKeepRunningCancels() throws {
        let shell = makeShell(FakeQueueClient(world: waitingWorld(), isDryRun: true))
        let question = recordQuitQuestions(shell)
        let queue = start(shell)
        var replies: [Bool] = []

        XCTAssertEqual(shell.mergeQueueTerminateReply { replies.append($0) }, .terminateLater)
        XCTAssertTrue(question.asked.isEmpty, "asked after AppKit hears .terminateLater")
        waitUntil("the question", timeout: 10) { !question.asked.isEmpty }
        XCTAssertTrue(question.asked[0].hasPrefix("A dry-run merge queue is running\nacme/widgets: "), question.asked[0])
        XCTAssertEqual(question.cameForward, 1, "a quit from the Dock while hidden must show the question")
        XCTAssertEqual(shell.mergeQueueTerminateReply { _ in XCTFail("a second quit waits for the first") }, .terminateCancel)

        try XCTUnwrap(question.answer)(false)
        XCTAssertEqual(replies, [false])
        XCTAssertTrue(queue.isRunning, "Keep Running keeps it running")
        queue.stop()
    }

    @MainActor
    func testQuittingStopsTheQueueAndWaitsForAMergeAlreadySent() throws {
        let client = HeldMutationClient(world: readyWorld())
        let shell = makeShell(client)
        let question = recordQuitQuestions(shell)
        let queue = start(shell)
        waitUntil("the merge is sent", timeout: 10) { client.isHoldingMutation }
        var replies: [Bool] = []

        XCTAssertEqual(shell.mergeQueueTerminateReply { replies.append($0) }, .terminateLater)
        waitUntil("the question", timeout: 10) { question.answer != nil }
        XCTAssertTrue(question.asked[0].hasPrefix("A merge queue is running\n"), question.asked[0])
        try XCTUnwrap(question.answer)(true)
        XCTAssertEqual(queue.engine?.phase, .stopping, "a merge can't be taken back: its answer is awaited")
        XCTAssertEqual(replies, [], "Nirux doesn't quit before the merge answers")

        client.release()
        waitUntil("the queue stops once the merge answered", timeout: 10) { !queue.isRunning }
        XCTAssertEqual(replies, [true])
        guard case .stopped(let reason)? = queue.engine?.phase else { return XCTFail("not stopped") }
        XCTAssertTrue(reason.message.contains("Check #52 on GitHub: it may be merged."), reason.message)
    }

    /// Stop Queue and Quit while the checks run leaves nothing GitHub could
    /// merge later: GitHub keeps an armed auto-merge across a writer's push
    /// (probe #978), so an agent's push while Nirux is closed would land,
    /// unconfirmed, once its checks pass. One found on the pull request is
    /// called off first.
    @MainActor
    func testAPushAfterAQuitLandsNothingTheQueueDidNotConfirm() throws {
        var world = waitingWorld()
        world.pullRequests[52] = MQ.pullRequest(52, head: MQ.sha("a"), autoMerge: true)
        let client = FakeQueueClient(world: world)
        let shell = makeShell(client)
        let question = recordQuitQuestions(shell)
        let queue = start(shell)
        waitUntil("the queue waits for the checks", timeout: 10) { queue.waitsBetweenLooks }
        var replies: [Bool] = []

        XCTAssertEqual(shell.mergeQueueTerminateReply { replies.append($0) }, .terminateLater)
        waitUntil("the question", timeout: 10) { question.answer != nil }
        try XCTUnwrap(question.answer)(true)
        waitUntil("the quit", timeout: 10) { replies == [true] }
        XCTAssertEqual(client.mutations, [.disarmAutoMerge(number: 52)], "only the call-off of the auto-merge it found")

        let pushed = MQ.sha("b")
        client.update { world in
            world.push(52, head: pushed)
            world.checks[pushed] = MQ.checks(MQ.checkRun(id: 2))
            world.runAutoMerge(52, as: MQ.sha("m"))
        }
        var pullRequest: MergeQueue.PullRequestSnapshot?
        client.update { pullRequest = $0.pullRequests[52] }
        XCTAssertEqual(pullRequest?.state, .open, "the push isn't merged")
    }

    @MainActor
    func testNoQueueStartsOnceAQuitIsAsked() throws {
        let shell = makeShell(FakeQueueClient(world: waitingWorld(), isDryRun: true))
        _ = recordQuitQuestions(shell)
        let running = start(shell, projectID: "first")
        XCTAssertEqual(shell.mergeQueueTerminateReply { _ in }, .terminateLater)

        // Another project, fully configured: without the guard, its queue would start.
        let space = shell.workspaceStore.createProfile(named: "Gadgets")
        shell.setTeam(true, spaceID: space.id)
        let gadgets = BoardConfig(repository: "acme/gadgets", baseBranch: "main", requiredChecks: ["test"],
                                  postMergeWorkflow: .workflow("nightly.yml"))
        _ = try XCTUnwrap(BoardConfigStore(spaceID: space.id)).save(gadgets)
        let settings = try XCTUnwrap(BoardConfigStore(spaceID: space.id)?.load().queueSettings)
        let confirmation = startable(settings, isDryRun: true)
        let panel = MergeQueueConfirmationPanel(
            projectID: space.id, repository: settings.gitHubRepository, isDryRun: true, numbers: [7]
        )
        panel.show(attachedTo: nil, repository: "acme/gadgets", baseBranch: "main")
        defer { panel.dismiss() }

        shell.confirmMergeQueueStart(confirmation, panel: panel)
        XCTAssertEqual(panel.statusLabel?.stringValue, "Nirux is quitting.")
        XCTAssertNil(shell.mergeQueue(projectID: space.id, repository: settings.gitHubRepository).engine, "nothing started")
        running.stop()
    }

    /// The close button's quit comes from a main-queue block if anything
    /// defers it there: AppKit then waits inside that block, where the main
    /// queue runs nothing else. The question must still come.
    @MainActor
    func testTheQuestionComesWhenTheQuitWaitsInsideAMainQueueBlock() {
        let shell = makeShell(FakeQueueClient(world: waitingWorld(), isDryRun: true))
        let question = recordQuitQuestions(shell)
        let queue = start(shell)
        let asked = Flag()
        let done = expectation(description: "the block ends")
        DispatchQueue.main.async { @MainActor in
            XCTAssertEqual(shell.mergeQueueTerminateReply { _ in }, .terminateLater)
            // AppKit's wait for the answer: a modal-panel run loop, inside this block.
            let deadline = Date().addingTimeInterval(5)
            while question.asked.isEmpty, Date() < deadline {
                RunLoop.main.run(mode: .modalPanel, before: Date().addingTimeInterval(0.02))
            }
            asked.value = !question.asked.isEmpty
            done.fulfill()
        }
        wait(for: [done], timeout: 10)
        XCTAssertTrue(asked.value)
        question.answer?(false)
        queue.stop()
    }

    @MainActor
    private final class Flag {
        var value = false
    }

    @MainActor
    func testTheWindowsCloseButtonQuitsThroughTheOneQuestion() throws {
        let shell = makeShell(FakeQueueClient(world: waitingWorld(), isDryRun: true))
        let question = recordQuitQuestions(shell)
        var quits = 0
        shell.sideEffects.requestQuit = { quits += 1 }
        XCTAssertTrue(shell.mainWindowShouldClose(), "nothing runs: the window closes, and Nirux quits")
        let queue = start(shell)
        waitUntil("the queue waits for the checks between two looks") { queue.waitsBetweenLooks }

        XCTAssertFalse(shell.mainWindowShouldClose(), "the window stays while a queue runs")
        XCTAssertEqual(quits, 1, "and Nirux quits, which asks")
        XCTAssertTrue(question.asked.isEmpty, "the quit asks, not the close button")
        var replies: [Bool] = []
        XCTAssertEqual(shell.mergeQueueTerminateReply { replies.append($0) }, .terminateLater)
        waitUntil("the question", timeout: 10) { question.answer != nil }
        try XCTUnwrap(question.answer)(true)
        XCTAssertFalse(queue.isRunning)
        XCTAssertEqual(replies, [true])
        XCTAssertEqual(question.asked.count, 1, "asked once")
    }
}

/// Answers reads like `FakeQueueClient`, and holds each mutation, off the
/// main thread, until the test releases it: a merge sent and not answered.
final class HeldMutationClient: MergeQueueGitHub, @unchecked Sendable {
    private let reads: FakeQueueClient
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private var holding = false

    init(world: MQ.World) {
        reads = FakeQueueClient(world: world)
    }

    var isDryRun: Bool { false }
    var isHoldingMutation: Bool { lock.withLock { holding } }

    func release() { gate.signal() }

    func read(_ read: MergeQueue.Read, settings: BoardConfig.QueueSettings) -> Result<MergeQueue.ReadResult, GitHub.CLI.Failure> {
        reads.read(read, settings: settings)
    }

    /// Holds a merge only: any other call answers at once.
    func mutate(_ mutation: MergeQueue.Mutation, settings: BoardConfig.QueueSettings) -> MergeQueue.MutationResult {
        guard case .merge = mutation else { return reads.mutate(mutation, settings: settings) }
        lock.withLock { holding = true }
        gate.wait()
        lock.withLock { holding = false }
        return .sent
    }

    func commandLine(_ mutation: MergeQueue.Mutation, settings: BoardConfig.QueueSettings) -> String { "gh \(mutation)" }
}
