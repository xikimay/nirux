import XCTest
@testable import Nirux

/// The queue's files and lock (sections 3.4, 3.5 and 4), and its local
/// preflight on real git repositories.
final class MergeQueueStoreTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nirux-merge-queue-\(UUID().uuidString)")
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let root { try? FileManager.default.removeItem(at: root) }
        super.tearDown()
    }

    func testCadenceRoundTripsAndLegacyStateReadsAsStandard() throws {
        let url = root.appendingPathComponent("queue-state.json")
        let engine = MergeQueue.Engine(settings: MQ.settings(), entries: [], cadence: .batchPostMerge)
        MergeQueue.SavedQueue(engine: engine, dryRun: true, savedAt: Date()).save(to: url)
        XCTAssertEqual(MergeQueue.SavedQueue.load(from: url)?.effectiveCadence, .batchPostMerge)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual(json.removeValue(forKey: "cadence") as? String, "batchPostMerge")
        try JSONSerialization.data(withJSONObject: json).write(to: url)
        XCTAssertEqual(MergeQueue.SavedQueue.load(from: url)?.effectiveCadence, .standard)
    }

    /// Over a file others could read, in a folder left as it is.
    func testTheSavedQueueIsPrivate() throws {
        func permissions(_ url: URL) throws -> Int? {
            try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        }
        let url = root.appendingPathComponent("queue-state.json")
        try Data("{}".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        let folder = try permissions(root)
        MergeQueue.SavedQueue(
            engine: MergeQueue.Engine(settings: MQ.settings(), entries: [], cadence: .standard), dryRun: true, savedAt: Date()
        ).save(to: url)
        XCTAssertNotNil(MergeQueue.SavedQueue.load(from: url))
        XCTAssertEqual(try permissions(url), 0o600)
        XCTAssertEqual(try permissions(root), folder)
    }

    // MARK: Lock

    func testTheLockExcludesASecondHolderUntilReleased() throws {
        let folder = root.appendingPathComponent("locks")
        let first = try XCTUnwrap(MergeQueueLock.acquire(repository: MQ.widgets, folder: folder))
        // Another open of the file, as another process would make.
        XCTAssertNil(MergeQueueLock.acquire(repository: MQ.widgets, folder: folder))
        XCTAssertTrue(MergeQueueLock.isHeld(repository: MQ.widgets, folder: folder))
        // Another repository has its own lock.
        let other = MergeQueueLock.acquire(repository: GitHubRepository(owner: "acme", name: "gadgets"), folder: folder)
        XCTAssertNotNil(other)
        XCTAssertEqual(first.url.lastPathComponent, "acme+widgets.lock")

        first.release()
        XCTAssertFalse(MergeQueueLock.isHeld(repository: MQ.widgets, folder: folder))
        var second = MergeQueueLock.acquire(repository: MQ.widgets, folder: folder)
        XCTAssertNotNil(second)
        // Dropping the holder releases it, as a dying process does.
        second = nil
        XCTAssertNotNil(MergeQueueLock.acquire(repository: MQ.widgets, folder: folder))
    }

    // MARK: Journal

    func testTheJournalIsCappedWithOnePreviousFile() throws {
        var journal = MergeQueue.Journal(url: root.appendingPathComponent("queue.log"))
        journal.maxBytes = 400
        let date = Date(timeIntervalSince1970: 1_790_000_000)
        for index in 0..<12 {
            journal.append([MergeQueue.Journal.line(MergeQueue.Note(number: 52, step: "checks", message: "poll \(index)"), at: date)])
        }
        let current = try String(contentsOf: journal.url, encoding: .utf8)
        let previous = try String(contentsOf: journal.previousURL, encoding: .utf8)
        XCTAssertLessThanOrEqual(current.utf8.count, 400)
        XCTAssertLessThanOrEqual(previous.utf8.count, 400)
        XCTAssertTrue(current.contains("poll 11"))
        XCTAssertFalse(current.contains("poll 0\""))
        let files = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertEqual(Set(files), ["queue.log", "queue.log.1"])
        let attributes = try FileManager.default.attributesOfItem(atPath: journal.url.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)

        let line = try XCTUnwrap(current.split(separator: "\n").last)
        let decoded = try JSONDecoder().decode(MergeQueue.Journal.Line.self, from: Data(line.utf8))
        XCTAssertEqual(decoded.pr, 52)
        XCTAssertEqual(decoded.step, "checks")
        XCTAssertEqual(decoded.time, "2026-09-21T14:13:20Z")
    }

    func testNeitherTheJournalNorTheSavedQueueHoldsAToken() {
        let line = MergeQueue.Journal.line(
            number: 52, step: "merging",
            command: "gh pr merge 52 --repo github.com/acme/widgets --merge --match-head-commit \(MQ.sha("a"))",
            result: "HTTP 401: Bad credentials for ghp_ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 and github_pat_11ABCDEFG0123456789_abcdefghij",
            at: Date()
        )
        XCTAssertFalse(line.result.contains("ghp_"))
        XCTAssertFalse(line.result.contains("github_pat_"))
        XCTAssertEqual(line.result, "HTTP 401: Bad credentials for [token] and [token]")
        XCTAssertTrue(line.command?.contains("--match-head-commit") == true)
        // Stop reasons, saved in queue-state.json, carry gh's messages too.
        let reason = MergeQueue.StopReason(kind: .github, message: "GitHub refused a read: bad token gho_ABCDEFGHIJKLMNOPQRSTUVWXYZ0123")
        XCTAssertEqual(reason.message, "GitHub refused a read: bad token [token]")
    }

    private func journalFiles(dryRun: Bool = false) throws -> MergeQueue.Files {
        let files = try XCTUnwrap(MergeQueue.Files(projectID: "space", repository: MQ.widgets, stateDirectory: root, dryRun: dryRun))
        try FileManager.default.createDirectory(at: files.journal.deletingLastPathComponent(), withIntermediateDirectories: true)
        return files
    }

    func testJournalReadsTheLast200LinesAcrossRotationAndSkipsUnrecognizedRecords() throws {
        let files = try journalFiles()
        let journal = MergeQueue.Journal(url: files.journal)
        let lines = (1...204).map { MergeQueue.Journal.Line(time: "now", pr: $0, step: "checks", result: "ok") }
        journal.append(Array(lines.prefix(201)))
        try FileManager.default.moveItem(at: journal.url, to: journal.previousURL)
        try Data("not json\n{\"futureEvent\":true}\n".utf8).write(to: journal.url)
        journal.append(Array(lines.suffix(3)))
        let handle = try FileHandle(forWritingTo: journal.url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"time\":".utf8))
        try handle.close()
        XCTAssertTrue(files.hasJournal)
        XCTAssertEqual(files.recentEntries().compactMap(\.pr), Array(7...204))
        let dryRun = try journalFiles(dryRun: true)
        XCTAssertFalse(dryRun.hasJournal)
        XCTAssertTrue(dryRun.recentEntries().isEmpty)
    }

    func testJournalReadsOnlyTheByteBudgetAcrossBothFiles() throws {
        let files = try journalFiles(dryRun: true)
        let journal = MergeQueue.Journal(url: files.journal)
        journal.append([.init(time: "then", pr: 1, step: "checks", result: "outside budget"),
                        .init(time: "then", pr: 2, step: "checks", result: String(repeating: "x", count: 180_000)),
                        .init(time: "then", pr: 3, step: "checks", result: "previous")])
        try FileManager.default.moveItem(at: journal.url, to: journal.previousURL)
        journal.append([.init(time: "now", pr: 4, step: "checks", result: String(repeating: "y", count: 160_000))])
        XCTAssertEqual(files.recentEntries().compactMap(\.pr), [3, 4])
        journal.append([.init(time: "now", pr: 5, step: "checks", result: String(repeating: "z", count: 300_000)),
                        .init(time: "now", pr: 6, step: "checks", result: "latest")])
        XCTAssertEqual(files.recentEntries().compactMap(\.pr), [6])
    }

    func testJournalSkipsLinksAndNonRegularFiles() throws {
        let files = try journalFiles()
        let external = root.appendingPathComponent("another-log")
        MergeQueue.Journal(url: external).append([.init(time: "now", pr: 1, step: "queue", result: "elsewhere")])
        try FileManager.default.createSymbolicLink(at: files.journal, withDestinationURL: external)
        XCTAssertEqual(mkfifo(files.journal.appendingPathExtension("1").path, 0o600), 0)
        XCTAssertFalse(files.hasJournal)
        XCTAssertTrue(files.recentEntries().isEmpty)
        let folder = files.journal.deletingLastPathComponent()
        try FileManager.default.removeItem(at: folder)
        let other = root.appendingPathComponent("elsewhere")
        MergeQueue.Journal(url: other.appendingPathComponent(files.journal.lastPathComponent))
            .append([.init(time: "now", pr: 1, step: "queue", result: "outside the repository")])
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: other)
        XCTAssertFalse(files.hasJournal)
        XCTAssertTrue(files.recentEntries().isEmpty)
    }

    func testJournalExportsTheStopAndChronologicalEntriesWithSecretsMaskedAgain() throws {
        let token = "ghp_" + String(repeating: "a", count: 36)
        let engine = MergeQueue.Engine(settings: MQ.settings(), entries: [MQ.entry(52, head: MQ.sha("a"))])
        var saved = MergeQueue.SavedQueue(engine: engine, dryRun: true, savedAt: Date())
        saved.status = .stopped
        saved.current = 0
        // Decode as an old saved file would, bypassing the writer's masking.
        let cause = #"{"kind":"checks","message":"failed TOKEN","url":"https://github.com/acme/widgets/actions/runs/72?token=TOKEN"}"#
        saved.stopReason = try JSONDecoder().decode(MergeQueue.StopReason.self, from: Data(cause.replacingOccurrences(of: "TOKEN", with: token).utf8))
        let journal = MergeQueue.JournalSnapshot(repository: MQ.widgets, dryRun: true, engine: nil, saved: saved, entries: [
            .init(time: "09:00", pr: nil, step: "queue", result: "started"),
            .init(time: "09:01 " + token, pr: 52, step: "checks " + token, command: "gh " + token, result: "failed " + token)
        ])
        XCTAssertEqual(journal.copyText, """
        acme/widgets · Merge Queue Journal · Dry Run
        Stopped: failed [token]
        https://github.com/acme/widgets/actions/runs/72
        09:00 · queue · started
        09:01 [token] · #52 · checks [token] · gh [token] · failed [token]
        """)
        saved.stopReason = .init(kind: .checks, message: "failed", url: "https://github.com/acme/other/actions/runs/72")
        let fallback = MergeQueue.JournalSnapshot(repository: MQ.widgets, dryRun: true, engine: nil, saved: saved, entries: [])
        XCTAssertEqual(fallback.link?.absoluteString, "https://github.com/acme/widgets/pull/52/checks")
    }

    func testStopLinksOnlyOpenPullRequestsAndRunsOfTheConfiguredRepository() {
        let repo = GitHubRepository(host: "git.example", owner: "acme", name: "widgets")
        let base = "https://git.example/acme/widgets/"
        for route in ["pull/2", "pull/2/checks", "pull/2/checks/35", "actions/runs/72/job/11", "checks/44", "runs/12"] {
            XCTAssertEqual(MergeQueue.JournalSnapshot.stopURL(base + route, repository: repo)?.absoluteString, base + route)
        }
        XCTAssertEqual(MergeQueue.JournalSnapshot.stopURL(base + "pull/2/checks?token=private&check_run_id=35", repository: repo)?.query,
                       "check_run_id=35")
        for address in [
            "http://git.example/acme/widgets/pull/2", "https://git.example.evil/acme/widgets/pull/2",
            "https://github.com/acme/widgets/pull/2", "https://git.example:8080/acme/widgets/pull/2",
            "https://user:pass@git.example/acme/widgets/pull/2", "https://git.example/acme/widgets2/pull/2",
            base + "../other/pull/2", base + "pull/%2e%2e", base + "actions/runs/4%2f..", base + "settings",
            base + "pull/2/../../other/pull/1", base + "pull//2", base + "pull/0", base + "actions/runs/nope"
        ] {
            XCTAssertNil(MergeQueue.JournalSnapshot.stopURL(address, repository: repo), address)
        }
    }

    // MARK: Saved state

    func testAQueueSavedWhileRunningReadsAsInterrupted() throws {
        let c = MQ.sha("c")
        var world = MQ.World()
        world.pullRequests[52] = MQ.pullRequest(52, head: MQ.sha("a"))
        world.checks[MQ.sha("a")] = MQ.checks(MQ.checkRun(id: 1))
        var queue = MQ.Harness(entries: [MQ.entry(52, head: MQ.sha("a")), MQ.entry(53, head: MQ.sha("b"))])
        queue.start()
        queue.run(world)
        world.merge(52, as: c)
        world.pushRuns[c] = [MQ.run(10, head: c, status: "in_progress", conclusion: nil)]
        queue.mutated(.sent)
        queue.answer(world)

        let url = root.appendingPathComponent("queue-state.json")
        MergeQueue.SavedQueue(engine: queue.engine, dryRun: false, savedAt: Date()).save(to: url)
        let saved = try XCTUnwrap(MergeQueue.SavedQueue.load(from: url))
        XCTAssertEqual(saved.status, .running)
        XCTAssertEqual(saved.entries[0].step, .waitingForPostMerge(c))

        let interrupted = saved.interrupted()
        XCTAssertEqual(interrupted.status, .stopped)
        XCTAssertEqual(interrupted.stopReason?.kind, .interrupted)
        XCTAssertEqual(interrupted.stopReason?.message, "Interrupted while waiting for the nightly of #52: Nirux quit.")
        XCTAssertEqual(interrupted.entries[0].step, interrupted.stopReason.map { .stopped($0) })
        XCTAssertEqual(interrupted.entries[0].mergeCommit, c)
        XCTAssertEqual(interrupted.entries[1].step, .waiting)
        // A stopped queue stays as it was.
        XCTAssertEqual(interrupted.interrupted(), interrupted)

        // A newer Nirux's file isn't read.
        var newer = saved
        newer.schemaVersion = 2
        newer.save(to: url)
        XCTAssertNil(MergeQueue.SavedQueue.load(from: url))
    }

    /// An older Nirux reads it as a queue that was interrupted; no other stop writes more than before.
    func testAStopForWantOfAnAgreementReadsBack() throws {
        let stop = MergeQueue.StopReason.withheld("A setting is off.")
        let data = try JSONEncoder().encode(stop)
        XCTAssertEqual(try JSONDecoder().decode(MergeQueue.StopReason.self, from: data), stop)
        XCTAssertEqual((try JSONSerialization.jsonObject(with: data) as? [String: Any])?["kind"] as? String, "interrupted")
        XCTAssertTrue(stop.appending("More.").isWithheld)
        let other = MergeQueue.StopReason(kind: .interrupted, message: "Quit.")
        XCTAssertFalse(other.isWithheld)
        XCTAssertFalse(try XCTUnwrap(String(data: try JSONEncoder().encode(other), encoding: .utf8)).contains("withheld"))
        XCTAssertEqual(ProjectBoard.queueStopLabel(stop, workflow: nil), "not allowed")
    }

    func testAnInterruptedMergeSaysWhenItsCallWasSent() {
        var world = MQ.World()
        world.pullRequests[52] = MQ.pullRequest(52, head: MQ.sha("a"))
        world.checks[MQ.sha("a")] = MQ.checks(MQ.checkRun(id: 1))
        var queue = MQ.Harness(entries: [MQ.entry(52, head: MQ.sha("a"))])
        queue.start()
        queue.run(world)
        let saved = MergeQueue.SavedQueue(engine: queue.engine, dryRun: false, savedAt: Date()).interrupted()
        XCTAssertEqual(saved.stopReason?.message, "Interrupted while merging #52: Nirux quit. Its merge of #52 at aaaaaaa "
            + "was sent but not answered: check #52 on GitHub.")
        // gh answered, but GitHub doesn't show the pull request merged yet.
        queue.mutated(.uncertain("timeout"))
        let confirming = MergeQueue.SavedQueue(engine: queue.engine, dryRun: false, savedAt: Date()).interrupted()
        XCTAssertTrue(confirming.stopReason?.message.contains("check #52 on GitHub") == true)

        // A branch update GitHub hasn't applied yet may still land.
        world.behind[MQ.sha("a")] = 1
        var updating = MQ.Harness(entries: [MQ.entry(52, head: MQ.sha("a"))])
        updating.start()
        updating.run(world)
        updating.mutated(.sent)
        let pendingUpdate = MergeQueue.SavedQueue(engine: updating.engine, dryRun: false, savedAt: Date()).interrupted()
        XCTAssertTrue(pendingUpdate.stopReason?.message.contains("Its update-branch #52 from aaaaaaa was sent") == true)
        world.behind = [:]

        // Checked for the merge, but no call sent yet: nothing to check.
        var waiting = MQ.Harness(entries: [MQ.entry(52, head: MQ.sha("a"))])
        world.baseRuns = [MQ.run(77, head: world.mainTip, status: "in_progress", conclusion: nil)]
        waiting.start()
        waiting.answer(world, until: { $0.pendingDelay == 30 })
        let interrupted = MergeQueue.SavedQueue(engine: waiting.engine, dryRun: false, savedAt: Date()).interrupted()
        XCTAssertEqual(interrupted.stopReason?.message, "Interrupted while merging #52: Nirux quit.")
    }

    // MARK: Local preflight

    @MainActor
    private func git(_ arguments: [String], at path: URL) throws {
        _ = try UIFlowHarness.git(arguments, at: path.path)
    }

    @MainActor
    func testTheLocalPreflightFindsTrackedChangesAndUnpushedCommits() throws {
        let repository = root.appendingPathComponent("widgets")
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        try git(["init", "-q", "-b", "main"], at: repository)
        try git(["remote", "add", "origin", "git@github.com:Acme/widgets.git"], at: repository)
        try "one\n".write(to: repository.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        try git(["add", "file.txt"], at: repository)
        try git(["-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-q", "-m", "init"], at: repository)
        let worktree = root.appendingPathComponent("widgets.feat-52")
        try git(["worktree", "add", "-q", "-b", "feat/52", worktree.path], at: repository)
        let head = try UIFlowHarness.git(["rev-parse", "HEAD"], at: worktree.path).trimmingCharacters(in: .whitespacesAndNewlines)

        let client = FakeQueueClient()
        let tools = WorktreeCleanup.Tools()
        func inspect(_ prHead: String) throws -> MergeQueue.LocalInspection {
            try MergeQueue.inspectLocal(folders: [repository.path], branch: "feat/52", head: prHead, settings: MQ.settings(),
                                        client: client, tools: tools).get()
        }

        // At the PR's head, with an untracked handover: clean.
        try "notes\n".write(to: worktree.appendingPathComponent(".claude-handover.md"), atomically: true, encoding: .utf8)
        var inspection = try inspect(head)
        XCTAssertEqual(inspection.worktrees.map(\.problem), [nil])
        XCTAssertEqual(inspection.worktrees.first?.path, worktree.path.comparablePath)
        XCTAssertEqual(Set(inspection.allWorktreePaths),
                       Set([repository.path, worktree.path].map(\.comparablePath)))
        XCTAssertTrue(client.reads.isEmpty)

        // A tracked file changed.
        try "two\n".write(to: worktree.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        XCTAssertEqual(try inspect(head).worktrees.map(\.problem), [.trackedChanges])
        try git(["checkout", "--", "file.txt"], at: worktree)

        // A local commit: only GitHub can say whether it is pushed.
        try git(["-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-q", "--allow-empty", "-m", "local"],
                at: worktree)
        let local = try UIFlowHarness.git(["rev-parse", "HEAD"], at: worktree.path).trimmingCharacters(in: .whitespacesAndNewlines)
        let compare = MergeQueue.Read.compare(base: head, head: local)
        client.update { $0.compares[compare] = MergeQueue.Comparison(status: "ahead", aheadBy: 1, behindBy: 0, baseCommit: head) }
        XCTAssertEqual(try inspect(head).worktrees.map(\.problem), [.unpushed])
        client.update { $0.compares[compare] = .some(nil) }
        XCTAssertEqual(try inspect(head).worktrees.map(\.problem), [.unpushed])
        // The local branch only lacks the queue's own update: fine.
        client.update { $0.compares[compare] = MergeQueue.Comparison(status: "behind", aheadBy: 0, behindBy: 1, baseCommit: head) }
        inspection = try inspect(head)
        XCTAssertEqual(inspection.worktrees.map(\.problem), [nil])
        XCTAssertEqual(client.reads.last, compare)

        // A checkout git can't list fails closed.
        let failingGit = root.appendingPathComponent("git")
        try "#!/bin/sh\ncase \"$*\" in *\"worktree list\"*) exit 128;; esac\nexec /usr/bin/git \"$@\"\n"
            .write(to: failingGit, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: failingGit.path)
        var unlistable = tools
        unlistable.gitPath = failingGit.path
        let unlisted = try MergeQueue.inspectLocal(folders: [worktree.path], branch: "feat/52", head: head,
                                                   settings: MQ.settings(), client: client, tools: unlistable).get()
        XCTAssertEqual(unlisted.worktrees.map(\.problem), [.unreadable("git couldn’t list its worktrees")])

        // A folder holding a bare repository and its worktrees is no
        // checkout of its own.
        let layout = root.appendingPathComponent("gadgets")
        try FileManager.default.createDirectory(at: layout, withIntermediateDirectories: true)
        try git(["clone", "-q", "--bare", repository.path, layout.appendingPathComponent(".bare").path], at: root)
        try "gitdir: ./.bare\n".write(to: layout.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        try git(["worktree", "add", "-q", layout.appendingPathComponent("main").path, "main"], at: layout)
        let bare = try MergeQueue.inspectLocal(folders: [layout.path], branch: "feat/52", head: head,
                                               settings: MQ.settings(), client: client, tools: tools).get()
        XCTAssertTrue(bare.worktrees.isEmpty, "\(bare.worktrees)")

        // Another branch, or another repository: no worktree to check.
        XCTAssertTrue(try MergeQueue.inspectLocal(folders: [repository.path], branch: "feat/53", head: head,
                                                  settings: MQ.settings(), client: client, tools: tools).get().worktrees.isEmpty)
        XCTAssertTrue(MergeQueue.unpushed(nil))
    }

    func testAWorkspaceInANestedWorktreeBelongsToThatOne() {
        let roots = ["/w/repo"]
        let all = ["/w/repo", "/w/repo/.claude/worktrees/x"]
        XCTAssertTrue(MergeQueue.isInside("/w/repo/Sources", roots: roots, allWorktrees: all))
        XCTAssertFalse(MergeQueue.isInside("/w/repo/.claude/worktrees/x/Sources", roots: roots, allWorktrees: all))
        XCTAssertFalse(MergeQueue.isInside("/w/repo-other", roots: roots, allWorktrees: all))
    }
}
