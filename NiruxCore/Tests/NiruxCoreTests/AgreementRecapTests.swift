import Foundation
import NiruxCore
import Testing

/// What merged without asking while the user was away. A case named after a `_Buggy` config of Specs/Agreements/Recap.tla
/// holds what that config shows breaking.
struct AgreementRecapTests {
    private static func lamp(_ number: Int) -> Agreement.PullRequest { .init(repository: "acme/lamp", number: number) }

    private static func call(
        _ number: Int, at time: TimeInterval, away: TimeInterval? = 50, isBySetting: Bool = true, isRefused: Bool = false
    ) -> Agreement.Line {
        .intent(.init(at: time, pullRequest: lamp(number), heads: ["h1"], isRefused: isRefused, isBySetting: isBySetting, awaySince: away))
    }

    private static func merged(_ number: Int) -> Agreement.Line { .merged(at: 200, [lamp(number)]) }
    private static func told(_ number: Int) -> Agreement.Line { .told(at: 300, [lamp(number)]) }
    private static func read(at time: TimeInterval) -> Agreement.Line { .read(at: time, repository: "acme/lamp") }

    /// GitHub's list has it, read after a quit.
    private static func listed(_ number: Int, head: String = "h1") -> Agreement.Line {
        let merge = Agreement.Merge(pullRequest: lamp(number), title: "Dim the lamp", url: "", head: head, openedAt: 1, mergedAt: 110)
        var log = Agreement.Log([.began(at: 0)])
        return .judged(log.judge([merge], at: 900)[0])
    }

    @Test(arguments: [
        ("it merged", [call(12, at: 100), merged(12)], [12], []),
        ("ACallIsAMerge", [call(12, at: 100)], [], [12]),
        ("in front", [call(12, at: 100, away: nil), merged(12)], [], []),
        ("AnyMerge", [call(12, at: 100, isBySetting: false), merged(12)], [], []),
        ("refused", [call(12, at: 100), call(12, at: 101, isRefused: true)], [], []),
        ("refused, then merged by someone else", [call(12, at: 100), call(12, at: 101, isRefused: true), listed(12)], [], []),
        ("ANoIsFinal", [call(12, at: 100), call(12, at: 101, isRefused: true), merged(12)], [12], []),
        ("FirstCallCounts", [call(12, at: 100), call(12, at: 101, isRefused: true), call(12, at: 150, away: nil), merged(12)], [], []),
        ("told, by name", [call(12, at: 100), call(13, at: 100), merged(12), merged(13), told(12)], [13], []),
        ("told before its answer", [call(12, at: 100), told(12), merged(12)], [], []),
        ("ToldForGood", [told(12), call(12, at: 400), merged(12)], [12], []),
        ("listed", [call(12, at: 100), listed(12)], [12], []),
        ("another version listed", [call(12, at: 100), listed(12, head: "h2")], [], [12]),
        ("LookedTooSoon", [call(12, at: 100), read(at: 700)], [], [12]),
        ("not listed", [call(12, at: 100), read(at: 800)], [], []),
        ("listed late", [call(12, at: 100), read(at: 800), listed(12)], [12], []),
        ("a line that can’t be read", [call(12, at: 100), nil, merged(12)], [12], []),
    ] as [(String, [Agreement.Line?], [Int], [Int])])
    func theLogSaysWhatToTell(name: String, lines: [Agreement.Line?], merged: [Int], unanswered: [Int]) {
        let recap = Agreement.Recap(lines)
        #expect(recap.merged.map(\.pullRequest.number) == merged, "\(name)")
        #expect(recap.unanswered.map(\.pullRequest.number) == unanswered, "\(name)")
    }
}
