import Foundation
import NiruxCore
@testable import nirux_friction
import Testing

struct FrictionTests {
    private let start = Transcript.start

    private func friction(_ lines: [String], sleeps: [Range<TimeInterval>] = []) -> Friction {
        var friction = Friction(sleeps: Spans(sleeps.map { start + $0.lowerBound..<start + $0.upperBound }))
        friction.add(Transcript.claude(lines), session: "s")
        return friction
    }

    private func seconds(_ friction: Friction, _ kind: Friction.Kind, _ what: String) -> [TimeInterval]? {
        friction.sightings[.init(kind: kind, what: what)]?.map(\.seconds)
    }

    private func tokens(_ friction: Friction, _ kind: Friction.Kind, _ what: String) -> Double? {
        friction.sightings[.init(kind: kind, what: what)]?.map(\.tokens).reduce(0, +)
    }

    @Test func theMacsSleepIsTakenOutOfACommandAndCountedOnce() {
        let friction = friction(Transcript.script("a", from: 0, to: 300, commands: ["swift test"]), sleeps: [100..<250, 200..<260, 400..<500])
        #expect(seconds(friction, .command, "tests") == [140])
        #expect(seconds(friction, .asleep, "in the middle of a turn") == [160])
    }

    @Test func aScriptWithSeveralSlowCommandsIsNamedAfterThemAll() {
        let friction = friction(Transcript.script("a", from: 0, to: 10, commands: ["swift build", "cd /x && scripts/test-app.sh 'A'", "cat f"]))
        #expect(seconds(friction, .command, "tests + build") == [10])
    }

    @Test func aRepeatedCommandCountsAfterItsFirstRun() {
        let runs = (0..<3).flatMap { Transcript.script("\($0)", from: Double($0) * 100, to: Double($0) * 100 + 40, commands: ["A=1 swift build -q"]) }
        #expect(seconds(friction(runs), .repeated, "swift build -q") == [40, 40])
        #expect(seconds(friction(Array(runs.prefix(runs.count * 2 / 3))), .repeated, "swift build -q") == nil)
    }

    @Test func aFailureThatStoppedAScriptCountsItsTimeAndTheAnswerToIt() {
        let friction = friction(
            Transcript.script("a", from: 0, to: 20, commands: [], report: "<error>Error: edit 2 of 5: /Users/me/a.swift not found\nat 3</error>")
                + [Transcript.answer("m", at: 32, input: 1_000)]
        )
        #expect(seconds(friction, .stopped, "Error: edit 2 of 5: … not found") == [32])
        #expect(tokens(friction, .stopped, "Error: edit 2 of 5: … not found") == 1_000)
    }

    @Test func aLargeOutputCostsEveryAnswerUntilTheNextCompaction() throws {
        let output = String(repeating: "x", count: 40_000)
        let friction = friction([
            Transcript.call("a", "Read", ["file_path": "/f"], at: 0), Transcript.result("a", output, at: 1),
            Transcript.answer("1", at: 2), Transcript.answer("2", at: 3), Transcript.answer("3", at: 4),
            Transcript.line(5, "system", ["subtype": "compact_boundary"]), Transcript.answer("4", at: 6)
        ])
        let written = TokenCounts(cacheWrite: 10_000).weighted(model: "claude-opus-5-6")
        let read = TokenCounts(cacheRead: 10_000).weighted(model: "claude-opus-5-6")
        #expect(tokens(friction, .output, "reading files") == written + 2 * read)
    }

    @Test func aContextSentAgainWholeIsALostCacheUnlessItWasCompacted() {
        let first = Transcript.answer("1", at: 0)
        let cold = Transcript.answer("2", at: 4_000, cacheWrite: 150_000)
        let compacted = Transcript.line(3_999, "system", ["subtype": "compact_boundary"])
        #expect(tokens(friction([first, cold]), .context, "cache lost after more than 1 hour") ?? 0 > 150_000)
        #expect(tokens(friction([first, compacted, cold]), .context, "cache lost after more than 1 hour") == nil)
    }

    @Test func onlyWhatIsReadPastTheHeavyContextCounts() {
        let friction = friction([Transcript.answer("1", at: 0, cacheRead: 200_000), Transcript.answer("2", at: 1, cacheRead: 250_000)])
        #expect(tokens(friction, .context, "re-read past 200k") == TokenCounts(cacheRead: 50_000).weighted(model: "claude-opus-5-6"))
    }

    @Test func aCutLastsUntilTheNextAnswer() {
        let friction = friction([
            Transcript.prompt("go", at: 0), Transcript.line(10, "assistant", ["error": "authentication_failed"]),
            Transcript.prompt("go on", at: 7_000), Transcript.answer("1", at: 7_010)
        ])
        #expect(seconds(friction, .cut, "authentication_failed") == [7_010])
    }

    @Test func anAnswerStartsAtTheLastInputWhateverTheFilesOrder() {
        let day = Transcript.claude([Transcript.prompt("second", at: 100), Transcript.prompt("first", at: 0), Transcript.answer("1", at: 105)])
        #expect(Answers(day).working == [start + 100..<start + 105])
    }

    @Test func aQuestionWaitsFromTheTurnsEndToItsAnswer() {
        let friction = friction([
            Transcript.call("a", "Bash", ["command": "\"$NIRUX_CLI_PATH\" --mission ask --kind decision"], at: 0), Transcript.result("a", at: 1),
            Transcript.answer("1", at: 5), Transcript.prompt("[Nirux Mission] Answer from \"Lead\": yes", at: 65),
            Transcript.answer("2", at: 70), Transcript.prompt("thanks", at: 500)
        ])
        #expect(seconds(friction, .waited, "Lead") == [60])
        #expect(friction.sightings.keys.filter { $0.kind == .waited }.count == 1)
    }
}
