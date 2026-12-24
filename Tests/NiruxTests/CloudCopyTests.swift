import NiruxCore
import XCTest
@testable import Nirux

/// A session's copy takes its conversation from where the server's ends, its notes and its code.
final class CloudCopyTests: XCTestCase {
    private var folder = URL(fileURLWithPath: "/")
    private var transcript: URL { folder.appendingPathComponent("session.jsonl") }

    override func setUpWithError() throws { folder = try temporaryFolder("nirux-cloud-copy") }

    func testACopyTakesTheWholeLinesTheServerLacks() throws {
        try write("one\ntwo\nhal", to: "session.jsonl")
        let first = try copy(held: nil)
        XCTAssertEqual(try said(first), "0: one\ntwo\n", "a line still being written waits")
        XCTAssertEqual(first.held.bytes, 8)
        try write("one\ntwo\nhalf\nthree\n", to: "session.jsonl")
        let second = try copy(held: first.held)
        XCTAssertEqual(try said(second), "8: half\nthree\n")
        XCTAssertEqual(try said(copy(held: second.held)), "19: ", "nothing new")
        XCTAssertEqual(try said(copy(held: .init(session: "earlier", bytes: 8, digest: first.held.digest))), "0: one\ntwo\nhalf\nthree\n", "another conversation")
        for rewritten in ["one\n", "one\ntwo and more\n", "six\nten\nmore\n"] {
            try write(rewritten, to: "session.jsonl")
            XCTAssertEqual(try said(copy(held: first.held)), "0: " + rewritten)
        }
    }

    func testAFolderGoesWithoutWhatItsGitignoreLeavesOutAndNotesGoWhole() throws {
        try write("{}\n", to: "session.jsonl")
        try write("- one\n", to: "memory/MEMORY.md")
        try write(".env\n", to: "work/.gitignore")
        try write("TOKEN=secret\n", to: "work/.env")
        try write("draft\n", to: "work/notes.md")
        try CloudSnapshot.git(["init", "--quiet", folder.path + "/work/tools"], in: folder.path)
        try write("one\n", to: "work/tools/one.txt")
        let copy = try copy(held: nil)
        XCTAssertEqual([copy.sent.after, copy.sent.through], [2, 31])
        XCTAssertEqual(copy.sent.session.memory, ["MEMORY.md": "- one\n"])
        XCTAssertEqual(copy.nested, ["tools"], "its files stay here")
        guard case .folder(let archive) = copy.sent.code else { return XCTFail("no folder") }
        let there = try temporaryFolder("nirux-cloud-copy-there")
        try CloudSnapshot.extract(archive, to: there)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: there.path).sorted(), [".gitignore", "notes.md"])
    }

    func testWhatIsTooMuchIsRefused() throws {
        let long = Data((0..<20_000).map { _ in UInt8.random(in: 32...126) }) + Data("\n".utf8)
        try long.write(to: transcript)
        XCTAssertThrowsError(try copy(held: nil, limit: 4_000)) {
            XCTAssertEqual($0.localizedDescription, "The conversation is too long to send: Nirux Cloud takes 3 KB at most, compressed.")
        }
        try write("{}\n", to: "session.jsonl")
        try write(String(decoding: long, as: UTF8.self), to: "work/long.txt")
        XCTAssertThrowsError(try copy(held: nil, limit: 4_000)) {
            XCTAssertEqual($0.localizedDescription, "This task’s files are too much to send: Nirux Cloud takes 3 KB at most, compressed.")
        }
    }

    private func copy(held: CloudCopy.Held?, limit: Int = NiruxCloud.maxArchiveLength) throws -> CloudCopy {
        let work = folder.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        return try CloudCopy(
            of: .init(session: "session", transcript: transcript, memory: folder.appendingPathComponent("memory"), cwd: work.path, isFolder: true),
            after: 2, through: 31, held: held, limit: limit
        )
    }

    /// "8: half\n": where its part of the transcript starts, and that part.
    private func said(_ copy: CloudCopy) throws -> String {
        let part = copy.sent.session.transcript
        return try "\(part.from): " + String(decoding: CloudSnapshot.run("/usr/bin/gzip", ["-dc"], in: "/", input: part.gzip), as: UTF8.self)
    }

    private func write(_ text: String, to path: String) throws {
        let url = folder.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }
}
