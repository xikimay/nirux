import Foundation
import NiruxCore
import Testing

struct GitBlameTests {
    @Test func linesCarryTheirCommitTimeAndASquashedPullRequest() {
        let first = String(repeating: "a", count: 40)
        let second = String(repeating: "b", count: 40)
        let zero = String(repeating: "0", count: 40)
        let porcelain = [
            "\(first) 1 1 2", "author Someone", "author-time 1795918174", "author-tz +0100", "summary Keep the token (#970)",
            "filename Sources/Keychain.swift", "\tlet a = 1",
            "\(first) 2 2", "\t    let b = 2",
            "\(second) 5 3 1", "author Someone", "author-time 1795000000", "summary Merge (#12) into main, then more",
            "previous \(first) Sources/Keychain.swift", "filename Sources/Keychain.swift", "\t",
            "\(zero) 4 4 1", "author Not Committed Yet", "author-time 1796000000", "summary Version of Keychain.swift from Keychain.swift",
            "filename Sources/Keychain.swift", "\tlet unsaved = true", ""
        ].joined(separator: "\n")

        let lines = GitBlame.parse(porcelain: porcelain)

        #expect(lines == [
            .init(number: 1, commit: first, time: Date(timeIntervalSince1970: 1_795_918_174), pullRequest: 970, text: "let a = 1"),
            .init(number: 2, commit: first, time: Date(timeIntervalSince1970: 1_795_918_174), pullRequest: 970, text: "    let b = 2"),
            .init(number: 3, commit: second, time: Date(timeIntervalSince1970: 1_795_000_000), pullRequest: nil, text: ""),
            .init(number: 4, commit: zero, time: nil, pullRequest: nil, text: "let unsaved = true")
        ])
    }
}
