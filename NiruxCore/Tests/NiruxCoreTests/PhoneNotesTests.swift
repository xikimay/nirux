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

    private func scope(_ task: String, space: String) throws -> NiruxCloud.LeadScope {
        let access = #"{"source":"mac","id":"lead","deviceId":"dev","generation":"\#(UUID())","target":"\#(UUID())"}"#
        return try JSONDecoder().decode(NiruxCloud.LeadScope.self, from: Data(
            #"{"task":"\#(task)","space":"\#(space)","agent":"codex","access":\#(access)}"#.utf8
        ))
    }

    @Test func aClosedThreadKeepsTheMessagesThatMayNotHaveArrived() throws {
        var notes = PhoneNotes()
        notes.rememberLeads(["lead": try scope("lead", space: "studio"), "open": try scope("open", space: "home")], listed: nil)
        func send(_ text: String, in task: String = "lead", _ states: NiruxCloud.DirectReceipt.State...) throws -> UUID {
            let id = UUID()
            notes.edit(text, in: task)
            notes.stage(.init(id: id, to: .init(target: UUID(), mode: .send), text: text, images: []), in: task)
            _ = notes.beginLeadSend(try #require(notes.letters.last))
            for state in states { notes.received(.init(id, state), in: task) }
            return id
        }
        let queued = try send("Queued", .queued)
        _ = try send("Taken", .queued, .claimed)
        _ = try send("Uncertain", .uncertain)
        notes.cancel(try send("Withdrawn", .queued))
        _ = try send("Arrived", .queued, .claimed, .delivered)
        _ = try send("Read", .active)
        _ = try send("Elsewhere", in: "open", .queued, .claimed)
        #expect(notes.leftovers.isEmpty)

        notes.rememberLeads([:], listed: ["open"])
        var again = try JSONDecoder().decode(PhoneNotes.self, from: JSONEncoder().encode(notes))
        again.holdLeadDrafts(in: "lead")
        #expect(again.leftovers.map(\.text) == ["Queued", "Taken", "Uncertain"])
        #expect(again.leftovers.map(\.delivery) == [.queued, .unconfirmed, .unconfirmed])
        #expect(again.nextLetter("lead") == nil, "A closed thread has nothing left to send or cancel")
        let left = try #require(again.leftovers.first { $0.id == .message(queued) })
        let discarded = again.discard(left)
        #expect(discarded && !again.leftovers.contains(left))
        #expect(again.letters.last?.phase == .recorded(.claimed) && again.letters.last?.task == "open")
    }

    @Test func textWrittenToALeadThatClosedCanOnlyBeDeleted() throws {
        var notes = PhoneNotes()
        notes.rememberLeads(["old": try scope("old", space: "studio"), "open": try scope("open", space: "home")], listed: nil)
        let photo = UUID()
        func send(_ text: String) throws -> PhoneNotes.Letter {
            notes.edit(text, in: "old")
            notes.stage(.init(id: UUID(), to: .init(target: UUID(), mode: .send), text: text, images: []), in: "old")
            return try #require(notes.letters.last)
        }
        let started = try send("Maybe received")
        let left = notes.beginLeadSend(started)
        #expect(left)
        let waiting = try send("Never left")
        notes.edit("Message", in: "old")
        notes.attach([photo], in: "old", wait: "question")
        notes.edit("Still open", in: "open")
        notes.edit("Ordinary", in: "task")
        #expect(notes.leftovers.isEmpty)

        notes.rememberLeads([:], listed: ["open"])
        var again = try JSONDecoder().decode(PhoneNotes.self, from: JSONEncoder().encode(notes))
        #expect(again.leftovers.map(\.text) == ["Message", "", "Never left", "Maybe received"])
        #expect(again.leftovers.map(\.images) == [[], [photo], [], []])
        #expect(again.leftovers.map(\.delivery) == [.unsent, .unsent, .unsent, .unconfirmed])
        #expect(again.leftovers[2...].map(\.id) == [.message(waiting.id), .message(started.id)])
        #expect(Set(again.leftovers.map(\.space)) == ["studio"])

        let stale = again.leftovers[0]
        again.edit("Message, edited", in: "old")
        let deleted = ([stale] + again.leftovers).map { again.discard($0) }
        #expect(deleted == [false, true, true, true, true])
        #expect(again.leftovers.isEmpty && again.imageIDs.isEmpty && again.letters.isEmpty && !again.hasDraft("old"))
        #expect(again.text("open") == "Still open" && again.text("task") == "Ordinary")
    }
}
