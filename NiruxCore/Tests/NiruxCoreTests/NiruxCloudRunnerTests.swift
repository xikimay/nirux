import Foundation
import NiruxCore
import Testing

struct NiruxCloudRunnerTests {
    typealias Runner = NiruxCloud.Runner
    typealias Data = NiruxCloud.EntryData
    typealias Entry = NiruxCloud.Entry

    private static let bash = Runner.Permission(tool: "Bash", summary: "ls")
    private static let nirux = NiruxCloud.Space(id: "sp1", name: "Nirux", order: 2)

    private static func numbered(_ written: [Data]) -> [Entry] {
        written.enumerated().map { Entry(seq: $0.offset + 1, data: $0.element) }
    }

    private static func reading(_ entries: [Entry], _ runner: Runner) -> Runner {
        entries.reduce(runner) { $0.after(.journal($1)).runner }
    }

    /// A journal as nirux-cloud's API (protocol 2) writes it, with an entry
    /// this Nirux doesn't read.
    @Test func theJournalReadsAsTheServerWritesIt() throws {
        let written = Foundation.Data("""
        [{"taskId":"task_0000000007","seq":1,"at":"2026-12-08T10:00:00.000Z","type":"task.created","data":{"owner":"mac","task":{}}},
        {"taskId":"task_0000000007","seq":2,"at":"2026-12-08T10:00:01.000Z","type":"wait.opened","data":{"wait":"w1"}},
        {"taskId":"task_0000000007","seq":3,"at":"2026-12-08T10:00:02.000Z","type":"message","data":{"from":"user","text":"yes","answers":"w1"}},
        {"taskId":"task_0000000007","seq":4,"at":"2026-12-08T10:00:03.000Z","type":"wait.closed","data":{"wait":"w1","by":3}},
        {"taskId":"task_0000000007","seq":5,"at":"2026-12-08T10:00:04.000Z","type":"permission.requested","data":{"requestId":"r1","tool":"Bash","summary":"ls"}},
        {"taskId":"task_0000000007","seq":6,"at":"2026-12-08T10:00:05.000Z","type":"permission.answered","data":{"requestId":"r1","allow":false}},
        {"taskId":"task_0000000007","seq":7,"at":"2026-12-08T10:00:06.000Z","type":"wait.closed","data":{"wait":"r1"}},
        {"taskId":"task_0000000007","seq":8,"at":"2026-12-08T10:00:07.000Z","type":"task.status","data":{"status":"working"}},
        {"taskId":"task_0000000007","seq":9,"at":"2026-12-08T10:00:08.000Z","type":"agent.session","data":{"id":"s1"}},
        {"taskId":"task_0000000007","seq":10,"at":"2026-12-08T10:00:09.000Z","type":"message","data":{"from":"agent","text":"Done."}},
        {"taskId":"task_0000000007","seq":11,"at":"2026-12-08T10:00:10.000Z","type":"task.space","data":{"space":{"id":"sp1","name":"Nirux","order":2}}}]
        """.utf8)
        let journal = try JSONDecoder().decode([Entry].self, from: written)
        let read: [Data] = [
            .unread("task.created"), .waitOpened("w1"), .message(from: .user, text: "yes", answers: "w1"), .waitClosed("w1", by: 3),
            .permissionRequested(wait: "r1", tool: "Bash", summary: "ls"), .permissionAnswered(wait: "r1", allow: false),
            .waitClosed("r1", by: nil), .status("working"), .session("s1"), .message(from: .agent, text: "Done.", answers: nil),
            .space(.init(id: "sp1", name: "Nirux", order: 2)),
        ]
        #expect(journal == Self.numbered(read))
        #expect(NiruxCloud.openWaits(Array(journal.prefix(5))) == ["r1"], "w1 closed, r1 asked")

        let served = try #require(try JSONSerialization.jsonObject(with: written) as? [NSDictionary])
        for (data, entry) in zip(read, served).dropFirst() {
            let sent = try JSONSerialization.jsonObject(with: JSONEncoder().encode(data)) as? NSDictionary
            let type = try #require(entry["type"]), fields = try #require(entry["data"])
            #expect(sent == ["type": type, "data": fields], "the Mac writes an entry as the server does: no other field, none set to null")
        }
        #expect(throws: EncodingError.self) { try JSONEncoder().encode(Data.unread("task.created")) }
    }

    @Test func aDirectMessageWaitsUntilTheMacSaysWhatBecameOfIt() {
        let message = NiruxCloud.DirectMessage(id: UUID(), to: .init(target: UUID(), mode: .send), text: "Go on", images: [])
        let waiting: [NiruxCloud.DirectReceipt.State] = [.queued, .claimed]
        #expect(!NiruxCloud.holdsDirectMessage([]))
        #expect(NiruxCloud.holdsDirectMessage(Self.numbered([.direct(message)])))
        for state in waiting + [.delivered, .active, .cancelled, .refused, .uncertain] {
            #expect(NiruxCloud.holdsDirectMessage(Self.numbered([.direct(message), .receipt(.init(message.id, state))])) == waiting.contains(state))
        }
    }

    @Test func anAnswerReachesTheAgentOnlyAtTheWaitItNames() {
        var (runner, written) = Runner().after(.waits(at: [.init(name: "w1")]))
        #expect(written == [.waitOpened("w1")])
        runner = Self.reading(Self.numbered([
            .waitOpened("w1"), .message(from: .user, text: "old", answers: "w0"),
            .message(from: .user, text: "anytime", answers: nil), .permissionAnswered(wait: "w1", allow: true),
            .message(from: .agent, text: "Shall I?", answers: "w1"),
            .message(from: .user, text: "yes", answers: "w1"), .message(from: .user, text: "no", answers: "w1"),
        ]), runner)
        #expect(runner.toGive == [.init(seq: 6, stop: "w1", reply: .text("yes"))], "the oldest answer in the user's words to the wait the agent is at")
        for seq in [6, 9] {
            let misread = runner.after(.journal(.init(seq: seq, data: .message(from: .user, text: "again", answers: "w1")))).runner
            #expect(misread == runner, "only the journal's next entry is read")
        }

        (runner, written) = runner.after(.gives(seq: 6))
        #expect(written == [.waitClosed("w1", by: 6)])
        #expect(runner.toGive.isEmpty && runner.waits.isEmpty, "the second answer lost the wait")
        #expect(runner.after(.gives(seq: 7)).write.isEmpty)
        #expect(runner.after(.waits(at: [.init(name: "w1")])).write.isEmpty, "a wait closes once, for good")
    }

    @Test func aWaitTheAgentLeavesClosesUnanswered() {
        let turn = Runner.Stop(name: "w1"), ask = Runner.Stop(name: "r1", permission: Self.bash)
        var (runner, written) = Runner().after(.waits(at: [turn, ask, turn]))
        #expect(written == [.waitOpened("w1"), .permissionRequested(wait: "r1", tool: "Bash", summary: "ls")], "one wait to a stop")
        #expect(runner.after(.waits(at: [ask, turn])).write.isEmpty, "the agent is where it was")
        runner = Self.reading(Self.numbered([
            .message(from: .user, text: "yes", answers: "r1"), .permissionAnswered(wait: "r1", allow: false),
            .message(from: .user, text: "go on", answers: "w1"),
        ]), runner)
        #expect(runner.toGive == [.init(seq: 2, stop: "r1", reply: .permission(allow: false)), .init(seq: 3, stop: "w1", reply: .text("go on"))],
                "an answer to each wait, oldest first; words are never given at a permission")

        (runner, written) = runner.after(.waits(at: [turn]))
        #expect(written == [.waitClosed("r1", by: nil)], "answered at the Mac, or out of Nirux's reach: no screen's answer is the one the agent got")
        #expect(runner.toGive.map(\.seq) == [3] && runner.after(.gives(seq: 2)).write.isEmpty)
        #expect(runner.after(.waits(at: [])).write == [.waitClosed("w1", by: nil)])
    }

    @Test func aRestartFindsTheAgentAtItsWaitWithTheAnswerSentMeanwhile() {
        let journal = Self.numbered([
            .waitOpened("w0"), .waitClosed("w0", by: nil), .waitOpened("w1"), .session("s1"), .space(Self.nirux),
            .permissionRequested(wait: "r1", tool: "Bash", summary: "ls"), .status("needs-you"),
            .message(from: .user, text: "sure", answers: "r1"), .message(from: .user, text: "yes", answers: "w1"),
            .permissionAnswered(wait: "r1", allow: true),
        ])
        let (resumed, kept) = Runner.resuming(journal, at: [.init(name: "w1"), .init(name: "r1", permission: Self.bash)])
        #expect(kept.isEmpty && resumed.seen == 10 && resumed.waits == ["w1", "r1"])
        #expect(resumed.toGive == [.init(seq: 9, stop: "w1", reply: .text("yes")), .init(seq: 10, stop: "r1", reply: .permission(allow: true))],
                "the permission still takes no words")
        #expect(resumed.after(.session("s1")).write.isEmpty && resumed.after(.status(.needsYou)).write.isEmpty, "what the journal already says")
        #expect(resumed.after(.status(.idle)).write == [.status("idle")])
        #expect(resumed.after(.session("s2")).write == [.session("s2")])
        #expect(resumed.after(.space(Self.nirux)).write.isEmpty)
        let renamed = NiruxCloud.Space(id: "sp1", name: "Nirux public", order: 0)
        #expect(resumed.after(.space(renamed)).write == [.space(renamed)], "a rename or a move says it again")
        #expect(resumed.after(.said("Done.")).write == [.message(from: .agent, text: "Done.", answers: nil)])

        let (found, written) = Runner.resuming(journal, at: [.init(name: "w1"), .init(name: "w0")])
        #expect(written == [.waitClosed("r1", by: nil)], "the permission is out of reach; w0 had closed, for good")
        #expect(found.after(.gives(seq: 10)).write.isEmpty)
        #expect(found.after(.gives(seq: 9)).write == [.waitClosed("w1", by: 9)])
        let missed = found.after(.misses(seq: 9))
        #expect(missed.write == [.waitClosed("w1", by: nil)] && missed.runner.given == 8)
        let still = missed.runner.after(.waits(at: [.init(name: "w1")]))
        #expect(still.write.isEmpty && still.runner.given == 8, "unsent while the agent is at w1")
    }

    @Test func wordsKeptButNeverTypedAreGivenAfterARestart() {
        let journal = Self.numbered([
            .waitOpened("w1"), .message(from: .user, text: "no", answers: "w1"), .message(from: .user, text: "yes", answers: "w1"),
            .waitClosed("w1", by: 3), .permissionRequested(wait: "r1", tool: "Bash", summary: "ls"),
        ])
        let (still, written) = Runner.resuming(journal, at: [.init(name: "w1"), .init(name: "w2")])
        #expect(written == [.waitClosed("r1", by: nil), .waitOpened("w2")])
        #expect(still.toGive == [.init(seq: 3, stop: "w1", reply: .text("yes"))], "the words w1 closed with, where the agent still is")
        let given = still.after(.gives(seq: 3))
        #expect(given.write.isEmpty && given.runner.toGive.isEmpty, "given once")
        #expect(still.given == 1 && given.runner.given == 1, "maybe unsent while the agent is at w1")
        #expect(given.runner.after(.waits(at: [.init(name: "w2")])).runner.given == 5)
        #expect(still.after(.skips(seq: 3)).runner == still, "words given once are typed again, never skipped")
        #expect(given.runner.after(.waits(at: [.init(name: "w1"), .init(name: "w2")])).write.isEmpty)
        #expect(Runner.resuming(journal, at: []).runner.toGive.isEmpty, "the agent left: it got the answer")
        #expect(still.after(.waits(at: [.init(name: "w2")])).runner.toGive.isEmpty, "nor once it leaves")

        let read = Self.reading(Array(Self.numbered(journal.map(\.data) + written + [
            .message(from: .user, text: "\u{7}", answers: "w2"), .message(from: .user, text: "go on", answers: "w2"),
        ]).dropFirst(5)), given.runner)
        #expect(read.toGive.map(\.seq) == [8])
        let skipped = read.after(.skips(seq: 8)).runner
        #expect(skipped.toGive.map(\.seq) == [9], "an answer Nirux can't type leaves the next its turn")
        let atW2 = skipped.after(.waits(at: [.init(name: "w2")])).runner
        #expect(atW2.given == 7, "before the words the agent never got")
        #expect(atW2.after(.gives(seq: 9)).runner.given == 7)
        #expect(atW2.after(.waits(at: [])).runner.given == 9)
    }

    /// The server's journal, the entries Nirux still has to write, the
    /// runner, and what the agent itself knows.
    private struct World {
        var journal: [Entry] = []
        var unwritten: [Data] = []
        var runner = Runner()
        /// Where the agent waits, and whether it asks a permission there.
        var stops: [(name: String, permission: Bool)] = []
        var left: [String] = []
        /// The answer the agent got at a stop.
        var got: [String: Int] = [:]
        /// Answers Nirux can't type.
        var untypable: Set<Int> = []
        var met = 0

        var asked: [Runner.Stop] {
            stops.map { .init(name: $0.name, permission: $0.permission ? NiruxCloudRunnerTests.bash : nil) }
        }

        mutating func tell(_ event: Runner.Event) {
            let (next, written) = runner.after(event)
            runner = next
            unwritten += written
        }

        mutating func write() {
            guard !unwritten.isEmpty else { return }
            journal.append(.init(seq: journal.count + 1, data: unwritten.removeFirst()))
        }

        mutating func stop(permission: Bool) {
            guard stops.count < 3 else { return }
            met += 1
            stops.append(("s\(met)", permission))
            tell(.waits(at: asked))
        }

        /// A key at the Mac, a hook that gave up, the agent's end.
        mutating func leave(_ pick: Int) {
            guard !stops.isEmpty else { return }
            left.append(stops.remove(at: pick % stops.count).name)
            tell(.waits(at: asked))
        }

        /// Nirux takes the agent to be back at a stop it left.
        mutating func flap(_ pick: Int) {
            guard !left.isEmpty else { return }
            tell(.waits(at: asked + [.init(name: left[pick % left.count])]))
            tell(.waits(at: asked))
        }

        /// The server takes an answer, of either kind, only while its wait is open.
        mutating func answerFromAScreen(_ pick: Int) {
            let open = NiruxCloud.openWaits(journal)
            guard !open.isEmpty else { return }
            let wait = open[pick % open.count]
            journal.append(.init(seq: journal.count + 1, data: pick % 3 == 0
                ? .permissionAnswered(wait: wait, allow: pick % 2 == 0)
                : .message(from: .user, text: "answer \(journal.count)", answers: wait)))
            if pick % 3 != 0, pick % 5 == 1 { untypable.insert(journal.count) }
        }

        mutating func read() {
            guard runner.seen < journal.count else { return }
            tell(.journal(journal[runner.seen]))
        }

        /// An entry again, or one too far.
        mutating func misread(_ pick: Int) {
            guard !journal.isEmpty else { return }
            tell(.journal(journal[pick % journal.count]))
        }

        static func sent(_ entry: Entry) -> (wait: String, reply: Runner.Reply)? {
            switch entry.data {
            case .message(.user, let text, let wait?, let images): (wait, .text(text, images: images))
            case .permissionAnswered(let wait, let allow): (wait, .permission(allow: allow))
            default: nil
            }
        }

        static func asksPermission(_ reply: Runner.Reply) -> Bool {
            if case .permission = reply { true } else { false }
        }

        /// Words may be lost in a quit between keeping their wait's close
        /// and typing them.
        mutating func give(_ pick: Int, quitting: Bool) {
            let offered = runner.toGive
            guard !offered.isEmpty else { return }
            let answer = offered[pick % offered.count]
            let words = if case .text = answer.reply { true } else { false }
            guard !words || !untypable.contains(answer.seq) else { return tell(.skips(seq: answer.seq)) }
            let sent = Self.sent(journal[answer.seq - 1])
            #expect(sent?.wait == answer.stop && sent?.reply == answer.reply, "an answer reaches the agent only at the wait it names")
            #expect(stops.first { $0.name == answer.stop }?.permission == Self.asksPermission(answer.reply), "as what the agent takes there")
            #expect(got[answer.stop] == nil, "one answer to a wait")
            tell(.gives(seq: answer.seq))
            if quitting, words { return restart(quit: true) }
            typed(answer)
        }

        mutating func typed(_ answer: Runner.Answer) {
            got[answer.stop] = answer.seq
            tell(.waits(at: asked))
            stops.removeAll { $0.name == answer.stop }
            tell(.waits(at: asked))
        }

        /// Nirux writes what it had kept and reads the journal whole again:
        /// with the agent still in its hands, or after it quit, the
        /// permissions then out of its reach.
        mutating func restart(quit: Bool) {
            while !unwritten.isEmpty { write() }
            if quit {
                left += stops.filter { $0.permission }.map { $0.name }
                stops.removeAll { $0.permission }
            }
            (runner, unwritten) = Runner.resuming(journal, at: asked)
            for _ in 0..<runner.toGive.count { give(0, quitting: false) }
        }

        func check() {
            #expect(runner.seen == journal.count)
            #expect(runner.waits == stops.map { $0.name })
            let opened: [String] = journal.compactMap {
                switch $0.data {
                case .waitOpened(let wait), .permissionRequested(let wait, _, _): wait
                default: nil
                }
            }
            let closes: [(String, Int?)] = journal.compactMap { if case .waitClosed(let wait, let by) = $0.data { (wait, by) } else { nil } }
            #expect(opened == (0..<met).map { "s\($0 + 1)" }, "each stop opens one wait")
            #expect(Set(closes.map { $0.0 }).count == closes.count, "which closes once")
            let closedBy = Dictionary(closes, uniquingKeysWith: { first, _ in first })
            for name in opened {
                if let stop = stops.first(where: { $0.name == name }) {
                    #expect(closedBy[name] == nil, "open while the agent waits there")
                    let pending = journal.filter { !untypable.contains($0.seq) }.compactMap(Self.sent)
                        .filter { $0.wait == name && Self.asksPermission($0.reply) == stop.permission }
                    #expect(pending.isEmpty, "an answer the agent can take doesn't wait")
                } else {
                    #expect(closedBy[name] == .some(got[name]), "closed by what the agent got")
                }
            }
        }
    }

    // nirux-cloud's specs/Answers.tla, each wait on its own: RightWait and
    // Consumed as each answer is given; Truthful and EveryCommandSettles
    // once everything is written, read and given.
    @Test func onAnyRunTheJournalSaysWhatTheAgentGot() {
        var random = SeededRandom(state: 2026_12_08)
        for _ in 0..<400 {
            var world = World()
            for _ in 0..<80 {
                let pick = Int.random(in: 0..<60, using: &random)
                switch Int.random(in: 0..<15, using: &random) {
                case 0: world.stop(permission: false)
                case 1: world.stop(permission: true)
                case 2: world.leave(pick)
                case 3, 4: world.answerFromAScreen(pick)
                case 5, 6: world.give(pick, quitting: pick % 4 == 0)
                case 7: world.restart(quit: true)
                case 14: world.restart(quit: false)
                case 8: world.flap(pick)
                case 9: world.misread(pick)
                case 10, 11: world.write()
                default: world.read()
                }
            }
            var rounds = 0
            while rounds < 500, !world.unwritten.isEmpty || world.runner.seen < world.journal.count || !world.runner.toGive.isEmpty {
                world.write()
                world.read()
                world.give(0, quitting: false)
                rounds += 1
            }
            #expect(rounds < 500, "everything written, read and given")
            world.check()
        }
    }
}
