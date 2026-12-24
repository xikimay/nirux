import NiruxCore
import XCTest
@testable import Nirux

/// The code of a session as a small pack over a commit origin has: it makes the same branch and files in another clone, and
/// leaves no trace in the repository it was read from.
final class CloudSnapshotCodeTests: XCTestCase {
    private var root = ""
    private var origin: String { root + "/origin.git" }
    private var mac: String { root + "/a:mac" }
    private let address = "https://github.com/acme/web.git"

    override func setUpWithError() throws {
        root = try XCTUnwrap(temporaryFolder("nirux-cloud-code").path.realPath)
        try git(["init", "--quiet", "--bare", "--initial-branch=main", origin], at: root)
        try git(["init", "--quiet", "--initial-branch=main", mac], at: root)
        try git(["remote", "add", "origin", origin], at: mac)
        try write(".env\nbuild/\n", to: ".gitignore")
        for name in ["edited", "deleted", "staged", "still"] { try write(String(repeating: "\(name)\n", count: 400), to: name + ".txt") }
        try noise(50_000).write(to: URL(fileURLWithPath: mac + "/still.bin"))
        try commit("first")
        try push("main")
        try git(["remote", "set-head", "origin", "main"], at: mac)
    }

    func testACloneOfOriginAndTheCopyMakeTheSameBranchAndFiles() throws {
        try git(["switch", "--quiet", "-c", "fix/csv"], at: mac)
        try write("one\n", to: "committed.txt")
        try commit("second")
        try write("staged here\n", to: "staged.txt")
        try git(["add", "staged.txt"], at: mac)
        try write("edited here\n", to: "edited.txt")
        try FileManager.default.removeItem(atPath: mac + "/deleted.txt")
        try write("#!/bin/sh\n", to: "bin/new tool.sh")
        XCTAssertEqual(chmod(mac + "/bin/new tool.sh", 0o755), 0)
        try FileManager.default.createSymbolicLink(atPath: mac + "/link", withDestinationPath: "still.txt")
        try write("TOKEN=secret\n", to: ".env")
        try write("binary", to: "build/out.bin")
        let before = try trace(of: mac)

        let code = try copy(of: mac)

        XCTAssertEqual(try trace(of: mac), before, "nothing written, not even an object")
        XCTAssertEqual([code.url, code.branch], [address, "fix/csv"])
        XCTAssertEqual(code.base, try git(["rev-parse", "main"], at: mac))
        XCTAssertLessThan(code.pack.count, 2_000, "only what origin lacks")

        let machine = try machine(for: code)
        XCTAssertEqual(try git(["log", "--format=%s"], at: machine), "second\nfirst")
        XCTAssertEqual(try git(["rev-parse", "HEAD"], at: machine), code.head)
        XCTAssertEqual(try git(["status", "--porcelain"], at: machine), """
         D deleted.txt
         M edited.txt
         M staged.txt
        ?? bin/
        ?? link
        """, "the work in progress, uncommitted")
        XCTAssertEqual(try String(contentsOfFile: machine + "/edited.txt", encoding: .utf8), "edited here\n")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: machine + "/bin/new tool.sh"))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: machine + "/link"), "still.txt")
        for ignored in [".env", "build"] { XCTAssertFalse(FileManager.default.fileExists(atPath: machine + "/" + ignored)) }
    }

    func testWorkDoneOnAMachineComesBackOverABaseTheMacNeverSaw() throws {
        try git(["switch", "--quiet", "-c", "fix/csv"], at: mac)
        try write("draft\n", to: "notes.md")
        try write("TOKEN=secret\n", to: ".env")
        let sent = try CloudSnapshot.take(in: mac)
        let code = try copy(of: mac)
        XCTAssertEqual(code.head, code.base)
        XCTAssertLessThan(code.pack.count, 2_000, "nor what origin has when nothing is committed")
        let machine = try machine(for: code)
        let other = root + "/other"
        try git(["clone", "--quiet", origin, other], at: root)
        try commit("newer", at: other)
        try git(["push", "--quiet", "origin", "main"], at: other)
        try git(["fetch", "--quiet", "origin"], at: machine)
        try git(["merge", "--quiet", "--no-edit", "origin/main"], at: machine)
        try write("draft\ndone\n", to: "notes.md", at: machine)

        let back = try copy(of: machine)
        XCTAssertThrowsError(try git(["cat-file", "-e", back.base], at: mac), "the Mac hasn't fetched it")
        try install(back, over: sent, in: mac)

        XCTAssertEqual(try git(["rev-parse", "HEAD"], at: mac), back.head)
        XCTAssertEqual(try git(["status", "--porcelain"], at: mac), "?? notes.md")
        XCTAssertEqual(try String(contentsOfFile: mac + "/notes.md", encoding: .utf8), "draft\ndone\n")
        XCTAssertEqual(try String(contentsOfFile: mac + "/.env", encoding: .utf8), "TOKEN=secret\n", "ignored, so kept")
    }

    func testTheCopyBuildsOnTheDefaultBranchUnlessThatIsTooFar() throws {
        try git(["switch", "--quiet", "-c", "develop"], at: mac)
        try noise(200_000).write(to: URL(fileURLWithPath: mac + "/noise.bin"))
        try commit("far from main")
        try push("develop")
        let pushed = try git(["rev-parse", "HEAD"], at: mac)
        try write("one\n", to: "one.txt")
        try commit("not pushed")

        let whole = try copy(of: mac)
        XCTAssertEqual(whole.base, try git(["rev-parse", "main"], at: mac), "a pushed branch can go once merged")
        let near = try copy(of: mac, limit: 100_000)
        XCTAssertEqual(near.base, pushed)
        XCTAssertThrowsError(try copy(of: mac, limit: 100))
        try git(["remote", "set-head", "origin", "--delete"], at: mac)
        XCTAssertEqual(try copy(of: mac).base, whole.base, "the default branch unnamed here")
        try push("develop")
        XCTAssertEqual(try copy(of: mac, limit: 100_000).base, whole.head, "all of it is on origin")
    }

    func testABranchThatMergedAnotherBuildsOnWhatItMerged() throws {
        try git(["switch", "--quiet", "-c", "fix/csv"], at: mac)
        try write("one\n", to: "one.txt")
        try commit("mine")
        try git(["switch", "--quiet", "-c", "develop", "main"], at: mac)
        try noise(200_000).write(to: URL(fileURLWithPath: mac + "/noise.bin"))
        for subject in ["theirs", "theirs again"] { try commit(subject) }
        try push("develop")
        try git(["switch", "--quiet", "fix/csv"], at: mac)
        try git(["merge", "--quiet", "--no-edit", "develop"], at: mac)
        XCTAssertEqual(try copy(of: mac, limit: 100_000).base, try git(["rev-parse", "develop"], at: mac), "not where the branch started")
    }

    func testAFileHiddenFromGitTravelsAsTheSnapshotHoldsIt() throws {
        try write("edited here\n", to: "edited.txt")
        try write("staged here\n", to: "staged.txt")
        try git(["update-index", "--skip-worktree", "edited.txt", "deleted.txt"], at: mac)
        try git(["update-index", "--assume-unchanged", "staged.txt"], at: mac)
        try FileManager.default.removeItem(atPath: mac + "/deleted.txt")
        try FileManager.default.createDirectory(atPath: mac + "/folder", withIntermediateDirectories: true)
        let tree = try copy(of: mac, from: "folder").tree
        let machine = try machine(for: copy(of: mac))
        XCTAssertEqual(try git(["rev-parse", "HEAD"], at: machine), try git(["rev-parse", "HEAD"], at: mac))
        XCTAssertEqual(try git(["status", "--porcelain"], at: machine), " M edited.txt\n M staged.txt", "a file left out of the checkout isn't deleted")
        XCTAssertEqual(try CloudSnapshot.tree(in: machine), tree, "the same from any folder of the checkout")
        try git(["sparse-checkout", "set", "--cone", "bin"], at: mac)
        try write("new\n", to: "outside/new.txt")
        XCTAssertNoThrow(try copy(of: mac), "a file where the checkout holds none")
    }

    func testReadingRunsNoHookAndSplitsNoIndex() throws {
        try write("edited here\n", to: "edited.txt")
        try git(["update-index", "--assume-unchanged", "edited.txt"], at: mac)
        try git(["config", "core.splitIndex", "true"], at: mac)
        try write("#!/bin/sh\ntouch '\(root)/ran'\n", to: ".git/hooks/post-index-change")
        XCTAssertEqual(chmod(mac + "/.git/hooks/post-index-change", 0o755), 0)
        let before = try trace(of: mac)
        _ = try copy(of: mac)
        XCTAssertEqual(try trace(of: mac), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root + "/ran"))
    }

    func testFilesTooLongToReadAreRefused() throws {
        // Why: git waits on this filter until the file goes, so it never ends before the deadline is looked at.
        try git(["config", "filter.held.clean", "while test -e '\(mac)/held.txt'; do sleep 0.05; done"], at: mac)
        try write("held.txt filter=held\n", to: ".gitattributes")
        try write("mine\n", to: "held.txt")
        defer { try? FileManager.default.removeItem(atPath: mac + "/held.txt") }
        XCTAssertThrowsError(try copy(of: mac, patience: 0)) {
            XCTAssertEqual(
                $0.localizedDescription, "The files changed here take too long to read. Commit and push them, or leave out with .gitignore those that needn’t travel."
            )
        }
    }

    func testABranchNamedLikeATagKeepsItsName() throws {
        try git(["switch", "--quiet", "-c", "v2"], at: mac)
        try git(["tag", "v2"], at: mac)
        XCTAssertEqual(try copy(of: mac).branch, "v2")
    }

    func testWhatACopyCouldNotSayIsRefused() throws {
        try git(["switch", "--quiet", "-c", "theirs"], at: mac)
        try write("theirs\n", to: "edited.txt")
        try commit("theirs")
        try git(["switch", "--quiet", "main"], at: mac)
        try write("mine\n", to: "edited.txt")
        try commit("mine")
        XCTAssertThrowsError(try git(["merge", "--quiet", "theirs"], at: mac))
        XCTAssertThrowsError(try copy(of: mac), "a merge under way")
        try FileManager.default.removeItem(atPath: mac + "/.git/MERGE_HEAD")
        XCTAssertThrowsError(try copy(of: mac)) { XCTAssertEqual($0.localizedDescription, "Some files here have conflicts to settle.") }
        try write("both\n", to: "edited.txt")
        try commit("settled")
        XCTAssertNoThrow(try copy(of: mac))

        // Why: the code under test would run a Git LFS installed on this Mac, and the git of these tests doesn't.
        for setting in [["filter.lfs.process", ""], ["filter.lfs.required", "false"]] { try git(["config"] + setting, at: mac) }
        try write("*.psd filter=lfs\n", to: ".gitattributes")
        XCTAssertNoThrow(try copy(of: mac))
        try write("poster\n", to: "poster.psd")
        XCTAssertThrowsError(try copy(of: mac)) { XCTAssertEqual($0.localizedDescription, "poster.psd is kept in Git LFS and isn’t on origin yet.") }
        try commit("poster")
        try FileManager.default.removeItem(atPath: mac + "/poster.psd")
        XCTAssertThrowsError(try copy(of: mac), "nor when only a commit holds it")
        try git(["restore", "poster.psd"], at: mac)
        try push("main")
        try git(["mv", "poster.psd", "moved.psd"], at: mac)
        XCTAssertNoThrow(try copy(of: mac))
    }

    func testHistoryRewrittenOnAMachineLeavesTheBranch() throws {
        try write("one\n", to: "one.txt")
        try commit("second")
        let sent = try CloudSnapshot.take(in: mac)
        let machine = try machine(for: copy(of: mac))
        try git(["commit", "--quiet", "--amend", "-m", "reworded"], at: machine)
        let back = try copy(of: machine)
        XCTAssertEqual(try CloudSnapshot.receive(back, over: sent, sessionID: "session", in: mac).head, sent.head)
        XCTAssertEqual(try git(["rev-parse", CloudSnapshot.returnedRef("session")], at: mac), back.head)
    }

    func testABranchOriginKnowsNothingOfHasNoCopy() throws {
        try git(["switch", "--quiet", "--detach"], at: mac)
        XCTAssertThrowsError(try copy(of: mac), "no branch")
        try git(["switch", "--quiet", "--orphan", "apart"], at: mac)
        try write("one\n", to: "one.txt")
        try commit("unrelated")
        XCTAssertThrowsError(try copy(of: mac), "no history in common")
    }

    func testOnlyASoundCopyIsReceived() throws {
        try write("one\n", to: "one.txt")
        try commit("second")
        try write("two\n", to: "two.txt")
        let code = try copy(of: mac)
        let machine = root + "/machine"
        try git(["clone", "--quiet", origin, machine], at: root)
        let clean = try CloudSnapshot.take(in: machine)
        func received(base: String? = nil, head: String? = nil, tree: String? = nil, pack: Data? = nil) -> Bool {
            let changed = CloudSnapshot.Code(
                url: code.url, base: base ?? code.base, branch: code.branch, head: head ?? code.head, tree: tree ?? code.tree, pack: pack ?? code.pack
            )
            return (try? CloudSnapshot.receive(changed, over: clean, sessionID: "session", in: machine)) != nil
        }
        try commit("third")
        let last = try XCTUnwrap(BoundedProcess.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/git"), arguments: ["pack-objects", "--quiet", "--revs", "--stdout"],
            currentDirectoryURL: URL(fileURLWithPath: mac), standardInput: Data("HEAD\n^HEAD~1\n".utf8), timeout: 60, captureStandardError: true
        )).standardOutput
        XCTAssertFalse(received(head: try git(["rev-parse", "HEAD"], at: mac), pack: last), "a commit whose parent is missing")
        XCTAssertFalse(received(base: "--upload-pack=touch \(root)/ran"))
        XCTAssertFalse(received(pack: code.pack.dropLast(30) + Data(count: 30)), "damaged")
        XCTAssertFalse(received(head: String(repeating: "a", count: 40)), "a commit the pack lacks")
        XCTAssertFalse(received(tree: code.head), "a commit is no tree of files")
        XCTAssertEqual(try git(["for-each-ref", "refs/nirux"], at: machine), "")
        XCTAssertTrue(received())
        XCTAssertFalse(FileManager.default.fileExists(atPath: root + "/ran"))
    }

    func testAFileANewGitignoreLeavesOutIsNotDeletedHere() throws {
        for name in ["sub/kept.log", "logs/a.log", "build/gone.txt"] { try write("mine\n", to: name) }
        try git(["add", "--force", "build/gone.txt"], at: mac)
        try git(["commit", "--quiet", "-m", "tracked, though ignored"], at: mac)
        let sent = try CloudSnapshot.take(in: mac)
        let machine = try machine(for: copy(of: mac))
        for name in ["build/gone.txt", "logs"] { try FileManager.default.removeItem(atPath: machine + "/" + name) }
        try write("theirs\n", to: "logs", at: machine)
        try write(".env\nbuild/\n*.log\n", to: ".gitignore", at: machine)
        try write("theirs\n", to: "build/forced.txt", at: machine)
        try git(["add", "--force", "build/forced.txt"], at: machine)

        let received = try CloudSnapshot.receive(copy(of: machine), over: sent, sessionID: "session", in: mac + "/sub")
        try CloudSnapshot.applyReturn(head: received.head, tree: received.tree, taken: sent, in: mac, retry: false)

        XCTAssertEqual(try String(contentsOfFile: mac + "/sub/kept.log", encoding: .utf8), "mine\n")
        XCTAssertEqual(try String(contentsOfFile: mac + "/logs", encoding: .utf8), "theirs\n", "what came back wins")
        XCTAssertTrue(FileManager.default.fileExists(atPath: mac + "/build/forced.txt"), "added there on purpose")
        XCTAssertEqual(try git(["status", "--porcelain"], at: mac), " M .gitignore\n D build/gone.txt\n?? logs")
    }

    func testAFileOnlyThisMacLeavesOutStaysItsOwn() throws {
        try write(".venv/\ntracked.txt\n", to: ".git/info/exclude")
        try write("mine\n", to: ".venv/settings")
        try write("mine\n", to: "tracked.txt")
        try git(["add", "--force", "tracked.txt"], at: mac)
        try git(["commit", "--quiet", "-m", "tracked, though left out on this Mac"], at: mac)
        let sent = try CloudSnapshot.take(in: mac)
        let machine = try machine(for: copy(of: mac))
        try FileManager.default.removeItem(atPath: machine + "/tracked.txt")
        try write("theirs\n", to: ".venv/pinned", at: machine)
        try commit("two changes", at: machine)
        for name in [".venv/settings", ".venv/more"] { try write("theirs\n", to: name, at: machine) }

        try install(copy(of: machine), over: sent, in: mac)

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: mac + "/.venv").sorted(), ["pinned", "settings"], "with the one committed")
        XCTAssertEqual(try String(contentsOfFile: mac + "/.venv/settings", encoding: .utf8), "mine\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: mac + "/tracked.txt"), "deleted there")
        XCTAssertEqual(try git(["status", "--porcelain"], at: mac), "")
    }

    /// A machine gets an empty folder where a repository is nested, and gives back a tree without it.
    func testARepositoryNestedInTheCheckoutStaysAsItIs() throws {
        for name in ["tools", "module"] {
            try git(["init", "--quiet", "--initial-branch=main", mac + "/" + name], at: root)
            try write("one\n", to: name + "/one.txt")
            XCTAssertThrowsError(try copy(of: mac)) {
                XCTAssertEqual($0.localizedDescription, "\(name) is a repository without a commit: commit there first, or leave it out with .gitignore.")
            }
            try commit("inside", at: mac + "/" + name)
        }
        try git(["add", "module"], at: mac)
        try git(["commit", "--quiet", "-m", "a submodule"], at: mac)
        try commit("its next commit", at: mac + "/module")
        try write("mine\n", to: "notes.md")
        let sent = try CloudSnapshot.take(in: mac)
        let code = try copy(of: mac)
        XCTAssertEqual(code.nested, ["module", "tools"])
        for name in ["tools", "module"] { try git(["update-ref", "refs/remotes/origin/main", "HEAD"], at: mac + "/" + name) }
        try write("[submodule \"module\"]\n\tpath = module\n\turl = \(address)\n", to: ".gitmodules")
        XCTAssertEqual(try copy(of: mac).nested, ["tools"], "a submodule with nothing of its own can be fetched")
        try write("mine\n", to: "module/two.txt")
        XCTAssertEqual(try copy(of: mac).nested, ["module", "tools"])
        try FileManager.default.removeItem(atPath: mac + "/.gitmodules")
        try FileManager.default.removeItem(atPath: mac + "/module/two.txt")
        let machine = try machine(for: code)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: machine + "/tools"), [])
        try write("done\n", to: "notes.md", at: machine)

        try install(copy(of: machine), over: sent, in: mac)

        XCTAssertEqual(try String(contentsOfFile: mac + "/notes.md", encoding: .utf8), "done\n")
        XCTAssertEqual(try git(["status", "--porcelain"], at: mac), " M module\n?? notes.md\n?? tools/")
        XCTAssertEqual(try String(contentsOfFile: mac + "/tools/one.txt", encoding: .utf8), "one\n")

        let again = try CloudSnapshot.take(in: mac)
        try write("theirs\n", to: "tools/two.txt", at: machine)
        XCTAssertThrowsError(try install(copy(of: machine), over: again, in: mac)) {
            XCTAssertEqual($0.localizedDescription, "tools is a repository here, and files where the session was.")
        }
    }

    // MARK: - Helpers

    /// Read as on a Mac whose origin is on GitHub.
    private func copy(
        of folder: String, from inner: String = ".", limit: Int = NiruxCloud.maxArchiveLength, patience: TimeInterval = 120
    ) throws -> CloudSnapshot.Code {
        try git(["remote", "set-url", "origin", address], at: folder)
        defer { _ = try? git(["remote", "set-url", "origin", origin], at: folder) }
        return try CloudSnapshot.code(in: folder + "/" + inner, limit: limit, patience: patience)
    }

    /// A fresh clone, brought to `code`.
    private func machine(for code: CloudSnapshot.Code) throws -> String {
        let folder = root + "/machine"
        try git(["clone", "--quiet", origin, folder], at: root)
        try git(["switch", "--quiet", "-C", code.branch, code.base], at: folder)
        try install(code, over: CloudSnapshot.take(in: folder), in: folder)
        return folder
    }

    private func install(_ code: CloudSnapshot.Code, over taken: CloudSnapshot.Taken, in folder: String) throws {
        let received = try CloudSnapshot.receive(code, over: taken, sessionID: "session", in: folder)
        try CloudSnapshot.applyReturn(head: received.head, tree: received.tree, taken: taken, in: folder, retry: false)
    }

    /// Everything of the repository a copy could change.
    private func trace(of folder: String) throws -> [String] {
        let index = try Data(contentsOf: URL(fileURLWithPath: folder + "/.git/index")).base64EncodedString()
        let files = try FileManager.default.subpathsOfDirectory(atPath: folder + "/.git").sorted().joined(separator: "\n")
        return try [index, files, git(["--no-optional-locks", "status", "--porcelain", "--ignored"], at: folder), git(["for-each-ref"], at: folder)]
    }

    private func noise(_ count: Int) -> Data { Data((0..<count).map { _ in UInt8.random(in: 0...255) }) }

    private func push(_ branch: String) throws { try git(["push", "--quiet", "origin", branch], at: mac) }

    private func commit(_ subject: String, at folder: String? = nil) throws {
        try git(["add", "--all"], at: folder ?? mac)
        try git(["commit", "--quiet", "--allow-empty", "-m", subject], at: folder ?? mac)
    }

    private func write(_ text: String, to path: String, at folder: String? = nil) throws {
        let url = URL(fileURLWithPath: (folder ?? mac) + "/" + path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    @discardableResult
    private func git(_ arguments: [String], at directory: String) throws -> String {
        try BoardConfigSuggestionsTests.git(arguments, at: directory).trimmingCharacters(in: .newlines)
    }
}
