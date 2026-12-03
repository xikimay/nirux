import XCTest
@testable import Nirux

/// `LocalMerge` (Keep and Discard) on real, temporary repositories: a
/// project on main, and a task's worktree on feat/x. Git runs without the
/// developer's global and system config; the Trash is a folder of the test.
final class LocalMergeTests: XCTestCase {
    private var root: String!
    private var project: String!
    private var task: String!
    private var tools: WorktreeCleanup.Tools!

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("nirux-local-merge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        root = try XCTUnwrap(base.path.realPath)
        project = root + "/widgets"
        task = root + "/widgets.feat-x"
        tools = WorktreeCleanup.Tools(environment: [
            "HOME": root, "XDG_CONFIG_HOME": root, "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "test@example.com",
            "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "test@example.com"
        ], timeout: 30)
        try FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: true)
        try "one\ntwo\n".write(toFile: project + "/notes.txt", atomically: true, encoding: .utf8)
        try git(["init", "-q", "-b", "main"], at: project)
        try git(["add", "notes.txt"], at: project)
        try git(["commit", "-q", "-m", "initial"], at: project)
        try git(["worktree", "add", "-q", "-b", "feat/x", task], at: project)
    }

    override func tearDown() {
        if let root { try? FileManager.default.removeItem(atPath: root) }
    }

    /// A tag named like the project's branch changes nothing.
    func testKeepMergesTheTasksBranchWithAMergeCommit() throws {
        try commit("one\ntwo\nthree\n", in: task)
        try git(["tag", "main"], at: project)
        let before = try git(["rev-parse", "HEAD"], at: project)

        XCTAssertEqual(LocalMerge.keep(worktree: task, branch: "feat/x", into: "main", tools: tools), .kept(branch: "feat/x", into: "main"))
        XCTAssertEqual(try git(["rev-parse", "HEAD^1"], at: project), before)
        XCTAssertEqual(try git(["rev-parse", "HEAD^2"], at: project), try git(["rev-parse", "HEAD"], at: task))
        XCTAssertEqual(try git(["log", "-1", "--format=%s"], at: project), "Merge branch 'feat/x' into main")
        XCTAssertEqual(try String(contentsOfFile: project + "/notes.txt", encoding: .utf8), "one\ntwo\nthree\n")
        XCTAssertEqual(LocalMerge.keep(worktree: task, branch: "feat/x", into: "main", tools: tools), .alreadyIn(branch: "feat/x", into: "main"))
    }

    /// Each refusal leaves the project as it was: same commit, no change,
    /// no merge in progress.
    func testKeepChangesNothingWhenItCantMergeCleanly() throws {
        try commit("one\ndeux\n", in: task)
        try assertRefused(containing: "The task is on feat/x now, not feat/old", branch: "feat/old")

        try "draft\n".write(toFile: task + "/draft.txt", atomically: true, encoding: .utf8)
        try assertRefused(containing: "The task has uncommitted changes")
        try FileManager.default.removeItem(atPath: task + "/draft.txt")

        try "one\nTWO\n".write(toFile: project + "/notes.txt", atomically: true, encoding: .utf8)
        try assertRefused(containing: "The project (main) has uncommitted changes", projectClean: false)
        try git(["checkout", "--", "notes.txt"], at: project)

        try git(["checkout", "-q", "--detach"], at: project)
        try assertRefused(containing: "has no branch checked out")
        try git(["checkout", "-q", "-b", "side", "main"], at: project)
        try assertRefused(containing: "The project is on side now, not main")
        try commit("one\nSIDE\n", in: project)
        try git(["checkout", "-q", "main"], at: project)
        try commit("one\nzwei\n", in: project)

        XCTAssertNotEqual(WorktreeCleanup.git(["merge", "side"], in: project, tools: tools).status, 0)
        try assertRefused(containing: "A merge is in progress", projectClean: false)
        try git(["merge", "--abort"], at: project)
        try git(["checkout", "-q", "side"], at: project)
        XCTAssertNotEqual(WorktreeCleanup.git(["rebase", "main"], in: project, tools: tools).status, 0)
        try assertRefused(containing: "A rebase is in progress", projectClean: false)
        try git(["rebase", "--abort"], at: project)
        try git(["checkout", "-q", "main"], at: project)

        try assertRefused(containing: "Merging feat/x into main would conflict in notes.txt")
    }

    /// The project ignores .vscode/ and build, where the user keeps files;
    /// the task commits files there. Keep refuses until they're moved
    /// away: git would replace them, keeping no copy.
    func testKeepNeverReplacesFilesTheProjectIgnores() throws {
        try ".vscode/\nbuild\n".write(toFile: project + "/.gitignore", atomically: true, encoding: .utf8)
        try git(["add", ".gitignore"], at: project)
        try git(["commit", "-q", "-m", "ignore"], at: project)
        try FileManager.default.createDirectory(atPath: project + "/.vscode", withIntermediateDirectories: true)
        try "mine\n".write(toFile: project + "/.vscode/settings.json", atomically: true, encoding: .utf8)
        try "my build notes\n".write(toFile: project + "/build", atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(atPath: task + "/.vscode", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: task + "/build", withIntermediateDirectories: true)
        try "theirs\n".write(toFile: task + "/.vscode/settings.json", atomically: true, encoding: .utf8)
        try "log\n".write(toFile: task + "/build/log.txt", atomically: true, encoding: .utf8)
        try git(["add", ".vscode/settings.json", "build/log.txt"], at: task)
        try git(["commit", "-q", "-m", "editor settings"], at: task)

        try assertRefused(containing: "would replace files of the project that git doesn’t track: .vscode/settings.json, build/log.txt")
        XCTAssertEqual(try String(contentsOfFile: project + "/.vscode/settings.json", encoding: .utf8), "mine\n")
        XCTAssertEqual(try String(contentsOfFile: project + "/build", encoding: .utf8), "my build notes\n")

        try FileManager.default.removeItem(atPath: project + "/.vscode")
        try FileManager.default.removeItem(atPath: project + "/build")
        XCTAssertEqual(LocalMerge.keep(worktree: task, branch: "feat/x", into: "main", tools: tools), .kept(branch: "feat/x", into: "main"))
        XCTAssertEqual(try String(contentsOfFile: project + "/.vscode/settings.json", encoding: .utf8), "theirs\n")
    }

    /// The task renames Readme.md to README.md and Docs to docs, and turns
    /// the file guide into a folder and the folder assets into a file. On a
    /// disk that ignores case, as macOS's does by default, what the merge
    /// adds stands where what it removes is. A file of the user's under
    /// another case still stops it.
    func testKeepTakesRenamesThatOnlyChangeCase() throws {
        try FileManager.default.createDirectory(atPath: project + "/Docs", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: project + "/assets", withIntermediateDirectories: true)
        for (name, text) in ["Readme.md": "read me\n", "Docs/a.md": "a\n", "guide": "guide\n", "assets/logo.txt": "logo\n", ".gitignore": "/todo.md\n"] {
            try text.write(toFile: project + "/" + name, atomically: true, encoding: .utf8)
        }
        try git(["add", "."], at: project)
        try git(["commit", "-q", "-m", "files"], at: project)
        try XCTSkipUnless(FileManager.default.fileExists(atPath: project + "/README.MD"), "this disk tells case apart")
        try git(["merge", "-q", "main"], at: task)
        try git(["mv", "Readme.md", "README.md"], at: task)
        try git(["mv", "Docs", "Docs-"], at: task)
        try git(["mv", "Docs-", "docs"], at: task)
        try git(["rm", "-q", "guide", "assets/logo.txt"], at: task)
        try FileManager.default.createDirectory(atPath: task + "/guide", withIntermediateDirectories: true)
        for (name, text) in ["guide/index.md": "guide\n", "assets": "assets\n", "TODO.md": "to do\n"] {
            try text.write(toFile: task + "/" + name, atomically: true, encoding: .utf8)
        }
        try git(["add", "-f", "guide/index.md", "assets", "TODO.md"], at: task)
        try git(["commit", "-q", "-m", "reshape"], at: task)
        try "mine\n".write(toFile: project + "/todo.md", atomically: true, encoding: .utf8)

        try assertRefused(containing: "that git doesn’t track: TODO.md. Move them away")
        XCTAssertEqual(try String(contentsOfFile: project + "/todo.md", encoding: .utf8), "mine\n")

        try FileManager.default.removeItem(atPath: project + "/todo.md")
        XCTAssertEqual(LocalMerge.keep(worktree: task, branch: "feat/x", into: "main", tools: tools), .kept(branch: "feat/x", into: "main"))
        XCTAssertEqual(
            Set(try FileManager.default.contentsOfDirectory(atPath: project)),
            [".git", ".gitignore", "notes.txt", "README.md", "TODO.md", "assets", "docs", "guide"]
        )
        XCTAssertEqual(try git(["status", "--porcelain"], at: project), "")
    }

    /// The project moves between the checks and the merge: a commit lands,
    /// the user switches branch or starts a merge of their own. Keep refuses and leaves it
    /// all as it is.
    func testAProjectThatMovesMeanwhileIsLeftAsItIs() throws {
        try commit("one\ndeux\n", in: task)
        try "a\n".write(toFile: project + "/other.txt", atomically: true, encoding: .utf8)
        try git(["add", "other.txt"], at: project)
        try git(["commit", "-q", "-m", "other"], at: project)
        try git(["checkout", "-q", "-b", "side"], at: project)
        try "SIDE\n".write(toFile: project + "/other.txt", atomically: true, encoding: .utf8)
        try git(["commit", "-q", "-am", "side"], at: project)
        try git(["checkout", "-q", "main"], at: project)
        try "MAIN\n".write(toFile: project + "/other.txt", atomically: true, encoding: .utf8)
        try git(["commit", "-q", "-am", "main"], at: project)
        let wrapper = root + "/git"
        try """
        #!/bin/sh
        if [ "$1 $2" = "merge --ff-only" ]; then
          case "$RACE" in
            commit) echo race > race.txt && /usr/bin/git add race.txt && /usr/bin/git -c core.hooksPath=/dev/null commit -q -m race ;;
            merge) /usr/bin/git -c core.hooksPath=/dev/null merge -q side > /dev/null 2>&1 ;;
          esac
        fi
        if [ "$1" = commit-tree ] && [ "$RACE" = switch ]; then /usr/bin/git switch -q -c other; fi
        exec /usr/bin/git "$@"
        """.write(toFile: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper)
        let keep = { (race: String) -> LocalMerge.Outcome in
            self.tools.gitPath = wrapper
            self.tools.environment["RACE"] = race
            defer { self.tools.gitPath = "/usr/bin/git" }
            return LocalMerge.keep(worktree: self.task, branch: "feat/x", into: "main", tools: self.tools)
        }

        guard case .refused(let moved) = keep("commit") else { return XCTFail("kept") }
        XCTAssertTrue(moved.hasPrefix("git didn’t merge feat/x"), moved)
        XCTAssertEqual(try git(["log", "-1", "--format=%s"], at: project), "race")
        XCTAssertFalse(isMerging())
        XCTAssertEqual(try git(["status", "--porcelain", "--untracked-files=no"], at: project), "")

        let main = try git(["rev-parse", "main"], at: project)
        XCTAssertEqual(keep("switch"), .refused("The project is on other now, not main. Nothing was merged."))
        XCTAssertEqual(try git(["rev-parse", "other"], at: project), main, "git fast-forwards the branch checked out")
        XCTAssertEqual(try git(["rev-parse", "main"], at: project), main)
        try git(["switch", "-q", "main"], at: project)

        guard case .refused = keep("merge") else { return XCTFail("kept") }
        XCTAssertEqual(try git(["rev-parse", "MERGE_HEAD"], at: project), try git(["rev-parse", "side"], at: project), "the user's merge")
        XCTAssertEqual(try git(["log", "-1", "--format=%s"], at: project), "race")
    }

    func testOfferedOnlyWithoutGitHub() throws {
        let gitDir = try git(["rev-parse", "--absolute-git-dir"], at: task)
        let offered = { NiruxShellView.offersLocalMerge(gitDir: gitDir, gitHubReachable: $0) }
        XCTAssertTrue(offered(true), "no remote")
        try git(["remote", "add", "lab", "https://gitlab.com/acme/widgets.git"], at: project)
        XCTAssertTrue(offered(true), "a remote elsewhere")
        try git(["remote", "add", "origin", "git@github.com:acme/widgets.git"], at: project)
        XCTAssertFalse(offered(true), "GitHub, and gh to reach it")
        XCTAssertTrue(offered(false), "gh missing or signed out")
        XCTAssertFalse(NiruxShellView.hasGitHubRemote(config: "[submodule \"lib\"]\n\turl = https://github.com/acme/lib.git\n"))
        XCTAssertTrue(NiruxShellView.hasGitHubRemote(config: "[remote \"o\"]\n\tpushurl = https://github.com/acme/w.git\n"))
        XCTAssertTrue(NiruxShellView.hasGitHubRemote(config: "[Remote \"o\"]\n\turl = \"git@github.com:acme/w.git\"\n"))

        XCTAssertEqual(NiruxShellView.headBranch(gitDir: gitDir), "feat/x")
        XCTAssertEqual(NiruxShellView.headBranch(gitDir: NiruxShellView.commonDirectory(of: gitDir)), "main")
        try git(["checkout", "-q", "--detach"], at: project)
        XCTAssertNil(NiruxShellView.headBranch(gitDir: NiruxShellView.commonDirectory(of: gitDir)))
    }

    /// gh's hosts file loses github.com on `gh auth logout`.
    func testGitHubCLISignedIn() throws {
        let signedIn = { NiruxShellView.gitHubCLISignedIn(environment: $0, home: self.root) }
        XCTAssertFalse(signedIn([:]), "never signed in")
        try FileManager.default.createDirectory(atPath: root + "/.config/gh", withIntermediateDirectories: true)
        try "github.com:\n    user: someone\n".write(toFile: root + "/.config/gh/hosts.yml", atomically: true, encoding: .utf8)
        XCTAssertTrue(signedIn([:]))
        try FileManager.default.createDirectory(atPath: root + "/ghe", withIntermediateDirectories: true)
        try "ghe.example.com:\n    user: someone\n".write(toFile: root + "/ghe/hosts.yml", atomically: true, encoding: .utf8)
        XCTAssertFalse(signedIn(["GH_CONFIG_DIR": root + "/ghe"]), "another host only")
        XCTAssertTrue(signedIn(["GH_CONFIG_DIR": root + "/ghe", "GH_TOKEN": "token"]))
    }

    // MARK: - Discard

    /// Unmerged: the folder goes to the Trash with its uncommitted work, git
    /// forgets the worktree, the branch stays. The question says so.
    @MainActor
    func testDiscardKeepsABranchTheProjectDoesntHold() throws {
        try commit("one\ndeux\n", in: task)
        let tip = try git(["rev-parse", "HEAD"], at: task)
        try "draft\n".write(toFile: task + "/draft.txt", atomically: true, encoding: .utf8)
        let trash = try useTestTrash()

        let plan = try LocalMerge.discardPlan(worktree: task, tools: tools).get()
        XCTAssertFalse(plan.isMerged)
        try "written after the question\n".write(toFile: task + "/late.txt", atomically: true, encoding: .utf8)
        let lines = NiruxShellView.discardLines(plan, candidate: WorktreeCleanupCandidate(
            path: task, workspaces: [], agents: [], unsavedEditors: [], inspection: nil
        ))
        XCTAssertTrue(lines[0].hasPrefix("Its folder goes to the Trash with its uncommitted changes (draft.txt"), lines[0])
        XCTAssertEqual(lines.dropFirst(), ["Branch feat/x stays: main doesn’t hold all of it. Delete it yourself once you don’t need it."])
        XCTAssertEqual(LocalMerge.discard(plan, tools: tools), .discarded(trashed: trash + "/widgets.feat-x", branchDeleted: false, problem: nil))
        XCTAssertEqual(try String(contentsOfFile: trash + "/widgets.feat-x/draft.txt", encoding: .utf8), "draft\n")
        XCTAssertTrue(FileManager.default.fileExists(atPath: trash + "/widgets.feat-x/late.txt"))
        XCTAssertEqual(try worktreeCount(), 1)
        XCTAssertEqual(try git(["rev-parse", "feat/x"], at: project), tip)
    }

    /// Another worktree whose folder is missing (on a drive not mounted)
    /// stays registered.
    func testDiscardDeletesABranchItKept() throws {
        let away = root + "/widgets.feat-y"
        try git(["worktree", "add", "-q", "-b", "feat/y", away], at: project)
        try FileManager.default.moveItem(atPath: away, toPath: root + "/unmounted")
        try commit("one\ndeux\n", in: task)
        XCTAssertEqual(LocalMerge.keep(worktree: task, branch: "feat/x", into: "main", tools: tools), .kept(branch: "feat/x", into: "main"))
        _ = try useTestTrash()

        let plan = try LocalMerge.discardPlan(worktree: task, tools: tools).get()
        XCTAssertTrue(plan.isMerged)
        tools.reviewStateDirectory = URL(fileURLWithPath: root + "/state")
        let review = try XCTUnwrap(BranchReview.Store(
            repository: plan.worktree.commonDirectory, branch: "feat/x", stateDirectory: URL(fileURLWithPath: root + "/state")
        )).fileURL
        try FileManager.default.createDirectory(at: review.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: review)
        guard case .discarded(_, branchDeleted: true, problem: nil) = LocalMerge.discard(plan, tools: tools) else { return XCTFail("branch kept") }
        XCTAssertNotEqual(WorktreeCleanup.git(["rev-parse", "-q", "--verify", "refs/heads/feat/x"], in: project, tools: tools).status, 0)
        XCTAssertEqual(try worktreeCount(), 2)
        XCTAssertTrue(try git(["worktree", "list", "--porcelain"], at: project).contains("worktree \(away)\n"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: review.path), "its Branch Review")
    }

    /// git refuses to forget the worktree: the folder is in the Trash, and
    /// Discard says why the branch the question named stays.
    func testDiscardSaysWhatGitDidntDo() throws {
        try commit("one\ndeux\n", in: task)
        XCTAssertEqual(LocalMerge.keep(worktree: task, branch: "feat/x", into: "main", tools: tools), .kept(branch: "feat/x", into: "main"))
        _ = try useTestTrash()
        let wrapper = root + "/git"
        try """
        #!/bin/sh
        [ "$1 $2" = "worktree remove" ] && { echo "fatal: refused" >&2; exit 128; }
        exec /usr/bin/git "$@"
        """.write(toFile: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper)
        tools.gitPath = wrapper

        let plan = try LocalMerge.discardPlan(worktree: task, tools: tools).get()
        XCTAssertTrue(plan.isMerged)
        guard case .discarded(_, false, let problem?) = LocalMerge.discard(plan, tools: tools) else { return XCTFail("no problem told") }
        XCTAssertEqual(problem, "git still lists its worktree: fatal: refused")
        XCTAssertFalse(FileManager.default.fileExists(atPath: task))
        XCTAssertEqual(WorktreeCleanup.git(["rev-parse", "-q", "--verify", "refs/heads/feat/x"], in: project, tools: tools).status, 0)
    }

    /// The folder couldn't go to the Trash, the task changed after the
    /// question, or it has no branch: the folder, the worktree and the
    /// branch stay.
    func testDiscardChangesNothingWhenItCant() throws {
        try commit("one\ndeux\n", in: task)
        XCTAssertEqual(LocalMerge.keep(worktree: task, branch: "feat/x", into: "main", tools: tools), .kept(branch: "feat/x", into: "main"))
        tools.trash = { _ in throw CocoaError(.fileWriteNoPermission) }

        let plan = try LocalMerge.discardPlan(worktree: task, tools: tools).get()
        guard case .refused(let notTrashed) = LocalMerge.discard(plan, tools: tools) else { return XCTFail("discarded") }
        XCTAssertTrue(notTrashed.hasPrefix("Its folder couldn’t go to the Trash"), notTrashed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: task + "/notes.txt"))
        XCTAssertEqual(try worktreeCount(), 2)
        XCTAssertEqual(try git(["rev-parse", "feat/x"], at: project), try git(["rev-parse", "HEAD"], at: task))

        // The agent ran on while the question was up: a commit, then a detached HEAD.
        _ = try useTestTrash()
        try commit("one\ndrei\n", in: task)
        guard case .refused(let changed) = LocalMerge.discard(plan, tools: tools) else { return XCTFail("discarded") }
        XCTAssertEqual(changed, "The task changed after the question. Discard it again to see what goes.")
        let replanned = try LocalMerge.discardPlan(worktree: task, tools: tools).get()
        try git(["checkout", "-q", "--detach"], at: task)
        guard case .refused(let detached) = LocalMerge.discard(replanned, tools: tools) else { return XCTFail("discarded") }
        XCTAssertTrue(detached.contains("its commits would be lost"), detached)
        XCTAssertTrue(FileManager.default.fileExists(atPath: task + "/notes.txt"))
        XCTAssertEqual(try worktreeCount(), 2)

        try git(["checkout", "-q", "--detach"], at: task)
        guard case .failure(let refusal) = LocalMerge.discardPlan(worktree: task, tools: tools) else { return XCTFail("planned") }
        XCTAssertTrue(refusal.reason.contains("its commits would be lost"), refusal.reason)
    }

    // MARK: - Helpers

    private func assertRefused(
        containing expected: String, branch: String = "feat/x", projectClean: Bool = true,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let head = try git(["rev-parse", "HEAD"], at: project)
        let merging = isMerging()
        guard case .refused(let reason) = LocalMerge.keep(worktree: task, branch: branch, into: "main", tools: tools) else {
            return XCTFail("kept", file: file, line: line)
        }
        XCTAssertTrue(reason.contains(expected), reason, file: file, line: line)
        XCTAssertEqual(try git(["rev-parse", "HEAD"], at: project), head, file: file, line: line)
        XCTAssertEqual(isMerging(), merging, file: file, line: line)
        if projectClean {
            XCTAssertEqual(try git(["status", "--porcelain", "--untracked-files=no"], at: project), "", file: file, line: line)
        }
    }

    private func isMerging() -> Bool {
        WorktreeCleanup.git(["rev-parse", "-q", "--verify", "MERGE_HEAD"], in: project, tools: tools).status == 0
    }

    private func worktreeCount() throws -> Int {
        try git(["worktree", "list", "--porcelain"], at: project).split(separator: "\n").filter { $0.hasPrefix("worktree ") }.count
    }

    /// Moves to `<root>/Trash`.
    private func useTestTrash() throws -> String {
        let trash = root + "/Trash"
        try FileManager.default.createDirectory(atPath: trash, withIntermediateDirectories: true)
        tools.trash = { url in
            let destination = URL(fileURLWithPath: trash).appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: destination)
            return destination
        }
        return trash
    }

    private func commit(_ notes: String, in folder: String) throws {
        try notes.write(toFile: folder + "/notes.txt", atomically: true, encoding: .utf8)
        try git(["commit", "-q", "-am", "edit notes"], at: folder)
    }

    @discardableResult
    private func git(_ arguments: [String], at directory: String) throws -> String {
        let result = WorktreeCleanup.git(["-c", "core.hooksPath=/dev/null", "-c", "commit.gpgSign=false"] + arguments, in: directory, tools: tools)
        guard result.status == 0 else {
            throw NSError(domain: "git", code: Int(result.status), userInfo: [NSLocalizedDescriptionKey: result.stderr])
        }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
