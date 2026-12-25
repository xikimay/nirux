import XCTest
@testable import Nirux

/// A conversation comes back where Claude Code reads it, never outside its
/// folders, and never over a memory note written here meanwhile.
final class CloudTaskTests: XCTestCase {
    func testMemoryNotesComeBackWithoutLosingNotesWrittenHere() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("nirux-cloud-task-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let (project, memory) = (root.appendingPathComponent("project"), root.appendingPathComponent("memory"))
        try FileManager.default.createDirectory(at: memory, withIntermediateDirectories: true)
        for (name, text) in [("same.md", "as sent"), ("online.md", "as sent"), ("both.md", "edited here")] {
            try Data(text.utf8).write(to: memory.appendingPathComponent(name))
        }
        let sent = ["same.md", "online.md", "both.md"].reduce(into: [String: String]()) { $0[$1] = CloudTask.digest("as sent") }
        let session = NiruxCloud.Session(id: "7f3a-2b", transcript: "{}\n", memory: [
            "same.md": "as sent", "online.md": "edited online", "both.md": "edited online", "new/note.md": "new online"
        ], archive: nil)

        try CloudTask.restore(session, projectFolder: project, memory: memory, sent: sent)

        let read = { (name: String) in try String(contentsOf: memory.appendingPathComponent(name), encoding: .utf8) }
        XCTAssertEqual(try String(contentsOf: project.appendingPathComponent("7f3a-2b.jsonl"), encoding: .utf8), "{}\n")
        XCTAssertEqual(try read("same.md"), "as sent")
        XCTAssertEqual(try read("online.md"), "edited online")
        XCTAssertEqual(try read("both.md"), "edited here", "edited here meanwhile")
        XCTAssertEqual(try read("both.md.from-nirux-cloud"), "edited online")
        XCTAssertEqual(try read("new/note.md"), "new online")
    }

    func testNothingIsWrittenOutsideClaudesFolders() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("nirux-cloud-task-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let restore = { (id: String, memory: [String: String]) in
            try CloudTask.restore(
                NiruxCloud.Session(id: id, transcript: "{}\n", memory: memory, archive: nil),
                projectFolder: root.appendingPathComponent("project"), memory: root.appendingPathComponent("memory"), sent: [:]
            )
        }
        for (id, memory) in [("../escape", [:]), ("ok-1", ["../../escape.md": "x"]), ("ok-2", ["/etc/escape.md": "x"])] {
            XCTAssertThrowsError(try restore(id, memory), id)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path), "nothing written")
    }

    /// Resume Here waits for the hand-back as long as the server's runner
    /// moves, and says why once it doesn't, or once the outcome is unknown.
    func testTheReturnWaitsWhileTheServerMovesAndSaysWhyItStopped() {
        let verdict = { CloudReturnWait.verdict(status: $0, of: .claude, waited: $1, unchanged: $2) }
        XCTAssertNil(verdict("working", 599, 599), "a long turn ends first")
        XCTAssertNil(verdict("idle", 119, 119))
        XCTAssertNil(verdict("stopped", 299, 299))
        XCTAssertNil(verdict(nil, 599, 599), "an older server says no status")
        XCTAssertTrue(verdict("idle", 120, 120)?.contains("runner may not be running") == true)
        XCTAssertTrue(verdict("needs-you", 130, 120)?.contains("answer it in Nirux Cloud’s page") == true)
        XCTAssertTrue(verdict("stopped", 400, 300)?.contains("may have refused it") == true)
        XCTAssertTrue(verdict(nil, 600, 600)?.contains("where it stands is unknown") == true)
        XCTAssertTrue(verdict("working", 600, 10)?.contains("where it stands is unknown") == true)
    }
}
