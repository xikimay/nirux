import Foundation
@testable import NiruxCore
import Testing

struct LiveScreenPreviewTests {
    private let created = NiruxCloud.Entry(seq: 1, data: .unread("task.created"))

    @Test func onlyDurableAgentTextReplacesWritingWithinATurn() {
        let turn = UUID()
        let preview = LiveScreenPreview(turn: turn, after: 2, text: "same")
        var journal = [created]
        #expect(!preview.matches(turn: turn, journal: journal))
        journal.append(.init(seq: 2, data: .steps([.text("same")], skipped: 0)))
        journal.append(.init(seq: 3, data: .steps([.tool("Read", target: "x")], skipped: 0)))
        journal.append(.init(seq: 4, data: .message(from: .user, text: "same", answers: nil)))
        #expect(preview.matches(turn: turn, journal: journal))
        #expect(!preview.matches(turn: UUID(), journal: journal))
        #expect(!preview.matches(turn: nil, journal: journal))
        journal.append(.init(seq: 5, data: .message(from: .agent, text: "same", answers: nil)))
        #expect(!preview.matches(turn: turn, journal: journal))
        #expect(LiveScreenPreview.boundary(in: journal) == 5)
    }

    @Test func unknownOrIncompleteJournalsCannotEstablishZero() {
        #expect(LiveScreenPreview.boundary(in: [created]) == 0)
        #expect(LiveScreenPreview.boundary(in: []) == nil)
        #expect(LiveScreenPreview.boundary(in: [created, .init(seq: 3, data: .status("working"))]) == nil)
        for data in [NiruxCloud.EntryData.unread("message"), .unread("steps"), .role(.init(.lead)), .steps([.unread("new")], skipped: 0)] {
            #expect(LiveScreenPreview.boundary(in: [created, .init(seq: 2, data: data)]) == nil)
        }
    }

    @Test func appendIdentityAndResumeControlTheBoundary() throws {
        typealias Line = NiruxCloud.Line
        var line = Line(key: UUID()).after(.launched(keys: UUID())).after(.started(taskID: "task_synthetic1"))
        #expect(line.liveScreenAfter == 0)
        line = line.after(.agent(.did([.text("new")])))
        let key = try #require(line.kept.first?.key)
        #expect(line.liveScreenAfter == nil)
        #expect(line.after(.refused(key)).liveScreenAfter == nil)
        #expect(line.after(.wrote(UUID(), seq: 3)).liveScreenAfter == nil)
        line = line.after(.wrote(key, seq: 2))
        #expect(line.after(.wrote(key, seq: 3)).liveScreenAfter == 2)
        let back = try JSONDecoder().decode(Line.self, from: JSONEncoder().encode(line)).after(.launched(keys: UUID()))
        #expect(back.liveScreenAfter == nil)
        #expect(back.after(.resumed([created, .init(seq: 2, data: .steps([.text("new")], skipped: 0))], at: [])).liveScreenAfter == 2)
    }
}
