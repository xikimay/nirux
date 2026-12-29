import NiruxCore
import XCTest
@testable import Nirux

/// The history search over what Nirux keeps of the conversations
/// (ConversationMessages, ConversationArchive), on throwaway transcripts and
/// spaces.
final class HistorySearchKeptTests: XCTestCase {
    private var folder = URL(fileURLWithPath: "/")
    private var state: URL { folder.appendingPathComponent("state") }
    private var repository: String { folder.path + "/repo" }

    override func setUpWithError() throws {
        try super.setUpWithError()
        folder = URL(fileURLWithPath: try XCTUnwrap(temporaryFolder("nirux-history-kept").path.realPath))
        try FileManager.default.createDirectory(atPath: repository, withIntermediateDirectories: true)
        try HistorySearchTests.git(["init", "-q", "-b", "main"], at: repository)
    }

    // MARK: - Helpers

    private struct Conversation {
        let id = UUID().uuidString.lowercased()
        let transcript: URL

        init(in folder: URL) { transcript = folder.appendingPathComponent(id + ".jsonl") }

        func write(_ text: String) throws { try Data(text.utf8).write(to: transcript) }

        func append(_ text: String) throws {
            let handle = try FileHandle(forWritingTo: transcript)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(text.utf8))
        }
    }

    private func line(_ text: String, cwd: String? = nil) throws -> String {
        // A copy keeps the lines that have a `uuid`.
        try HistorySearchTests.line([
            "type": "user", "uuid": UUID().uuidString, "timestamp": "2026-10-01T09:00:00Z", "cwd": cwd ?? repository, "gitBranch": "main",
            "message": ["role": "user", "content": text]
        ]) + "\n"
    }

    /// A conversation of `space`'s ledger, in a folder of Claude's that names
    /// no repository: only the ledger or its copy can bring it.
    private func conversation(_ text: String, in spaces: [String] = ["space"], cwd: String? = nil) throws -> Conversation {
        let claude = folder.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: claude, withIntermediateDirectories: true)
        let conversation = Conversation(in: claude)
        try conversation.write(try line(text, cwd: cwd))
        let record = AgentSessionRecord(
            schemaVersion: 1, agent: .claude, sessionID: conversation.id, name: nil, cwd: cwd ?? repository,
            transcriptPath: conversation.transcript.path, checkout: nil, pullRequest: nil, startedAt: 0, lastStartAt: 0, lastActivityAt: 0,
            endedAt: nil, status: .idle, hasConversation: true, workspaceID: nil, workspaceTitle: nil, agentUUID: nil, columnIndex: nil
        )
        for space in spaces {
            let ledger = try XCTUnwrap(AgentSessionLedger.fileURL(spaceID: space, stateDirectory: state))
            try FileManager.default.createDirectory(at: ledger.deletingLastPathComponent(), withIntermediateDirectories: true)
            let known = (try? Data(contentsOf: ledger)) ?? Data()
            try (known + JSONEncoder().encode(record) + [0x0A]).write(to: ledger)
        }
        return conversation
    }

    private func archive(_ space: String = "space") throws -> ConversationArchive {
        try XCTUnwrap(SpaceConversations.archive(spaceID: space, stateDirectory: state))
    }

    /// The pass, once the transcripts are quiet, so copied; or while they
    /// are still written.
    private func keep(whileWritten: Bool = false) {
        _ = SpaceConversations.keep(
            stateDirectory: state, retention: ConversationArchive.defaultRetention, now: Date() + (whileWritten ? 0 : 7200)
        )
    }

    private func found(_ text: String, space: String = "space") throws -> [String] {
        let scope = HistorySearch.scope(workingDirectory: repository, spaceID: space, stateDirectory: state)
        var budget = TranscriptSearch.Budget.standard()
        let transcripts = HistorySearch.transcripts(in: scope, claudeProjects: folder.appendingPathComponent("projects"), budget: &budget)
        return HistorySearch.search(try HistorySearch.Query(text), in: transcripts, budget: &budget).hits.map(\.message.text).sorted()
    }

    // MARK: - Tests

    func testAConversationClaudeDeletedIsFoundOnceUntilItsCopyGoes() throws {
        let conversation = try conversation("The parser rounds up.")
        let messages = try XCTUnwrap(archive().messagesURL(sessionID: conversation.id))
        keep()
        XCTAssertEqual(try found("parser"), ["The parser rounds up."], "both Claude's and the copy are there")
        try FileManager.default.removeItem(at: conversation.transcript)
        XCTAssertEqual(try found("parser"), ["The parser rounds up."])

        // Without its messages, from the copy, which gives them again.
        try FileManager.default.removeItem(at: messages)
        XCTAssertEqual(try found("parser"), ["The parser rounds up."])
        keep()
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: messages.path)[.posixPermissions] as? Int, 0o600)

        let copy = try XCTUnwrap(archive().copyURL(sessionID: conversation.id))
        try FileManager.default.removeItem(at: copy)
        XCTAssertEqual(try found("parser"), [], "messages without a copy don't count")
        keep()
        XCTAssertFalse(FileManager.default.fileExists(atPath: messages.path))
    }

    func testAMessageWrittenAfterTheLastPassIsFoundOnce() throws {
        let conversation = try conversation("The parser rounds up.")
        let output = #"{"type":"user","message":{"content":[{"type":"tool_result","content":"\#(String(repeating: "x", count: 8192))"}]}}"#
        try conversation.append(output + "\n")
        let added = try line("The parser rounds down now.")
        // Claude is writing it: its newline is still to come.
        try conversation.append(String(added.dropLast()))
        keep(whileWritten: true)
        XCTAssertNil(try archive().copyModified(sessionID: conversation.id))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: archive().folder.path)[.posixPermissions] as? Int, 0o700)
        try conversation.append("\n")
        let both = ["The parser rounds down now.", "The parser rounds up."]
        XCTAssertEqual(try found("parser"), both)
        keep(whileWritten: true)
        XCTAssertEqual(try found("parser"), both)

        // What was kept isn't read again: gone from the transcript's start,
        // it is still found.
        let handle = try FileHandle(forWritingTo: conversation.transcript)
        try handle.write(contentsOf: Data(repeating: 0x20, count: try line("The parser rounds up.").utf8.count - 1))
        try handle.close()
        XCTAssertEqual(try found("parser"), both)
    }

    func testATranscriptRewrittenIsReadFromItsStart() throws {
        let conversation = try conversation("The parser rounds up.")
        keep()
        try conversation.write(try line("The parser was dropped, whatever it rounded.") + line("The parser is back."))
        let expected = ["The parser is back.", "The parser was dropped, whatever it rounded."]
        XCTAssertEqual(try found("parser"), expected)
        keep()
        XCTAssertEqual(try found("parser"), expected)
    }

    func testADamagedOrOlderFileGivesWayToTheConversation() throws {
        let conversation = try conversation("The parser rounds up.")
        let messages = try XCTUnwrap(archive().messagesURL(sessionID: conversation.id))
        for isDeleted in [false, true] {
            if isDeleted { try FileManager.default.removeItem(at: conversation.transcript) }
            for (damage, change) in [
                ("cut", { String($0.dropLast(10)) }),
                ("changed", { $0.replacingOccurrences(of: "rounds up", with: "rounds 42") }),
                ("older", { $0.replacingOccurrences(of: "\"version\":1", with: "\"version\":0") }),
                ("empty", { _ in "" })
            ] as [(String, (String) -> String)] {
                keep()
                let whole = try String(contentsOf: messages, encoding: .utf8)
                XCTAssertNotEqual(change(whole), whole, damage)
                try Data(change(whole).utf8).write(to: messages)
                XCTAssertEqual(try found("parser"), ["The parser rounds up."], "\(damage), deleted: \(isDeleted)")
            }
        }
    }

    func testWithTheSwitchOffOnlyClaudesTranscriptsAreSearched() throws {
        let conversation = try conversation("The parser rounds up.")
        let messages = try XCTUnwrap(archive().messagesURL(sessionID: conversation.id))
        keep(whileWritten: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: messages.path))
        let defaults = try XCTUnwrap(SpaceDefaultsStore(spaceID: "space", stateDirectory: state))
        _ = try defaults.save(SpaceDefaults(keepsConversations: false)).get()
        keep()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: archive().folder.path), [])
        XCTAssertEqual(try found("parser"), ["The parser rounds up."])
        try FileManager.default.removeItem(at: conversation.transcript)
        XCTAssertEqual(try found("parser"), [])
    }

    func testAnOldCopyGetsNoMessagesOnceTheSwitchIsOff() throws {
        let conversation = try conversation("The parser rounds up.")
        keep()
        let messages = try XCTUnwrap(archive().messagesURL(sessionID: conversation.id))
        try FileManager.default.removeItem(at: messages)
        try FileManager.default.removeItem(at: conversation.transcript)
        _ = try XCTUnwrap(SpaceDefaultsStore(spaceID: "space", stateDirectory: state)).save(SpaceDefaults(keepsConversations: false)).get()
        keep()
        XCTAssertFalse(FileManager.default.fileExists(atPath: messages.path))
        XCTAssertEqual(try found("parser"), ["The parser rounds up."], "its copy is still searched")
    }

    /// Past `maxRecordsPerSpace`, a session that goes on is still Claude's.
    func testAConversationTheLedgerForgotIsReadFromClaudesTranscript() throws {
        let other = folder.path + "/other"
        let conversation = try conversation("The parser rounds up.", cwd: other)
        keep()
        try FileManager.default.removeItem(at: XCTUnwrap(AgentSessionLedger.fileURL(spaceID: "space", stateDirectory: state)))
        let claudes = folder.appendingPathComponent("projects/" + HistorySearch.claudeFolderName(other))
        try FileManager.default.createDirectory(at: claudes, withIntermediateDirectories: true)
        try conversation.append(try line("The parser rounds down now.", cwd: other))
        try FileManager.default.moveItem(at: conversation.transcript, to: claudes.appendingPathComponent(conversation.id + ".jsonl"))
        XCTAssertEqual(try found("parser"), ["The parser rounds down now.", "The parser rounds up."])
    }

    /// A copy counts where its transcript did: by the space's ledger, or by
    /// the repository its session started in, whichever space keeps it.
    func testCopiesFollowTheScopeOfTheirTranscripts() throws {
        let other = folder.path + "/other"
        for (text, spaces, cwd) in [
            ("parser of the space", ["space"], repository), ("parser of the space, elsewhere", ["space"], other),
            ("parser of another space", ["second"], repository), ("parser of another space, elsewhere", ["second"], other),
            ("parser of the default space", [WorkspaceProfile.defaultID], repository),
            ("parser of the default space, elsewhere", [WorkspaceProfile.defaultID], other),
            // Kept in the first alone: neither was active later.
            ("parser that moved, elsewhere", ["second", "space"], other)
        ] {
            let conversation = try conversation(text, in: spaces, cwd: cwd)
            keep()
            try FileManager.default.removeItem(at: conversation.transcript)
        }
        XCTAssertEqual(try archive("second").kept().count, 3)
        let repositorys = ["parser of another space", "parser of the default space", "parser of the space"]
        let spaces = repositorys + ["parser of the space, elsewhere", "parser that moved, elsewhere"]
        for hasMessages in [true, false] {
            if !hasMessages {
                for space in ["space", "second", WorkspaceProfile.defaultID] {
                    for sessionID in try archive(space).kept().keys {
                        try FileManager.default.removeItem(at: XCTUnwrap(archive(space).messagesURL(sessionID: sessionID)))
                    }
                }
            }
            XCTAssertEqual(try found("parser", space: "space"), spaces)
            XCTAssertEqual(try found("parser", space: WorkspaceProfile.defaultID), repositorys)
        }
    }
}
