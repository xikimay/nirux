import XCTest
@testable import Nirux

final class FuzzyMatchTests: XCTestCase {
    func testFileFilterKeepsOrderAndOriginalNamesAcrossScripts() {
        let paths = ["Test/SomeFile.swift", "SOMEFILE.txt", "Répertoire/e\u{301}tage", "project/ß.txt",
                     "İstanbul/文件", "one file.txt", "a\r\nb", "🔎.swift"]
        let files = WorkspaceFileScanner.Files(paths)
        for query in ["", "file", "Test/Some", "one file", "E", "É", "İ", "文", "ss", "🔎", "\r", "\n"] {
            let expected = paths.filter { query.isEmpty || $0.lowercased().contains(query.lowercased()) }
            XCTAssertEqual(files.matching(query), expected, query)
        }
    }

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

    /// The file list's order is Foundation's in each language: the ones the
    /// byte order serves, and ones where it differs (case first, letters
    /// read together, a dotless i), which sort through Foundation.
    func testTheFileOrderIsFoundationsInEachLanguage() {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ019 -_.$").map(String.init)
        var names = Set(alphabet)
        for first in alphabet { for second in alphabet { names.insert(first + second) } }
        var random = SplitMix(state: 42)
        let printable = (0x20..<0x7F).map { String(UnicodeScalar(UInt8($0))) }
        for _ in 0..<600 {
            names.insert((0..<Int.random(in: 1...5, using: &random)).map { _ in
                switch Int.random(in: 0..<10, using: &random) {
                case 0..<5: return alphabet[Int.random(in: 0..<52, using: &random)]
                case 5..<7:
                    // A run of digits, long or with leading zeros at times.
                    let length = Int.random(in: 1...(Bool.random(using: &random) ? 3 : 25), using: &random)
                    return String(repeating: "0", count: Int.random(in: 0...2, using: &random))
                        + (0..<length).map { _ in String(Int.random(in: 0...9, using: &random)) }.joined()
                default: return printable[Int.random(in: 0..<printable.count, using: &random)]
                }
            }.joined())
        }
        names.formUnion(["x18446744073709551616", "x1", "x9223372036854775808", "a01", "A1", "a1", "A01", "G", "g", "file9", "File10"])
        let corpus = Array(names)
        for language in Array(WorkspaceFileScanner.byteOrderLanguages) + [
            "en_US@rg=frzzzz", "en_US_POSIX", "zh-Hant", "tr", "da", "nb", "cs", "sk", "hu", "et", "lt", "lv", "hr", "cy", "az", "sq",
            "es@collation=traditional"
        ] {
            let locale = Locale(identifier: language)
            let byFoundation = corpus.sorted { WorkspaceFileScanner.finderOrder($0, $1, locale: locale) == .orderedAscending }
            XCTAssertTrue(WorkspaceFileScanner.sorted(corpus, locale: locale) == byFoundation, language)
        }
    }

    /// The order the file list asks Foundation for is localizedStandardCompare's.
    func testTheFinderOrderIsLocalizedStandardCompare() {
        let pieces = ["é", "e", "E", "ß", "ss", "Å", "a", "ı", "i", "İ", "ｆｉｌｅ", "file", "１０", "9", "\u{0F}", "日本", "ü", "u", "-", " "]
        var random = SplitMix(state: 7)
        func name() -> String { (0..<Int.random(in: 1...4, using: &random)).map { _ in pieces.randomElement(using: &random)! }.joined() }
        for _ in 0..<5_000 {
            let (lhs, rhs) = (name(), name())
            XCTAssertEqual(WorkspaceFileScanner.finderOrder(lhs, rhs, locale: .current), lhs.localizedStandardCompare(rhs), "\(lhs) \(rhs)")
        }
    }

    /// The list stops at its cap, files of a subfolder included.
    func testTheFileListStopsAtItsCap() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("nirux-scan-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createDirectory(atPath: root + "/sub", withIntermediateDirectories: true)
        for index in 0..<(WorkspaceFileScanner.maxFiles + 8) {
            FileManager.default.createFile(atPath: root + (index % 2 == 0 ? "/sub/" : "/") + "f\(index)", contents: nil)
        }
        XCTAssertEqual(WorkspaceFileScanner.scan(cwd: root).count, WorkspaceFileScanner.maxFiles)
    }
}

/// A seeded generator: the same draws on every run.
private struct SplitMix: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}
