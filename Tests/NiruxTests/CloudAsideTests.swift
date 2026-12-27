import NiruxCore
import XCTest
@testable import Nirux

/// A session a machine went on with from this Mac's copy: its work takes the place of what is here, and what this Mac did
/// since that copy is kept apart first.
final class CloudAsideTests: XCTestCase {
    private var root = ""
    private var mac: String { root + "/mac" }
    private var machine: String { root + "/machine" }
    private var conversations: URL { CloudTask.claudeProjectFolder(cwd: mac, home: root) }
    private let session = "7f3a-2b"
    private let address = "https://github.com/acme/web.git"

    override func setUpWithError() throws {
        root = try XCTUnwrap(temporaryFolder("nirux-cloud-aside").path.realPath)
        try FileManager.default.createDirectory(atPath: mac, withIntermediateDirectories: true)
        try write("draft\n", to: "notes.md")
        try write(".env\n", to: ".gitignore")
        try write("TOKEN=secret\n", to: ".env")
        try say(prompt("Add an export"), said("Done."), in: session)
    }

    func testTheMachinesWorkTakesThePlaceOfThisMacsWhichIsKept() throws {
        try makeRepository()
        let copy = try leave()
        try goOn(from: copy)
        try git(["add", "notes.md"], at: machine)
        try git(["commit", "--quiet", "-m", "on the machine"], at: machine)
        try write("theirs\n", to: "edited.txt", at: machine)

        try write("committed here\n", to: "mine.txt")
        try git(["add", "mine.txt"], at: mac)
        try git(["commit", "--quiet", "-m", "on this Mac"], at: mac)
        try write("staged here\n", to: "edited.txt")
        try git(["add", "edited.txt"], at: mac)
        try write("edited here\n", to: "edited.txt")
        try say(prompt("And a test"), said("Added."), in: session)
        let here = try transcript(session)

        let task = try online(from: copy).settingAside(for: returned, number: 2, title: "Fix the export", cwd: mac, home: root)

        XCTAssertEqual(try git(["show", ":edited.txt"], at: mac), "staged here", "nothing moves before the return is recorded")
        let aside = try XCTUnwrap(task.departure?.aside)
        let branch = try XCTUnwrap(aside.code.first), conversation = try XCTUnwrap(aside.conversations.first)
        XCTAssertTrue(branch.hasPrefix("nirux/aside/fix-the-export-"), branch)
        XCTAssertEqual(try task.settingAside(for: returned, number: 2, title: "Fix the export", cwd: mac, home: root), task, "tried again")
        try bringBack(theirs(), to: task)

        XCTAssertEqual(try git(["log", "--format=%s"], at: mac), "on the machine\nfirst")
        XCTAssertEqual(try git(["symbolic-ref", "--short", "HEAD"], at: mac), "fix/csv")
        XCTAssertEqual(try git(["status", "--porcelain"], at: mac), " M edited.txt")
        XCTAssertEqual(try read("edited.txt"), "theirs\n")
        XCTAssertEqual(try read(".env"), "TOKEN=secret\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: mac + "/mine.txt"))
        XCTAssertEqual(try transcript(session), "the machine's\n")

        XCTAssertEqual(try git(["show", branch + ":edited.txt"], at: mac), "edited here")
        XCTAssertEqual(try git(["show", branch + "~1:edited.txt"], at: mac), "staged here")
        XCTAssertEqual(try git(["show", branch + ":mine.txt"], at: mac), "committed here")
        XCTAssertEqual(try git(["show", branch + ":notes.md"], at: mac), "draft")
        XCTAssertEqual(try git(["log", "-1", "--format=%s", branch + "~2"], at: mac), "on this Mac")
        XCTAssertEqual(try transcript(conversation), here.replacingOccurrences(of: #""sessionId":"\#(session)""#, with: #""sessionId":"\#(conversation)""#))
        XCTAssertTrue(try transcript(conversation).contains("/\(session)/tool-results"), "a file it names stays where it is")
    }

    func testNothingIsSetAsideWhenTheMacDidNothing() throws {
        try makeRepository()
        let copy = try leave()
        try goOn(from: copy)
        try write("theirs\n", to: "notes.md", at: machine)
        try say(#"{"type":"system","subtype":"turn_duration","sessionId":"\#(session)"}"#, in: session)
        let branches = try git(["branch", "--list"], at: mac)

        let task = try online(from: copy).settingAside(for: returned, number: 2, title: "Fix the export", cwd: mac, home: root)
        try bringBack(theirs(), to: task)

        XCTAssertEqual(task.departure?.aside, CloudAside())
        XCTAssertEqual(try git(["branch", "--list"], at: mac), branches)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: conversations.path), [session + ".jsonl"])
        XCTAssertEqual(try read("notes.md"), "theirs\n")
    }

    func testWhatWasOnlyStagedIsKeptToo() throws {
        try makeRepository()
        try write("staged here\n", to: "edited.txt")
        try git(["add", "edited.txt"], at: mac)
        try write("one\n", to: "edited.txt")
        let task = try online(from: leave()).settingAside(for: returned, number: 2, title: "", cwd: mac, home: root)
        XCTAssertEqual(try git(["show", XCTUnwrap(task.departure?.aside.code.first) + "~1:edited.txt"], at: mac), "staged here", "the copy left it out")
    }

    func testWorkDoneBetweenTwoTriesIsKeptToo() throws {
        try makeRepository()
        try write("one\n", to: "mine.txt")
        let copy = try leave()
        try write("two\n", to: "mine.txt")
        let first = try online(from: copy).settingAside(for: returned, number: 2, title: "", cwd: mac, home: root)
        try write("three\n", to: "mine.txt")
        let second = try first.settingAside(for: returned, number: 2, title: "", cwd: mac, home: root)
        XCTAssertEqual(try git(["show", XCTUnwrap(second.departure?.aside.code.last) + ":mine.txt"], at: mac), "three")
        XCTAssertEqual(second.departure?.aside.code.first, first.departure?.aside.code.first)
        try write("one\n", to: "mine.txt")
        XCTAssertEqual(try second.settingAside(for: returned, number: 2, title: "", cwd: mac, home: root).departure, second.departure, "still named once it is gone here")
        var returning = first
        returning.restoreTarget = "begun"
        XCTAssertEqual(try returning.settingAside(for: returned, number: 2, title: "", cwd: mac, home: root), returning, "what is here may be the machine's")
        let again = try returning.settingAside(for: returned, number: 4, title: "", cwd: mac, home: root)
        XCTAssertNil(again.restoreTarget, "a machine went on again since: another return")
        XCTAssertEqual(again.departure?.aside.code.first, first.departure?.aside.code.first)

        try say(prompt("Said since"), in: session)
        let late = try returning.settingAside(for: returned, number: 2, title: "", cwd: mac, home: root).departure?.aside
        XCTAssertEqual(late?.code, returning.departure?.aside.code)
        XCTAssertTrue(try transcript(XCTUnwrap(late?.conversations.first)).contains("Said since"), "the machine’s conversation hasn’t taken its place yet")
    }

    func testAReturnCutBetweenItsStepsFindsWhatWasStaged() throws {
        try makeRepository()
        let copy = try leave()
        try goOn(from: copy)
        try write("staged here\n", to: "edited.txt")
        try git(["add", "edited.txt"], at: mac)
        try write("one\n", to: "edited.txt")
        let first = try online(from: copy).settingAside(for: returned, number: 2, title: "", cwd: mac, home: root)
        let lock = URL(fileURLWithPath: mac + "/.git/index.lock")
        try Data().write(to: lock)
        XCTAssertThrowsError(try first.unstage(in: mac))
        try FileManager.default.removeItem(at: lock)
        try first.unstage(in: mac)

        let second = try first.settingAside(for: returned, number: 2, title: "", cwd: mac, home: root)
        XCTAssertEqual(second.departure?.aside, first.departure?.aside)
        try bringBack(theirs(), to: second)
        XCTAssertEqual(try git(["show", XCTUnwrap(second.departure?.aside.code.first) + "~1:edited.txt"], at: mac), "staged here")
    }

    func testAFileStagedByForceComesBackAsAnyOther() throws {
        try makeRepository()
        try git(["add", "--force", ".env"], at: mac)
        let copy = try leave()
        try goOn(from: copy)
        try write("TOKEN=theirs\n", to: ".env", at: machine)
        try git(["add", "--force", ".env"], at: machine)
        let task = try online(from: copy).settingAside(for: returned, number: 2, title: "", cwd: mac, home: root)
        XCTAssertEqual(task.departure?.aside, CloudAside(), "nothing changed here")
        try task.unstage(in: mac)
        let again = try task.settingAside(for: returned, number: 2, title: "", cwd: mac, home: root)
        XCTAssertEqual(again, task)
        try bringBack(theirs(), to: again)
        XCTAssertEqual(try read(".env"), "TOKEN=theirs\n")
    }

    func testAnotherConversationThisMacWentToIsNamed() throws {
        let copy = try leave(isFolder: true)
        for (now, named) in [("b21c", ["b21c"]), (session, [])] {
            var task = try online(from: copy)
            task.departure?.conversation = now
            XCTAssertEqual(try task.settingAside(for: returned, number: 2, title: "", cwd: mac, home: root).departure?.aside.conversations, named)
        }
    }

    func testAConversationKeptUnderAnotherFolderIsKeptApartToo() throws {
        let copy = try leave(isFolder: true), elsewhere = root + "/elsewhere"
        var task = try online(from: copy)
        task.departure?.folder = elsewhere
        try write(transcript(session) + prompt("later") + "\n", to: session + ".jsonl", at: elsewhere)
        try FileManager.default.removeItem(at: conversations)
        let aside = try task.settingAside(for: returned, number: 2, title: "", cwd: mac, home: root).departure?.aside
        XCTAssertTrue(try transcript(XCTUnwrap(aside?.conversations.first)).contains("later"))
        try say(prompt("here"), in: session)
        let both = try task.settingAside(for: returned, number: 2, title: "", cwd: mac, home: root).departure?.aside.conversations
        XCTAssertEqual(try both?.map(transcript).filter { $0.contains("here") }.count, 1, "the machine’s takes its place there")
        XCTAssertEqual(both?.count, 2)
    }

    func testAnotherBranchCheckedOutHereIsLeftAlone() throws {
        try makeRepository()
        let copy = try leave()
        try git(["switch", "--quiet", "-c", "other"], at: mac)
        XCTAssertThrowsError(try CloudAside.requireBranch(of: copy.left.code, in: mac)) {
            XCTAssertEqual($0.localizedDescription, "This session’s work is on the branch fix/csv. Switch to it here, then try again.")
        }
        XCTAssertEqual(try git(["branch", "--list", "nirux/*"], at: mac), "")
    }

    func testAFoldersFilesAreKeptInAFolderBesideIt() throws {
        let copy = try leave(isFolder: true)
        try write("draft\nmine\n", to: "notes.md")
        try write("new\n", to: "sub/new.txt")
        let task = try online(from: copy).settingAside(for: returned, number: 2, title: "", cwd: mac, home: root)
        let aside = try XCTUnwrap(task.departure?.aside.code.first)
        XCTAssertTrue((aside as NSString).lastPathComponent.hasPrefix("mac aside "), aside)
        XCTAssertEqual(try task.settingAside(for: returned, number: 2, title: "", cwd: mac, home: root), task, "tried again")
        try write("theirs\n", to: "notes.md", at: machine)
        try bringBack(.folder(archive: CloudSnapshot.archive(URL(fileURLWithPath: machine))), to: task)

        XCTAssertEqual(try read("notes.md"), "theirs\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: mac + "/sub/new.txt"))
        XCTAssertEqual(try read("notes.md", at: aside), "draft\nmine\n")
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: aside).sorted(), [".gitignore", "notes.md", "sub", "sub/new.txt"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root).filter { $0.hasPrefix(".nirux") }, [])
    }

    // MARK: - Helpers

    /// `mac` on "fix/csv", from an origin named as on GitHub that git reads in `root`.
    private func makeRepository() throws {
        try git(["init", "--quiet", "--bare", "--initial-branch=main", root + "/origin.git"], at: root)
        try git(["init", "--quiet", "--initial-branch=main", mac], at: root)
        try git(["config", "url.\(root)/origin.git.insteadOf", address], at: mac)
        try git(["remote", "add", "origin", address], at: mac)
        try write("one\n", to: "edited.txt")
        try git(["add", "edited.txt", ".gitignore"], at: mac)
        try git(["commit", "--quiet", "-m", "first"], at: mac)
        try git(["push", "--quiet", "origin", "main"], at: mac)
        try git(["switch", "--quiet", "-c", "fix/csv"], at: mac)
    }

    private func leave(isFolder: Bool = false) throws -> CloudCopy {
        try CloudCopy(
            of: .init(
                session: session, transcript: conversations.appendingPathComponent(session + ".jsonl"),
                memory: conversations.appendingPathComponent("memory"), cwd: mac, isFolder: isFolder
            ),
            after: 0, through: 4, held: nil
        )
    }

    /// The machine's checkout, as `copy` makes it.
    private func goOn(from copy: CloudCopy) throws {
        guard case .repository(let url, let base, let branch, let head, let tree, let pack) = copy.sent.code else { return XCTFail("a folder") }
        try git(["clone", "--quiet", root + "/origin.git", machine], at: root)
        try git(["config", "url.\(root)/origin.git.insteadOf", address], at: machine)
        try git(["remote", "set-url", "origin", address], at: machine)
        try git(["switch", "--quiet", "-C", branch, base], at: machine)
        let taken = try CloudSnapshot.take(in: machine)
        let code = try CloudSnapshot.receive(
            .init(url: url, base: base, branch: branch, head: head, tree: tree, pack: pack), over: taken, sessionID: session, in: machine
        )
        try CloudSnapshot.applyReturn(head: code.head, tree: code.tree, taken: taken, in: machine, retry: false)
    }

    private func theirs() throws -> NiruxCloud.SessionCopy.Code {
        let code = try CloudSnapshot.code(in: machine)
        return .repository(url: code.url, base: code.base, branch: code.branch, head: code.head, tree: code.tree, pack: code.pack)
    }

    private func online(from copy: CloudCopy) throws -> CloudTask {
        CloudTask(
            id: "task_7", server: try XCTUnwrap(URL(string: "https://nirux.example.com")), sessionID: session, branch: nil,
            taken: copy.left.code, memorySent: copy.left.notes, departure: .init(left: copy.left)
        )
    }

    private var returned: NiruxCloud.Session { .init(id: session, transcript: "the machine's\n", memory: [:], archive: nil) }

    private func bringBack(_ code: NiruxCloud.SessionCopy.Code, to task: CloudTask) throws {
        let theirs = NiruxCloud.Session(id: session, transcript: returned.transcript, memory: [:], archive: nil, code: code)
        try task.unstage(in: mac)
        let back = try CloudReturn(session: theirs, online: task, cwd: mac, home: root)
        defer { back.discard() }
        try back.apply()
    }

    private func prompt(_ text: String) -> String {
        #"{"type":"user","sessionId":"\#(session)","message":{"role":"user","content":"\#(text)"}}"#
    }

    private func said(_ text: String) -> String {
        #"{"type":"assistant","sessionId":"\#(session)","message":{"role":"assistant","content":[{"type":"text","text":"\#(text) See /\#(session)/tool-results/1.txt"}]}}"#
    }

    private func say(_ lines: String..., in id: String) throws {
        let before = (try? transcript(id)) ?? ""
        try FileManager.default.createDirectory(at: conversations, withIntermediateDirectories: true)
        try Data((before + lines.map { $0 + "\n" }.joined()).utf8).write(to: conversations.appendingPathComponent(id + ".jsonl"))
    }

    private func transcript(_ id: String) throws -> String {
        try String(contentsOf: conversations.appendingPathComponent(id + ".jsonl"), encoding: .utf8)
    }

    private func read(_ path: String, at folder: String? = nil) throws -> String {
        try String(contentsOfFile: (folder ?? mac) + "/" + path, encoding: .utf8)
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
