import NiruxCore
import XCTest
@testable import Nirux

final class MissionHoldTests: XCTestCase {
    func testOnlyAnUnambiguousEmptyAntigravityBoxClearsKeys() {
        func box(_ rows: String) -> Bool? { MissionPromptBox.isEmpty("────\n" + rows + "\n────", agent: .agy) }
        XCTAssertEqual(box("> "), true)
        XCTAssertEqual(box("> Auto mode: edits & safe commands auto-approved (shift+tab to cycle)"), false)
        XCTAssertEqual(box("> text"), false)
        XCTAssertEqual(box(">\n  more"), false)
        XCTAssertNil(box("text"))
        XCTAssertNil(box(">\n────\nmenu"))
        XCTAssertNil(MissionPromptBox.isEmpty(">\n────", agent: .agy))
        XCTAssertNil(MissionPromptBox.isEmpty("› Ask Codex to do anything", agent: .codex))
    }

    func testAlertRepliesNeverReachTheAgentOrDisplaceItsOwnAnswer() throws {
        let line = NiruxCloud.Line(key: UUID()).after(.launched(keys: UUID())).after(.started(taskID: "task_synthetic1"))
        var journal = CloudJournal(server: try XCTUnwrap(URL(string: "https://example.invalid")), title: "Reader", agent: .claude, line: line)
        let name = CloudJournal.missionAlertPrefix + "one"
        journal.apply(.agent(.waits(at: [.init(name: "turn-1")])))
        let text = "Nirux has held a message for the Lead. " + MissionHold.advice(.draft, agent: .claude)
        journal.openMissionAlert(name, text: text)
        let entries = journal.line.kept.enumerated().map { NiruxCloud.Entry(seq: $0.offset + 1, data: $0.element.data) }
        XCTAssertEqual(NiruxCloud.ringing(of: name, in: nil, journal: entries)?.body, text)
        XCTAssertEqual(journal.line.runner?.waits, ["turn-1", name])
        for entry in journal.line.kept { journal.apply(.wrote(entry.key)) }
        journal.apply(.read(entries + [
            .init(seq: 4, data: .message(from: .user, text: "dismiss", answers: name)),
            .init(seq: 5, data: .message(from: .user, text: "continue", answers: "turn-1"))
        ]))
        XCTAssertEqual(journal.line.runner?.toGive, [.init(seq: 5, stop: "turn-1", reply: .text("continue"))])
        XCTAssertEqual(journal.line.runner?.waits, ["turn-1"])
        XCTAssertEqual(journal.line.kept.last?.data, .waitClosed(name, by: nil))
        journal.closeMissionAlert(name)
        XCTAssertEqual(journal.line.runner?.waits, ["turn-1"])
    }
}
