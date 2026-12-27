import XCTest
@testable import Nirux

/// A space's bricks against a real repository: the recheck, the proofs a
/// proposal needs, corrections, the switch, Codex's start, the receiver.
final class SpaceKnowledgeTests: XCTestCase {
    private var root: URL!
    private var state: URL { root.appendingPathComponent("state") }
    private var repo: URL { root.appendingPathComponent("repo") }
    private let spaceID = "space-1"
    /// Each git read's bound, far past any runner's git: the tests read the
    /// result, not the machine's speed.
    private let gitTimeout: TimeInterval = 120

    override func setUpWithError() throws {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("space-knowledge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        // Anchors keep symlinks resolved, /private included.
        let real = try XCTUnwrap(realpath(temporary.path, nil))
        defer { free(real) }
        root = URL(fileURLWithPath: String(cString: real))
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git("init", "-q", "-b", "main")
        try commit("Sources/Views/Glass.swift", "/// AppKit owns a view's backing\n/// layer: it rewrites its transform.\nfunc glass() {}\n",
                   message: "Merge pull request #12 from me/glass")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    @discardableResult
    private func git(_ arguments: String...) throws -> String {
        let result = GitWorktree.gitRunFull(arguments, cwd: repo.path, timeout: 30, environment: [
            "GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "test@example.invalid",
            "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "test@example.invalid", "GIT_CONFIG_GLOBAL": "/dev/null"
        ])
        guard result.status == 0 else { throw NSError(domain: "git", code: Int(result.status), userInfo: [NSLocalizedDescriptionKey: result.stderr]) }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func commit(_ path: String, _ text: String, message: String) throws {
        let url = repo.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        try git("add", "-A")
        try git("commit", "-q", "-m", message)
    }

    private var anchor: SpaceAnchor { .repository(commonDir: repo.appendingPathComponent(".git").path, topLevel: nil) }
    private var store: KnowledgeStore { SpaceKnowledge.store(spaceID: spaceID, stateDirectory: state)! }

    private func brick(proofs: [Proof] = [.text(path: "Sources/Views/Glass.swift", text: "backing layer: it rewrites"), .pullRequest(12)],
                       paths: [String] = ["Sources/Views/**"]) -> KnowledgeBrick {
        KnowledgeBrick(
            sentence: "AppKit rewrites a view's backing layer: its transform, clip and size.", subject: "backing layer",
            scope: .init(anchor: anchor.key!, name: "repo", paths: paths), proofs: proofs, proposedBy: "the Lead", validatedAt: 10
        )
    }

    /// Writes \`brick\` as validated, as the panel does.
    @discardableResult
    private func validated(_ brick: KnowledgeBrick) throws -> String {
        let id = try store.add(brick)
        var loaded = store.load()
        loaded.state.bricks[id] = BrickState()
        try store.save(loaded.state, now: 10)
        return id
    }

    @discardableResult
    private func recheck(serves: Bool = true, at now: TimeInterval) -> SpaceKnowledge.Pass {
        SpaceKnowledge.recheck(spaceID: spaceID, serves: serves, now: now, stateDirectory: state)
    }

    @discardableResult
    private func kept(_ sentence: String = "The filters are K120/30 B7.", subject: String = "filters") throws -> String {
        try validated(KnowledgeBrick(
            sentence: sentence, subject: subject, scope: .space, proofs: [.typed(quote: "Keep this", day: "2026-12-04")], proposedBy: "Codex",
            validatedAt: Date().timeIntervalSince1970
        ))
    }

    private var served: [String] { ServedKnowledge.read(store.servedURL)?.bricks.map(\.id) ?? [] }

    // MARK: Recheck

    func testAProofThatStopsHoldingOnTheBaseBranchClosesItsBrick() throws {
        let id = try validated(brick())
        XCTAssertEqual(recheck(at: 100), SpaceKnowledge.Pass())
        XCTAssertEqual(served, [id])
        XCTAssertEqual(store.load().state.checkedTips[anchor.key!], try git("rev-parse", "HEAD"))
        try commit("Sources/Views/Glass.swift", "func glass() {}\n", message: "Drop the comment")
        XCTAssertEqual(recheck(at: 200).closed, [], "a first failure may be a blip")
        XCTAssertEqual(served, [], "a failing brick reaches no agent")
        try commit("README.md", "hello\n", message: "Readme")
        XCTAssertEqual(recheck(at: 300).closed, [id])
        guard case .closed(let why)? = store.load().status(of: id, now: 201, macOS: SpaceKnowledge.macOS) else { return XCTFail("still open") }
        XCTAssertTrue(why.contains("no longer says"), why)
        XCTAssertEqual(served, [], "a closed brick reaches no agent")
    }

    /// Undo reopens a brick the checks left out while it was closed.
    func testABrickReopenedIsCheckedAlone() throws {
        let held = try validated(brick())
        let failing = try validated(brick(proofs: [.text(path: "Sources/Views/Glass.swift", text: "gone long ago")]))
        recheck(at: 100)
        let start = store.load()
        XCTAssertEqual(start.state(of: failing).failedAt, 100)

        var retired = start
        XCTAssertTrue([held, failing].allSatisfy { retired.close($0, because: "Retired by you.", now: 200) })
        try commit("Sources/Views/Glass.swift", "func glass() {}\n", message: "Drop the comment")
        let undone = SpaceKnowledge.checkingReopened(start, since: retired, now: 300)
        XCTAssertEqual(undone.state(of: held).failedAt, 300, "its proof broke meanwhile")
        XCTAssertNil(undone.state(of: held).closedAt)
        XCTAssertEqual(undone.state(of: failing), start.state(of: failing), "the failure it had isn’t counted twice")

        retired = start
        XCTAssertTrue(retired.close(held, because: "Retired by you.", now: 200))
        XCTAssertEqual(SpaceKnowledge.checkingReopened(start, since: retired, now: 300).state(of: failing), start.state(of: failing), "it wasn’t reopened")
    }

    func testABrickIsCheckedAgainWhenItsBaseMovesOrOnceADay() throws {
        let id = try validated(brick())
        recheck(at: 100)
        recheck(at: 200)
        XCTAssertEqual(store.load().state(of: id).checkedAt, 100, "same tip, same day: nothing to check")
        try commit("README.md", "hello\n", message: "Readme")
        recheck(at: 300)
        XCTAssertEqual(store.load().state(of: id).checkedAt, 300)
        recheck(at: 300 + SpaceKnowledge.dailyInterval)
        XCTAssertEqual(store.load().state(of: id).checkedAt, 300 + SpaceKnowledge.dailyInterval)
    }

    func testAProposalNeedsProofsThatHoldNow() throws {
        try commit("Sources/Model/Store.swift", "struct Store {}\n", message: "Store a thing (#14)")
        try commit("Sources/Model/Train.swift", "struct Train {}\n", message: "Merge #15 (feat/train) into the train")
        func problem(_ proofs: [Proof]) -> String? {
            SpaceKnowledge.proofProblem(of: brick(proofs: proofs), anchor: anchor, now: Date().timeIntervalSince1970, gitTimeout: gitTimeout)
        }
        XCTAssertNil(problem([.pullRequest(12), .pullRequest(14), .pullRequest(15), .commit(try git("rev-parse", "HEAD~2"))]))
        XCTAssertNil(problem([.test(path: "Sources/Views/Glass.swift", name: "glass"), .file(path: "Sources/Model")]))
        XCTAssertTrue(problem([.pullRequest(13)])?.contains("PR #13") == true)
        XCTAssertTrue(problem([.commit("deadbeefdeadbeef")])?.contains("commit deadbee") == true)
        XCTAssertTrue(problem([.file(path: "Sources/Gone.swift")])?.contains("is gone") == true)
        XCTAssertTrue(problem([.said(quote: "keep it", day: "2999-01-01")])?.contains("past day") == true)
        XCTAssertNil(problem([.said(quote: "keep it", day: "2026-11-01")]))
    }

    func testABareRepositoryIsCheckedThroughItsGitDir() throws {
        let bare = root.appendingPathComponent("bare.git")
        try git("clone", "-q", "--bare", repo.path, bare.path)
        let anchor = SpaceAnchor.repository(commonDir: bare.path, topLevel: nil)
        XCTAssertNil(anchor.folder, "no main checkout to run git in")
        XCTAssertNil(SpaceKnowledge.proofProblem(of: brick(), anchor: anchor, now: Date().timeIntervalSince1970, gitTimeout: gitTimeout))
        XCTAssertNotNil(SpaceKnowledge.proofProblem(
            of: brick(proofs: [.pullRequest(13)]), anchor: anchor, now: Date().timeIntervalSince1970, gitTimeout: gitTimeout
        ))
        // Its HEAD names its default branch, whatever it is called.
        try git("--git-dir=" + bare.path, "branch", "-q", "-m", "main", "trunk")
        XCTAssertEqual(SpaceKnowledge.baseTip(gitDir: bare.path, timeout: gitTimeout), .at(try git("rev-parse", "HEAD")))
        try git("branch", "-q", "-m", "main", "trunk")
        XCTAssertEqual(SpaceKnowledge.baseTip(gitDir: repo.appendingPathComponent(".git").path, timeout: gitTimeout), .missing,
                       "a checkout's HEAD follows its branch")
    }

    /// A git that doesn't answer leaves the base branch unknown, and a
    /// proposal free to try again; only one that answers can find none.
    func testABaseBranchGitDidntAnswerForIsntMissing() throws {
        let head = repo.appendingPathComponent(".git/HEAD")
        let kept = try Data(contentsOf: head)
        // A pipe nothing writes to: git waits on it, as a starved git would.
        try FileManager.default.removeItem(at: head)
        XCTAssertEqual(mkfifo(head.path, 0o644), 0)
        XCTAssertEqual(SpaceKnowledge.proofProblem(of: brick(), anchor: anchor, now: Date().timeIntervalSince1970, gitTimeout: 1),
                       "Nirux couldn’t read the branches of repo: git didn’t answer in time. Try again later.")
        XCTAssertNil(SpaceKnowledge.resolvingCommits(of: brick(proofs: [.commit("abc1234")]), anchor: anchor, gitTimeout: 1),
                     "a commit isn't kept short for want of an answer")
        try FileManager.default.removeItem(at: head)
        try kept.write(to: head)
        try git("branch", "-q", "-m", "main", "trunk")
        XCTAssertEqual(SpaceKnowledge.proofProblem(of: brick(), anchor: anchor, now: Date().timeIntervalSince1970, gitTimeout: gitTimeout),
                       "Nirux finds no base branch in repo to check the proofs at: origin’s default branch, or main or master.")
    }

    /// git's own answers: an empty repository has no base branch yet; one
    /// gone, locked or broken is said so, with nothing to try again.
    func testAnEmptyGoneLockedOrBrokenRepositoryIsSaidSo() throws {
        let empty = root.appendingPathComponent("empty.git").path
        try git("init", "-q", "--bare", empty)
        XCTAssertEqual(SpaceKnowledge.baseTip(gitDir: empty, timeout: gitTimeout), .missing, "a HEAD on no commit yet")
        let gone = root.appendingPathComponent("gone.git").path
        XCTAssertEqual(SpaceKnowledge.baseTip(gitDir: gone, timeout: gitTimeout), .unreadable("\(gone) is gone."))
        let locked = root.appendingPathComponent("locked").path
        try FileManager.default.createDirectory(atPath: locked, withIntermediateDirectories: false, attributes: [.posixPermissions: 0])
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked) }
        XCTAssertEqual(SpaceKnowledge.baseTip(gitDir: locked, timeout: gitTimeout), .unreadable("git can’t run in \(locked)."))
        let broken = root.appendingPathComponent("broken").path
        try FileManager.default.createDirectory(atPath: broken, withIntermediateDirectories: false)
        XCTAssertEqual(SpaceKnowledge.baseTip(gitDir: broken, timeout: gitTimeout), .unreadable("git failed (fatal: not a git repository: '\(broken)')."))
        // git's error, not the advice after it, nor a warning before it.
        let dubious = "fatal: detected dubious ownership in repository at '/x'\nTo add an exception for this directory, call:\n\n\tgit config --global --add safe.directory /x\n"
        XCTAssertEqual(SpaceKnowledge.errorLine(in: Data(dubious.utf8)), "fatal: detected dubious ownership in repository at '/x'")
        XCTAssertEqual(SpaceKnowledge.errorLine(in: Data("warning: ignoring a ref\nerror: bad object HEAD\n".utf8)), "error: bad object HEAD")
    }

    func testCorrectionsInTwoTasksMakeItsBrickSuspectUntilTheUserConfirmsIt() throws {
        let id = try validated(brick())
        recheck(at: 100)
        try FileManager.default.createDirectory(at: store.folder, withIntermediateDirectories: true)
        func correct(in task: String, at time: TimeInterval) {
            KnowledgeUse.append([KnowledgeUse(time: time, brick: id, kind: .corrected, task: task, agent: "claude")], in: store)
        }
        correct(in: "w1", at: 150)
        correct(in: "w1", at: 160)
        XCTAssertEqual(recheck(at: 200).suspected, [], "one task's corrections are recorded, not acted on")
        XCTAssertEqual(served, [id])
        correct(in: "w2", at: 210)
        XCTAssertEqual(recheck(at: 220).suspected, [id])
        XCTAssertEqual(served, [])
        var loaded = store.load()
        XCTAssertTrue(loaded.reconfirm(id, now: 300, macOS: SpaceKnowledge.macOS))
        try store.save(loaded.state, now: 300)
        correct(in: "w3", at: 310)
        XCTAssertEqual(recheck(at: 400), SpaceKnowledge.Pass(), "corrections before the confirmation no longer count")
        XCTAssertEqual(served, [id])
    }

    func testAgentsFlaggingABrickWrongCountLikeCorrections() throws {
        let id = try validated(brick())
        recheck(at: 100)
        try KnowledgeFlag.append(KnowledgeFlag(time: 140, kind: .error, brick: id, about: "clip", text: "never had it", evidence: nil, task: "lead"), in: store)
        KnowledgeUse.append([KnowledgeUse(time: 145, brick: id, kind: .got, task: "w1", agent: "claude")], in: store)
        try KnowledgeFlag.append(KnowledgeFlag(time: 150, kind: .error, brick: id, about: "clip", text: "the code sets bounds", evidence: nil, task: "w1"), in: store)
        try KnowledgeFlag.append(KnowledgeFlag(time: 151, kind: .gap, brick: nil, about: "train", text: "riders are inner merges", evidence: nil, task: "w2"), in: store)
        XCTAssertEqual(recheck(at: 200).suspected, [], "one task's flag counts, a task that never had it doesn't, a gap names no brick")
        KnowledgeUse.append([KnowledgeUse(time: 210, brick: id, kind: .corrected, task: "w2", agent: "claude")], in: store)
        XCTAssertEqual(recheck(at: 220).suspected, [id])
        guard case .suspect(let why)? = store.load().status(of: id, now: 221, macOS: SpaceKnowledge.macOS) else { return XCTFail("not suspect") }
        XCTAssertTrue(why.hasPrefix("You and agents"), why)
    }

    func testAgentsAloneNeedThreeTasksToMakeABrickSuspect() throws {
        let id = try validated(brick())
        recheck(at: 100)
        for (index, task) in ["w1", "w2", "w3"].enumerated() {
            KnowledgeUse.append([KnowledgeUse(time: 110 + Double(index), brick: id, kind: .got, task: task, agent: "agy")], in: store)
            try KnowledgeFlag.append(KnowledgeFlag(time: 120 + Double(index), kind: .contradiction, brick: id, about: "clip",
                                                   text: "the code disagrees", evidence: nil, task: task), in: store)
            XCTAssertEqual(recheck(at: 200 + Double(index)).suspected, index == 2 ? [id] : [], "after \(index + 1) task(s)")
        }
    }

    func testAnUnansweredCheckIsTriedAgainAtTheNextPass() throws {
        // Nothing listens on port 9: the page can't be read.
        let id = try validated(brick(proofs: [.file(path: "Sources/Views/Glass.swift"), .page(url: "https://127.0.0.1:9/glass", quote: "a quote of the page")]))
        recheck(at: SpaceKnowledge.dailyInterval + 100)
        let state = store.load().state
        XCTAssertNil(state.checkedTips[anchor.key!], "the base isn't recorded as checked")
        XCTAssertNil(state.dailyChecks?[anchor.key!], "nor the daily check")
        XCTAssertEqual(store.load().status(of: id, now: SpaceKnowledge.dailyInterval + 101, macOS: SpaceKnowledge.macOS), .open)
    }

    func testOnlyAMissingCommitIsOffTheBranchAndProposalsKeepFullSHAs() throws {
        let head = try git("rev-parse", "HEAD")
        let resolved = SpaceKnowledge.resolvingCommits(of: brick(proofs: [.commit(String(head.prefix(8)))]), anchor: anchor, gitTimeout: gitTimeout)
        XCTAssertEqual(resolved?.proofs, [.commit(head)])
        let gitDir = repo.appendingPathComponent(".git").path
        XCTAssertEqual(SpaceKnowledge.repositorySource(gitDir: gitDir, tip: head, readsPages: false).hasCommit(String(repeating: "ab", count: 20)), false)
        let notARepository = root.appendingPathComponent("empty")
        try FileManager.default.createDirectory(at: notARepository, withIntermediateDirectories: true)
        XCTAssertNil(SpaceKnowledge.repositorySource(gitDir: notARepository.path, tip: head, readsPages: false).hasCommit(head), "a git error says nothing")
    }

    func testTurningTheSwitchOffTakesBackWhatAgentsGet() throws {
        let id = try validated(brick())
        recheck(at: 100)
        XCTAssertEqual(served, [id])
        let before = store.load().state
        recheck(serves: false, at: 200)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.servedURL.path))
        XCTAssertEqual(store.load().state, before)
    }

    // MARK: Codex

    func testCodexGetsAtItsStartTheBricksOfFilesItsBranchChanges() throws {
        try validated(brick())
        recheck(at: Date().timeIntervalSince1970)
        try git("checkout", "-q", "-b", "task")
        try Data("notes\n".utf8).write(to: repo.appendingPathComponent("NOTES.md"))
        XCTAssertEqual(SpaceKnowledge.writeCodexInstructions(
            spaceID: spaceID, task: "w1", launchDirectory: repo.path, withBrief: false, gitTimeout: gitTimeout, stateDirectory: state
        ), [])
        try Data("func glass() { }\n".utf8).write(to: repo.appendingPathComponent("Sources/Views/Glass.swift"))
        let brief = try XCTUnwrap(SpaceBrief.briefURL(spaceID: spaceID, stateDirectory: state))
        try Data("- Keep it short.".utf8).write(to: brief)
        XCTAssertEqual(SpaceKnowledge.writeCodexInstructions(
            spaceID: spaceID, task: "w1", launchDirectory: repo.path, withBrief: true, gitTimeout: gitTimeout, stateDirectory: state
        ).count, 1)
        let file = SpaceKnowledge.codexFile(in: store, task: "w1").path
        let text = try String(contentsOfFile: file, encoding: .utf8)
        XCTAssertTrue(text.hasPrefix("\"# Space brief"), "one TOML string, the brief first")
        XCTAssertTrue(text.contains("Keep it short."))
        XCTAssertTrue(text.contains("about the files this branch changes"))
        XCTAssertTrue(text.contains("AppKit rewrites a view's backing layer"))
        XCTAssertEqual(KnowledgeUse.load(in: store).map(\.agent), ["codex"])

        // Closed since: a restarted column replays the launch naming this file.
        try git("checkout", "-q", "main")
        try git("stash", "push", "-q", "-u", "-m", "space-knowledge-test")
        try commit("Sources/Views/Glass.swift", "func glass() {}\n", message: "Drop the comment")
        recheck(at: Date().timeIntervalSince1970 + 1)
        let replayed = try String(contentsOfFile: file, encoding: .utf8)
        XCTAssertTrue(replayed.contains("Keep it short."))
        XCTAssertFalse(replayed.contains("backing layer"), replayed)
    }

    /// Its first turn can't miss them: they are there before the branch is
    /// read, and stay when a restarted column replays its launch.
    func testCodexGetsTheSpacesFactsAtOnce() throws {
        let fact = try kept()
        let file = try validated(brick())
        recheck(at: Date().timeIntervalSince1970)
        let now = Date().timeIntervalSince1970
        func text() throws -> String { try String(contentsOf: SpaceKnowledge.codexFile(in: store, task: "w1"), encoding: .utf8) }
        XCTAssertEqual(try SpaceKnowledge.writeCodexFile(in: store, task: "w1", withBrief: false, now: now), [fact])
        XCTAssertTrue(try text().contains("[\(fact)] The filters are K120/30 B7. (proof: the user, 2026-12-04)"))
        XCTAssertEqual(KnowledgeUse.load(in: store), [], "not started yet")

        try git("checkout", "-q", "-b", "task")
        try Data("func glass() { }\n".utf8).write(to: repo.appendingPathComponent("Sources/Views/Glass.swift"))
        let given = SpaceKnowledge.writeCodexInstructions(
            spaceID: spaceID, task: "w1", launchDirectory: repo.path, withBrief: false, gitTimeout: gitTimeout, stateDirectory: state
        )
        XCTAssertEqual(given, [fact, file])
        XCTAssertTrue(try text().contains("The filters are") && text().contains("backing layer"))
        XCTAssertEqual(KnowledgeUse.load(in: store).map(\.brick), given)

        let newer = try kept("The van is blue.", subject: "van")
        recheck(at: now + 1)
        XCTAssertTrue(try text().contains("[\(newer)]") && text().contains("[\(fact)]"))
        recheck(serves: false, at: now + 2)
        XCTAssertEqual(try text(), "\"\"", "the space's switch is off")
    }

    /// An Antigravity conversation leaves one where nothing is served too.
    func testOldSessionRecordsGoWithTheSwitchOff() throws {
        let record = KnowledgeSession.url(in: store.sessionsFolder, agent: "agy", session: UUID().uuidString.lowercased(), subagent: nil)
        _ = KnowledgeSession.update(record) { _ in }
        let now = Date().timeIntervalSince1970
        recheck(serves: false, at: now)
        XCTAssertTrue(FileManager.default.fileExists(atPath: record.path))
        recheck(serves: false, at: now + 8 * 86_400)
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.path))
    }

    // MARK: The receiver

    /// What the installed hook of `agent` prints for `payload`, run by
    /// `launcher` or by this process.
    private func receive(
        _ payload: [String: Any], from agent: [String] = ["claude"], under launcher: [String] = [], environment: [String: String] = [:]
    ) throws -> [String: Any]? {
        let process = Process()
        let line = launcher + [try niruxExecutable(), "--hook"] + agent
        process.executableURL = URL(fileURLWithPath: line[0])
        process.environment = [
            "NIRUX_STATE_DIR": state.path, "NIRUX_AGENT_UUID": "uuid-1", "NIRUX_PROFILE_ID": spaceID, "NIRUX_WORKSPACE_ID": "w1",
            "HOME": root.path, "PATH": "/usr/bin:/bin"
        ].merging(environment) { $1 }
        let input = try JSONSerialization.data(withJSONObject: payload)
        let isCodex = agent == ["codex"]
        process.arguments = line.dropFirst() + (isCodex ? [String(decoding: input, as: UTF8.self)] : [])
        let stdin = Pipe()
        let stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        try process.run()
        if !isCodex { stdin.fileHandleForWriting.write(input) }
        try stdin.fileHandleForWriting.close()
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return output.isEmpty ? nil : try XCTUnwrap(JSONSerialization.jsonObject(with: output) as? [String: Any])
    }

    private func context(_ answer: [String: Any]?, at event: String) -> String? {
        let specific = answer?["hookSpecificOutput"] as? [String: Any]
        return specific?["hookEventName"] as? String == event ? specific?["additionalContext"] as? String : nil
    }

    func testTheReceiverHandsClaudeTheBrickAboutTheFileItRead() throws {
        try validated(brick())
        recheck(at: Date().timeIntervalSince1970)
        let payload: [String: Any] = [
            "hook_event_name": "PostToolUse", "session_id": "s1", "tool_name": "Read", "cwd": repo.path,
            "tool_input": ["file_path": "Sources/Views/Glass.swift"], "tool_use_id": "t1"
        ]
        XCTAssertTrue(try context(receive(payload), at: "PostToolUse")?.contains("AppKit rewrites a view's backing layer") == true)
        XCTAssertEqual(KnowledgeUse.load(in: store).map(\.task), ["w1"])
        XCTAssertNil(try receive(payload), "once per session")
    }

    func testClaudeAndItsSubagentsStartWithTheSpacesFacts() throws {
        let fact = try kept()
        recheck(at: Date().timeIntervalSince1970)
        let session = try receive(["hook_event_name": "SessionStart", "session_id": "s1", "source": "startup", "cwd": repo.path])
        XCTAssertTrue(context(session, at: "SessionStart")?.contains("[\(fact)] The filters are K120/30 B7.") == true)
        let subagent = try receive(["hook_event_name": "SubagentStart", "session_id": "s1", "agent_id": "a1", "agent_type": "Explore", "cwd": repo.path])
        XCTAssertEqual(context(subagent, at: "SubagentStart"), context(session, at: "SessionStart"))
        let events = try String(contentsOf: state.appendingPathComponent("hook-events.jsonl"), encoding: .utf8)
        XCTAssertTrue(events.contains(#""subagentStart""#), "the row shows it at work")
        XCTAssertEqual(KnowledgeUse.load(in: store).map(\.brick), [fact], "one task")
    }

    /// Claude reads one answer of a hook.
    func testSeveralContextsAreOneAnswer() throws {
        let answers = [KnowledgeHook.claudeContext("One", at: "SessionStart"), nil, KnowledgeHook.claudeContext("Two", at: "SessionStart")]
        let joined = try XCTUnwrap(AgentHookCLI.contexts(answers, at: "SessionStart"))
        XCTAssertEqual(context(try JSONSerialization.jsonObject(with: joined) as? [String: Any], at: "SessionStart"), "One\n\nTwo")
        XCTAssertNil(AgentHookCLI.contexts([nil, nil], at: "SessionStart"))
    }

    /// The conversation the user types in learns how to keep a fact, its
    /// subagents and `agy -p` don't; each gets the facts before its first
    /// model call.
    func testAntigravityStartsWithTheSpacesFactsAndAWayToKeepOne() throws {
        let (user, subagent) = (UUID().uuidString.lowercased(), UUID().uuidString.lowercased())
        func given(_ conversation: String, root: String? = nil, under launcher: [String] = []) throws -> [String] {
            let answer = try receive([
                "hookEventName": "PreInvocation", "conversationId": conversation, "rootConversationId": root ?? user, "invocationNum": 0,
                "lastUserInput": "The filters are K120/30 B7", "cwd": repo.path
            ], from: ["claude", "--agy"], under: launcher)
            return (answer?["injectSteps"] as? [[String: Any]] ?? []).compactMap { ($0["systemMessage"] as? [String: Any])?["systemMessage"] as? String }
        }
        let told = try given(user)
        XCTAssertTrue(told.count == 1 && told[0].contains("/Nirux' --keep-fact \(user) <<'END'\n"), "in a space that holds no fact yet too: \(told)")
        XCTAssertEqual(try given(subagent), [])
        let fact = try kept()
        recheck(at: Date().timeIntervalSince1970)
        let headless = UUID().uuidString.lowercased()
        for answer in [try given(subagent), try given(headless, root: headless, under: ["/usr/bin/perl", "-e", "shift; system @ARGV", "--", "-p"])] {
            XCTAssertTrue(answer.count == 1 && answer[0].contains("[\(fact)] The filters are K120/30 B7."), "\(answer)")
        }
        XCTAssertEqual(KnowledgeUse.load(in: store).map(\.kind), [.got, .got], "an agent wrote those")
        XCTAssertEqual(try given(user).count, 1)
        XCTAssertEqual(try given(user), [])
        XCTAssertEqual(KnowledgeUse.load(in: store).map(\.kind), [.got, .got, .got, .repeated, .repeated])
    }

    func testAPromptAnAgentGivesToClaudeIsNotTheUsers() throws {
        let fact = try kept()
        recheck(at: Date().timeIntervalSince1970)
        let prompt = "Order them.\nThe filters are K120/30 B7"
        let runs: [(entry: String, launchedWith: String, kinds: [KnowledgeUse.Kind])] = [
            ("sdk-cli", "", []), ("cli", prompt, []), ("cli", "Order them.", [.repeated])
        ]
        for run in runs {
            XCTAssertNil(try receive(
                ["hook_event_name": "UserPromptSubmit", "session_id": "s1", "prompt": prompt, "cwd": repo.path],
                under: ["/usr/bin/perl", "-e", "shift; system @ARGV", "--", run.launchedWith], environment: ["CLAUDE_CODE_ENTRYPOINT": run.entry]
            ))
            let uses = KnowledgeUse.load(in: store)
            XCTAssertTrue(uses.map(\.kind) == run.kinds && uses.allSatisfy { $0.brick == fact }, "\(run)")
        }
    }

    /// Nirux types a parent agent's words with no mark of its own.
    func testWhatAnAgentTellsATaskIsNotTheUsers() throws {
        let fact = try kept()
        recheck(at: Date().timeIntervalSince1970)
        let told = MissionEvent(
            id: "e", missionID: "m", childWorkspaceID: "w1", childAgentUUID: "uuid-1", kind: .instruction,
            message: "Order them:\r\nthe filters are K120/30 B7 ", timestamp: 1
        )
        let mission = Mission(
            id: "m", parentWorkspaceID: "lead", parentAgentUUID: "l", childWorkspaceID: "w1", childAgentUUID: "uuid-1", childAgentKind: "claude",
            branch: "b", status: .active, createdAt: 0, updatedAt: 0, events: [told]
        )
        try JSONEncoder().encode([mission]).write(to: MissionStore.fileURL(in: state))
        for (prompt, bricks) in [("Order them:\nthe filters are K120/30 B7", []), ("The filters are K120/30 B7", [fact])] {
            _ = try receive(["hook_event_name": "UserPromptSubmit", "session_id": "s1", "prompt": prompt, "cwd": repo.path])
            XCTAssertEqual(KnowledgeUse.load(in: store).map(\.brick), bricks, prompt)
        }
    }

    /// Codex tells of the turns of its subagents and of `codex exec` too:
    /// what those are told, an agent wrote.
    func testOnlyTheUsersCodexThreadSaysAFactAgain() throws {
        let fact = try kept()
        recheck(at: Date().timeIntervalSince1970)
        let sessions = root.appendingPathComponent("codex-home/sessions/2026/12/26")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        func says(from source: Any?) throws -> [KnowledgeUse.Kind] {
            let thread = UUID().uuidString.lowercased()
            if let source {
                let meta: [String: Any] = ["type": "session_meta", "payload": ["id": thread, "cwd": repo.path, "source": source]]
                try JSONSerialization.data(withJSONObject: meta).write(to: sessions.appendingPathComponent("rollout-2026-12-26T09-30-00-\(thread).jsonl"))
            }
            let before = KnowledgeUse.load(in: store).count
            XCTAssertNil(try receive(
                ["type": "agent-turn-complete", "thread-id": thread, "input-messages": ["I told you: the filters are K120/30 B7"]],
                from: ["codex"], environment: ["CODEX_HOME": root.appendingPathComponent("codex-home").path]
            ))
            let since = KnowledgeUse.load(in: store).dropFirst(before)
            XCTAssertTrue(since.allSatisfy { $0.brick == fact && $0.agent == "codex" })
            return since.map(\.kind)
        }
        XCTAssertEqual(try says(from: "cli"), [.repeated])
        for other in [["subagent": "review"], "exec", nil] as [Any?] { XCTAssertEqual(try says(from: other), [], "\(String(describing: other))") }
    }
}

/// propose_brick's arguments, as the Lead sends them.
final class ProposeBrickArgumentsTests: XCTestCase {
    private let valid: [String: Any] = [
        "sentence": "GitHub counts a cancelled check as failed on a pull request.", "subject": "cancelled check",
        "paths": ["Sources/Nirux/Model/MergeQueue+Checks.swift"],
        "proofs": [
            ["kind": "pull_request", "number": 512], ["kind": "commit", "sha": "ABC1234"], ["kind": "file", "path": "a.swift"],
            ["kind": "text", "path": "a.swift", "text": "case cancelled"], ["kind": "test", "path": "T.swift", "name": "testCancelled"],
            ["kind": "page", "url": "https://docs.github.com/x", "quote": "a cancelled check fails"],
            ["kind": "said", "quote": "treat it as red", "day": "2026-11-20"]
        ]
    ]

    func testEachProofKindTakesWhatItNames() throws {
        var arguments = valid
        arguments["proofs"] = Array((valid["proofs"] as! [[String: Any]]).prefix(6))
        guard case .success(let parsed) = LeadTools.brickProposal(arguments) else { return XCTFail("refused") }
        XCTAssertEqual(parsed.proofs, [
            .pullRequest(512), .commit("abc1234"), .file(path: "a.swift"), .text(path: "a.swift", text: "case cancelled"),
            .test(path: "T.swift", name: "testCancelled"), .page(url: "https://docs.github.com/x", quote: "a cancelled check fails")
        ])
        XCTAssertNil(LeadTools.problem(tool: LeadTools.proposeBrick, arguments: arguments))
        XCTAssertNotNil(LeadTools.problem(tool: LeadTools.proposeBrick, arguments: valid), "at most six proofs")
    }

    func testWhatIsWrongIsSaid() {
        for (key, value, words) in [
            ("proofs", [["kind": "guess"]] as Any, "kind is one of"), ("proofs", [["kind": "text", "path": "a.swift"]] as Any, "misses"),
            ("paths", "a.swift" as Any, "array of strings"), ("replaces", "old" as Any, "b-"), ("macos", "yes" as Any, "true or false"),
            ("sentence", "One fact. And another one here." as Any, "one sentence")
        ] {
            var arguments = valid
            arguments["proofs"] = [["kind": "pull_request", "number": 1]]
            arguments[key] = value
            let problem = LeadTools.problem(tool: LeadTools.proposeBrick, arguments: arguments) ?? ""
            XCTAssertTrue(problem.contains(words), "\(key): \(problem)")
        }
    }
}

/// flag_knowledge, as an agent calls it through the MCP server.
final class FlagKnowledgeToolTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("flag-tool-\(UUID().uuidString)")
    private var state: URL { root.appendingPathComponent("state") }
    private func context(workspace: String? = "w1") -> NiruxMCPServer.Context {
        var environment = ["NIRUX_PROFILE_ID": "space-1"]
        if let workspace {
            environment["NIRUX_WORKSPACE_ID"] = workspace
            environment["NIRUX_AGENT_UUID"] = "agent-1"
            environment[NiruxLaunchAuthorization.environmentKey] = "launch-1"
        }
        return .init(workingDirectory: root.path, environment: environment, stateDirectory: state, claudeProjects: root.appendingPathComponent("claude"))
    }
    private var store: KnowledgeStore { SpaceKnowledge.store(spaceID: "space-1", stateDirectory: state)! }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testAnAgentFlagsOnceAndChangesNoBrick() throws {
        let gap: [String: Any] = ["kind": "gap", "about": "merge train", "text": "a rider shows as Merge #N into the train", "evidence": "#801"]
        let result = FlagKnowledgeTool.call(gap, context: context(), now: 100)
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(KnowledgeFlag.load(in: store).map(\.about), ["merge train"])
        XCTAssertEqual(KnowledgeFlag.load(in: store).first?.task, "w1")
        XCTAssertTrue(FlagKnowledgeTool.call(gap, context: context(), now: 200).isError, "the same flag from the same task, the same day")
        XCTAssertFalse(FlagKnowledgeTool.call(gap, context: context(workspace: "w2"), now: 200).isError, "another task may")
        XCTAssertTrue(store.load().bricks.isEmpty)
    }

    /// What got in an agent's way names no brick, and leaves what the daily
    /// pass reads once the user dismissed it.
    func testAnEnvironmentFlagNamesNoBrickAndGoesWhenDismissed() throws {
        let broken: [String: Any] = ["kind": "environment", "about": "gh", "text": "gh is signed out"]
        let named: [String: Any] = ["kind": "environment", "about": "gh", "text": "gh is signed out", "brick": "b-0123456789ab"]
        let refusal = FlagKnowledgeTool.call(named, context: context(), now: 100)
        XCTAssertTrue(refusal.isError && refusal.text.hasPrefix("An environment flag"), refusal.text)
        XCTAssertFalse(FlagKnowledgeTool.call(broken, context: context(), now: 100).isError)
        XCTAssertFalse(FlagKnowledgeTool.call(["kind": "gap", "about": "merge train", "text": "t"], context: context(), now: 100).isError)
        let flagged = SpaceKnowledge.environmentFlags(spaceID: "space-1", stateDirectory: state)
        XCTAssertEqual(flagged.map(\.about), ["gh"])
        var loaded = store.load()
        XCTAssertTrue(loaded.dismissFlag(try XCTUnwrap(flagged.first).id))
        try store.save(loaded.state, now: 200)
        XCTAssertTrue(SpaceKnowledge.environmentFlags(spaceID: "space-1", stateDirectory: state).isEmpty)
    }

    func testFiveFlagsADayPerTaskEvenAtOnce() {
        let agent = context()
        DispatchQueue.concurrentPerform(iterations: 12) { number in
            _ = FlagKnowledgeTool.call(["kind": "gap", "about": "gap \(number)", "text": "t"], context: agent, now: 300)
        }
        XCTAssertEqual(KnowledgeFlag.load(in: store).count, KnowledgeFlag.maxPerTaskPerDay)
        XCTAssertTrue(FlagKnowledgeTool.call(["kind": "gap", "about": "one more", "text": "t"], context: agent, now: 400).isError)
    }

    func testWhatAFlagCantHold() {
        let calls: [[String: Any]] = [
            ["kind": "guess", "about": "a", "text": "b"],
            ["kind": "gap", "about": "a", "text": "reach me at jane.doe@example.com"],
            ["kind": "error", "about": "a", "text": "wrong", "brick": "b-0123456789ab"],
            ["kind": "gap", "about": "a", "text": "b", "extra": 1]
        ]
        for call in calls {
            XCTAssertTrue(FlagKnowledgeTool.call(call, context: context(), now: 1).isError, "\(call)")
        }
        XCTAssertTrue(FlagKnowledgeTool.call(["kind": "gap", "about": "a", "text": "b"], context: context(workspace: nil), now: 1).isError,
                      "only an agent Nirux started")
        XCTAssertTrue(KnowledgeFlag.load(in: store).isEmpty)
    }
}
