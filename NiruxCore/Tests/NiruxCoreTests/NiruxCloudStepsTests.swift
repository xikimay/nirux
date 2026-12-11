import Foundation
@testable import NiruxCore
import Testing

struct NiruxCloudStepsTests {
    typealias Line = NiruxCloud.Line
    typealias Step = NiruxCloud.Step

    private static func numbered(_ range: Range<Int>) -> [Step] { range.map { .text("\($0)") } }

    private static func steps(_ kept: [Line.Kept]) -> [(steps: [Step], skipped: Int)] {
        kept.compactMap { if case .steps(let steps, let skipped) = $0.data { (steps, skipped) } else { nil } }
    }

    @Test func aStepIsFittedToWhatAServerTakes() throws {
        #expect(Step(tool: " ", target: "x") == nil && Step(text: " \n") == nil)
        #expect(Step(tool: String(repeating: "t", count: 70), target: String(repeating: "a", count: 400))
            == .tool(String(repeating: "t", count: 64), target: String(repeating: "a", count: 300)))
        #expect(Step(text: String(repeating: "é", count: 2_500)) == .text(String(repeating: "é", count: 2_000)))
        let entry = NiruxCloud.EntryData.steps([.tool("Bash", target: "swift build"), .text("Builds.")], skipped: 2)
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(entry)) as? NSDictionary
        #expect(json == [
            "type": "steps",
            "data": ["steps": [["kind": "tool", "tool": "Bash", "target": "swift build"], ["kind": "text", "text": "Builds."]], "skipped": 2]
        ] as NSDictionary)
        #expect(try JSONDecoder().decode(NiruxCloud.EntryData.self, from: JSONEncoder().encode(entry)) == entry)
    }

    @Test func stepsJoinBehindTheEntryOnItsWayUpToFiftyEach() {
        var line = NiruxCloudLineTests.line().after(.started(taskID: "task_7")).after(.agent(.did(Self.numbered(0..<1))))
        let onItsWay = line.kept[0]
        line = line.after(.agent(.did(Self.numbered(1..<31)))).after(.agent(.did(Self.numbered(31..<61))))
        #expect(line.kept[0] == onItsWay, "the entry on its way never changes")
        #expect(Self.steps(line.kept).map(\.steps.count) == [1, 50, 10])
        line = line.after(.agent(.said("Done?"))).after(.agent(.did(Self.numbered(61..<62))))
        #expect(Self.steps(line.kept).map(\.steps.count) == [1, 50, 10, 1], "a message between keeps them apart")
        #expect(Self.steps(line.kept).flatMap(\.steps) == Self.numbered(0..<62))
        #expect(line.after(.agent(.did([]))) == line)
    }

    @Test func aFullLineDropsItsOldestStepsAndCountsThemSkipped() {
        var line = NiruxCloudLineTests.line().after(.started(taskID: "task_7"))
        for start in stride(from: 0, to: 130, by: 10) { line = line.after(.agent(.did(Self.numbered(start..<start + 10)))) }
        let rest = Self.steps(Array(line.kept.dropFirst()))
        #expect(rest.flatMap(\.steps) == Self.numbered(30..<130), "the newest \(Line.maxKeptSteps)")
        #expect(rest.map(\.skipped) == [20, 0, 0], "counted where they fell")
    }

    /// nirux-cloud's specs/Steps.tla, run on the line: steps written in
    /// order, each once, and every one produced either shown or counted
    /// skipped, through any order of steps, messages and writes.
    @Test func everyStepIsShownOrCountedSkipped() {
        var seed: UInt64 = 0x5EED
        func next(_ bound: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int(seed >> 33) % bound
        }
        for _ in 0..<200 {
            var line = NiruxCloudLineTests.line().after(.started(taskID: "task_7"))
            var produced = 0
            var written: [Line.Kept] = []
            for _ in 0..<80 {
                switch next(4) {
                case 0, 1:
                    let count = 1 + next(40)
                    line = line.after(.agent(.did(Self.numbered(produced..<produced + count))))
                    produced += count
                case 2:
                    line = line.after(.agent(.said("turn")))
                default:
                    guard case .write(let kept)? = line.step else { continue }
                    written.append(kept)
                    line = line.after(.wrote(kept.key))
                }
            }
            while case .write(let kept)? = line.step {
                written.append(kept)
                line = line.after(.wrote(kept.key))
            }
            #expect(Set(written.map(\.key)).count == written.count, "each entry once")
            var accounted = 0
            for (steps, skipped) in Self.steps(written) {
                accounted += skipped + steps.count
                #expect(steps.count <= Line.maxStepsPerEntry)
                #expect(steps.last == .text("\(accounted - 1)"), "in order, the gap counted")
            }
            #expect(accounted == produced)
        }
    }
}
