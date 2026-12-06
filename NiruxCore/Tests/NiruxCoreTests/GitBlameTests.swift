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
}
