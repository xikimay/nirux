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
        #expect(day.runs[1].failure == "Error: no such file")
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

    @Test func aScriptsCommandsGoToTheNearestEndWithinTenSeconds() {
        let day = Transcript.claude(
            Transcript.script("a", from: 0, to: 90, commands: ["swift test"], stamped: 4)
                + Transcript.script("b", from: 100, to: 110, commands: ["ls"], stamped: 60)
        )
        #expect(day.runs.map { $0.commands.map(\.text) } == [["swift test"], []])
        #expect(day.unplaced == 1)
    }

    @Test func theDayIsReadWithTheRecordsJustBeforeIt() {
        let old = (0..<DayRecords.context).map { Transcript.answer("old \($0)", at: -200_000 + Double($0)) }
        let day = Transcript.claude(old + [
            Transcript.call("a", "Bash", ["command": "swift test"], at: -36_010), Transcript.result("a", at: -35_990),
            Transcript.answer("today", at: 0), Transcript.answer("tomorrow", at: 60_000)
        ])
        #expect(day.runs.map(\.span) == [start - 36_010..<start - 35_990])
        #expect(day.answers.count == DayRecords.context)
        #expect(day.answers.last?.timestamp == start)
    }

    @Test(arguments: [
        (hours: -11.0..<13.0, read: [-10.5, 2.0]), // Paris: two UTC dates.
        (hours: -11.0..<14.0, read: [2.0]) // London, the clocks going back: three, the first and last barely.
    ])
    func aLocalDayIsReadWhateverItsUTCDates(hours: Range<Double>, read: [Double]) {
        var records = DayRecords(start + hours.lowerBound * 3_600..<start + hours.upperBound * 3_600)
        #expect(read.map { records.next(Data(Transcript.answer("m", at: $0 * 3_600).utf8)).count } == read.map { _ in 1 })
    }

    @Test func aSkillKeepsItsArguments() {
        let day = Transcript.claude([Transcript.call("a", "Skill", ["skill": "code-review", "args": "high"], at: 0), Transcript.result("a", at: 1)])
        #expect(day.runs.first?.commands.map(\.text) == ["code-review high"])
    }

    @Test func aCompactionLastsWhatItsBoundarySays() {
        let day = Transcript.claude([Transcript.line(100, "system", ["subtype": "compact_boundary", "compactMetadata": ["durationMs": 90_000]])])
        #expect(day.compactions == [start + 10..<start + 100])
    }

    @Test func aCutSaysWhatEndedTheAnswer() {
        let day = Transcript.claude([
            Transcript.line(5, "assistant", ["error": "server_error", "apiError": "computer_slept"]),
            Transcript.line(6, "assistant", ["error": "authentication_failed"])
        ])
        #expect(day.cuts.map(\.reason) == ["computer_slept", "authentication_failed"])
    }

    private func codex(_ seconds: TimeInterval, _ type: String, _ payload: [String: Any]) -> String {
        Transcript.line(seconds, type, ["payload": payload])
    }

    private func codexItem(_ seconds: TimeInterval, _ item: [String: Any], from start: TimeInterval) -> String {
        codex(seconds, "event_msg", ["type": "item_completed", "started_at_ms": (self.start + start) * 1000, "item": item])
    }

    @Test func aCodexRolloutGivesItsCommandsPromptsAndCompactions() {
        let day = Transcript.read([
            codexItem(0, ["type": "UserMessage", "content": [["type": "text", "text": "go"]]], from: 0),
            codexItem(50, ["type": "CommandExecution", "command": ["zsh", "-lc", "swift test"], "exit_code": 1, "aggregated_output": "all it printed"], from: 10),
            codex(51, "response_item", ["type": "custom_tool_call_output", "output": [["type": "input_text", "text": "read"]]]),
            codexItem(52, ["type": "McpToolCall", "server": "nirux", "tool": "read_task", "status": "failed", "error": ["message": "no"]], from: 51),
            codexItem(60, ["type": "ContextCompaction"], from: 55)
        ], with: CodexDayReader(DayRecords(Transcript.day)))
        #expect(day.runs.map(\.span) == [start + 10..<start + 50, start + 51..<start + 52])
        #expect(day.runs.map(\.output) == [4, 0])
        #expect(day.runs.flatMap(\.commands).map(\.text) == ["swift test", ""])
        #expect(day.runs.flatMap(\.commands).map(\.failure) == ["Exit code 1", "no"])
        #expect(day.prompts.map(\.text) == ["go"])
        #expect(day.compactions == [start + 55..<start + 60])
    }

    @Test func aCodexAnswerEndsWithTheCallItMakes() {
        let day = Transcript.read([
            codex(4, "response_item", ["type": "custom_tool_call"]), codex(30, "response_item", ["type": "custom_tool_call_output", "output": "ok"]),
            codex(30.1, "event_msg", ["type": "token_count", "info": ["last_token_usage": ["input_tokens": 10], "total_token_usage": ["input_tokens": 10]]])
        ], with: CodexDayReader(DayRecords(Transcript.day)))
        #expect(day.answers.map(\.timestamp) == [start + 4])
    }
}
