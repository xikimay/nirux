import Foundation
import NiruxCore
@testable import nirux_friction
import Testing

struct FrictionTests {
    private let start = Transcript.start

    private func friction(_ lines: [String], sleeps: [Range<TimeInterval>] = []) -> Friction {
        var friction = Friction(during: Transcript.day, sleeps: Spans(sleeps.map { start + $0.lowerBound..<start + $0.upperBound }))
        friction.add(Transcript.claude(lines), session: "s")
        return friction
    }

    private func seconds(_ friction: Friction, _ kind: Friction.Kind, _ what: String) -> [TimeInterval]? {
        friction.sightings[.init(kind: kind, what: what)]?.map(\.spans.length)
    }

    private func tokens(_ friction: Friction, _ kind: Friction.Kind, _ what: String) -> Double? {
        friction.sightings[.init(kind: kind, what: what)]?.tokens
    }

    @Test func theMacsSleepIsTakenOutOfACommandAndCountedOnce() {
        let friction = friction(Transcript.script("a", from: 0, to: 300, commands: ["swift test"]), sleeps: [100..<250, 200..<260, 400..<500])
        #expect(seconds(friction, .command, "tests") == [140])
        #expect(seconds(friction, .asleep, "in the middle of a turn") == [160])
    }

    @Test func aScriptWithSeveralSlowCommandsIsNamedAfterThemAll() {
        let friction = friction(Transcript.script("a", from: 0, to: 10, commands: ["A='b c' swift build", "cd /x && scripts/test-app.sh 'A'", "zsh -c 'sleep 5'", "cat f"]))
        #expect(seconds(friction, .command, "tests + build + sleep") == [10])
    }

    @Test func readingATestsScriptIsNotRunningIt() {
        let friction = friction(
            Transcript.script("a", from: 0, to: 10, commands: ["cat scripts/test-app.sh; rg 'swift test' docs"])
                + [Transcript.call("b", "Read", ["file_path": "scripts/test-app.sh"], at: 20), Transcript.result("b", at: 21)]
        )
        #expect(friction.sightings.keys.map(\.what) == ["others"])
    }

    @Test func callsMadeTogetherShareTheirTimeAndTheAnswerToThem() throws {
        let friction = friction([
            Transcript.call("a", "Bash", ["command": "swift test"], at: 0), Transcript.call("b", "Bash", ["command": "swift test -q"], at: 0),
            Transcript.result("a", at: 50), Transcript.result("b", at: 60), Transcript.answer("1", at: 61, input: 1_000)
        ])
        let tests = try #require(friction.sightings[.init(kind: .command, what: "tests")])
        #expect(tests.count == 2)
        #expect(tests.seconds == 60)
        #expect(tests.tokens == 1_000)
    }

    @Test func aCommandAcrossMidnightCountsOnBothDays() {
        let friction = friction([
            Transcript.call("a", "Bash", ["command": "swift test"], at: -36_100), Transcript.result("a", at: -35_990),
            Transcript.call("b", "Bash", ["command": "swift test"], at: 50_380),
            Transcript.result("b", "Exit code 1", at: 50_500, failed: true), Transcript.answer("tomorrow", at: 50_501, input: 1_000)
        ])
        #expect(seconds(friction, .command, "tests") == [10, 20])
        #expect(tokens(friction, .command, "tests") == 0)
        #expect(friction.sightings.keys.map(\.kind) == [.command])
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

    @Test func aFailureAScriptWentPastIsntWhatStoppedIt() {
        let friction = friction(Transcript.script(
            "a", from: 0, to: 20, commands: ["gh pr checks 1", "false"], failures: [0: "Exit code 8\npending", 1: "Exit code 1"],
            report: "<error>ShellError: Command failed with exit code 1:</error>"
        ) + Transcript.script("b", from: 30, to: 40, commands: ["gh pr checks 1"], failures: [0: "Exit code 8"], report: "<error>Error: no</error>"))
        #expect(seconds(friction, .stopped, "false: Exit code 1") == [20])
        #expect(seconds(friction, .stopped, "Error: no") == [10])
        #expect(friction.sightings.filter { $0.key.kind == .failed }.mapValues(\.count) == [.init(kind: .failed, what: "gh: Exit code 8"): 2])
    }

    @Test func aLargeOutputCostsEveryAnswerUntilTheNextCompaction() throws {
        let output = String(repeating: "x", count: 40_000)
        let friction = friction([
            Transcript.call("a", "Read", ["file_path": "/f"], at: 0), Transcript.result("a", output, at: 1),
            Transcript.answer("1", at: 2), Transcript.answer("2", at: 3), Transcript.answer("3", at: 4),
            Transcript.line(5, "system", ["subtype": "compact_boundary"]), Transcript.answer("4", at: 6),
            Transcript.call("b", "WebFetch", at: 50_000), Transcript.result("b", output, at: 50_001),
            Transcript.answer("5", at: 50_002), Transcript.answer("tomorrow", at: 50_500)
        ])
        let written = TokenCounts(cacheWrite: 10_000).weighted(model: "claude-opus-5-6")
        let read = TokenCounts(cacheRead: 10_000).weighted(model: "claude-opus-5-6")
        #expect(tokens(friction, .output, "reading files") == written + 2 * read)
        #expect(tokens(friction, .output, "web") == written)
    }

    @Test func aContextSentAgainWholeIsALostCacheUnlessItWasCompacted() {
        let last = Transcript.answer("1", at: -50_000, cacheRead: 150_000)
        let cold = Transcript.answer("2", at: -30_000, input: 5, cacheWrite: 150_000)
        let compacted = Transcript.line(-30_001, "system", ["subtype": "compact_boundary"])
        let written = TokenCounts(cacheWrite: 150_000).weighted(model: "claude-opus-5-6")
        #expect(tokens(friction([last, cold]), .context, "cache lost after more than 1 hour") == written)
        #expect(tokens(friction([last, compacted, cold]), .context, "cache lost after more than 1 hour") == nil)
        #expect(tokens(friction([Transcript.answer("1", at: -50_000), cold]), .context, "cache lost after more than 1 hour") == nil)
        // Codex: no cache write.
        let codex = Transcript.answer("2", at: -30_000, input: 150_000)
        #expect(tokens(friction([last, codex]), .context, "cache lost after more than 1 hour") == 150_000)
    }

    @Test func onlyWhatIsReadPastTheHeavyContextCounts() {
        let friction = friction([Transcript.answer("1", at: 0, cacheRead: 200_000), Transcript.answer("2", at: 1, cacheRead: 250_000)])
        #expect(tokens(friction, .context, "re-read past 200k") == TokenCounts(cacheRead: 50_000).weighted(model: "claude-opus-5-6"))
    }

    @Test func aDayWithOnlyTheEndOfACommandIsActive() {
        let day = Transcript.claude([Transcript.call("a", "Bash", ["command": "swift test"], at: -36_100), Transcript.result("a", at: -35_990)])
        #expect(Friction(during: Transcript.day, sleeps: Spans([])).isActive(day))
    }

    @Test func aCutLastsUntilTheNextAnswer() {
        let friction = friction([
            Transcript.prompt("go", at: 0), Transcript.line(10, "assistant", ["error": "authentication_failed"]),
            Transcript.prompt("go on", at: 7_000), Transcript.answer("1", at: 7_010)
        ])
        #expect(seconds(friction, .cut, "authentication_failed") == [7_010])
    }

    @Test func aCutWithNoAnswerAfterItLastsUntilTheDayEnds() {
        let friction = friction([Transcript.prompt("go", at: 50_000), Transcript.line(50_100, "assistant", ["error": "authentication_failed"])])
        #expect(seconds(friction, .cut, "authentication_failed, not resumed") == [400])
    }

    @Test func anAnswerStartsAtTheLastInputWhateverTheFilesOrder() {
        let day = Transcript.claude([Transcript.prompt("second", at: 100), Transcript.prompt("first", at: 0), Transcript.answer("1", at: 105)])
        #expect(Answers(day).working.ranges == [start + 100..<start + 105])
    }

    @Test func aQuestionWaitsForItsAnswerThroughOtherMessages() {
        let friction = friction([
            Transcript.call("a", "Bash", ["command": "\"$NIRUX_CLI_PATH\" --mission ask --kind decision"], at: 0), Transcript.result("a", at: 1),
            Transcript.answer("1", at: 5), Transcript.prompt("a task ended", at: 105), Transcript.answer("2", at: 125),
            Transcript.line(225, "attachment", ["attachment": ["type": "queued_command", "prompt": "[Nirux Mission] Answer from the user: yes"]]),
            Transcript.answer("3", at: 230), Transcript.prompt("[Nirux Mission] Answer from \"Lead\": late", at: 500)
        ])
        #expect(seconds(friction, .waited, "user") == [200])
        #expect(friction.sightings.keys.filter { $0.kind == .waited }.count == 1)
    }

    @Test func eachQuestionWaitsForAnAnswerAndAskedAgainIsTheSame() {
        func ask(_ id: String, _ text: String, at seconds: TimeInterval, failed: Bool = false) -> [String] {
            [Transcript.call(id, "Bash", ["command": "nirux --mission ask --message \(text)"], at: seconds),
             Transcript.result(id, failed ? "Exit code 2" : "", at: seconds, failed: failed)]
        }
        let answer = "[Nirux Mission] Answer from \"Lead\": yes"
        let friction = friction(ask("z", "wrong", at: -10, failed: true) + ask("a", "one", at: 0) + ask("b", "one", at: 10) + ask("c", "two", at: 20) + [
            Transcript.prompt(answer, at: 100), Transcript.prompt(answer, at: 200), Transcript.prompt(answer, at: 300)
        ] + ask("d", "one", at: 400) + [Transcript.prompt(answer, at: 450)])
        #expect(seconds(friction, .waited, "Lead") == [100, 180, 50])
    }

    @Test func aQuestionInTheSessionWaitsOnTheUserAndIsNoWork() {
        let friction = friction([Transcript.call("a", "AskUserQuestion", at: 0), Transcript.result("a", at: 2_400)], sleeps: [0..<100])
        #expect(seconds(friction, .waited, "the user") == [2_300])
        #expect(friction.sightings.count == 1)
    }
}
