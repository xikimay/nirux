import Foundation
import Testing
import os
@testable import NiruxCore

struct DirectMessageTests {
    private let target = NiruxCloud.DirectTarget(target: UUID(), mode: .send)
    private let task = "task_0123456789"

    @Test func retryAndReceiptsNeverMatchByTextOrAnswerAWait() throws {
        var notes = PhoneNotes()
        notes.edit("answer", in: task, wait: "asked")
        let first = NiruxCloud.DirectMessage(id: UUID(), to: target, text: "same", images: [])
        let second = NiruxCloud.DirectMessage(id: UUID(), to: target, text: "same", images: [])
        for message in [first, second] {
            notes.edit(message.text, in: task)
            let firstTap = notes.stage(message, in: task)
            let secondTap = notes.stage(message, in: task)
            #expect(firstTap && !secondTap)
        }
        let saved = try JSONEncoder().encode(notes)
        notes = try JSONDecoder().decode(PhoneNotes.self, from: saved)
        #expect(notes.nextLetter(task)?.id == first.id)
        notes.cancel(first.id)
        notes.received(.init(first.id, .queued), in: task)
        #expect(notes.nextLetter(task)?.phase == .cancelling)
        notes.received(.init(first.id, .claimed), in: task)
        #expect(notes.nextLetter(task)?.id == second.id)
        notes.received(.init(first.id, .uncertain), in: task)
        notes.retry(first.id)
        #expect(notes.letters.first?.phase == .recorded(.uncertain))
        let journal: [NiruxCloud.Entry] = [
            .init(seq: 1, data: .waitOpened("asked")),
            .init(seq: 2, data: .permissionRequested(wait: "permission", tool: "push", summary: "")),
            .init(seq: 3, data: .direct(first)),
            .init(seq: 4, data: .receipt(.init(first.id, .uncertain)))
        ]
        notes.reconcile(task, journal: journal)
        #expect(notes.letters.map(\.id) == [second.id])
        #expect(notes.journaled == nil, "Only a Lead's journal goes away")
        #expect(notes.text(task, wait: "asked") == "answer")
        #expect(NiruxCloud.Digest(journal).waits.map(\.answered) == [false, false])
        #expect(NiruxCloud.Moment.timeline(journal).map(\.id) == [2, 3])
    }

    @Test func cancellationWithoutAJournalKeepsOnlyTheKeyAndSharedPictures() throws {
        var notes = PhoneNotes()
        let photos = [UUID(), UUID()]
        let message = NiruxCloud.DirectMessage(id: UUID(), to: target, text: "private contents", images: photos)
        notes.edit(message.text, in: task)
        notes.attach(photos, in: task)
        notes.attach([photos[0]], in: "other")
        let staged = notes.stage(message, in: task)
        #expect(staged)
        notes.cancel(message.id)
        notes.received(.init(message.id, .cancelled), in: "other")
        notes.received(.init(message.id, .queued), in: task)
        #expect(notes.nextLetter(task)?.message == message)
        notes.received(.init(message.id, .cancelled), in: task)
        notes.reconcile(task, journal: [])
        let saved = try JSONEncoder().encode(notes)
        #expect(!String(decoding: saved, as: UTF8.self).contains(message.text))
        notes = try JSONDecoder().decode(PhoneNotes.self, from: saved)
        #expect(notes.letters.first?.phase == .recorded(.cancelled))
        #expect(notes.letters.first?.message == nil)
        #expect(notes.imageIDs == [photos[0]])
        notes.retry(message.id)
        notes.received(.init(message.id, .queued), in: task)
        #expect(notes.nextLetter(task) == nil)
        notes.edit(message.text, in: task)
        notes.attach(photos, in: task)
        let replayed = notes.stage(message, in: task)
        #expect(!replayed)
        notes.reconcile(task, journal: [
            .init(seq: 1, data: .direct(message)),
            .init(seq: 2, data: .receipt(.init(message.id, .cancelled)))
        ])
        #expect(notes.letters.isEmpty)
    }

    @Test func modesAndAttachmentsStayWithTheirDraft() throws {
        let photo = UUID()
        let resume = NiruxCloud.DirectTarget(target: target.target, mode: .resume)
        let message = NiruxCloud.DirectMessage(id: UUID(), to: resume, text: "", images: [photo])
        #expect(!message.matches(target))
        let other = NiruxCloud.DirectTarget(target: UUID(), mode: .resume)
        #expect(message.target != other.target)
        #expect(message.matches(other) == false)
        #expect(message.matches(resume))
        var notes = try JSONDecoder().decode(PhoneNotes.self, from: Data(#"{"drafts":{},"positions":{}}"#.utf8))
        notes.attach([photo], in: task, wait: "asked")
        let missing = notes.stage(message, in: task)
        #expect(!missing)
        notes.attach([photo], in: task)
        let ready = notes.stage(message, in: task)
        #expect(ready)
        #expect(notes.pictures(task).isEmpty)
        #expect(notes.pictures(task, wait: "asked") == [photo])
        #expect(notes.nextLetter(task)?.message?.images == [photo])
        #expect(notes.nextLetter("other") == nil)
    }

    @Test func recoveredDraftCannotReuseTheRefusedKeyOrChangeDestination() throws {
        var notes = PhoneNotes()
        let photo = UUID()
        let original = NiruxCloud.DirectMessage(id: UUID(), to: target, text: "OK", images: [photo])
        notes.edit(original.text, in: task)
        notes.attach(original.images, in: task)
        let staged = notes.stage(original, in: task)
        try #require(staged)
        let local = try #require(notes.letters.first)
        let rejected = NiruxCloud.DirectReceipt(original.id, .refused)
        notes.received(rejected, in: task)
        let refused = try #require(notes.letters.first)
        let stale = notes.resolve(local, action: .delete)
        let saved = notes.resolve(refused, action: .recover)
        #expect(!stale && saved)
        notes = try JSONDecoder().decode(PhoneNotes.self, from: JSONEncoder().encode(notes))
        notes.received(rejected, in: task)
        notes.reconcile(task, journal: [.init(seq: 1, data: .direct(original)), .init(seq: 2, data: .receipt(rejected))])
        let draft = try #require(notes.recoveredDrafts.first)
        #expect(notes.hasDraft(task))
        #expect(notes.letters.first?.message == nil)
        #expect(notes.nextLetter(task) == nil)
        let oldKey = notes.stage(original, in: task, from: draft)
        #expect(!oldKey)
        for address in [NiruxCloud.DirectTarget(target: UUID(), mode: .send), .init(target: target.target, mode: .resume)] {
            let other = NiruxCloud.DirectMessage(id: UUID(), to: address, text: original.text, images: [photo])
            let redirected = notes.stage(other, in: task, from: draft)
            #expect(!redirected)
        }
        let fresh = NiruxCloud.DirectMessage(id: UUID(), to: target, text: original.text, images: [photo])
        let wrongTask = notes.stage(fresh, in: "other", from: draft)
        let sent = notes.stage(fresh, in: task, from: draft)
        #expect(!wrongTask && sent)
        #expect(notes.recoveredDrafts.isEmpty)
        #expect(notes.nextLetter(task)?.message == fresh)
    }

    @Test func directTransportRejectsWrongRecipientAndReplayedGrants() async throws {
        let id = UUID()
        let message = NiruxCloud.DirectMessage(id: id, to: target, text: "continue", images: [])
        let line = UUID()
        let client = NiruxCloudClient(server: URL(string: "https://example.invalid")!, token: .init(clientID: "", clientSecret: "")) { request in
            let body = try #require(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
            let url = try #require(request.url)
            let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            #expect(body["line"] as? String == line.uuidString)
            if body["type"] as? String == "poll" {
                #expect(body["holding"] == nil)
                if body["capability"] is NSNull { return (Data("{}".utf8), response) }
                return (try JSONEncoder().encode(["head": message]), response)
            }
            return (Data(#"{"receipt":{"id":"\#(id)","state":"claimed"}}"#.utf8), response)
        }
        #expect(try await client.directMail(task, line: line, offering: nil) == .init(head: nil, stop: nil, holdEnded: false))
        #expect(try await client.directMail(task, line: line, offering: target).head == message)
        await #expect(throws: NiruxCloudClient.Failure.self) {
            _ = try await client.directMail(task, line: line, offering: .init(target: UUID(), mode: .send))
        }
        #expect(try await !client.takeDirect(message, in: task, line: line))
    }

    @Test func anyReceiptForTheHeldMessageEndsTheHold() async throws {
        let held = UUID()
        func poll(_ answer: String) async throws -> Bool {
            let client = NiruxCloudClient(server: URL(string: "https://example.invalid")!, token: .init(clientID: "", clientSecret: "")) { request in
                let body = try #require(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
                #expect(body["holding"] as? String == held.uuidString)
                let url = try #require(request.url)
                return (Data(answer.utf8), try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
            }
            return try await client.directMail(task, line: UUID(), offering: target, holding: held).holdEnded
        }
        #expect(try await !poll("{}"))
        #expect(try await !poll(#"{"receipt":{"id":"\#(UUID())","state":"uncertain"}}"#))
        #expect(try await poll(#"{"receipt":{"id":"\#(held)","state":"uncertain"}}"#))
        #expect(try await poll(#"{"retired":true}"#))
        #expect(try await poll(#"{"receipt":{"id":"\#(held)","state":"claimed"}}"#))
        #expect(try await poll(#"{"receipt":{"id":"\#(held)","state":"newer"}}"#))
    }

    @Test func theMacTakesAStopOnlyForTheTurnItOffers() async throws {
        let (stop, turn, line) = (UUID(), UUID(), UUID())
        let target = NiruxCloud.DirectTarget(target: UUID(), mode: .send)
        var granted = true
        func mac() -> NiruxCloudClient {
            let granted = granted
            return NiruxCloudClient(server: URL(string: "https://example.invalid")!, token: .init(clientID: "", clientSecret: "")) { request in
                let body = try #require(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
                let answer = switch body["type"] as? String {
                case "poll": #"{"interrupt":{"id":"\#(stop)","turn":"\#(turn)"}}"#
                case "take-interrupt" where granted: #"{"granted":true,"receipt":{"id":"\#(stop)","state":"claimed","reason":"question"}}"#
                case "take-interrupt": #"{"receipt":{"id":"\#(stop)","state":"expired"}}"#
                default: #"{"receipt":{"id":"\#(stop)","state":"\#(body["state"] ?? "")","reason":"\#(body["reason"] ?? "")"}}"#
                }
                #expect(body["type"] as? String != "poll" || body["turn"] as? String == turn.uuidString)
                let url = try #require(request.url)
                return (Data(answer.utf8), try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
            }
        }
        let mail = try await mac().directMail("task_0123456789", line: line, offering: target, turn: turn)
        let asked = try #require(mail.stop)
        #expect(asked.id == stop && mail.head == nil)
        #expect(try await mac().takeInterrupt(asked, in: "task_0123456789", line: line))
        try await mac().finishInterrupt(.init(stop, .interrupted, .resumed), in: "task_0123456789", line: line)
        granted = false
        #expect(try await !mac().takeInterrupt(asked, in: "task_0123456789", line: line))
        let features = #"{"version":7,"directInterruptV1":true}"#
        #expect(try JSONDecoder().decode(NiruxCloudClient.Capabilities.self, from: Data(features.utf8)).directInterruptV1 == true)
    }

    @Test func aReasonChangesNoReceiptOfTheMac() async throws {
        let said = OSAllocatedUnfairLock<[String?]>(initialState: [])
        let message = NiruxCloud.DirectMessage(id: UUID(), to: target, text: "continue", images: [])
        let client = NiruxCloudClient(server: URL(string: "https://example.invalid")!, token: .init(clientID: "", clientSecret: "")) { request in
            let body = try #require(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
            let state = body["type"] as? String == "take" ? "claimed" : "refused"
            let reason = body["reason"] as? String
            if body["type"] as? String == "finish" { said.withLock { $0.append(reason) } }
            let url = try #require(request.url)
            let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            return (Data(#"{"granted":true,"receipt":{"id":"\#(message.id)","state":"\#(state)","reason":"question"}}"#.utf8), response)
        }
        #expect(try await client.takeDirect(message, in: task, line: UUID()))
        try await client.finishDirect(.init(message.id, .refused), in: task, line: UUID())
        try await client.finishDirect(.init(message.id, .refused, .agentGone), in: task, line: UUID())
        #expect(said.withLock { $0 } == [nil, "agent-gone"])
        await #expect(throws: NiruxCloudClient.Failure.self) {
            try await client.finishDirect(.init(message.id, .delivered), in: task, line: UUID())
        }
    }

    @Test func aStopNamesTheTurnTheTaskShowsAndReadsNewerAnswers() async throws {
        let id = UUID()
        let turn = NiruxCloud.DirectTurn(turn: UUID(), seenAt: "2026-12-01T10:00:00.000Z")
        func row(_ offer: String) throws -> NiruxCloud.TaskSummary {
            let json = #"{"id":"task_0123456789","title":"T","owner":"mac","wanted":"mac","directInterruptV1":\#(offer)}"#
            return try JSONDecoder().decode(NiruxCloud.TaskSummary.self, from: Data(json.utf8))
        }
        #expect(try row(#"{"turn":"\#(turn.turn)","seenAt":"\#(turn.seenAt)"}"#).directInterruptV1 == turn)
        #expect(try row(#"{"turn":7}"#).directInterruptV1 == nil)

        func ask(_ answer: String) async throws -> NiruxCloud.DirectInterrupt {
            let client = NiruxCloudClient(server: URL(string: "https://example.invalid")!, token: .init(clientID: "", clientSecret: "")) { request in
                let body = try JSONDecoder().decode([String: String].self, from: request.httpBody ?? Data())
                #expect(body == ["type": "interrupt", "id": id.uuidString, "turn": turn.turn.uuidString, "seenAt": turn.seenAt])
                #expect(request.url?.path == "/tasks/task_0123456789/direct")
                let url = try #require(request.url)
                return (Data(answer.utf8), try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
            }
            return try await client.interrupt(turn, id: id, in: task)
        }
        #expect(try await ask(#"{"id":"\#(id)","state":"refused","reason":"turn-over"}"#) == .init(id, .refused, .turnOver))
        #expect(try await ask(#"{"id":"\#(id)","state":"newer","reason":"newer"}"#) == .init(id, .uncertain))
        await #expect(throws: NiruxCloudClient.Failure.self) { _ = try await ask(#"{"id":"\#(UUID())","state":"queued"}"#) }
    }

    @Test func aStopAndReasonsStayReadableInTheJournalOfALead() throws {
        let id = UUID()
        func entry(_ seq: Int, _ type: String, _ data: String) throws -> NiruxCloud.Entry {
            try JSONDecoder().decode(NiruxCloud.Entry.self, from: Data(#"{"seq":\#(seq),"type":"\#(type)","data":\#(data)}"#.utf8))
        }
        let stopped = try entry(5, "direct.interrupt", #"{"id":"\#(id)","state":"interrupted","reason":"resumed"}"#)
        let waiting = try entry(6, "direct.receipt", #"{"id":"\#(id)","state":"queued","reason":"unread-message"}"#)
        let newer = try entry(7, "direct.receipt", #"{"id":"\#(id)","state":"queued","reason":"newer"}"#)
        #expect([stopped, waiting, newer].map(\.data) == [
            .interrupt(.init(id, .interrupted, .resumed)), .receipt(.init(id, .queued, .unreadMessage)), .receipt(.init(id, .queued))
        ])
        let access = #"{"source":"\#(String(repeating: "a", count: 64))","id":"lead-a","deviceId":"dev_0123456789","generation":"\#(UUID())","target":"\#(UUID())"}"#
        let json = #"{"id":"task_0123456789","title":"Lead","owner":"mac","wanted":"mac","status":"working","agent":"claude","space":{"id":"s","name":"S","order":0},"role":{"kind":"lead"},"leadConversationV1":\#(access)}"#
        let row = try JSONDecoder().decode(NiruxCloud.TaskSummary.self, from: Data(json.utf8))
        let scope = try #require(NiruxCloud.LeadScope(row, device: "dev_0123456789"))
        try scope.validate([stopped, waiting, newer], after: 4)
    }
}
