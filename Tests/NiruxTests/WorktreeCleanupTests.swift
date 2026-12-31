import XCTest
@testable import Nirux

/// `WorktreeCleanup` on real, temporary git repositories, with a stub `gh`
/// answering from a JSON file. Git runs pinned against the developer's
/// global and system config (hooks, signing, excludes, templates).
final class WorktreeCleanupTests: XCTestCase {
    private var root: String!
    private var repo: String!
    private var remote: String!
    private var worktree: String!
    private var environment: [String: String]!
    private var tools: WorktreeCleanup.Tools!

    /// The repositories every test starts from, made once per class: each
    /// test works on a copy.
    nonisolated(unsafe) private static var template: String?

    override class func setUp() {
        super.setUp()
        template = try? makeTemplate()
    }

    override class func tearDown() {
        if let template { try? FileManager.default.removeItem(atPath: template) }
        template = nil
        super.tearDown()
    }

    override func setUpWithError() throws {
        root = try Self.makeRoot()
        environment = Self.environment(root: root)
        remote = root + "/remote.git"
        repo = root + "/widgets"
        worktree = root + "/widgets.feat-x"
        let template = try Self.template ?? Self.makeTemplate()
        Self.template = template
        for folder in ["remote.git", "widgets", "widgets.feat-x"] {
            try FileManager.default.copyItem(atPath: template + "/" + folder, toPath: root + "/" + folder)
        }
        // Where the repository, its worktree and its remote name each other.
        // Their commits are empty: no index holds a file whose inode changed.
        for file in ["widgets/.git/config", "widgets/.git/worktrees/widgets.feat-x/gitdir", "widgets.feat-x/.git"] {
            let path = root + "/" + file
            try String(contentsOfFile: path, encoding: .utf8).replacingOccurrences(of: template, with: root)
                .write(toFile: path, atomically: true, encoding: .utf8)
        }

        let gh = root + "/gh"
        try """
        #!/bin/sh
        dir="$(dirname "$0")"
        printf '%s\\n' "$*" >> "$dir/gh-args"
        printf '%s\\n' "NO_COLOR=$NO_COLOR CLICOLOR_FORCE=$CLICOLOR_FORCE GIT_OPTIONAL_LOCKS=$GIT_OPTIONAL_LOCKS HOME=$HOME" >> "$dir/gh-env"
        pwd -P >> "$dir/gh-folder"
        if [ -f "$dir/gh-error" ]; then cat "$dir/gh-error" >&2; exit 1; fi
        cat "$dir/gh-prs.json"
        """.write(toFile: gh, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gh)
        try setPullRequests([])
        tools = WorktreeCleanup.Tools(ghPath: gh, environment: environment, timeout: 30)
        // Never the developer's Trash.
        let trash = root + "/Trash"
        tools.trash = { url in
            try FileManager.default.createDirectory(atPath: trash, withIntermediateDirectories: true)
            let target = URL(fileURLWithPath: trash).appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: target)
            return target
        }
    }

    override func tearDown() {
        if let root { try? FileManager.default.removeItem(atPath: root) }
    }

    private static func makeRoot() throws -> String {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("nirux-cleanup-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let root = try XCTUnwrap(base.path.realPath)
        try FileManager.default.createDirectory(atPath: root + "/home", withIntermediateDirectories: true)
        return root
    }

    private static func environment(root: String) -> [String: String] {
        ["HOME": root + "/home", "XDG_CONFIG_HOME": root + "/home", "GIT_CONFIG_NOSYSTEM": "1"]
    }

    private static func makeTemplate() throws -> String {
        let root = try makeRoot()
        do {
            try makeRepositories(in: root)
            return root
        } catch {
            try? FileManager.default.removeItem(atPath: root)
            throw error
        }
    }

    private static func makeRepositories(in root: String) throws {
        let environment = Self.environment(root: root)
        let git = { (arguments: [String], directory: String) in _ = try Self.git(arguments, at: directory, environment: environment) }
        let remote = root + "/remote.git", repo = root + "/widgets", worktree = root + "/widgets.feat-x"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try git(["init", "-q", "--bare", "--template=", remote], root)
        try git(["init", "-q", "--template=", "-b", "main"], repo)
        try git(["commit", "-q", "--allow-empty", "-m", "initial"], repo)
        try git(["remote", "add", "origin", remote], repo)
        try git(["push", "-q", "-u", "origin", "main"], repo)
        try git(["worktree", "add", "-q", "-b", "feat/x", worktree], repo)
        try git(["commit", "-q", "--allow-empty", "-m", "work on x"], worktree)
        try git(["push", "-q", "-u", "origin", "feat/x"], worktree)
        // gh matches the head repository on the push URL; git never pushes again.
        try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/widgets.git"], repo)
    }

    // MARK: - Helpers

    @discardableResult
    private func git(_ arguments: [String], at directory: String) throws -> String {
        try Self.git(arguments, at: directory, environment: environment)
    }

    private static func git(_ arguments: [String], at directory: String, environment: [String: String]) throws -> String {
        let pinned = [
            "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false", "-c", "tag.gpgSign=false",
            "-c", "user.name=Nirux Tests", "-c", "user.email=nirux@example.test"
        ]
        let result = try XCTUnwrap(BoundedProcess.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/git"),
            arguments: pinned + arguments,
            currentDirectoryURL: URL(fileURLWithPath: directory),
            environment: environment,
            timeout: 30,
            captureStandardError: true
        ))
        let stderr = String(data: result.standardError, encoding: .utf8) ?? ""
        guard result.terminationStatus == 0 else {
            throw NSError(domain: "WorktreeCleanupTests.git", code: Int(result.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: "git \(arguments.joined(separator: " ")): \(stderr)"])
        }
        return (String(data: result.standardOutput, encoding: .utf8) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func commit(_ message: String, at directory: String) throws {
        try git(["commit", "-q", "--allow-empty", "-m", message], at: directory)
    }

    private func head(at directory: String) throws -> String {
        try git(["rev-parse", "HEAD"], at: directory)
    }

    private func pullRequest(
        _ number: Int, _ state: String, head: String, owner: String = "acme", name: String = "widgets"
    ) -> [String: Any] {
        [
            "number": number,
            "state": state,
            "headRefOid": head,
            "url": "https://github.com/acme/widgets/pull/\(number)",
            "headRepositoryOwner": ["login": owner],
            "headRepository": ["name": name]
        ]
    }

    private func setPullRequests(_ pullRequests: [[String: Any]]) throws {
        let data = try JSONSerialization.data(withJSONObject: pullRequests)
        try data.write(to: URL(fileURLWithPath: root + "/gh-prs.json"))
    }

    private func write(_ text: String, to relative: String, in directory: String) throws {
        let path = directory + "/" + relative
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true
        )
        try text.write(toFile: path, atomically: true, encoding: .utf8)
    }

    private func report(_ path: String? = nil, agentFolders: [String] = []) throws -> WorktreeCleanup.Report {
        guard case .inspected(let report) = WorktreeCleanup.inspect(
            path: path ?? worktree, agentFolders: agentFolders, tools: tools
        ) else {
            XCTFail("expected an inspected worktree")
            throw NSError(domain: "WorktreeCleanupTests", code: 1)
        }
        return report
    }

    private func readyPlan(agentFolders: [String] = []) throws -> WorktreeCleanup.Plan {
        let report = try report(agentFolders: agentFolders)
        XCTAssertEqual(report.problems, [])
        return try XCTUnwrap(report.plan)
    }

    /// Runs `script` in a shell standing in for git, then the real git:
    /// a writer racing the cleanup, or a git that refuses.
    private func gitRunning(_ script: String) throws {
        let wrapper = root + "/git-wrapper"
        try "#!/bin/sh\n\(script)\nexec /usr/bin/git \"$@\"\n".write(toFile: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper)
        tools.gitPath = wrapper
    }

    private func trashed(_ relative: String) -> String {
        root + "/Trash/widgets.feat-x leftovers/" + relative
    }

    private func isListed(_ path: String) throws -> Bool {
        try git(["worktree", "list", "--porcelain"], at: repo).contains("worktree \(path)\n")
    }

    private func branchExists(_ branch: String) -> Bool {
        (try? git(["rev-parse", "--verify", "-q", "refs/heads/\(branch)"], at: repo)) != nil
    }

    // MARK: - Ready and executed

    func testSquashMergedWorktreeIsCleanedUpWithForcedBranchDelete() throws {
        let tip = try head(at: worktree)
        try setPullRequests([pullRequest(12, "MERGED", head: tip)])
        // GitHub deleted the head branch and a pruning fetch dropped its
        // remote-tracking ref: git sees feat/x merged nowhere.
        try git(["update-ref", "-d", "refs/remotes/origin/feat/x"], at: repo)
        // Handover leftovers and ignored files don't block: they go to the
        // Trash, except build output.
        try write("# handover\n", to: ".claude-handover.md", in: worktree)
        try write("{}\n", to: ".claude/settings.local.json", in: worktree)
        try write("build/\n.env\n", to: "info/exclude", in: root + "/widgets/.git")
        try write("artifact\n", to: "build/output.o", in: worktree)
        try write("TOKEN=1\n", to: ".env", in: worktree)

        let plan = try readyPlan()
        XCTAssertEqual(plan.branch, "feat/x")
        XCTAssertEqual(plan.tip, tip)
        XCTAssertEqual(plan.pullRequest.number, 12)
        XCTAssertEqual(plan.worktree.path, worktree)
        XCTAssertEqual(plan.worktree.mainCheckout, repo)
        XCTAssertEqual(plan.worktree.untrackedDisposable, [".claude-handover.md", ".claude/settings.local.json"])
        XCTAssertEqual(plan.worktree.ignoredEntries, [".env", "build/"])
        XCTAssertEqual(plan.worktree.leftovers, [".claude-handover.md", ".claude/settings.local.json", ".env"])
        XCTAssertEqual(plan.worktree.buildOutput, ["build/"])
        XCTAssertTrue(plan.worktree.folderMatchesBranch)
        XCTAssertTrue(try String(contentsOfFile: root + "/gh-args", encoding: .utf8).contains("--head=feat/x"))
        XCTAssertEqual(
            try String(contentsOfFile: root + "/gh-env", encoding: .utf8),
            "NO_COLOR=1 CLICOLOR_FORCE=0 GIT_OPTIONAL_LOCKS=0 HOME=\(root!)/home\n", "no colour forced; git's read-only and the tools' environment"
        )
        XCTAssertEqual(try String(contentsOfFile: root + "/gh-folder", encoding: .utf8), worktree + "\n", "gh finds the repository from the worktree")

        // The squash left feat/x unmerged as far as git knows: -D after -d.
        XCTAssertEqual(
            WorktreeCleanup.execute(plan, tools: tools),
            .cleaned(forcedBranchDelete: true, trashFolder: "widgets.feat-x leftovers")
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: worktree))
        XCTAssertEqual(try String(contentsOfFile: trashed(".claude-handover.md"), encoding: .utf8), "# handover\n")
        XCTAssertTrue(FileManager.default.fileExists(atPath: trashed(".claude/settings.local.json")))
        XCTAssertTrue(FileManager.default.fileExists(atPath: trashed(".env")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: trashed("build")))
        XCTAssertFalse(branchExists("feat/x"))
        XCTAssertFalse(try git(["worktree", "list", "--porcelain"], at: repo).contains("widgets.feat-x"))
        // The remote branch is untouched.
        XCTAssertEqual(try git(["rev-parse", "refs/heads/feat/x"], at: remote), tip)
    }

    func testBranchMergedIntoItsUpstreamIsDeletedWithoutForce() throws {
        let tip = try head(at: worktree)
        try setPullRequests([pullRequest(12, "MERGED", head: tip)])

        XCTAssertEqual(
            WorktreeCleanup.execute(try readyPlan(), tools: tools),
            .cleaned(forcedBranchDelete: false, trashFolder: nil)
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: worktree))
        XCTAssertFalse(branchExists("feat/x"))
        XCTAssertEqual(try git(["rev-parse", "refs/remotes/origin/feat/x"], at: repo), tip)
        XCTAssertEqual(try git(["rev-parse", "refs/heads/feat/x"], at: remote), tip)
    }

    func testTipBehindTheMergedHeadIsReady() throws {
        // The pull request got one more commit (pushed from elsewhere) that
        // this checkout never pulled: nothing local is missing from it.
        let tip = try head(at: worktree)
        try commit("pushed from elsewhere", at: worktree)
        let mergedHead = try head(at: worktree)
        try git(["reset", "-q", "--hard", tip], at: worktree)
        try setPullRequests([pullRequest(12, "MERGED", head: mergedHead)])

        let plan = try readyPlan()
        XCTAssertEqual(plan.pullRequest.headOid, mergedHead)

        // Squash-merged and pruned: -D, since the tip is in the merged head.
        try git(["update-ref", "-d", "refs/remotes/origin/feat/x"], at: repo)
        XCTAssertEqual(WorktreeCleanup.execute(plan, tools: tools), .cleaned(forcedBranchDelete: true, trashFolder: nil))
        XCTAssertFalse(branchExists("feat/x"))
    }

    func testBranchWithoutUpstreamMatchesOriginPushURL() throws {
        try git(["branch", "--unset-upstream", "feat/x"], at: worktree)
        try setPullRequests([pullRequest(12, "MERGED", head: try head(at: worktree))])
        XCTAssertEqual(try readyPlan().pullRequest.number, 12)
    }

    // MARK: - Blocked

    func testOpenPullRequestIsNotMergedYet() throws {
        let tip = try head(at: worktree)
        try setPullRequests([pullRequest(12, "MERGED", head: tip), pullRequest(15, "OPEN", head: tip)])
        let report = try report()
        XCTAssertNil(report.plan)
        XCTAssertEqual(report.pullRequest?.number, 15)
        XCTAssertEqual(report.problems, ["Pull request #15 for feat/x is still open."])
        XCTAssertEqual(report.notMerged, "PR #15 open")
    }

    func testMergedPullRequestFromARenamedRepositoryBlocksAForksDoesNot() throws {
        let tip = try head(at: worktree)
        // The repository was renamed acme/gadgets; the remote still says widgets.
        try setPullRequests([pullRequest(12, "MERGED", head: tip, name: "gadgets")])
        let renamed = try report()
        XCTAssertEqual(renamed.problems, [
            "A merged pull request for feat/x holds its tip but comes from another repository than acme/widgets. "
                + "If the repository was renamed, update the remote's URL."
        ])
        XCTAssertNil(renamed.notMerged)
        // Its head holds the tip, or isn't here to tell (a commit made on GitHub).
        let child = try git(["commit-tree", "HEAD^{tree}", "-p", "HEAD", "-m", "later commit"], at: worktree)
        try setPullRequests([pullRequest(13, "MERGED", head: child, name: "gadgets")])
        XCTAssertNil(try self.report().notMerged)
        try setPullRequests([pullRequest(14, "MERGED", head: String(repeating: "ab", count: 20), name: "gadgets")])
        let unknown = try report()
        XCTAssertEqual(unknown.problems.count, 1)
        XCTAssertTrue(unknown.problems[0].contains("A git fetch may bring it in."), unknown.problems[0])
        XCTAssertNil(unknown.notMerged)
        // Its head repository deleted: gh keeps the owner, nulls the repository.
        var deleted = pullRequest(15, "MERGED", head: tip)
        deleted["headRepository"] = NSNull()
        try setPullRequests([deleted])
        XCTAssertNil(try self.report().notMerged)

        // A fork's, from a branch of the same name: not this branch's, even
        // holding its tip (this branch has no commit of its own), merged,
        // open, or with a head that isn't here.
        for forks in [
            [pullRequest(16, "MERGED", head: child, owner: "someone")],
            [pullRequest(17, "MERGED", head: tip, owner: "someone")],
            [pullRequest(18, "OPEN", head: tip, owner: "someone")],
            [pullRequest(19, "MERGED", head: String(repeating: "cd", count: 20), owner: "someone")],
            []
        ] {
            try setPullRequests(forks)
            XCTAssertEqual(try self.report().notMerged, "no pull request")
        }
    }

    func testLocalCommitsMissingFromTheMergedPullRequestBlock() throws {
        let mergedHead = try head(at: worktree)
        try commit("after the merge", at: worktree)
        try setPullRequests([pullRequest(12, "MERGED", head: mergedHead)])
        let report = try report()
        XCTAssertNil(report.plan)
        XCTAssertNil(report.notMerged, "merged, with work left out: a real blocker")
        XCTAssertEqual(report.problems.count, 1)
        XCTAssertTrue(report.problems[0].hasPrefix("feat/x has commits that aren't in merged pull request #12"))
    }

    func testMergedHeadMissingLocallyBlocks() throws {
        try setPullRequests([pullRequest(12, "MERGED", head: String(repeating: "ab", count: 20))])
        let problems = try report().problems
        XCTAssertEqual(problems.count, 1)
        XCTAssertTrue(problems[0].contains("isn't in the local repository"), problems[0])
    }

    func testUncommittedAndUntrackedChangesBlock() throws {
        try write("tracked\n", to: "tracked.txt", in: worktree)
        try write("other\n", to: "other.txt", in: worktree)
        try write("gone\n", to: "gone.txt", in: worktree)
        try git(["add", "tracked.txt", "other.txt", "gone.txt"], at: worktree)
        try commit("add tracked", at: worktree)
        try setPullRequests([pullRequest(12, "MERGED", head: try head(at: worktree))])
        try write("changed\n", to: "tracked.txt", in: worktree)
        try write("staged\n", to: "other.txt", in: worktree)
        try git(["add", "other.txt"], at: worktree)
        try FileManager.default.removeItem(atPath: worktree + "/other.txt")
        try git(["rm", "-q", "gone.txt"], at: worktree)
        try write("notes\n", to: "notes.txt", in: worktree)
        // A handover's name in a folder no workspace started in: someone's file.
        try write("x\n", to: "docs/.claude-handover.md", in: worktree)

        let report = try report()
        XCTAssertNil(report.plan)
        XCTAssertEqual(report.worktree.changes, [
            "gone.txt (deleted, staged)", "other.txt (staged, then deleted)", "tracked.txt (modified)",
            "docs/.claude-handover.md (untracked)", "notes.txt (untracked)"
        ])
        XCTAssertEqual(
            report.problems,
            ["Uncommitted changes: gone.txt (deleted, staged), other.txt (staged, then deleted), tracked.txt (modified) and 2 more."]
        )

        // A task that started in docs/ gets its handover there.
        let started = try self.report(agentFolders: [worktree + "/docs"])
        XCTAssertEqual(started.worktree.untrackedDisposable, ["docs/.claude-handover.md"])
        XCTAssertEqual(started.worktree.startFolders, ["docs"])
    }

    func testCommittedHandoversNiruxWroteOverDoNotBlock() throws {
        // The repository tracks the handovers, so the info/exclude patterns
        // don't apply: Nirux's new handover reads as a change.
        try write("# committed\n", to: ".claude-handover.md", in: worktree)
        try write("# committed\n", to: ".codex-handover.md", in: worktree)
        try write("# committed\n", to: "app/.claude-handover.md", in: worktree)
        try git(["add", ".claude-handover.md", ".codex-handover.md", "app/.claude-handover.md"], at: worktree)
        try commit("an agent committed its handovers", at: worktree)
        try setPullRequests([pullRequest(12, "MERGED", head: try head(at: worktree))])
        try write("# new handover\n", to: ".claude-handover.md", in: worktree)
        try write("# task in app/\n", to: "app/.claude-handover.md", in: worktree)
        try FileManager.default.removeItem(atPath: worktree + "/.codex-handover.md")

        // A task started in app/ too.
        let agentFolders = [worktree + "/app"]
        // Staged, it is someone's work.
        try git(["add", ".claude-handover.md"], at: worktree)
        XCTAssertEqual(
            try report(agentFolders: agentFolders).problems, ["Uncommitted changes: .claude-handover.md (staged)."]
        )
        try git(["reset", "-q", "--", ".claude-handover.md"], at: worktree)

        let plan = try readyPlan(agentFolders: agentFolders)
        XCTAssertEqual(plan.worktree.changes, [])
        XCTAssertEqual(plan.worktree.modifiedDisposable, [".claude-handover.md", "app/.claude-handover.md"])
        XCTAssertEqual(plan.worktree.deletedDisposable, [".codex-handover.md"])
        XCTAssertEqual(plan.worktree.leftovers, [".claude-handover.md", "app/.claude-handover.md"])

        // The handovers' commit was never pushed: -D after -d.
        XCTAssertEqual(
            WorktreeCleanup.execute(plan, tools: tools),
            .cleaned(forcedBranchDelete: true, trashFolder: "widgets.feat-x leftovers")
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: worktree))
        XCTAssertEqual(try String(contentsOfFile: trashed(".claude-handover.md"), encoding: .utf8), "# new handover\n")
        XCTAssertEqual(try String(contentsOfFile: trashed("app/.claude-handover.md"), encoding: .utf8), "# task in app/\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: trashed(".codex-handover.md")))
        XCTAssertFalse(branchExists("feat/x"))
    }

    func testHandoverOverACommittedSymlinkDoesNotBlock() throws {
        try FileManager.default.createSymbolicLink(atPath: worktree + "/.claude-handover.md", withDestinationPath: "docs/plan.md")
        try git(["add", ".claude-handover.md"], at: worktree)
        try commit("an agent committed a symlink as its handover", at: worktree)
        try setPullRequests([pullRequest(12, "MERGED", head: try head(at: worktree))])
        // Nirux replaces the link with its handover: git reads " T".
        try FileManager.default.removeItem(atPath: worktree + "/.claude-handover.md")
        try write("# new handover\n", to: ".claude-handover.md", in: worktree)
        XCTAssertEqual(try readyPlan().worktree.modifiedDisposable, [".claude-handover.md"])

        // git writes the link back; refused, the link makes way again.
        try gitRunning("""
            if [ "$1 $2" = "worktree remove" ]; then echo 'fatal: refused by the test' >&2; exit 128; fi
            """)
        guard case .failed(let message) = WorktreeCleanup.execute(try readyPlan(), tools: tools) else {
            return XCTFail("the refused removal must stop the cleanup")
        }
        XCTAssertTrue(message.contains("still there"), message)
        let attributes = try FileManager.default.attributesOfItem(atPath: worktree + "/.claude-handover.md")
        XCTAssertEqual(attributes[.type] as? FileAttributeType, .typeRegular)
        XCTAssertEqual(try String(contentsOfFile: worktree + "/.claude-handover.md", encoding: .utf8), "# new handover\n")

        // git writes the link back, then fails: the link, the index's, makes way.
        try gitRunning("""
            if [ "$1" = "checkout-index" ]; then /usr/bin/git "$@"; echo 'error: failed by the test' >&2; exit 1; fi
            """)
        guard case .failed(let failure) = WorktreeCleanup.execute(try readyPlan(), tools: tools) else {
            return XCTFail("the failed write-back must stop the cleanup")
        }
        XCTAssertTrue(failure.hasSuffix("Nothing was deleted."), failure)
        let after = try FileManager.default.attributesOfItem(atPath: worktree + "/.claude-handover.md")
        XCTAssertEqual(after[.type] as? FileAttributeType, .typeRegular)
        XCTAssertEqual(try String(contentsOfFile: worktree + "/.claude-handover.md", encoding: .utf8), "# new handover\n")

        tools.gitPath = "/usr/bin/git"
        XCTAssertEqual(
            WorktreeCleanup.execute(try readyPlan(), tools: tools),
            .cleaned(forcedBranchDelete: true, trashFolder: "widgets.feat-x leftovers")
        )
        XCTAssertEqual(try String(contentsOfFile: trashed(".claude-handover.md"), encoding: .utf8), "# new handover\n")
    }

    func testFailedWriteBackPutsTheLeftoversBack() throws {
        try write("{}\n", to: ".claude/settings.local.json", in: worktree)
        try write("# committed\n", to: ".codex-handover.md", in: worktree)
        try git(["add", ".claude/settings.local.json", ".codex-handover.md"], at: worktree)
        try commit("committed local settings and a handover", at: worktree)
        try setPullRequests([pullRequest(12, "MERGED", head: try head(at: worktree))])
        try FileManager.default.removeItem(atPath: worktree + "/.claude/settings.local.json")
        try write("# new handover\n", to: ".codex-handover.md", in: worktree)
        try write("# handover\n", to: ".claude-handover.md", in: worktree)
        let plan = try readyPlan()
        XCTAssertEqual(plan.worktree.restoredFiles, [".claude/settings.local.json", ".codex-handover.md"])
        // git can't write it back: its folder is read-only.
        let folder = worktree + "/.claude"
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }

        guard case .failed(let message) = WorktreeCleanup.execute(plan, tools: tools) else {
            return XCTFail("a failed write-back must stop the cleanup")
        }
        XCTAssertTrue(
            message.hasPrefix("git couldn't write back the committed .claude/settings.local.json, .codex-handover.md:\n"),
            message
        )
        XCTAssertTrue(message.hasSuffix("Nothing was deleted."), message)
        XCTAssertEqual(try String(contentsOfFile: worktree + "/.claude-handover.md", encoding: .utf8), "# handover\n")
        // git wrote the committed one before failing on the other: it made
        // way for the new one.
        XCTAssertEqual(try String(contentsOfFile: worktree + "/.codex-handover.md", encoding: .utf8), "# new handover\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root + "/Trash/widgets.feat-x leftovers"))
        XCTAssertTrue(try isListed(worktree))
        XCTAssertTrue(branchExists("feat/x"))
    }

    func testDetachedHeadBlocksWithoutAskingGitHub() throws {
        try git(["checkout", "-q", "--detach"], at: worktree)
        let report = try report()
        XCTAssertNil(report.pullRequest)
        XCTAssertEqual(report.problems, ["HEAD is detached: there is no branch to match with a pull request."])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root + "/gh-args"))
    }

    func testLockedWorktreeBlocks() throws {
        try setPullRequests([pullRequest(12, "MERGED", head: try head(at: worktree))])
        try git(["worktree", "lock", worktree], at: repo)
        XCTAssertEqual(try report().problems, ["The worktree is locked (git worktree unlock)."])
    }

    func testGitHubCLIFailureOrAbsenceBlocks() throws {
        try "gh: To get started with GitHub CLI, please run: gh auth login\n"
            .write(toFile: root + "/gh-error", atomically: true, encoding: .utf8)
        XCTAssertEqual(
            try report().problems,
            ["gh couldn't list the pull requests of feat/x: gh isn’t signed in to github.com"]
        )

        tools.ghPath = root + "/no-gh"
        XCTAssertEqual(try report().problems, ["gh couldn't list the pull requests of feat/x: gh couldn’t start, or took longer than 30 s"])

        tools.ghPath = nil
        XCTAssertEqual(
            try report().problems,
            ["The GitHub CLI (gh) isn’t installed: the pull request can’t be checked."]
        )
    }

    // MARK: - Not a linked worktree

    func testMainCheckoutPlainFolderAndMissingFolder() throws {
        guard case .unavailable(let main) = WorktreeCleanup.inspect(path: repo, tools: tools) else {
            return XCTFail("the main checkout is not a cleanup target")
        }
        XCTAssertTrue(main.contains("main checkout"), main)

        let plain = root + "/plain"
        try FileManager.default.createDirectory(atPath: plain, withIntermediateDirectories: true)
        guard case .unavailable = WorktreeCleanup.inspect(path: plain, tools: tools) else {
            return XCTFail("a folder outside git is not a cleanup target")
        }
        XCTAssertEqual(WorktreeCleanup.inspect(path: root + "/gone", tools: tools), .folderMissing)
    }

    // MARK: - Execution re-checks

    func testExecuteRefusesWhenFilesAppearAfterTheCheck() throws {
        try setPullRequests([pullRequest(12, "MERGED", head: try head(at: worktree))])
        let plan = try readyPlan()
        try write("new work\n", to: "draft.txt", in: worktree)

        guard case .failed(let message) = WorktreeCleanup.execute(plan, tools: tools) else {
            return XCTFail("a changed worktree must not be removed")
        }
        XCTAssertTrue(message.contains("Nothing was deleted"), message)
        XCTAssertTrue(FileManager.default.fileExists(atPath: worktree + "/draft.txt"))
        XCTAssertTrue(branchExists("feat/x"))
    }

    func testExecuteRefusesWhenTheBranchMovedAfterTheCheck() throws {
        try setPullRequests([pullRequest(12, "MERGED", head: try head(at: worktree))])
        let plan = try readyPlan()
        try commit("late commit", at: worktree)

        guard case .failed(let message) = WorktreeCleanup.execute(plan, tools: tools) else {
            return XCTFail("a moved branch must not be removed")
        }
        XCTAssertTrue(message.contains("feat/x moved"), message)
        XCTAssertTrue(FileManager.default.fileExists(atPath: worktree))
        XCTAssertTrue(branchExists("feat/x"))
    }

    func testExecuteRefusesAHandoverFileThatWasNotListed() throws {
        try setPullRequests([pullRequest(12, "MERGED", head: try head(at: worktree))])
        let plan = try readyPlan()
        try write("# late\n", to: ".codex-handover.md", in: worktree)

        guard case .failed(let message) = WorktreeCleanup.execute(plan, tools: tools) else {
            return XCTFail("only confirmed files may be deleted")
        }
        XCTAssertTrue(message.contains(".codex-handover.md"), message)
        XCTAssertTrue(FileManager.default.fileExists(atPath: worktree + "/.codex-handover.md"))
    }

    func testLockedAfterTheCheckIsRefused() throws {
        try setPullRequests([pullRequest(12, "MERGED", head: try head(at: worktree))])
        let plan = try readyPlan()
        try git(["worktree", "lock", "--reason", "in use", worktree], at: repo)

        guard case .failed(let message) = WorktreeCleanup.execute(plan, tools: tools) else {
            return XCTFail("a locked worktree must not be removed")
        }
        XCTAssertTrue(message.contains("locked"), message)
        XCTAssertTrue(FileManager.default.fileExists(atPath: worktree))
        XCTAssertTrue(branchExists("feat/x"))
    }

    func testFailedRemovalStopsWithGitsOutputAndKeepsTheBranch() throws {
        // A tracked file git can't unlink: its folder is read-only.
        try write("# handover\n", to: ".claude-handover.md", in: worktree)
        try write("kept\n", to: "readonly/file.txt", in: worktree)
        try git(["add", "readonly/file.txt"], at: worktree)
        try commit("read-only folder", at: worktree)
        try setPullRequests([pullRequest(12, "MERGED", head: try head(at: worktree))])
        let plan = try readyPlan()
        let folder = worktree + "/readonly"
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }

        guard case .failed(let message) = WorktreeCleanup.execute(plan, tools: tools) else {
            return XCTFail("git's failure must stop the cleanup")
        }
        XCTAssertTrue(message.hasPrefix("git worktree remove failed:\n"), message)
        XCTAssertTrue(message.contains("failed to delete"), message)
        // git dropped the worktree's entry but not all of its folder: said
        // so, and the handover stays in the Trash rather than in a folder
        // that is no longer a worktree.
        XCTAssertFalse(try isListed(worktree))
        XCTAssertTrue(message.contains("git no longer tracks"), message)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder + "/file.txt"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: trashed(".claude-handover.md")))
        XCTAssertTrue(branchExists("feat/x"))
        guard case .unavailable(let reason) = WorktreeCleanup.inspect(path: worktree, tools: tools) else {
            return XCTFail("what's left is no longer a worktree")
        }
        XCTAssertTrue(reason.contains("git no longer tracks"), reason)
    }

    func testUndoKeepsAFileChangedAfterTheWriteBack() throws {
        try write("# committed\n", to: ".codex-handover.md", in: worktree)
        try git(["add", ".codex-handover.md"], at: worktree)
        try commit("committed handover", at: worktree)
        try setPullRequests([pullRequest(12, "MERGED", head: try head(at: worktree))])
        try write("# new handover\n", to: ".codex-handover.md", in: worktree)
        let plan = try readyPlan()
        // An agent writes over what git wrote back, then the removal fails.
        try gitRunning("""
            if [ "$1 $2" = "worktree remove" ]; then
              printf '# agent edit, longer\\n' > '\(worktree!)/.codex-handover.md'
              echo 'fatal: refused by the test' >&2; exit 128
            fi
            """)

        guard case .failed(let message) = WorktreeCleanup.execute(plan, tools: tools) else {
            return XCTFail("the refused removal must stop the cleanup")
        }
        XCTAssertTrue(message.contains("refused by the test"), message)
        XCTAssertTrue(message.contains("couldn't be put back"), message)
        XCTAssertEqual(
            try String(contentsOfFile: worktree + "/.codex-handover.md", encoding: .utf8), "# agent edit, longer\n"
        )
        XCTAssertEqual(try String(contentsOfFile: trashed(".codex-handover.md"), encoding: .utf8), "# new handover\n")
        XCTAssertTrue(try isListed(worktree))
    }

    func testUndoKeepsAFileWrittenBeforeAFailedWriteBack() throws {
        try write("# committed\n", to: ".codex-handover.md", in: worktree)
        try git(["add", ".codex-handover.md"], at: worktree)
        try commit("committed handover", at: worktree)
        try setPullRequests([pullRequest(12, "MERGED", head: try head(at: worktree))])
        try write("# new handover\n", to: ".codex-handover.md", in: worktree)
        let plan = try readyPlan()
        // An agent writes a handover once the copy is in the Trash: git
        // won't write over it, and the file isn't git's to delete.
        try gitRunning("""
            if [ "$1" = "checkout-index" ]; then
              printf '# agent edit, longer\\n' > '\(worktree!)/.codex-handover.md'
            fi
            """)

        guard case .failed(let message) = WorktreeCleanup.execute(plan, tools: tools) else {
            return XCTFail("a failed write-back must stop the cleanup")
        }
        XCTAssertTrue(message.hasPrefix("git couldn't write back the committed .codex-handover.md:\n"), message)
        XCTAssertEqual(
            try String(contentsOfFile: worktree + "/.codex-handover.md", encoding: .utf8), "# agent edit, longer\n"
        )
        XCTAssertEqual(try String(contentsOfFile: trashed(".codex-handover.md"), encoding: .utf8), "# new handover\n")
        XCTAssertTrue(try isListed(worktree))
    }

    func testRefusedRemovalPutsTheLeftoversBack() throws {
        // git refuses a worktree holding a submodule before deleting anything.
        let library = root + "/library"
        try FileManager.default.createDirectory(atPath: library, withIntermediateDirectories: true)
        try git(["init", "-q", "--template=", "-b", "main"], at: library)
        try commit("library", at: library)
        try git(["-c", "protocol.file.allow=always", "submodule", "add", "-q", library, "library"], at: worktree)
        try write("# committed\n", to: ".codex-handover.md", in: worktree)
        try write("{}\n", to: ".claude/settings.local.json", in: worktree)
        try git(["add", ".codex-handover.md", ".claude/settings.local.json"], at: worktree)
        try commit("add submodule", at: worktree)
        try setPullRequests([pullRequest(12, "MERGED", head: try head(at: worktree))])
        try write("# handover\n", to: ".claude-handover.md", in: worktree)
        try write("# new handover\n", to: ".codex-handover.md", in: worktree)
        try FileManager.default.removeItem(atPath: worktree + "/.claude")
        let plan = try readyPlan()
        XCTAssertEqual(plan.worktree.restoredFiles, [".claude/settings.local.json", ".codex-handover.md"])

        guard case .failed(let message) = WorktreeCleanup.execute(plan, tools: tools) else {
            return XCTFail("git's refusal must stop the cleanup")
        }
        XCTAssertTrue(message.contains("submodules"), message)
        XCTAssertTrue(message.contains("still there"), message)
        XCTAssertEqual(try String(contentsOfFile: worktree + "/.claude-handover.md", encoding: .utf8), "# handover\n")
        // What git wrote back made way: the new handover is back, and the
        // deleted folder is gone again.
        XCTAssertEqual(try String(contentsOfFile: worktree + "/.codex-handover.md", encoding: .utf8), "# new handover\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: worktree + "/.claude"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root + "/Trash/widgets.feat-x leftovers"))
        XCTAssertTrue(try isListed(worktree))
        XCTAssertTrue(branchExists("feat/x"))
    }

    func testIgnoredFilesAppearingAfterTheCheckStopIt() throws {
        try setPullRequests([pullRequest(12, "MERGED", head: try head(at: worktree))])
        try write("vendor/\n", to: "info/exclude", in: root + "/widgets/.git")
        let plan = try readyPlan()
        try write("unpushed work\n", to: "vendor/clone/notes.txt", in: worktree)

        guard case .failed(let message) = WorktreeCleanup.execute(plan, tools: tools) else {
            return XCTFail("files the confirmation didn't list must not go")
        }
        XCTAssertTrue(message.contains("vendor/"), message)
        XCTAssertTrue(FileManager.default.fileExists(atPath: worktree + "/vendor/clone/notes.txt"))
    }

    /// F1 of the 2026-11-19 evaluation: an agent writes an ignored file
    /// after the re-read, as the leftovers go to the Trash. git would
    /// delete it with the folder, even under a name the confirmation listed.
    func testFilesWrittenDuringTheCleanUpStopIt() throws {
        try setPullRequests([pullRequest(12, "MERGED", head: try head(at: worktree))])
        try write("*.log\n.env.local\n", to: "info/exclude", in: root + "/widgets/.git")
        try write("SECRET=1\n", to: ".env.local", in: worktree)
        let plan = try readyPlan()
        let (trash, folder) = (tools.trash, worktree!)
        let executeWriting = { (file: String, text: String) -> WorktreeCleanup.Execution in
            self.tools.trash = { bundle in
                try text.write(toFile: folder + "/" + file, atomically: false, encoding: .utf8)
                return try trash(bundle)
            }
            return WorktreeCleanup.execute(plan, tools: self.tools)
        }

        guard case .failed(let message) = executeWriting("agent.log", "agent output\n") else {
            return XCTFail("agent.log would have been deleted for good")
        }
        XCTAssertTrue(message.contains("agent.log"), message)
        XCTAssertEqual(try String(contentsOfFile: worktree + "/agent.log", encoding: .utf8), "agent output\n")
        XCTAssertEqual(try String(contentsOfFile: worktree + "/.env.local", encoding: .utf8), "SECRET=1\n", "back from the Trash")
        XCTAssertTrue(try isListed(worktree))
        XCTAssertTrue(branchExists("feat/x"))

        try FileManager.default.removeItem(atPath: worktree + "/agent.log")
        guard case .failed(let again) = executeWriting(".env.local", "SECRET=2\n") else {
            return XCTFail("the second .env.local would have been deleted for good")
        }
        XCTAssertTrue(again.contains("couldn't be put back"), again)
        XCTAssertEqual(try String(contentsOfFile: worktree + "/.env.local", encoding: .utf8), "SECRET=2\n")
        XCTAssertEqual(try String(contentsOfFile: trashed(".env.local"), encoding: .utf8), "SECRET=1\n")
        XCTAssertTrue(try isListed(worktree))
    }

    /// git hides the ignored files of an untracked folder holding a file
    /// it shows: Claude Code's local settings, a handover in a start folder
    /// (under an untracked one, named as git pathspec magic). They are
    /// listed, and go to the Trash with it, or with the folder for build
    /// output.
    func testIgnoredFilesHiddenInUntrackedFoldersAreListed() throws {
        try setPullRequests([pullRequest(12, "MERGED", head: try head(at: worktree))])
        try write("*.key\n.DS_Store\n*.log\n", to: "info/exclude", in: root + "/widgets/.git")
        try write("{}\n", to: ".claude/settings.local.json", in: worktree)
        try write("key\n", to: ".claude/signing.key", in: worktree)
        try write("finder\n", to: ".claude/.DS_Store", in: worktree)
        try write("# handover\n", to: ":scratch/agent/.claude-handover.md", in: worktree)
        try write("notes\n", to: ":scratch/notes.log", in: worktree)
        // One entry for a folder of ignored files, as git gives it, unless build output is in it.
        try write("a\n", to: ":scratch/logs/a.log", in: worktree)
        try write("b\n", to: ":scratch/logs/b.log", in: worktree)
        try write("c\n", to: ":scratch/cache/c.log", in: worktree)
        try write("finder\n", to: ":scratch/cache/.DS_Store", in: worktree)
        let plan = try readyPlan(agentFolders: [worktree + "/:scratch/agent"])
        XCTAssertEqual(plan.worktree.leftovers, [
            ".claude/settings.local.json", ".claude/signing.key", ":scratch/agent/.claude-handover.md",
            ":scratch/cache/c.log", ":scratch/logs/", ":scratch/notes.log"
        ])
        XCTAssertEqual(plan.worktree.buildOutput, [".claude/.DS_Store", ":scratch/cache/.DS_Store"])

        XCTAssertEqual(
            WorktreeCleanup.execute(plan, tools: tools),
            .cleaned(forcedBranchDelete: false, trashFolder: "widgets.feat-x leftovers")
        )
        XCTAssertEqual(try String(contentsOfFile: trashed(".claude/signing.key"), encoding: .utf8), "key\n")
        XCTAssertEqual(try String(contentsOfFile: trashed(":scratch/notes.log"), encoding: .utf8), "notes\n")
        XCTAssertEqual(try String(contentsOfFile: trashed(":scratch/logs/b.log"), encoding: .utf8), "b\n")
    }

    /// More build output than a command line takes still gets checked.
    func testThousandsOfBuildOutputEntriesAreChecked() throws {
        try setPullRequests([pullRequest(12, "MERGED", head: try head(at: worktree))])
        try write(".DS_Store\n", to: "info/exclude", in: root + "/widgets/.git")
        try write("{}\n", to: ".claude/settings.local.json", in: worktree)
        for index in 0..<4_100 { try write("", to: ".claude/f\(index)/.DS_Store", in: worktree) }
        let plan = try readyPlan()
        XCTAssertEqual(plan.worktree.buildOutput.count, 4_100)
        XCTAssertEqual(plan.worktree.leftovers, [".claude/settings.local.json"])
    }

    func testFolderOfIgnoredFilesUnderABuildNameGoesToTheTrash() throws {
        try setPullRequests([pullRequest(12, "MERGED", head: try head(at: worktree))])
        try write("*.secret\nbuild/\n", to: "info/exclude", in: root + "/widgets/.git")
        try write("key\n", to: "target/signing.secret", in: worktree)
        try write("artifact\n", to: "build/output.o", in: worktree)
        let plan = try readyPlan()
        XCTAssertEqual(plan.worktree.buildOutput, ["build/"])
        XCTAssertEqual(plan.worktree.leftovers, ["target/"])

        XCTAssertEqual(
            WorktreeCleanup.execute(plan, tools: tools),
            .cleaned(forcedBranchDelete: false, trashFolder: "widgets.feat-x leftovers")
        )
        XCTAssertEqual(try String(contentsOfFile: trashed("target/signing.secret"), encoding: .utf8), "key\n")
    }

    func testNewBuildOutputAfterTheCheckDoesNotStopIt() throws {
        try setPullRequests([pullRequest(12, "MERGED", head: try head(at: worktree))])
        try write(".DS_Store\n", to: "info/exclude", in: root + "/widgets/.git")
        let plan = try readyPlan()
        try write("finder\n", to: ".DS_Store", in: worktree)

        XCTAssertEqual(WorktreeCleanup.execute(plan, tools: tools), .cleaned(forcedBranchDelete: false, trashFolder: nil))
        XCTAssertFalse(FileManager.default.fileExists(atPath: worktree))
    }

    // MARK: - Branch Review files

    /// The review of `branch` as the Branch Review column files it,
    /// written once.
    private func review(of branch: String = "feat/x", head: String) throws -> BranchReview.Store {
        let options = BranchReview.Options(gitHub: nil, environment: environment)
        let repository = try XCTUnwrap(BranchReview.repositoryIdentity(root: worktree, options: options))
        let store = try XCTUnwrap(BranchReview.Store(
            repository: repository, branch: branch, stateDirectory: URL(fileURLWithPath: root + "/state")
        ))
        let opened = store.open(
            head: head, pullRequest: .notFound,
            history: BranchReview.History(isOwnCommit: { _ in true }, isInReflog: { _ in true })
        )
        _ = try store.update(try XCTUnwrap(opened.access)) { _ in }.get()
        return store
    }

    func testCleanedUpBranchLosesItsReview() throws {
        tools.reviewStateDirectory = URL(fileURLWithPath: root + "/state")
        let tip = try head(at: worktree)
        let branchReview = try review(head: tip)
        let mainReview = try review(of: "main", head: try head(at: repo))
        let checkpoints = try LocalCheckpoints(stateDirectory: URL(fileURLWithPath: root + "/state"), workspaceID: "cleanup")
        let saved = try checkpoints.save(worktree: worktree, label: "Before cleanup")
        try setPullRequests([pullRequest(12, "MERGED", head: tip)])

        XCTAssertEqual(WorktreeCleanup.execute(try readyPlan(), tools: tools), .cleaned(forcedBranchDelete: false, trashFolder: nil))
        XCTAssertFalse(FileManager.default.fileExists(atPath: branchReview.fileURL.path))
        XCTAssertEqual(mainReview.load().status, .loaded)
        XCTAssertEqual(try checkpoints.list().first?.manifest, saved)
    }

    func testBranchKeptByTheCleanUpKeepsItsReview() throws {
        tools.reviewStateDirectory = URL(fileURLWithPath: root + "/state")
        let tip = try head(at: worktree)
        let branchReview = try review(head: tip)
        try setPullRequests([pullRequest(12, "MERGED", head: tip)])
        try git(["update-ref", "-d", "refs/remotes/origin/feat/x"], at: repo)
        let plan = try readyPlan()
        // git can't delete a branch whose ref is locked.
        try write("", to: "refs/heads/feat/x.lock", in: root + "/widgets/.git")

        guard case .branchKept = WorktreeCleanup.execute(plan, tools: tools) else {
            return XCTFail("the branch should have been kept")
        }
        XCTAssertTrue(branchExists("feat/x"))
        XCTAssertEqual(branchReview.load().status, .loaded)
    }

    func testTrashFailurePutsTheLeftoversBack() throws {
        try setPullRequests([pullRequest(12, "MERGED", head: try head(at: worktree))])
        try write("# handover\n", to: ".claude-handover.md", in: worktree)
        try write("{}\n", to: ".claude/settings.local.json", in: worktree)
        let plan = try readyPlan()
        tools.trash = { _ in throw CocoaError(.fileWriteVolumeReadOnly) }

        guard case .failed(let message) = WorktreeCleanup.execute(plan, tools: tools) else {
            return XCTFail("no Trash, no cleanup")
        }
        XCTAssertTrue(message.hasPrefix("Couldn't move the leftovers to the Trash"), message)
        XCTAssertEqual(try String(contentsOfFile: worktree + "/.claude-handover.md", encoding: .utf8), "# handover\n")
        XCTAssertTrue(FileManager.default.fileExists(atPath: worktree + "/.claude/settings.local.json"))
        XCTAssertTrue(try isListed(worktree))
        XCTAssertTrue(branchExists("feat/x"))
    }

    // MARK: - Hidden work

    func testNestedWorktreeBlocks() throws {
        // Claude Code keeps its own worktrees under an ignored .claude/.
        try write(".claude/\n", to: "info/exclude", in: root + "/widgets/.git")
        try git(["worktree", "add", "-q", "-b", "agent", worktree + "/.claude/worktrees/agent"], at: repo)
        try setPullRequests([pullRequest(12, "MERGED", head: try head(at: worktree))])
        let report = try report()
        XCTAssertNil(report.plan)
        XCTAssertEqual(report.problems, ["Other worktrees are inside it: .claude/worktrees/agent."])
    }

    func testEditsHiddenFromStatusBlock() throws {
        try write("secret=placeholder\n", to: "config.txt", in: worktree)
        try git(["add", "config.txt"], at: worktree)
        try commit("config", at: worktree)
        try setPullRequests([pullRequest(12, "MERGED", head: try head(at: worktree))])
        try git(["update-index", "--skip-worktree", "config.txt"], at: worktree)
        try write("secret=real\n", to: "config.txt", in: worktree)

        let report = try report()
        XCTAssertNil(report.plan)
        XCTAssertEqual(report.worktree.changes, [])
        XCTAssertEqual(report.problems, ["Files git status doesn't check (skip-worktree or assume-unchanged): config.txt."])
    }

    func testFolderNamedForAnotherBranchIsFlagged() throws {
        try git(["checkout", "-q", "-b", "fix/other"], at: worktree)
        try setPullRequests([pullRequest(20, "MERGED", head: try head(at: worktree))])
        XCTAssertFalse(try readyPlan().worktree.folderMatchesBranch)
    }
}

/// The pure parts: status parsing and the pull request verdict.
final class WorktreeCleanupVerdictTests: XCTestCase {
    private let tip = String(repeating: "a", count: 40)
    private let other = String(repeating: "b", count: 40)

    private func pullRequest(_ number: Int, _ state: String, head: String) -> WorktreeCleanup.PullRequest {
        WorktreeCleanup.PullRequest(number: number, state: GitHub.PullRequestState(state)!, headOid: head, url: "https://github.com/acme/w/pull/\(number)")
    }

    func testStatusEntriesSkipTheOriginalPathOfARename() {
        let output = "R  new.swift\0old.swift\0 M changed.swift\0?? .claude-handover.md\0"
        XCTAssertEqual(WorktreeCleanup.statusEntries(output), [
            .init(code: "R ", path: "new.swift"),
            .init(code: " M", path: "changed.swift"),
            .init(code: "??", path: ".claude-handover.md")
        ])
        // Cut by bytes: a leading combining accent isn't one Character
        // with the space before it.
        XCTAssertEqual(
            WorktreeCleanup.statusEntries("?? \u{301}.claude-handover.md\0"),
            [.init(code: "??", path: "\u{301}.claude-handover.md")]
        )
    }

    func testMalformedStatusReadsAsAChange() {
        // Never a clean tree: the badge and the clean-up fail closed.
        XCTAssertEqual(WorktreeCleanup.statusEntries("?? a\0xy\0"), [
            .init(code: "??", path: "a"), .init(code: "", path: "xy")
        ])
        XCTAssertTrue(GitDetect.isDirty(status: Data("xy\0".utf8)))
        XCTAssertEqual(WorktreeCleanup.describe(.init(code: "", path: "xy")), "xy (unreadable git status)")
    }

    func testExactHeadWinsWithoutAskingGit() {
        let verdict = WorktreeCleanup.verdict(
            branch: "b", tip: tip, candidates: [pullRequest(3, "MERGED", head: other), pullRequest(2, "MERGED", head: tip)]
        ) { _ in
            XCTFail("no ancestry check for an exact head")
            return .notContained
        }
        XCTAssertEqual(verdict.pullRequest?.number, 2)
        XCTAssertEqual(verdict.problems, [])
    }

    func testAncestorOfAnyMergedHeadIsEnough() {
        let verdict = WorktreeCleanup.verdict(
            branch: "b", tip: tip, candidates: [pullRequest(3, "MERGED", head: other), pullRequest(2, "CLOSED", head: tip)]
        ) { $0 == self.other ? .contained : .notContained }
        XCTAssertEqual(verdict.pullRequest?.number, 3)
        XCTAssertEqual(verdict.problems, [])
    }

    func testClosedPullRequestWithTheSameHeadIsNotAMerge() {
        let verdict = WorktreeCleanup.verdict(
            branch: "b", tip: tip, candidates: [pullRequest(2, "CLOSED", head: tip)]
        ) { _ in .contained }
        XCTAssertEqual(verdict.problems, ["Pull request #2 was closed without being merged."])
        XCTAssertEqual(verdict.notMerged, "PR #2 closed without merging")
    }

    func testHiddenEntriesAreSkipWorktreeOrAssumeUnchanged() {
        let output = "H tracked.txt\0S config.json\0h assumed.txt\0s both.txt\0M conflict.txt\0S \u{301}x.txt\0"
        XCTAssertEqual(WorktreeCleanup.hiddenEntries(output), ["config.json", "assumed.txt", "both.txt", "\u{301}x.txt"])
    }

    func testBuildOutputSummaryFoldsRepeatedNames() {
        let worktree = WorktreeCleanup.Worktree(
            path: "/tmp/w", mainCheckout: "/tmp/m", commonDirectory: "/tmp/m/.git", branch: "b", tip: nil,
            isLocked: false, changes: [],
            hiddenFiles: [], nestedWorktrees: [], untrackedDisposable: [], modifiedDisposable: [], deletedDisposable: [],
            ignoredEntries: [".DS_Store", ".build/", ".env", "Sources/.DS_Store", "Tests/.DS_Store"],
            buildOutput: [".DS_Store", ".build/", "Sources/.DS_Store", "Tests/.DS_Store"]
        )
        XCTAssertEqual(worktree.leftovers, [".env"])
        XCTAssertEqual(worktree.buildOutputSummary, [".DS_Store ×3", ".build/"])
    }

    func testBuildOutputIsTheOnlyIgnoredEntryNotTrashed() {
        XCTAssertTrue(WorktreeCleanup.isRegenerable(".build/"))
        XCTAssertTrue(WorktreeCleanup.isRegenerable("app/node_modules/"))
        XCTAssertTrue(WorktreeCleanup.isRegenerable("Sources/.DS_Store"))
        XCTAssertFalse(WorktreeCleanup.isRegenerable(".env"))
        XCTAssertFalse(WorktreeCleanup.isRegenerable(".claude/"))
        XCTAssertFalse(WorktreeCleanup.isRegenerable("vendor/"))
    }
}

/// What the confirmations list and which rows the bulk list preselects.
final class WorktreeCleanupCandidateTests: XCTestCase {
    private typealias LiveAgent = WorkspaceClosePolicy.LiveAgent

    private func plan(
        folder: String = "widgets.feat-x", disposable: [String] = [], ignored: [String] = []
    ) -> WorktreeCleanup.Plan {
        let worktree = WorktreeCleanup.Worktree(
            path: "/tmp/\(folder)", mainCheckout: "/tmp/widgets", commonDirectory: "/tmp/widgets/.git", branch: "feat/x",
            tip: String(repeating: "a", count: 40), isLocked: false, changes: [], hiddenFiles: [],
            nestedWorktrees: [], untrackedDisposable: disposable, modifiedDisposable: [], deletedDisposable: [],
            ignoredEntries: ignored,
            buildOutput: ignored.filter(WorktreeCleanup.isRegenerable)
        )
        let pullRequest = WorktreeCleanup.PullRequest(
            number: 12, state: .merged, headOid: String(repeating: "a", count: 40), url: "https://github.com/acme/widgets/pull/12"
        )
        return WorktreeCleanup.Plan(worktree: worktree, branch: "feat/x", tip: worktree.tip ?? "", pullRequest: pullRequest)
    }

    private func candidate(
        _ plan: WorktreeCleanup.Plan?,
        agents: [LiveAgent] = [],
        foreignAgents: [String] = [],
        unsavedEditors: [String] = [],
        titles: [String] = ["feat/x"]
    ) -> WorktreeCleanupCandidate {
        WorktreeCleanupCandidate(
            path: plan?.worktree.path ?? "/tmp/widgets.feat-x",
            workspaces: titles.enumerated().map { .init(id: "ws\($0.offset)", title: $0.element, cwd: "/tmp/widgets.feat-x") },
            agents: agents,
            foreignAgents: foreignAgents,
            unsavedEditors: unsavedEditors,
            inspection: plan.map {
                .inspected(WorktreeCleanup.Report(worktree: $0.worktree, pullRequest: $0.pullRequest, problems: []))
            } ?? .folderMissing
        )
    }

    func testReadyWithoutAgentsOrWithIdleOnesIsPreselected() {
        let ready = plan()
        XCTAssertEqual(candidate(ready).availability, .ready(ready, preselected: true))
        XCTAssertEqual(
            candidate(ready, agents: [LiveAgent(agent: .claude, status: .idle)]).availability,
            .ready(ready, preselected: true)
        )
    }

    func testClosingAloneSaysWhetherTheFolderStays() {
        XCTAssertEqual(candidate(plan()).closeAnywayLines().last?.hasSuffix("the folder and its branch stay."), true)
        XCTAssertEqual(candidate(nil, unsavedEditors: ["feat/x"]).closeAnywayLines().last?.hasSuffix("the folder no longer exists."), true)
    }

    func testBusyOrUntrustedAgentIsOfferedButNotPreselected() {
        let ready = plan()
        for status in [AgentStatus.working, .needsAttention, nil] {
            XCTAssertEqual(
                candidate(ready, agents: [LiveAgent(agent: .claude, status: status)]).availability,
                .ready(ready, preselected: false)
            )
        }
    }

    func testHubUnopenedOrImportedWorktreeIsOfferedButNotPreselected() {
        let hub = plan(folder: "widgets.chore-audit")
        XCTAssertEqual(candidate(hub).availability, .ready(hub, preselected: false))
        XCTAssertTrue(candidate(hub).detail.contains("folder named for another branch"))
        let ready = plan()
        XCTAssertEqual(candidate(ready, titles: []).availability, .ready(ready, preselected: false))
        XCTAssertTrue(candidate(ready, titles: []).detail.contains("not open in Nirux"))
        var imported = candidate(ready)
        imported.hasImportedWorkspace = true
        XCTAssertEqual(imported.availability, .ready(ready, preselected: false), "Nirux didn't make it")
    }

    func testUnsavedEditorOrForeignAgentBlocks() {
        XCTAssertEqual(candidate(nil).availability, .closeOnly)
        XCTAssertEqual(
            candidate(nil, unsavedEditors: ["feat/x"]).availability,
            .blocked(["Unsaved editor changes in “feat/x”."])
        )
        XCTAssertEqual(
            candidate(plan(), unsavedEditors: ["feat/x"]).availability,
            .blocked(["Unsaved editor changes in “feat/x”."])
        )
        XCTAssertEqual(
            candidate(plan(), foreignAgents: ["Claude in “main”"]).availability,
            .blocked(["Running in this folder from another workspace: Claude in “main”."])
        )
    }

    func testNotMergedYetIsOneQuietLineNotAFailure() {
        let ready = plan()
        // Uncommitted work and an unsaved editor are work in progress here.
        let waiting = WorktreeCleanupCandidate(
            path: ready.worktree.path, workspaces: [], agents: [], unsavedEditors: ["feat/x"],
            inspection: .inspected(WorktreeCleanup.Report(
                worktree: ready.worktree, pullRequest: nil,
                problems: ["Uncommitted changes: a (modified).", "Pull request #15 for feat/x is still open."],
                notMerged: "PR #15 open"
            ))
        )
        XCTAssertEqual(waiting.availability, .notMerged("PR #15 open"))
        XCTAssertEqual(waiting.detail, "Not merged yet · PR #15 open")
    }

    func testProblemsBlock() {
        let ready = plan()
        let blocked = WorktreeCleanupCandidate(
            path: ready.worktree.path, workspaces: [], agents: [], unsavedEditors: [],
            inspection: .inspected(WorktreeCleanup.Report(
                worktree: ready.worktree, pullRequest: ready.pullRequest,
                problems: ["Uncommitted changes: a (modified).", "The worktree is locked (git worktree unlock)."]
            ))
        )
        XCTAssertEqual(
            blocked.availability,
            .blocked(["Uncommitted changes: a (modified).", "The worktree is locked (git worktree unlock)."])
        )
        XCTAssertEqual(blocked.detail, "PR #12 merged · Uncommitted changes: a (modified). (+1 more)")
        XCTAssertEqual(blocked.title, "widgets.feat-x · feat/x")
    }

    func testConfirmationListsExactlyWhatGoes() {
        let ignored = [".build/", ".env", "a/", "b/", "c/", "d/", "e/", "f/", "g/", "h/"]
        let ready = plan(disposable: [".claude-handover.md"], ignored: ignored)
        let lines = candidate(ready, agents: [LiveAgent(agent: .claude, status: .idle)], titles: ["x", "x tests"])
            .confirmationLines(for: ready)
        XCTAssertEqual(lines, [
            "Pull request #12 is merged. This:",
            "• closes the workspaces “x”, “x tests” and waits for their programs to end",
            "• deletes the folder /tmp/widgets.feat-x",
            "• deletes the local branch feat/x",
            "• moves to the Trash, in “widgets.feat-x leftovers”: .claude-handover.md, .env, a/, b/, c/, d/, e/, f/, g/, h/",
            "• deletes its build output: .build/",
            "Claude is idle — closing the workspaces ends its session.",
            "The remote branch is not touched."
        ])
    }

    func testConfirmationWarnsAboutAFolderNamedForAnotherBranch() {
        let hub = plan(folder: "widgets.chore-audit")
        let lines = candidate(hub).confirmationLines(for: hub)
        XCTAssertTrue(lines.contains(
            "The folder isn’t named for feat/x: it may be a base reused across branches, with plans of its own."
        ))
    }

    func testSummaryRecapsEachCheckedWorktreeAndTheAgents() {
        let ready = plan(disposable: [".claude-handover.md"], ignored: [".build/"])
        let lines = WorktreeCleanupCandidate.summaryLines(for: [
            candidate(ready, agents: [LiveAgent(agent: .claude, status: .idle)]),
            candidate(nil, titles: ["old"])
        ])
        XCTAssertEqual(lines, [
            "• widgets.feat-x · feat/x, PR #12: folder and branch feat/x",
            "    to the Trash: .claude-handover.md",
            "    build output deleted: .build/",
            "• widgets.feat-x: folder already gone, workspace closes",
            "",
            "Closing their workspaces ends these agent sessions:",
            "• Claude idle in “feat/x”",
            "",
            "Leftovers go to the Trash, one folder per worktree. Remote branches are not touched."
        ])
    }

    @MainActor
    func testCleanupPathFollowsLinkedWorktreesOnly() throws {
        let base = try temporaryFolder("nirux-cleanup-path")
        let main = base.appendingPathComponent("repo")
        let linked = base.appendingPathComponent("repo.feat-x")
        let submodule = main.appendingPathComponent("vendor/lib")
        try FileManager.default.createDirectory(at: main.appendingPathComponent(".git/objects"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: linked.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: submodule, withIntermediateDirectories: true)
        try "gitdir: \(main.path)/.git/worktrees/repo.feat-x\n"
            .write(to: linked.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        try "gitdir: ../../.git/modules/vendor/lib\n"
            .write(to: submodule.appendingPathComponent(".git"), atomically: true, encoding: .utf8)

        XCTAssertEqual(NiruxShellView.worktreeCleanupPath(forCwd: linked.path), linked.path)
        XCTAssertEqual(NiruxShellView.worktreeCleanupPath(forCwd: linked.path + "/Sources"), linked.path)
        // A folder that's gone is only closed, even inside a worktree that's
        // still there: it may have been a worktree of its own.
        XCTAssertEqual(NiruxShellView.worktreeCleanupPath(forCwd: linked.path + "/Gone"), linked.path + "/Gone")
        XCTAssertNil(NiruxShellView.worktreeCleanupPath(forCwd: main.path))
        XCTAssertNil(NiruxShellView.worktreeCleanupPath(forCwd: submodule.path))
        XCTAssertNil(NiruxShellView.worktreeCleanupPath(forCwd: base.path))
        let gone = base.appendingPathComponent("gone").path
        XCTAssertEqual(NiruxShellView.worktreeCleanupPath(forCwd: gone), gone)
        XCTAssertEqual(NiruxShellView.worktreeCleanupPath(forCwd: main.path + "/deleted"), main.path + "/deleted")
    }
}
