import XCTest
@testable import Nirux

final class FuzzyMatchTests: XCTestCase {
    /// CR LF is one character, as Swift counts them.
    func testALineBreakWrittenCRLFIsOneCharacter() {
        XCTAssertEqual(FuzzyMatch.score(query: "x", candidate: "a\r\nx"), FuzzyMatch.score(query: "x", candidate: "abx"))
    }

    func testEmptyQueryMatchesEverything() {
        XCTAssertEqual(FuzzyMatch.score(query: "", candidate: "anything"), 0)
    }

    func testExactPrefixRanksHigh() {
        let prefix = FuzzyMatch.score(query: "new", candidate: "New Terminal")
        let scattered = FuzzyMatch.score(query: "new", candidate: "Rename Workspace")
        XCTAssertNotNil(prefix)
        // "Rename Workspace" doesn't contain n-e-w in order... check it does or doesn't
        if let scattered {
            XCTAssertGreaterThan(prefix!, scattered)
        }
    }

    func testSubsequenceRequired() {
        XCTAssertNil(FuzzyMatch.score(query: "xyz", candidate: "New Terminal"))
        XCTAssertNil(FuzzyMatch.score(query: "lt", candidate: "New Terminal")) // wrong order
        XCTAssertNil(FuzzyMatch.score(query: "longerquerythancandidate", candidate: "short"))
    }

    func testConsecutiveBeatsScattered() {
        let consecutive = FuzzyMatch.score(query: "term", candidate: "Terminal")!
        let scattered = FuzzyMatch.score(query: "term", candidate: "Toggle Editor Mode Room")!
        XCTAssertGreaterThan(consecutive, scattered)
    }

    func testShorterCandidatePreferred() {
        let short = FuzzyMatch.score(query: "open", candidate: "Open")!
        let long = FuzzyMatch.score(query: "open", candidate: "Open Something Quite Long Indeed")!
        XCTAssertGreaterThan(short, long)
    }

    /// The file picker lists a folder in Finder's order, punctuation included.
    func testTheFileListIsInFindersOrder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("nirux-scan-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createDirectory(atPath: root + "/a", withIntermediateDirectories: true)
        let names = ["a_b", "a-b", "a.b", "a b", "a(b", "A-c", "a~b", "a$b", "file10", "file9", "File8", "a/b", "G", "g\u{0F}"]
        for name in names { FileManager.default.createFile(atPath: root + "/" + name, contents: Data()) }
        XCTAssertEqual(WorkspaceFileScanner.scan(cwd: root), names.sorted { $0.localizedStandardCompare($1) == .orderedAscending })
    }
}
