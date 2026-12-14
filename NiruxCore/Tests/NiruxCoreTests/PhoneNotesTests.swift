import Foundation
import NiruxCore
import Testing

struct PhoneNotesTests {
    @Test func onlyNewActivityOnAFollowedTaskIsUnread() throws {
        var notes = PhoneNotes()
        let journal = [
            NiruxCloud.Entry(seq: 1, data: .waitOpened("w")),
            .init(seq: 2, data: .message(from: .user, text: "go", answers: "w")),
            .init(seq: 3, data: .waitClosed("w", by: 2)),
            .init(seq: 4, data: .message(from: .agent, text: "done", answers: nil))
        ]
        #expect(!notes.hasNews("a", in: journal))
        notes.toggle("a", through: 1)
        #expect(!notes.hasNews("a", in: Array(journal.prefix(3))))
        #expect(notes.hasNews("a", in: journal))
        notes.read("a", through: 4)
        notes.read("a", through: 1)
        #expect(!notes.hasNews("a", in: journal))
        notes.toggle("a", through: 0)
        notes.read("a", through: 8)
        #expect(!notes.follows("a"))
    }

    @Test func aDraftStaysWithItsTaskAndQuestionThroughARestart() throws {
        var notes = PhoneNotes()
        notes.edit("Composer", in: "a")
        notes.edit("Reply", in: "a", wait: "first")
        notes.edit("Other task", in: "b", wait: "first")
        notes.toggle("a", through: 3)
        var again = try JSONDecoder().decode(PhoneNotes.self, from: JSONEncoder().encode(notes))
        #expect(again == notes)
        #expect(again.follows("a"))
        #expect(again.text("a", wait: "second").isEmpty)
        #expect(again.draftReplies("a") == ["first"])
        again.edit("", in: "a", wait: "first")
        #expect(again.draftReplies("a").isEmpty)
        #expect(again.text("a") == "Composer")
        #expect(again.text("b", wait: "first") == "Other task")
        again.keep(["b"])
        #expect(!again.hasDraft("a") && !again.follows("a"))
        #expect(again.hasDraft("b"))
    }
}
