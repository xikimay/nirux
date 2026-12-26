import Foundation
import NiruxCore

// nirux-friction <yyyy-mm-dd> <space folder> <Codex sessions folder> <sleep log> <now>
//
// Prints what slowed the space's agent sessions down that day, from their
// transcripts, which it only reads. <sleep log> holds the first line of
// pmset's log and its Sleep lines; <now>, in epoch seconds, ends a day that
// isn't over.

@main
struct FrictionTool {
    static func main() throws {
        let arguments = Array(CommandLine.arguments.dropFirst())
        let calendar = Calendar(identifier: .gregorian)
        let numbers = arguments.first?.split(separator: "-").compactMap { Int($0) } ?? []
        guard arguments.count == 5, let now = TimeInterval(arguments[4]), numbers.count == 3,
              let start = calendar.date(from: DateComponents(year: numbers[0], month: numbers[1], day: numbers[2])),
              let end = calendar.date(byAdding: .day, value: 1, to: start) else {
            FileHandle.standardError.write(Data("usage: nirux-friction <yyyy-mm-dd> <space folder> <Codex sessions folder> <sleep log> <now>\n".utf8))
            exit(2)
        }
        let range = start.timeIntervalSince1970..<max(start.timeIntervalSince1970, min(end.timeIntervalSince1970, now))
        let ledger = try Data(contentsOf: URL(fileURLWithPath: arguments[1] + "/sessions.jsonl"))
        let sleepLog = try String(contentsOfFile: arguments[3], encoding: .utf8)
        let sources = SessionSource.all(in: ledger, during: range, codexFolder: arguments[2], files: FileManager.default)
        print(FrictionReport(day: arguments[0], range: range, sources: sources, sleep: SleepLog(sleepLog)).text)
    }
}
