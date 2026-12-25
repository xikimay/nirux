import NiruxCore
import XCTest
@testable import Nirux

/// A Codex or Antigravity conversation a machine went on with comes back into the file its CLI reads, and what this Mac said
/// meanwhile stays, under an id of its own.
final class CloudConversationTests: XCTestCase {
    private var home = ""
    private let session = "01a2aa88-baa0-7310-87a4-f6eda9e92282"
    private var codex: CloudConversation { .init(agent: .codex, cwd: home, home: home, environment: [:]) }
    private var agy: CloudConversation { .init(agent: .agy, cwd: home, home: home, environment: [:]) }
    private var database: URL { AgyConversation.folder(home: home).appendingPathComponent(session + ".db") }

    override func setUpWithError() throws {
        home = try XCTUnwrap(temporaryFolder("nirux-cloud-conversation").path.realPath)
        try FileManager.default.createDirectory(at: database.deletingLastPathComponent(), withIntermediateDirectories: true)
    }

    // MARK: - Codex

    func testACodexThreadComesBackIntoItsFileOrTheOneCodexWouldHaveMade() throws {
        let theirs = rollout("Here", "On the machine")
        try install(theirs, codex)
        let made = try XCTUnwrap(rollouts().first), name = DateFormatter()
        name.locale = Locale(identifier: "en_US_POSIX")
        name.dateFormat = "yyyy/MM/dd/'rollout-'yyyy-MM-dd'T'HH-mm-ss"
        XCTAssertTrue(made.path.hasSuffix("/.codex/sessions/\(name.string(from: Date(timeIntervalSince1970: 1_798_155_435)))-\(session).jsonl"), made.path)
        XCTAssertEqual(try String(contentsOf: made, encoding: .utf8), theirs)

        let moved = made.deletingLastPathComponent().appendingPathComponent("rollout-2026-12-01T10-00-00-\(session).jsonl")
        try FileManager.default.moveItem(at: made, to: moved)
        try install(theirs + message("Again"), codex)
        XCTAssertEqual(try rollouts(), [moved], "never two files of one thread")
        XCTAssertEqual(try String(contentsOf: moved, encoding: .utf8), theirs + message("Again"))

        XCTAssertThrowsError(try install(theirs.replacingOccurrences(of: session, with: UUID().uuidString.lowercased()), codex))
        XCTAssertThrowsError(try codex.writes(.init(id: "../../notes", transcript: theirs, memory: [:], archive: nil), sent: [:]))
    }

    func testWhatCodexSaidHereSinceIsAThreadOfItsOwn() throws {
        let copied = rollout("Here")
        try install(copied, codex)
        let file = try XCTUnwrap(rollouts().first), held = CloudCopy.Held(session: session, transcript: Data(copied.utf8))
        try Data((copied + #"{"type":"turn_context","payload":{}}"# + "\n").utf8).write(to: file)
        XCTAssertEqual(try codex.setAside(session, since: [held], alsoIn: nil), [], "nothing was said")

        let here = copied + message("Since, about \(session)")
        try Data(here.utf8).write(to: file)
        let id = try XCTUnwrap(codex.setAside(session, since: [held], alsoIn: nil).first)
        let kept = try XCTUnwrap(rollouts().first { $0.lastPathComponent.hasSuffix("-\(id).jsonl") })
        XCTAssertEqual(try String(contentsOf: kept, encoding: .utf8), meta(id) + message("Here") + message("Since, about \(session)"))
        try Data(rollout("It went on").utf8).write(to: kept)
        XCTAssertEqual(try codex.setAside(session, since: [held], alsoIn: nil), [id], "tried again")
        try install(rollout("Here", "On the machine"), codex)
        XCTAssertEqual(try rollouts().count, 2)
        XCTAssertEqual(try String(contentsOf: kept, encoding: .utf8), rollout("It went on"))
        XCTAssertEqual(CloudAside(conversations: [id], agent: .codex).commands, ["codex resume \(id)"])
    }

    /// In another window, once Resume Here began.
    @MainActor
    func testWhatIsSaidWhileItComesBackIsKeptToo() throws {
        let folder = home + "/task", url = URL(fileURLWithPath: folder), notes = url.appendingPathComponent("notes.md"), copied = rollout("Here")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data("theirs".utf8).write(to: notes)
        let theirs = NiruxCloud.Session(id: session, transcript: rollout("Here", "On the machine"), memory: [:], archive: nil,
                                        code: .folder(archive: try CloudSnapshot.archive(url)))
        try Data("mine".utf8).write(to: notes)
        let left = CloudCopy.Left(held: .init(session: session, transcript: Data(copied.utf8)),
                                  code: .init(commit: nil, head: nil, content: try CloudSnapshot.digest(of: url)), notes: [:])
        var task = CloudTask(id: "task_7", server: try XCTUnwrap(URL(string: "https://nirux.example.com")), sessionID: session, branch: nil,
                             taken: left.code, memorySent: [:], copiedAgent: .codex, departure: .init(left: left))
        func settingAside() throws -> CloudTask { try task.settingAside(for: theirs, number: 2, title: "", cwd: folder, home: home, environment: [:]) }
        func prepared() throws -> CloudReturn { try CloudReturn(session: theirs, online: task, cwd: folder, home: home, environment: [:]) }
        try install(copied, codex)
        let file = try XCTUnwrap(rollouts().first)
        task = try settingAside()
        XCTAssertEqual(task.departure?.aside, CloudAside())

        try Data((copied + message("First")).utf8).write(to: file)
        XCTAssertThrowsError(try prepared()) { XCTAssertTrue($0.localizedDescription.hasPrefix("More was said here"), $0.localizedDescription) }
        task = try settingAside()
        let terminal = try ConversationFiles.hold(file)
        addTeardownBlock { kill(terminal, SIGKILL) }
        XCTAssertThrowsError(try prepared()) { XCTAssertTrue($0.localizedDescription.hasPrefix("Codex still has"), $0.localizedDescription) }
        XCTAssertEqual(try String(contentsOf: notes, encoding: .utf8), "mine", "nor are the files replaced")
        kill(terminal, SIGKILL)
        waitUntil("it quit") { OpenFiles.holders(of: file.path).isEmpty }

        let cut = try prepared()
        task.restoreTarget = cut.target
        try Data((copied + message("Second")).utf8).write(to: file)
        XCTAssertThrowsError(try cut.apply())
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), copied + message("Second"))
        task = try settingAside()
        try prepared().apply()

        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), theirs.transcript)
        XCTAssertEqual(try String(contentsOf: notes, encoding: .utf8), "theirs")
        let kept = try XCTUnwrap(task.departure?.aside.conversations).map { id in
            try String(contentsOf: XCTUnwrap(rollouts().first { $0.lastPathComponent.hasSuffix("-\(id).jsonl") }), encoding: .utf8).dropFirst(meta(id).count)
        }
        XCTAssertEqual(kept, ["First", "Second"].map { Substring(message("Here") + message($0)) })
        XCTAssertEqual(try settingAside(), task, "what came back isn't this Mac's")
    }

    func testAnArchivedThreadIsFoundThenLeftAlone() throws {
        try install(rollout("Here"), codex)
        let sessions = URL(fileURLWithPath: home + "/.codex/sessions"), archive = URL(fileURLWithPath: home + "/.codex/archived_sessions")
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        let file = try XCTUnwrap(rollouts().first), archived = archive.appendingPathComponent(file.lastPathComponent)
        try FileManager.default.moveItem(at: file, to: archived)
        for refused in [{ try self.codex.requireClosed(self.session) }, { try self.install(self.rollout("Here", "On the machine"), self.codex) }] {
            XCTAssertThrowsError(try refused()) { XCTAssertTrue($0.localizedDescription.contains("codex unarchive \(session)"), $0.localizedDescription) }
        }
        XCTAssertEqual(try rollouts(), [], "never two files of one thread")

        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: sessions.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sessions.path) }
        func exists(_ session: String) throws -> Bool? {
            try XCTUnwrap(AgentConversationFile(agent: .codex, session: session, recordedPath: nil, home: home, environment: [:])).exists
        }
        XCTAssertEqual(try exists(session), true)
        XCTAssertNil(try exists(UUID().uuidString), "it may be in the folder that can't be read")
    }

    /// Codex's own background server keeps a thread open once its terminal closed.
    @MainActor
    func testAThreadOpenInATerminalIsLeftAloneAndCodexsServerIsNoTerminal() throws {
        try install(rollout("Here"), codex)
        let file = try XCTUnwrap(rollouts().first)
        let server = try ConversationFiles.hold(file, with: ["/usr/bin/perl", "-MPOSIX", "-e", "fork and exit; POSIX::setsid(); exec @ARGV"])
        addTeardownBlock { kill(server, SIGKILL) }
        XCTAssertThrowsError(try codex.requireClosed(session)) {
            XCTAssertTrue($0.localizedDescription.hasPrefix("Codex still works in this conversation in the background (process \(server))"), $0.localizedDescription)
        }
        let writer = try FileHandle(forWritingTo: file)
        try writer.seekToEnd()
        try writer.write(contentsOf: Data(ConversationFiles.turnEnd.utf8))
        try writer.close()
        XCTAssertNoThrow(try codex.requireClosed(session))
        try install(rollout("Here", "On the machine"), codex)

        let terminal = try ConversationFiles.hold(file)
        addTeardownBlock { kill(terminal, SIGKILL) }
        XCTAssertThrowsError(try codex.requireClosed(session)) {
            XCTAssertTrue($0.localizedDescription.hasPrefix("Codex still has this conversation open (process "), $0.localizedDescription)
        }
    }

    // MARK: - Antigravity

    func testAnAntigravityConversationComesBackOverWhatItsLogStillHeld() throws {
        try install(packed("Here", "On the machine"), agy)
        XCTAssertEqual(try steps(), ["Here", "On the machine"])
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: database.path)[.posixPermissions] as? Int, 0o600)

        // As a killed agy leaves it: its last words only in the log beside the file.
        try sqlite(database, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; INSERT INTO steps VALUES (9, 1, 'Only in the log');",
                   ".shell mkdir '\(home)/left'; cp '\(database.path)' '\(database.path)-wal' '\(home)/left'")
        let folder = database.deletingLastPathComponent(), log = URL(fileURLWithPath: database.path + "-wal")
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.moveItem(atPath: home + "/left", toPath: folder.path)
        let left = try Data(contentsOf: log)
        XCTAssertEqual(try steps().last, "Only in the log")
        try install(packed("Here", "On the machine", "And more"), agy)
        XCTAssertEqual(try steps(), ["Here", "On the machine", "And more"])

        try FileManager.default.removeItem(at: database)
        try left.write(to: log)
        try install(packed("Here", "Again"), agy)
        XCTAssertEqual(try steps(), ["Here", "Again"], "nor what the log of a removed file held")
    }

    func testAnAntigravityConversationThatCantBeReplacedStaysWhole() throws {
        try install(packed("Here"), agy)
        for (transcript, reason) in [("not packed", "can’t read"), (Data("words".utf8).base64EncodedString(), "gunzip"),
                                     (try packed("Elsewhere", id: UUID().uuidString.lowercased()), "another Antigravity conversation")] {
            XCTAssertThrowsError(try agy.held(theirs(transcript))) {
                XCTAssertTrue($0.localizedDescription.contains(reason), $0.localizedDescription)
                XCTAssertTrue($0 is CloudTask.Failure, "not that the files here changed")
            }
        }
        try sqlite(database, "PRAGMA journal_mode=WAL")
        let writer = try sqliteWriting(database)
        let snapshot = try XCTUnwrap(Data(base64Encoded: packed("On the machine")))
        XCTAssertThrowsError(try AgyConversation.install(snapshot, in: database, patience: 0.1)) {
            XCTAssertTrue($0.localizedDescription.contains("keeps writing"), $0.localizedDescription)
        }
        XCTAssertThrowsError(try agy.requireClosed(session)) { XCTAssertTrue($0.localizedDescription.hasPrefix("Antigravity still has this conversation open"), $0.localizedDescription) }
        writer.terminate()
        writer.waitUntilExit()
        XCTAssertEqual(try steps(), ["Here"])
        try install(packed("On the machine"), agy)
        XCTAssertEqual(try steps(), ["On the machine"])
    }

    func testWhatAntigravitySaidHereSinceIsAConversationOfItsOwn() throws {
        let held = try agy.held(theirs(packed("Here")))
        XCTAssertEqual(try agy.setAside(session, since: [held], alsoIn: nil), [], "none here")
        try install(packed("Here"), agy)
        try sqlite(database, "PRAGMA journal_mode=WAL; UPDATE trajectory_meta SET source = 2")
        XCTAssertEqual(try agy.setAside(session, since: [held], alsoIn: nil), [], "nothing was said")

        try sqlite(database, "INSERT INTO steps VALUES (1, 1, 'Since')")
        let id = try XCTUnwrap(agy.setAside(session, since: [held], alsoIn: nil).first)
        XCTAssertEqual(try agy.setAside(session, since: [held], alsoIn: nil), [id], "tried again")
        try install(packed("Here", "On the machine"), agy)
        let kept = database.deletingLastPathComponent().appendingPathComponent(id + ".db")
        XCTAssertEqual(try steps(kept), ["Here", "Since"])
        XCTAssertEqual(try sqlite(kept, "SELECT cascade_id FROM trajectory_meta"), id)
        let files = try FileManager.default.contentsOfDirectory(atPath: database.deletingLastPathComponent().path)
        XCTAssertEqual(Set(files.map { $0.prefix { $0 != "." } }), [session.prefix(36), id.prefix(36)])
        XCTAssertEqual(CloudAside(conversations: [id], agent: .agy).commands, ["agy --conversation \(id)"])
    }

    // MARK: - Helpers

    private func rollout(_ words: String...) -> String { ConversationFiles.rollout(session, words) }
    private func meta(_ id: String) -> String { ConversationFiles.meta(id) }
    private func message(_ text: String) -> String { ConversationFiles.message(text) }
    private func packed(_ words: String..., id: String? = nil) throws -> String { try ConversationFiles.packed(id ?? session, words) }
    private func steps(_ file: URL? = nil) throws -> [String] { try ConversationFiles.steps(file ?? database) }

    @discardableResult
    private func sqlite(_ file: URL, _ statements: String...) throws -> String { try ConversationFiles.sqlite(file, statements) }

    private func theirs(_ transcript: String) -> NiruxCloud.Session { .init(id: session, transcript: transcript, memory: [:], archive: nil) }

    private func install(_ transcript: String, _ kept: CloudConversation) throws {
        for write in try kept.writes(theirs(transcript), sent: [:]) { try write.install() }
    }

    private func rollouts() throws -> [URL] {
        let root = URL(fileURLWithPath: home + "/.codex/sessions")
        return try FileManager.default.subpathsOfDirectory(atPath: root.path).filter { $0.hasSuffix(".jsonl") }.sorted().map(root.appendingPathComponent)
    }

    /// Another program in the middle of a write to `file`, until it is stopped.
    private func sqliteWriting(_ file: URL) throws -> Process {
        let program = Process(), input = Pipe(), output = Pipe()
        (program.executableURL, program.arguments) = (URL(fileURLWithPath: "/usr/bin/sqlite3"), [file.path])
        (program.standardInput, program.standardOutput) = (input, output)
        try program.run()
        addTeardownBlock { program.terminate() }
        try input.fileHandleForWriting.write(contentsOf: Data("BEGIN IMMEDIATE;\nINSERT INTO steps VALUES (5, 1, 'Unfinished');\n.print writing\n".utf8))
        XCTAssertEqual(String(decoding: output.fileHandleForReading.availableData, as: UTF8.self), "writing\n")
        return program
    }
}

/// Conversations as Codex and Antigravity keep them, with the little of each that Nirux reads.
enum ConversationFiles {
    static func rollout(_ id: String, _ words: [String]) -> String { meta(id) + words.map(message).joined() }

    static func meta(_ id: String) -> String {
        #"{"timestamp":"2026-12-24T23:37:15.465Z","type":"session_meta","payload":{"session_id":"\#(id)","id":"\#(id)","timestamp":"2026-12-24T23:37:15.385Z"}}"# + "\n"
    }

    static func message(_ text: String) -> String {
        #"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"\#(text)"}]}}"# + "\n"
    }

    static let turnEnd = #"{"timestamp":"2026-12-24T23:38:02.120Z","type":"event_msg","payload":{"type":"task_complete"}}"# + "\n"

    /// Antigravity's, as a server sends it.
    static func packed(_ id: String, _ words: [String]) throws -> String {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".db")
        defer { try? FileManager.default.removeItem(at: file) }
        let steps = words.enumerated().map { "INSERT INTO steps VALUES (\($0.offset), 1, '\($0.element)');" }.joined()
        try sqlite(file, ["CREATE TABLE trajectory_meta (trajectory_id text PRIMARY KEY, cascade_id text, source integer);"
            + "CREATE TABLE steps (idx integer PRIMARY KEY, step_type integer, step_payload blob);"
            + "INSERT INTO trajectory_meta VALUES ('t', '\(id)', 1);" + steps])
        return try CloudSnapshot.run("/usr/bin/gzip", ["-cn", file.path], in: "/").base64EncodedString()
    }

    /// The process that keeps `file` open, in a terminal of its own unless `launcher` says otherwise. The caller ends it.
    @MainActor
    static func hold(_ file: URL, with launcher: [String] = ["/usr/bin/script", "-q", "/dev/null"]) throws -> pid_t {
        let before = Set(OpenFiles.holders(of: file.path)), holder = Process()
        (holder.executableURL, holder.arguments) = (URL(fileURLWithPath: launcher[0]), launcher.dropFirst() + ["/usr/bin/tail", "-f", file.path])
        (holder.standardInput, holder.standardOutput) = (FileHandle.nullDevice, FileHandle.nullDevice)
        try holder.run()
        var tail: pid_t?
        waitUntil("the file held") {
            tail = OpenFiles.holders(of: file.path).first { !before.contains($0) }
            return tail != nil
        }
        return try XCTUnwrap(tail)
    }

    static func steps(_ file: URL) throws -> [String] {
        try sqlite(file, ["SELECT step_payload FROM steps ORDER BY idx"]).split(separator: "\n").map(String.init)
    }

    @discardableResult
    static func sqlite(_ file: URL, _ statements: [String]) throws -> String {
        String(decoding: try CloudSnapshot.run("/usr/bin/sqlite3", [file.path] + statements, in: "/"), as: UTF8.self).trimmingCharacters(in: .newlines)
    }
}
