import Foundation
@testable import nirux_friction
import Testing

struct DayReaderTests {
    private let start = Transcript.start

    @Test func aScriptLastsUntilThePollThatBringsItsEndAndHoldsItsCommands() throws {
        let day = Transcript.claude(
            Transcript.script("a", from: 0, to: 90, commands: ["swift test", "git status"])
                + Transcript.script("b", from: 100, to: 101, commands: [], report: "<error>Error: no such file</error>")
        )
        #expect(day.runs.map(\.span) == [start..<start + 90, start + 100..<start + 101])
        #expect(day.runs[0].commands.map(\.text) == ["swift test", "git status"])
        #expect(day.runs[0].failure == nil)
        #expect(day.runs[1].failure?.hasPrefix("Error: no such file") == true)
    }

    @Test func aCallOfItsOwnKeepsItsFailureAndTheLimitItPassed() throws {
        let day = Transcript.claude([
            Transcript.call("a", "Bash", ["command": "swift build"], at: 0),
            Transcript.result("a", "Exit code 1", at: 30, failed: true, detail: ["timedOutAfterMs": 120_000])
        ])
        let run = try #require(day.runs.first)
        #expect(run.span == start..<start + 30)
        #expect(run.output == 11)
        #expect(run.failure == "Exit code 1")
        #expect(run.commands.map(\.passedLimit) == [120])
    }

    @Test func anotherDaysRecordsAreLeftOut() {
        let day = Transcript.claude([Transcript.answer("yesterday", at: -40_000), Transcript.answer("today", at: 0), Transcript.answer("tomorrow", at: 60_000)])
        #expect(day.answers.map(\.timestamp) == [start])
    }

    @Test func aCutSaysWhatEndedTheAnswer() {
        let day = Transcript.claude([
            Transcript.line(5, "assistant", ["error": "server_error", "apiError": "computer_slept"]),
            Transcript.line(6, "assistant", ["error": "authentication_failed"])
        ])
        #expect(day.cuts.map(\.reason) == ["computer_slept", "authentication_failed"])
    }

    @Test func aCodexRolloutGivesItsCommandsPromptsAndCompactions() throws {
        func item(_ seconds: TimeInterval, _ item: [String: Any], from start: TimeInterval) -> String {
            Transcript.line(seconds, "event_msg", ["payload": ["type": "item_completed", "started_at_ms": (Transcript.start + start) * 1000, "item": item]])
        }
        let day = Transcript.read([
            item(0, ["type": "UserMessage", "content": [["type": "text", "text": "go"]]], from: 0),
            item(50, ["type": "CommandExecution", "command": ["zsh", "-lc", "swift test"], "exit_code": 1, "aggregated_output": "four"], from: 10),
            item(60, ["type": "ContextCompaction"], from: 55)
        ], with: CodexDayReader(Transcript.window))
        let run = try #require(day.runs.first)
        #expect(run.span == start + 10..<start + 50)
        #expect(run.output == 4)
        #expect(run.commands.map(\.text) == ["swift test"])
        #expect(run.commands.map(\.failure) == ["Exit code 1"])
        #expect(day.prompts.map(\.text) == ["go"])
        #expect(day.compactions == [start + 60])
    }
}
