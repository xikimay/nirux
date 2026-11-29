import XCTest
@testable import Nirux

/// A task's code goes to Nirux Cloud without what git ignores and without
/// touching the checkout, and comes back with the commits made online,
/// never over a change made here meanwhile.
final class CloudSnapshotTests: XCTestCase {
    private var root = ""
    private var work: String { root + "/work" }

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("nirux-cloud-snapshot-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        root = try XCTUnwrap(base.path.realPath)
        try git(["init", "--quiet", "--bare", "--initial-branch=main", root + "/origin.git"], at: root)
        try git(["clone", "--quiet", root + "/origin.git", work], at: root)
        try write(".env\nbuild/\n", to: ".gitignore")
        try write("first\n", to: "README.md")
        try git(["add", "--all"], at: work)
        try git(["commit", "--quiet", "-m", "first"], at: work)
        try git(["push", "--quiet", "origin", "HEAD:main"], at: work)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: root)
        super.tearDown()
    }

    func testTheSnapshotLeavesIgnoredFilesAndTheCheckoutAlone() throws {
        try write("changed here\n", to: "README.md")
        try write("draft\n", to: "notes.md")
        try write("TOKEN=secret\n", to: ".env")
        try write("binary", to: "build/out.bin")
        let before = try [git(["status", "--porcelain", "--ignored"], at: work), git(["rev-parse", "HEAD"], at: work)]
        let index = try Data(contentsOf: URL(fileURLWithPath: work + "/.git/index"))

        let taken = try CloudSnapshot.take(in: work)
        let commit = try XCTUnwrap(taken.commit)
        try CloudSnapshot.push(commit, to: "nirux/online/fix-1a2b3c4d", in: work)

        XCTAssertEqual(try git(["ls-tree", "-r", "--name-only", commit], at: work), ".gitignore\nREADME.md\nnotes.md\n")
        XCTAssertEqual(try git(["show", "\(commit):README.md"], at: work), "changed here\n")
        XCTAssertEqual(try git(["rev-parse", "\(commit)^"], at: work), before[1])
        XCTAssertEqual(try git(["rev-parse", "refs/heads/nirux/online/fix-1a2b3c4d"], at: root + "/origin.git"), commit + "\n")
        XCTAssertEqual(try [git(["status", "--porcelain", "--ignored"], at: work), git(["rev-parse", "HEAD"], at: work)], before)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: work + "/.git/index")), index, "the checkout's index")
        XCTAssertTrue(try CloudSnapshot.isUnchanged(since: taken, in: work))
    }

    func testResumeBringsTheOnlineCommitsBackWithoutLosingAnything() throws {
        try write("draft\n", to: "notes.md")
        try write("TOKEN=secret\n", to: ".env")
        let taken = try CloudSnapshot.take(in: work)
        try CloudSnapshot.push(try XCTUnwrap(taken.commit), to: "nirux/online/fix-1a2b3c4d", in: work)
        let online = try workOnline(on: "nirux/online/fix-1a2b3c4d")

        try CloudSnapshot.bringBack("nirux/online/fix-1a2b3c4d", taken: taken, in: work)

        XCTAssertEqual(try git(["rev-parse", "HEAD"], at: work), online)
        XCTAssertEqual(try String(contentsOfFile: work + "/notes.md", encoding: .utf8), "draft\ndone online\n")
        XCTAssertEqual(try String(contentsOfFile: work + "/.env", encoding: .utf8), "TOKEN=secret\n", "ignored, so kept")
        XCTAssertEqual(try git(["status", "--porcelain"], at: work), "")
    }

    func testReturnRemovesAnOutgoingUntrackedFileDeletedOnlineIncludingOnRetry() throws {
        let file = "local-draft.txt"
        let branch = "nirux/online/deletion"
        try write("sent\n", to: file)
        try write("private\n", to: ".env")
        let taken = try CloudSnapshot.take(in: work)
        try CloudSnapshot.push(try XCTUnwrap(taken.commit), to: branch, in: work)
        let cloud = root + "/cloud"
        try git(["clone", "--quiet", "--branch", branch, root + "/origin.git", cloud], at: root)
        try git(["rm", file], at: cloud)
        try git(["commit", "--quiet", "-m", "Delete the draft"], at: cloud)
        try git(["push", "--quiet", "origin", "HEAD"], at: cloud)
        let tip = try CloudSnapshot.returnTip(branch, taken: taken, in: work)
        try CloudSnapshot.applyTip(tip, taken: taken, in: work, retry: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: work + "/" + file))
        XCTAssertEqual(try git(["status", "--porcelain"], at: work), "")

        // The previous return sequence could leave this file even with HEAD and index at tip.
        try write("edited since returning\n", to: file)
        XCTAssertThrowsError(try CloudSnapshot.applyTip(tip, taken: taken, in: work, retry: true))
        XCTAssertEqual(try String(contentsOfFile: work + "/" + file, encoding: .utf8), "edited since returning\n")
        try write("sent\n", to: file)
        try write("unrelated\n", to: "new-here.txt")
        XCTAssertThrowsError(try CloudSnapshot.applyTip(tip, taken: taken, in: work, retry: true))
        XCTAssertEqual(try String(contentsOfFile: work + "/new-here.txt", encoding: .utf8), "unrelated\n")
        try FileManager.default.removeItem(atPath: work + "/new-here.txt")
        try CloudSnapshot.applyTip(tip, taken: taken, in: work, retry: true)
        XCTAssertEqual(try git(["status", "--porcelain"], at: work), "")
        XCTAssertEqual(try String(contentsOfFile: work + "/.env", encoding: .utf8), "private\n")
        XCTAssertEqual(try CloudSnapshot.tree(in: work), try git(["rev-parse", "\(tip)^{tree}"], at: work).trimmingCharacters(in: .newlines))
    }

    func testResumeLeavesChangesMadeHereMeanwhile() throws {
        let taken = try CloudSnapshot.take(in: work)
        try CloudSnapshot.push(try XCTUnwrap(taken.commit), to: "nirux/online/fix-1a2b3c4d", in: work)
        _ = try workOnline(on: "nirux/online/fix-1a2b3c4d")
        try write("edited while online\n", to: "README.md")
        let head = try git(["rev-parse", "HEAD"], at: work)

        XCTAssertFalse(try CloudSnapshot.isUnchanged(since: taken, in: work))
        XCTAssertThrowsError(try CloudSnapshot.bringBack("nirux/online/fix-1a2b3c4d", taken: taken, in: work)) {
            XCTAssertEqual($0 as? CloudSnapshot.Failure, CloudSnapshot.changedHere)
        }
        XCTAssertEqual(try String(contentsOfFile: work + "/README.md", encoding: .utf8), "edited while online\n")
        XCTAssertEqual(try git(["rev-parse", "HEAD"], at: work), head)
    }

    func testResumeRefusesStagedOnlyChangesAndADifferentBranchAtTheSameCommit() throws {
        let taken = try CloudSnapshot.take(in: work)
        let branch = "nirux/online/staged"
        try CloudSnapshot.push(try XCTUnwrap(taken.commit), to: branch, in: work)
        try write("only in the index\n", to: "README.md")
        try git(["add", "README.md"], at: work)
        try write("first\n", to: "README.md")
        XCTAssertThrowsError(try CloudSnapshot.bringBack(branch, taken: taken, in: work))
        XCTAssertEqual(try git(["show", ":README.md"], at: work), "only in the index\n")
        try git(["restore", "--staged", "README.md"], at: work)
        try git(["switch", "-c", "another"], at: work)
        XCTAssertThrowsError(try CloudSnapshot.bringBack(branch, taken: taken, in: work))
        XCTAssertEqual(try git(["symbolic-ref", "--short", "HEAD"], at: work), "another\n")
        XCTAssertEqual(try git(["rev-parse", "HEAD"], at: work), try XCTUnwrap(taken.head) + "\n")
    }

    func testReturnCanRetryAfterCodeWasInstalledButAConversationWriteFailed() throws {
        let fm = FileManager.default
        let folder = URL(fileURLWithPath: root + "/task")
        let stage = URL(fileURLWithPath: root + "/remote")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: folder.appendingPathComponent("code"))
        try Data("returned".utf8).write(to: stage.appendingPathComponent("code"))
        let session = NiruxCloud.Session(id: "session", transcript: "new", memory: [:], archive: try CloudSnapshot.archive(stage).base64EncodedString())
        var online = CloudTask(id: "remote", server: URL(fileURLWithPath: root), sessionID: session.id, branch: nil, taken: try CloudSnapshot.takeFolder(folder))
        let project = CloudTask.claudeProjectFolder(cwd: folder.path, home: root)
        try fm.createDirectory(at: project, withIntermediateDirectories: true)
        let transcript = project.appendingPathComponent("session.jsonl")
        let first = try CloudReturn(session: session, online: online, cwd: folder.path, home: root)
        defer { first.discard() }
        online.restoreTarget = first.target
        try fm.createDirectory(at: transcript, withIntermediateDirectories: true)
        XCTAssertThrowsError(try first.apply())
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("code"), encoding: .utf8), "returned")
        try fm.removeItem(at: transcript)
        let retry = try CloudReturn(session: session, online: online, cwd: folder.path, home: root)
        defer { retry.discard() }
        try retry.apply()
        XCTAssertEqual(try String(contentsOf: transcript, encoding: .utf8), "new")
    }

    func testRetryFinishesAPartialFolderRestoreWithoutOverwritingANewerEdit() throws {
        let fm = FileManager.default
        let folder = URL(fileURLWithPath: root + "/task")
        let stage = URL(fileURLWithPath: root + "/returned")
        for directory in [folder, stage] { try fm.createDirectory(at: directory, withIntermediateDirectories: true) }
        for file in ["removed", "first", "second"] { try Data("before".utf8).write(to: folder.appendingPathComponent(file)) }
        for file in ["first", "second"] { try Data("after".utf8).write(to: stage.appendingPathComponent(file)) }
        let taken = try CloudSnapshot.takeFolder(folder)
        // A process exit after deleting the first file and installing one replacement.
        try fm.removeItem(at: folder.appendingPathComponent("removed"))
        try Data("after".utf8).write(to: folder.appendingPathComponent("first"))
        let second = folder.appendingPathComponent("second")
        try Data("edited locally".utf8).write(to: second)
        XCTAssertThrowsError(try CloudSnapshot.installFolder(stage, into: folder, taken: taken, retry: true))
        XCTAssertEqual(try String(contentsOf: second, encoding: .utf8), "edited locally")
        try Data("before".utf8).write(to: second)
        try CloudSnapshot.installFolder(stage, into: folder, taken: taken, retry: true)
        XCTAssertEqual(try CloudSnapshot.digest(of: folder), try CloudSnapshot.digest(of: stage))
    }

    func testAFolderTravelsAsAnArchive() throws {
        let folder = URL(fileURLWithPath: root + "/task")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data("a\n".utf8).write(to: folder.appendingPathComponent("a.txt"))
        try Data("b\n".utf8).write(to: folder.appendingPathComponent("sub/b.txt"))
        try Data("secret.txt\nbuild/\n".utf8).write(to: folder.appendingPathComponent(".gitignore"))
        try Data("TOKEN=1\n".utf8).write(to: folder.appendingPathComponent("secret.txt"))
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("build"), withIntermediateDirectories: true)
        try Data("binary".utf8).write(to: folder.appendingPathComponent("build/out.bin"))
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("docs").path, withDestinationPath: "sub")
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("gone").path, withDestinationPath: "nowhere")
        let taken = CloudSnapshot.Taken(commit: nil, head: nil, content: try CloudSnapshot.digest(of: folder))
        let sent = try CloudSnapshot.archive(folder)
        XCTAssertEqual(try CloudSnapshot.files(of: folder), [".gitignore", "a.txt", "docs", "gone", "sub/b.txt"], "what its .gitignore leaves out stays")

        // Online: a.txt changes, sub/b.txt goes, c.txt comes.
        let online = URL(fileURLWithPath: root + "/online")
        try FileManager.default.createDirectory(at: online, withIntermediateDirectories: true)
        let unpacked = Process()
        unpacked.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        unpacked.arguments = ["-xzf", "-", "-C", online.path]
        let input = Pipe()
        unpacked.standardInput = input
        try unpacked.run()
        input.fileHandleForWriting.write(sent)
        try input.fileHandleForWriting.close()
        unpacked.waitUntilExit()
        try Data("a, online\n".utf8).write(to: online.appendingPathComponent("a.txt"))
        try FileManager.default.removeItem(at: online.appendingPathComponent("sub/b.txt"))
        try Data("c\n".utf8).write(to: online.appendingPathComponent("c.txt"))
        try FileManager.default.createDirectory(at: online.appendingPathComponent("build"), withIntermediateDirectories: true)
        try Data("built online".utf8).write(to: online.appendingPathComponent("build/out.bin"))
        // As the server packs it: everything.
        let packed = Process()
        packed.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        packed.arguments = ["-czf", "-", "-C", online.path, "."]
        let output = Pipe()
        packed.standardOutput = output
        let back = try packed.runToEnd(reading: output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: online.appendingPathComponent("secret.txt").path), "never sent")

        try Data("TOKEN=2\n".utf8).write(to: folder.appendingPathComponent("secret.txt"))
        XCTAssertTrue(try CloudSnapshot.isUnchanged(since: taken, in: folder.path), "an ignored file changing here is no change")
        try CloudSnapshot.unpack(back, into: folder, taken: taken)
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("a.txt"), encoding: .utf8), "a, online\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("sub/b.txt").path))
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("c.txt"), encoding: .utf8), "c\n")
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("secret.txt"), encoding: .utf8), "TOKEN=2\n", "ignored, so kept")
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("build/out.bin"), encoding: .utf8), "binary", "the server's build stays there")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: folder.appendingPathComponent("docs").path), "sub")

        XCTAssertThrowsError(try CloudSnapshot.unpack(back, into: folder, taken: taken), "the folder isn't what went online any more") {
            XCTAssertEqual($0 as? CloudSnapshot.Failure, CloudSnapshot.changedHere)
        }
    }

    func testATooLargeFolderIsRefusedBeforeAnythingGoes() throws {
        XCTAssertEqual(try CloudSnapshot.encoded(Data(count: 48), limit: 64).count, 64)
        XCTAssertThrowsError(try CloudSnapshot.encoded(Data(count: 100), limit: 64)) {
            XCTAssertEqual(
                $0.localizedDescription, "The folder is too large to send: its archive comes to 100 bytes, and Nirux Cloud takes at most 48 bytes."
            )
        }
    }

    func testTheServerClonesOriginOverHTTPS() throws {
        try git(["remote", "set-url", "origin", "git@github.com:acme/web.git"], at: work)
        XCTAssertEqual(try CloudSnapshot.originURL(in: work), "https://github.com/acme/web.git")
        try git(["remote", "set-url", "origin", "https://me:t0ken@git.example.com/acme/web.git"], at: work)
        XCTAssertEqual(try CloudSnapshot.originURL(in: work), "https://git.example.com/acme/web.git")
        try git(["remote", "set-url", "origin", "https://github.com/acme/web.git"], at: work)
        try git(["config", "url.\(root)/origin.git.insteadOf", "https://github.com/acme/web.git"], at: work)
        XCTAssertEqual(try CloudSnapshot.originURL(in: work), "https://github.com/acme/web.git", "this Mac's rewrite stays here")
        try git(["remote", "remove", "origin"], at: work)
        XCTAssertThrowsError(try CloudSnapshot.originURL(in: work)) {
            XCTAssertEqual($0.localizedDescription, "This repository has no origin remote, so the server couldn’t clone it.")
        }
        XCTAssertEqual(CloudSnapshot.branch(title: "Fix the login page!", taskID: "1A2B3C4D-5E6F"), "nirux/online/fix-the-login-page-1a2b3c4d")
    }

    // MARK: - Helpers

    /// The server's runner: a commit on the hidden branch, pushed. Its sha.
    private func workOnline(on branch: String) throws -> String {
        let cloud = root + "/cloud"
        try git(["clone", "--quiet", "--branch", branch, root + "/origin.git", cloud], at: root)
        try Data("draft\ndone online\n".utf8).write(to: URL(fileURLWithPath: cloud + "/notes.md"))
        try git(["add", "--all"], at: cloud)
        try git(["commit", "--quiet", "-m", "Work done online"], at: cloud)
        try git(["push", "--quiet", "origin", "HEAD:\(branch)"], at: cloud)
        return try git(["rev-parse", "HEAD"], at: cloud)
    }

    private func write(_ text: String, to path: String) throws {
        let url = URL(fileURLWithPath: work + "/" + path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    @discardableResult
    private func git(_ arguments: [String], at directory: String) throws -> String {
        try BoardConfigSuggestionsTests.git(arguments, at: directory)
    }
}
