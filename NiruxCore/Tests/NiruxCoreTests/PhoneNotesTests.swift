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
            notes.stage(.init(id: id, to: .init(target: UUID(), mode: .send), text: text, images: notes.pictures(task)), in: task)
            _ = notes.beginLeadSend(try #require(notes.letters.last))
            for state in states { notes.received(.init(id, state), in: task) }
            return id
        }
        let photo = UUID()
        func read(_ state: NiruxCloud.DirectReceipt.State, _ text: String, in task: String = "lead", withdrawn: Bool = false) throws {
            if text == "Refused" { notes.attach([state == .refused ? photo : UUID()], in: task) }
            let id = try send(text, in: task, .queued)
            if withdrawn { notes.cancel(id) }
            let message = try #require(notes.letters.last?.message)
            let journal: [NiruxCloud.Entry] = [.init(seq: 1, data: .direct(message)), .init(seq: 2, data: .receipt(.init(message.id, state)))]
            for _ in 0..<2 {
                notes.reconcile(task, journal: journal)
                notes.holdLeadDrafts(in: task)
            }
        }
        let queued = try send("Queued", .queued)
        _ = try send("Taken", .queued, .claimed)
        _ = try send("Uncertain", .uncertain)
        notes.cancel(try send("Withdrawn", .queued))
        _ = try send("Arrived", .queued, .claimed, .delivered)
        _ = try send("Read", .active)
        try read(.refused, "Refused")
        try read(.uncertain, "Doubtful")
        try read(.delivered, "Told")
        try read(.cancelled, "Taken back")
        try read(.refused, "Withdrawn too late", withdrawn: true)
        try read(.refused, "Sent again")
        _ = try send("Sent again", .delivered)
        try read(.delivered, "Refused")
        try read(.refused, "Refused elsewhere", in: "open")
        _ = try send("Elsewhere", in: "open", .queued, .claimed)
        #expect(notes.leftovers.isEmpty)
        #expect(notes.recoveredDrafts.isEmpty, "An open thread offers nothing to send again")
        let saved = try JSONEncoder().encode(notes)
        #expect(!String(decoding: saved, as: UTF8.self).contains("Told"))
        notes = try JSONDecoder().decode(PhoneNotes.self, from: saved)
        #expect(notes.imageIDs == [photo])

        notes.rememberLeads([:], listed: ["open"])
        var again = try JSONDecoder().decode(PhoneNotes.self, from: JSONEncoder().encode(notes))
        again.holdLeadDrafts(in: "lead")
        #expect(again.leftovers.map(\.text) == ["Queued", "Taken", "Uncertain", "Refused", "Doubtful"])
        #expect(again.leftovers.map(\.delivery) == [.queued, .unconfirmed, .unconfirmed, .declined, .unconfirmed])
        #expect(again.nextLetter("lead") == nil, "A closed thread has nothing left to send or cancel")
        let left = try #require(again.leftovers.first { $0.id == .message(queued) })
        let discarded = again.discard(left)
        #expect(discarded && !again.leftovers.contains(left))
        #expect(again.letters.filter { $0.task == "open" }.map(\.phase) == [.recorded(.claimed)])
        let refused = again.discard(try #require(again.leftovers.first { $0.delivery == .declined }))
        #expect(refused && again.imageIDs.isEmpty)
        again.rememberLeads([:], listed: [])
        #expect(again.leftovers.map(\.text) == ["Taken", "Uncertain", "Doubtful", "Elsewhere", "Refused elsewhere"])
    }

    @Test func notesWrittenBeforeRepliesWereMarkedReadBackUnchanged() throws {
        // Written by 8abb17627.
        let old = #"""
        {"attachments":{"old":{"q1":["ABCD0000-0000-4000-8000-000000000021"]}},"drafts":{"old":{"q1":"Friday"},"task":{"":"Plain"}},"leadScopes":{"old":{"access":{"deviceId":"dev","generation":"ABCD0000-0000-4000-8000-000000000001","id":"lead","source":"mac","target":"ABCD0000-0000-4000-8000-000000000011"},"agent":"codex","space":"studio","task":"old"},"open":{"access":{"deviceId":"dev","generation":"ABCD0000-0000-4000-8000-000000000002","id":"lead","source":"mac","target":"ABCD0000-0000-4000-8000-000000000012"},"agent":"codex","space":"studio","task":"open"}},"pending":[{"id":"ABCD0000-0000-4000-8000-000000000022","message":{"id":"ABCD0000-0000-4000-8000-000000000022","images":[],"mode":"send","target":"ABCD0000-0000-4000-8000-000000000023","text":"Lost"},"phase":{"unconfirmed":{}},"task":"old"},{"id":"ABCD0000-0000-4000-8000-000000000025","message":{"id":"ABCD0000-0000-4000-8000-000000000025","images":[],"mode":"send","target":"ABCD0000-0000-4000-8000-000000000023","text":"Queued"},"phase":{"recorded":{"_0":"queued"}},"task":"open"}],"positions":{"task":3},"recovered":[{"address":{"mode":"send","target":"ABCD0000-0000-4000-8000-000000000023"},"id":"ABCD0000-0000-4000-8000-000000000024","images":[],"task":"old","text":"Kept"}],"retiredLeads":["old"],"space":"studio"}
        """#
        func object(_ data: Data) throws -> NSDictionary { try #require(JSONSerialization.jsonObject(with: data) as? NSDictionary) }
        var notes = try JSONDecoder().decode(PhoneNotes.self, from: Data(old.utf8))
        #expect(try object(JSONEncoder().encode(notes)) == object(Data(old.utf8)))
        #expect(notes.leftovers.map(\.text) == ["Friday", "Kept", "Lost"])
        #expect(notes.leftovers.map(\.delivery) == [.unsent, .unsent, .unconfirmed])
        #expect(notes.text("task") == "Plain" && notes.letters.last?.phase == .recorded(.queued))

        notes.setSentReply("Friday", to: "q1", in: "old")
        notes.setSentReply("Plain", to: "q1", in: "task")
        var again = try JSONDecoder().decode(PhoneNotes.self, from: JSONEncoder().encode(notes))
        #expect(again.leftovers.map(\.delivery) == [.unconfirmed, .unsent, .unconfirmed])
        #expect(again.sentReply(to: "q1", in: "task") == nil, "Only a Lead thread closes before its journal answers")
        let reply = try #require(again.leftovers.first)
        let discarded = again.discard(reply)
        #expect(discarded && again.sentReply(to: "q1", in: "old") == nil)
    }

    @Test func aReplySentWithoutAReceiptIsSettledByItsTextAndItsJournal() throws {
        let (sent, added) = (UUID(), UUID())
        func answered(_ texts: String..., closedBy seq: Int?) -> [NiruxCloud.Entry] {
            [.init(seq: 1, data: .waitOpened("q1"))]
                + texts.enumerated().map { .init(seq: $0 + 2, data: .message(from: .user, text: $1, answers: "q1", images: [sent])) }
                + (seq.map { [.init(seq: 9, data: .waitClosed("q1", by: $0))] } ?? [])
        }
        let cases: [(draft: String, journal: [NiruxCloud.Entry], left: PhoneNotes.Leftover.Delivery?)] = [
            ("Friday", [], .unconfirmed),
            ("Friday\n", [], .unconfirmed),
            ("Monday", [], .unsent),
            ("Friday", answered("Friday", closedBy: nil), .unconfirmed),
            ("Friday", answered("Friday", closedBy: 7), .unconfirmed),
            ("Friday", answered("Friday", "Monday", closedBy: nil), .unconfirmed),
            ("Friday", answered("Friday", closedBy: 2), nil),
            ("Monday", answered("Friday", closedBy: 2), .unsent),
            ("Friday", answered("Monday", closedBy: nil), .unsent)
        ]
        for (draft, journal, left) in cases {
            var notes = PhoneNotes()
            notes.rememberLeads(["lead": try scope("lead", space: "studio")], listed: nil)
            notes.setSentReply("Friday", to: "q1", in: "lead")
            notes.edit(draft, in: "lead", wait: "q1")
            notes.reconcile("lead", journal: journal)
            notes.rememberLeads([:], listed: [])
            #expect(notes.leftovers.map(\.delivery) == [left].compactMap(\.self), "\(draft), \(journal)")
        }

        var notes = PhoneNotes()
        notes.rememberLeads(["lead": try scope("lead", space: "studio")], listed: nil)
        notes.setSentReply("Friday", to: "q1", in: "lead")
        notes.edit("Friday", in: "lead", wait: "q1")
        notes.attach([sent, added], in: "lead", wait: "q1")
        notes.reconcile("lead", journal: answered("Friday", closedBy: 2))
        #expect(notes.text("lead", wait: "q1").isEmpty && notes.pictures("lead", wait: "q1") == [added])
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
