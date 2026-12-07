import Foundation
import NiruxCore
import Testing

struct GitBlameTests {
    @Test func linesCarryTheirCommitPathTimesAndASquashedPullRequest() {
        let first = String(repeating: "a", count: 40)
        let second = String(repeating: "b", count: 40)
        let zero = String(repeating: "0", count: 40)
        let porcelain = [
            "\(first) 1 1 2", "author Someone", "author-time 1795918174", "author-tz +0100", "committer-time 1795918200",
            "summary Keep the token (#970)", "filename Sources/Keychain.swift", "\tlet a = 1\r",
            "\(first) 2 2", "\t    let b = 2\r",
            "\(second) 5 3 1", "author Someone", "author-time 1795000000", "committer-time 1795000000",
            "summary Merge (#12) into main, then more", "previous \(first) Sources/Keychain.swift", "filename Sources/Old.swift", "\t\r",
            "\(zero) 4 4 1", "author Not Committed Yet", "author-time 1796000000", "committer-time 1796000000",
            "summary Version of Keychain.swift from Keychain.swift", "filename Sources/Keychain.swift", "\tlet unsaved = true", ""
        ].joined(separator: "\n")

        let lines = GitBlame.parse(porcelain: porcelain)

        let (authored, committed) = (Date(timeIntervalSince1970: 1_795_918_174), Date(timeIntervalSince1970: 1_795_918_200))
        let older = Date(timeIntervalSince1970: 1_795_000_000)
        let path = "Sources/Keychain.swift"
        #expect(lines == [
            .init(number: 1, commit: first, path: path, authored: authored, committed: committed, pullRequest: 970, text: "let a = 1"),
            .init(number: 2, commit: first, path: path, authored: authored, committed: committed, pullRequest: 970, text: "    let b = 2"),
            .init(number: 3, commit: second, path: "Sources/Old.swift", authored: older, committed: older, pullRequest: nil, text: ""),
            .init(number: 4, commit: zero, path: path, authored: nil, committed: nil, pullRequest: nil, text: "let unsaved = true")
        ])
    }

    @Test func malformedHeadersAreSkippedAndSourceTextKeepsUnicodeAndTabs() {
        let hash = String(repeating: "d", count: 40)
        let input = "bad header\n\tignored\n" + hash + "  1  42\nfilename Café.swift\n\t\t☕️ café\r\n" + hash + " x 43\n\tfin"
        let lines = GitBlame.parse(porcelain: input)
        #expect(lines.map(\.number) == [42, 43])
        #expect(lines.map(\.text) == ["\t☕️ café", "fin"])
        #expect(lines.map(\.path) == ["Café.swift", "Café.swift"])
    }

    @Test func aSHA256RepositorysLinesAreRead() {
        let commit = String(repeating: "c", count: 64)
        let porcelain = ["\(commit) 1 1 1", "author-time 1795000000", "committer-time 1795000000", "filename a.swift", "\tlet a = 1", ""]
        #expect(GitBlame.parse(porcelain: porcelain.joined(separator: "\n")).map(\.commit) == [commit])
    }

    @Test func aPathGitQuotesIsReadAsItIs() {
        #expect(GitBlame.unquoted(#""Sources/a\tb \"c\" \\d \303\251.swift""#) == "Sources/a\tb \"c\" \\d \u{e9}.swift")
        #expect(GitBlame.unquoted("Sources/Caf\u{e9}.swift") == "Sources/Caf\u{e9}.swift")
    }

    @Test func aFileGitDoesNotTrackIsAllLinesNotCommitted() {
        let zero = String(repeating: "0", count: 40)
        #expect(GitBlame.notCommitted("let a = 1\r\nlet b = 2", path: "New.swift") == [
            .init(number: 1, commit: zero, path: "New.swift", authored: nil, committed: nil, pullRequest: nil, text: "let a = 1"),
            .init(number: 2, commit: zero, path: "New.swift", authored: nil, committed: nil, pullRequest: nil, text: "let b = 2")
        ])
    }

    /// As Int() and Characters read them: a number past Int's range skips
    /// its line, "+42" is 42, an unreadable time after a good one is none,
    /// and a mark after a header's space joins it.
    @Test func headersAreReadAsIntAndCharactersReadThem() {
        let (a, b, c) = (String(repeating: "a", count: 40), String(repeating: "b", count: 40), String(repeating: "c", count: 40))
        let porcelain = [
            "\(a) 1 99999999999999999999 1", "\tskipped",
            "\(a) 1 +42 1", "author-time 100", "author-time x", "committer-time 200", "filename a.swift", "\tforty-two",
            "\(b) 1 7 1", "filename \u{301}b.swift", "\tseven",
            "\(c) 1 8 1", "filename \"\u{301}c.swift\"", "\teight"
        ].joined(separator: "\n")
        let lines = GitBlame.parse(porcelain: porcelain)
        #expect(lines.map(\.number) == [42, 7, 8])
        #expect(lines.map(\.text) == ["forty-two", "seven", "eight"])
        #expect(lines.first?.authored == nil)
        #expect(lines.first?.committed == Date(timeIntervalSince1970: 200))
        #expect(lines.map(\.path) == ["a.swift", "", "\"\u{301}c.swift\""])
    }
}
