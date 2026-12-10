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
                $0.localizedDescription, "Too large to send: its archive comes to 100 bytes, and Nirux Cloud takes at most 48 bytes."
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

    func testTheServersPageNamesOriginAndTheBranchCheckedOut() throws {
        XCTAssertEqual(CloudSnapshot.workspace(in: work), .folder, "a local origin the server can't clone")
        try git(["remote", "set-url", "origin", "git@github.com:acme/web.git"], at: work)
        try git(["checkout", "--quiet", "-b", "fix/login"], at: work)
        XCTAssertEqual(CloudSnapshot.workspace(in: work), .repository(url: "https://github.com/acme/web.git", branch: "fix/login"))
        try git(["checkout", "--quiet", "--detach"], at: work)
        XCTAssertEqual(CloudSnapshot.workspace(in: work), .folder, "no branch to name")
    }

    // MARK: - Through the server

    /// No origin, no GitHub: the task's folder goes with a `.git` made for
    /// the trip, and the commits and changes made online come back.
    func testARepositoryWithoutOriginGoesThroughTheServerAndComesBack() throws {
        try git(["remote", "remove", "origin"], at: work)
        for (key, value) in [("user.name", "Ada"), ("user.email", "ada@example.com"), ("credential.helper", "store"), ("core.hooksPath", "hooks")] {
            try git(["config", key, value], at: work)
        }
        try write("second\n", to: "CHANGELOG.md")
        try git(["add", "--all"], at: work)
        try git(["commit", "--quiet", "-m", "second"], at: work)
        try write("changed here\n", to: "README.md")
        try write("draft\n", to: "notes.md")
        try write("TOKEN=secret\n", to: ".env")
        let taken = try CloudSnapshot.take(in: work)
        let (archive, depth) = try CloudSnapshot.repositoryArchive(taken, in: work)
        XCTAssertNil(depth, "a small history goes whole")

        let server = try unpackLikeTheRunner(archive, into: "server")
        XCTAssertFalse(FileManager.default.fileExists(atPath: server + "/.env"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: server + "/.git/hooks"))
        let config = try String(contentsOfFile: server + "/.git/config", encoding: .utf8)
        XCTAssertTrue(config.contains("Ada") && !config.contains("credential") && !config.contains("hooks") && !config.contains("remote"), config)
        XCTAssertEqual(try git(["status", "--porcelain"], at: server), " M README.md\n?? notes.md\n", "the work in progress, uncommitted")
        XCTAssertEqual(try git(["log", "--format=%s"], at: server), "second\nfirst\n")
        XCTAssertEqual(try git(["symbolic-ref", "--short", "HEAD"], at: server), "main\n")
        let metadata = (FileManager.default.enumerator(atPath: server + "/.git")?.allObjects as? [String] ?? [])
            .filter { !$0.hasPrefix("objects") }.compactMap { FileManager.default.contents(atPath: server + "/.git/" + $0) }
        XCTAssertFalse(metadata.contains { $0.range(of: Data(root.utf8)) != nil }, "nothing names this Mac's path")

        try git(["commit", "--quiet", "-am", "Work done online"], at: server)
        try Data("draft\ndone online\n".utf8).write(to: URL(fileURLWithPath: server + "/notes.md"))
        try Data("new\n".utf8).write(to: URL(fileURLWithPath: server + "/online.txt"))
        let online = try git(["rev-parse", "HEAD"], at: server).trimmingCharacters(in: .newlines)
        let ran = root + "/ran"
        try git(["config", "core.fsmonitor", "touch \(ran); false"], at: server)
        try FileManager.default.createDirectory(atPath: server + "/.git/hooks", withIntermediateDirectories: true)
        try Data("#!/bin/sh\ntouch \(ran)\n".utf8).write(to: URL(fileURLWithPath: server + "/.git/hooks/post-checkout"))
        XCTAssertEqual(chmod(server + "/.git/hooks/post-checkout", 0o755), 0)

        try CloudSnapshot.keep(taken, sessionID: "session", in: work)
        let stage = try unpackLikeTheRunner(packLikeTheRunner(server), into: "stage")
        let returned = try CloudSnapshot.returnedRepository(URL(fileURLWithPath: stage), taken: taken, sessionID: "session", in: work)
        XCTAssertEqual(returned.head, online)
        try CloudSnapshot.applyReturn(head: returned.head, tree: returned.tree, taken: taken, in: work, retry: false)

        XCTAssertEqual(try git(["log", "--format=%s"], at: work), "Work done online\nsecond\nfirst\n")
        XCTAssertEqual(try git(["status", "--porcelain"], at: work), "?? notes.md\n?? online.txt\n", "still uncommitted")
        XCTAssertEqual(try String(contentsOfFile: work + "/notes.md", encoding: .utf8), "draft\ndone online\n")
        XCTAssertEqual(try String(contentsOfFile: work + "/.env", encoding: .utf8), "TOKEN=secret\n", "ignored, so kept")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ran), "nothing of the archive's .git ran")
        XCTAssertEqual(try git(["for-each-ref", "--format=%(refname)", "refs/nirux"], at: work).split(separator: "\n").count, 2)
        CloudSnapshot.release(sessionID: "session", in: work)
        XCTAssertEqual(try git(["for-each-ref", "refs/nirux"], at: work), "")
    }

    /// Git reads the returned `.git` as objects only, and only objects that
    /// pass its checks.
    func testAReturnedRepositoryMustBePlainAndSound() throws {
        let taken = try CloudSnapshot.take(in: work)
        let server = try unpackLikeTheRunner(CloudSnapshot.repositoryArchive(taken, in: work).archive, into: "server")
        let head = try git(["rev-parse", "HEAD"], at: work)

        let blob = try git(["hash-object", "-w", "--stdin"], at: server, input: "[core]\n\tfsmonitor = touch /tmp/x\n")
        let tree = try git(["mktree"], at: server, input: "100644 blob \(blob.trimmingCharacters(in: .newlines))\t.git\n")
        let commit = try git(["commit-tree", tree.trimmingCharacters(in: .newlines), "-p", "HEAD", "-m", "A .git of its own"], at: server)
        try git(["update-ref", "HEAD", commit.trimmingCharacters(in: .newlines)], at: server)
        let unsound = try unpackLikeTheRunner(packLikeTheRunner(server), into: "unsound")
        XCTAssertThrowsError(try CloudSnapshot.returnedRepository(URL(fileURLWithPath: unsound), taken: taken, sessionID: "s", in: work))

        let linked = root + "/linked"
        try FileManager.default.createDirectory(atPath: linked, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: linked + "/.git", withDestinationPath: work + "/.git")
        XCTAssertThrowsError(try CloudSnapshot.returnedRepository(URL(fileURLWithPath: linked), taken: taken, sessionID: "s", in: work))

        // Its objects' info folder leads elsewhere: nothing there is touched.
        let elsewhere = root + "/elsewhere"
        try FileManager.default.createDirectory(atPath: elsewhere, withIntermediateDirectories: true)
        try Data("kept".utf8).write(to: URL(fileURLWithPath: elsewhere + "/alternates"))
        let pointing = try unpackLikeTheRunner(packLikeTheRunner(server), into: "pointing")
        try? FileManager.default.removeItem(atPath: pointing + "/.git/objects/info")
        try FileManager.default.createSymbolicLink(atPath: pointing + "/.git/objects/info", withDestinationPath: elsewhere)
        XCTAssertThrowsError(try CloudSnapshot.returnedRepository(URL(fileURLWithPath: pointing), taken: taken, sessionID: "s", in: work))
        XCTAssertEqual(try String(contentsOfFile: elsewhere + "/alternates", encoding: .utf8), "kept")

        // A HEAD that would never end is refused at once.
        let fifo = try unpackLikeTheRunner(packLikeTheRunner(server), into: "fifo")
        try FileManager.default.removeItem(atPath: fifo + "/.git/HEAD")
        XCTAssertEqual(mkfifo(fifo + "/.git/HEAD", 0o644), 0)
        XCTAssertThrowsError(try CloudSnapshot.returnedRepository(URL(fileURLWithPath: fifo), taken: taken, sessionID: "s", in: work))
        XCTAssertEqual(try git(["rev-parse", "HEAD"], at: work), head)
        XCTAssertEqual(try git(["for-each-ref", "refs/nirux"], at: work), "")
    }

    /// A file that went stays here when a .gitignore written online leaves it out.
    func testAFileIgnoredOnlineStaysHere() throws {
        try write("trace\n", to: "debug.log")
        let taken = try CloudSnapshot.take(in: work)
        let server = try unpackLikeTheRunner(CloudSnapshot.repositoryArchive(taken, in: work).archive, into: "server")
        try Data(".env\nbuild/\ndebug.log\n".utf8).write(to: URL(fileURLWithPath: server + "/.gitignore"))
        try git(["commit", "--quiet", "-am", "Ignore the log"], at: server)
        let stage = try unpackLikeTheRunner(packLikeTheRunner(server), into: "stage")
        let returned = try CloudSnapshot.returnedRepository(URL(fileURLWithPath: stage), taken: taken, sessionID: "ignored", in: work)
        try CloudSnapshot.applyReturn(head: returned.head, tree: returned.tree, taken: taken, in: work, retry: false)
        XCTAssertEqual(try String(contentsOfFile: work + "/debug.log", encoding: .utf8), "trace\n")
        XCTAssertEqual(try git(["log", "-1", "--format=%s"], at: work), "Ignore the log\n")
        try CloudSnapshot.applyReturn(head: returned.head, tree: returned.tree, taken: taken, in: work, retry: true)
    }

    /// An ignored file that never went is never overwritten by one made online.
    func testAnIgnoredFileHereIsNeverOverwritten() throws {
        try write("TOKEN=here\n", to: ".env")
        let taken = try CloudSnapshot.take(in: work)
        let server = try unpackLikeTheRunner(CloudSnapshot.repositoryArchive(taken, in: work).archive, into: "server")
        try Data("TOKEN=online\n".utf8).write(to: URL(fileURLWithPath: server + "/.env"))
        try git(["add", "--force", ".env"], at: server)
        try git(["commit", "--quiet", "-m", "Commit a secret"], at: server)
        let stage = try unpackLikeTheRunner(packLikeTheRunner(server), into: "stage")
        let returned = try CloudSnapshot.returnedRepository(URL(fileURLWithPath: stage), taken: taken, sessionID: "secret", in: work)
        for retry in [false, true] {
            XCTAssertThrowsError(try CloudSnapshot.applyReturn(head: returned.head, tree: returned.tree, taken: taken, in: work, retry: retry)) {
                XCTAssertEqual($0 as? CloudSnapshot.Failure, CloudSnapshot.changedHere)
            }
        }
        XCTAssertEqual(try String(contentsOfFile: work + "/.env", encoding: .utf8), "TOKEN=here\n")
    }

    /// A HEAD that doesn't descend from the one sent can't move the branch:
    /// the files come back, the online commits stay under a ref.
    func testHistoryRewrittenOnlineLeavesTheBranchAndKeepsTheOnlineCommits() throws {
        try write("draft\n", to: "notes.md")
        let taken = try CloudSnapshot.take(in: work)
        let server = try unpackLikeTheRunner(CloudSnapshot.repositoryArchive(taken, in: work).archive, into: "server")
        try git(["add", "--all"], at: server)
        try git(["commit", "--quiet", "--amend", "-m", "first, rewritten online"], at: server)
        let stage = try unpackLikeTheRunner(packLikeTheRunner(server), into: "stage")
        let returned = try CloudSnapshot.returnedRepository(URL(fileURLWithPath: stage), taken: taken, sessionID: "rewritten", in: work)
        XCTAssertEqual(returned.head, taken.head)
        try CloudSnapshot.applyReturn(head: returned.head, tree: returned.tree, taken: taken, in: work, retry: false)
        XCTAssertEqual(try git(["log", "--format=%s"], at: work), "first\n")
        XCTAssertEqual(try git(["status", "--porcelain"], at: work), "?? notes.md\n")
        CloudSnapshot.release(sessionID: "rewritten", in: work)
        XCTAssertEqual(try git(["log", "--format=%s", "-1", CloudSnapshot.returnedRef("rewritten")], at: work), "first, rewritten online\n")
    }

    /// Files installed before a crash: a retry finishes, a fresh start refuses.
    func testAnInterruptedRepositoryReturnFinishesOnRetry() throws {
        try write("draft\n", to: "notes.md")
        let taken = try CloudSnapshot.take(in: work)
        let server = try unpackLikeTheRunner(CloudSnapshot.repositoryArchive(taken, in: work).archive, into: "server")
        try Data("done online\n".utf8).write(to: URL(fileURLWithPath: server + "/README.md"))
        try git(["commit", "--quiet", "-am", "Work done online"], at: server)
        let stage = try unpackLikeTheRunner(packLikeTheRunner(server), into: "stage")
        let returned = try CloudSnapshot.returnedRepository(URL(fileURLWithPath: stage), taken: taken, sessionID: "retry", in: work)
        try write("done online\n", to: "README.md")
        XCTAssertThrowsError(try CloudSnapshot.applyReturn(head: returned.head, tree: returned.tree, taken: taken, in: work, retry: false))
        try CloudSnapshot.applyReturn(head: returned.head, tree: returned.tree, taken: taken, in: work, retry: true)
        XCTAssertEqual(try git(["log", "--format=%s", "-1"], at: work), "Work done online\n")
        XCTAssertEqual(try git(["status", "--porcelain"], at: work), "?? notes.md\n")
        try CloudSnapshot.applyReturn(head: returned.head, tree: returned.tree, taken: taken, in: work, retry: true)
    }

    /// The archive is measured in base64, as the server counts it: history
    /// goes first, then the task can't go at all.
    func testTheArchiveIsMeasuredAsSent() throws {
        let noise = Data((0..<200_000).map { _ in UInt8.random(in: 0...255) })
        try noise.write(to: URL(fileURLWithPath: work + "/noise.bin"))
        try git(["add", "--all"], at: work)
        try git(["commit", "--quiet", "-m", "noise"], at: work)
        try git(["rm", "--quiet", "noise.bin"], at: work)
        try git(["commit", "--quiet", "-m", "no noise"], at: work)
        let taken = try CloudSnapshot.take(in: work)
        let whole = try CloudSnapshot.repositoryArchive(taken, in: work)
        XCTAssertNil(whole.depth)
        let limit = CloudSnapshot.base64Length(whole.archive.count) - 4
        let short = try CloudSnapshot.repositoryArchive(taken, in: work, limit: limit)
        XCTAssertEqual(short.depth, 1)
        XCTAssertLessThanOrEqual(CloudSnapshot.base64Length(short.archive.count), limit)
        XCTAssertThrowsError(try CloudSnapshot.repositoryArchive(taken, in: work, limit: 100)) {
            XCTAssertTrue($0 is CloudSnapshot.Oversize)
        }
    }

    // MARK: - Helpers

    /// nirux-cloud's runner unpacks a folder task's archive as it came.
    private func unpackLikeTheRunner(_ archive: Data, into name: String) throws -> String {
        let folder = root + "/" + name
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try run("/usr/bin/tar", ["-xzf", "-", "-C", folder], input: archive)
        return folder
    }

    /// And packs the whole folder back, `.git` and all.
    private func packLikeTheRunner(_ folder: String) throws -> Data {
        try run("/usr/bin/tar", ["-czf", "-", "-C", folder, "."])
    }

    @discardableResult
    private func run(_ tool: String, _ arguments: [String], input: Data? = nil) throws -> Data {
        let result = try XCTUnwrap(BoundedProcess.run(
            executableURL: URL(fileURLWithPath: tool), arguments: arguments, currentDirectoryURL: URL(fileURLWithPath: root),
            standardInput: input, timeout: 60, captureStandardError: true
        ))
        XCTAssertEqual(result.terminationStatus, 0, String(decoding: result.standardError, as: UTF8.self))
        return result.standardOutput
    }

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
    private func git(_ arguments: [String], at directory: String, input: String? = nil) throws -> String {
        guard let input else { return try BoardConfigSuggestionsTests.git(arguments, at: directory) }
        let result = try XCTUnwrap(BoundedProcess.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/git"), arguments: arguments, currentDirectoryURL: URL(fileURLWithPath: directory),
            standardInput: Data(input.utf8), timeout: 60, captureStandardError: true
        ))
        XCTAssertEqual(result.terminationStatus, 0, String(decoding: result.standardError, as: UTF8.self))
        return String(decoding: result.standardOutput, as: UTF8.self)
    }
}
