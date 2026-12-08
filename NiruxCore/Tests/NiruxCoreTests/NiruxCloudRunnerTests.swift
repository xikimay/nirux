import Foundation
import NiruxCore
import Testing

/// The same walks on every run.
private struct SplitMix: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}

struct NiruxCloudRunnerTests {
    typealias Runner = NiruxCloud.Runner
    typealias Data = NiruxCloud.EntryData

    /// A journal as nirux-cloud's API (protocol 2) writes it, with an entry
    /// this Nirux doesn't read.
    @Test func theJournalReadsAsTheServerWritesIt() throws {
        let written = """
        [{"taskId":"task_0000000007","seq":1,"at":"2026-12-08T10:00:00.000Z","type":"task.created","data":{"owner":"mac","task":{}}},
        {"taskId":"task_0000000007","seq":2,"at":"2026-12-08T10:00:01.000Z","type":"wait.opened","data":{"wait":"w1"}},
        {"taskId":"task_0000000007","seq":3,"at":"2026-12-08T10:00:02.000Z","type":"message","data":{"from":"user","text":"yes","answers":"w1"}},
        {"taskId":"task_0000000007","seq":4,"at":"2026-12-08T10:00:03.000Z","type":"wait.closed","data":{"wait":"w1","by":3}},
        {"taskId":"task_0000000007","seq":5,"at":"2026-12-08T10:00:04.000Z","type":"permission.requested","data":{"requestId":"r1","tool":"Bash","summary":"ls"}},
        {"taskId":"task_0000000007","seq":6,"at":"2026-12-08T10:00:05.000Z","type":"permission.answered","data":{"requestId":"r1","allow":false}},
        {"taskId":"task_0000000007","seq":7,"at":"2026-12-08T10:00:06.000Z","type":"wait.closed","data":{"wait":"r1"}},
        {"taskId":"task_0000000007","seq":8,"at":"2026-12-08T10:00:07.000Z","type":"task.status","data":{"status":"working"}}]
        """
        let journal = try JSONDecoder().decode([NiruxCloud.Entry].self, from: Foundation.Data(written.utf8))
        let read: [Data] = [
            .unread("task.created"), .waitOpened("w1"), .message(from: .user, text: "yes", answers: "w1"), .waitClosed("w1", by: 3),
            .permissionRequested(wait: "r1", tool: "Bash", summary: "ls"), .permissionAnswered(wait: "r1", allow: false),
            .waitClosed("r1", by: nil), .status("working"),
        ]
        #expect(journal == read.enumerated().map { NiruxCloud.Entry(seq: $0.offset + 1, data: $0.element) })
        #expect(NiruxCloud.openWaits(Array(journal.prefix(5))) == ["r1"], "w1 closed, r1 asked")
        for data in read.dropFirst() {
            #expect(try JSONDecoder().decode(Data.self, from: JSONEncoder().encode(data)) == data, "what the Mac writes reads back")
        }
    }

    @Test func anAnswerReachesTheAgentOnlyAtTheWaitItNames() {
        var (runner, written) = Runner().after(.asked(wait: "w1", permission: nil))
        #expect(written == [.waitOpened("w1"), .status("idle")])
        let journal: [Data] = [
            .waitOpened("w1"), .status("idle"), .message(from: .user, text: "old", answers: "w0"),
            .message(from: .user, text: "anytime", answers: nil), .message(from: .user, text: "yes", answers: "w1"),
            .message(from: .user, text: "no", answers: "w1"), .permissionAnswered(wait: "w1", allow: true),
        ]
        for (offset, data) in journal.enumerated() { runner = runner.after(.journal(.init(seq: offset + 1, data: data))).runner }
        #expect(runner.answers == [.init(seq: 5, reply: .text("yes")), .init(seq: 6, reply: .text("no"))])
        #expect(runner.next?.seq == 5)

        runner = runner.after(.gave(seq: 5)).runner
        #expect(runner.next == nil, "one answer at a time")
        (runner, written) = runner.after(.got(.text("yes")))
        #expect(written == [.waitClosed("w1", by: 5), .status("working")])
        #expect(runner.wait == nil && runner.next == nil, "the second answer lost the wait")
    }

    @Test func whatTheAgentGotElsewhereClosesTheWaitUnanswered() {
        let asked = Runner().after(.asked(wait: "w1", permission: nil)).runner
            .after(.journal(.init(seq: 1, data: .message(from: .user, text: "yes", answers: "w1")))).runner
        #expect(asked.after(.got(.text("yes"))).write == [
            .message(from: .user, text: "yes", answers: nil), .waitClosed("w1", by: nil), .status("working"),
        ], "typed at the Mac, not given by Nirux: the screen's answer is not the one delivered")
        #expect(asked.after(.got(nil)).write == [.waitClosed("w1", by: nil), .status("working")])
        #expect(asked.after(.stopped).write == [.waitClosed("w1", by: nil), .status("stopped")])
        #expect(asked.after(.asked(wait: "r1", permission: .init(tool: "Bash", summary: "ls"))).write == [
            .waitClosed("w1", by: nil), .permissionRequested(wait: "r1", tool: "Bash", summary: "ls"), .status("needs-you"),
        ])
    }

    @Test func aPermissionTakesYesOrNoAndARestartClosesWhatWasLeftOpen() {
        var runner = Runner().after(.asked(wait: "r1", permission: .init(tool: "Bash", summary: "ls"))).runner
        runner = runner.after(.journal(.init(seq: 1, data: .message(from: .user, text: "yes", answers: "r1")))).runner
        #expect(runner.next == nil, "words are never typed into a permission")
        runner = runner.after(.journal(.init(seq: 2, data: .permissionAnswered(wait: "r1", allow: false)))).runner
        #expect(runner.next == .init(seq: 2, reply: .permission(allow: false)))

        let journal: [Data] = [.waitOpened("w0"), .waitClosed("w0", by: nil), .waitOpened("w1"), .session("s1"),
                               .permissionRequested(wait: "r1", tool: "Bash", summary: "ls"), .status("needs-you")]
        let resumed = Runner.resuming(journal.enumerated().map { .init(seq: $0.offset + 1, data: $0.element) })
        #expect(resumed.write == [.waitClosed("w1", by: nil), .waitClosed("r1", by: nil)])
        #expect(resumed.runner.seen == 6 && resumed.runner.wait == nil)
        #expect(resumed.runner.after(.session("s1")).write.isEmpty, "the conversation the journal already names")
    }

    /// The server's journal with its door, the runner, and what the agent
    /// itself knows: any order of turn ends, permissions, answers from
    /// screens, keys pressed at the Mac, reads and restarts.
    private struct World {
        var journal: [NiruxCloud.Entry] = []
        var runner = Runner()
        var working = false
        var at: (wait: String, permission: Bool)?
        var got: [Int] = []
        var asked = 0

        mutating func write(_ entries: [Data]) {
            for data in entries { journal.append(.init(seq: journal.count + 1, data: data)) }
        }

        mutating func tell(_ event: Runner.Event) {
            let (next, written) = runner.after(event)
            runner = next
            write(written)
        }

        mutating func ask(permission: Bool) {
            guard working, at == nil else { return }
            asked += 1
            at = ("w\(asked)", permission)
            working = false
            tell(.asked(wait: "w\(asked)", permission: permission ? .init(tool: "Bash", summary: "ls") : nil))
        }

        mutating func pressAtTheMac() {
            guard !working else { return }
            let reply: Runner.Reply = at?.permission == true ? .permission(allow: true) : .text("typed at the Mac")
            at = nil
            working = true
            tell(.got(reply))
        }

        mutating func answerFromAScreen(permission: Bool, pick: Int) {
            let waits: [String] = journal.compactMap {
                switch $0.data {
                case .waitOpened(let wait) where !permission: wait
                case .permissionRequested(let wait, _, _) where permission: wait
                default: nil
                }
            }
            guard !waits.isEmpty else { return }
            let wait = waits[pick % waits.count]
            guard NiruxCloud.openWaits(journal).contains(wait) else { return }
            write([permission ? .permissionAnswered(wait: wait, allow: pick % 2 == 0)
                    : .message(from: .user, text: "answer \(journal.count)", answers: wait)])
        }

        mutating func read() {
            guard runner.seen < journal.count else { return }
            tell(.journal(journal[runner.seen]))
        }

        mutating func give() {
            guard let answer = runner.next else { return }
            let named: String? = switch journal[answer.seq - 1].data {
            case .message(_, _, let wait): wait
            case .permissionAnswered(let wait, _): wait
            default: nil
            }
            #expect(named != nil && named == at?.wait, "an answer reaches the agent only at the wait it names")
            tell(.gave(seq: answer.seq))
            got.append(answer.seq)
            at = nil
            working = true
            tell(.got(answer.reply))
        }

        mutating func restart() {
            let (resumed, written) = Runner.resuming(journal)
            runner = resumed
            write(written)
            at = nil
            working = false
        }
    }

    // nirux-cloud's specs/Answers.tla: RightWait as each answer is given;
    // Truthful and EveryCommandSettles once everything is read.
    @Test func onAnyRunTheJournalSaysWhatTheAgentGot() {
        var random = SplitMix(state: 2026_12_08)
        for _ in 0..<400 {
            var world = World()
            for _ in 0..<60 {
                switch Int.random(in: 0..<10, using: &random) {
                case 0: world.ask(permission: false)
                case 1: world.ask(permission: true)
                case 2: world.pressAtTheMac()
                case 3: world.answerFromAScreen(permission: false, pick: Int.random(in: 0..<20, using: &random))
                case 4: world.answerFromAScreen(permission: true, pick: Int.random(in: 0..<20, using: &random))
                case 5: world.give()
                case 6: world.restart()
                default: world.read()
                }
            }
            while world.runner.seen < world.journal.count || world.runner.next != nil {
                world.read()
                world.give()
            }
            #expect(world.runner.wait == world.at?.wait)
            let closedBy: [String: Int?] = world.journal.reduce(into: [:]) { closed, entry in
                if case .waitClosed(let wait, let by) = entry.data, closed[wait] == nil { closed[wait] = .some(by) }
            }
            for entry in world.journal {
                let named: String? = switch entry.data {
                case .message(.user, _, let wait?): wait
                case .permissionAnswered(let wait, _): wait
                default: nil
                }
                guard let named else { continue }
                let reached = world.got.filter { $0 == entry.seq }.count
                #expect(reached <= 1)
                #expect(closedBy[named] != nil, "every answer settles")
                #expect((closedBy[named] == .some(entry.seq)) == (reached == 1), "delivered in the journal means the agent got it")
            }
        }
    }
}
