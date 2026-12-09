import Foundation
import NiruxCore
import Testing

struct NiruxCloudLineTests {
    typealias Line = NiruxCloud.Line
    typealias Data = NiruxCloud.EntryData

    /// Its last four bytes say 0, as the first entry's would without the turned byte.
    private static let start = UUID(uuid: (0x0B, 0x8C, 0x5A, 0x0E, 0x6A, 0x0B, 0x4F, 0x0E, 0x9D, 0x53, 0x0C, 0x1D, 0x00, 0x00, 0x00, 0x00))

    @Test func aLineStartsOnceThenWritesEachEntryOnceInOrder() {
        var line = Line(key: Self.start)
        #expect(line.step == .start(key: Self.start))
        line = line.after(.started(taskID: "task_7"))
        #expect(line.step == .read(after: 0), "nothing to write yet")
        #expect(line.after(.started(taskID: "task_8")) == line, "a late reply changes nothing")
        line = line.after(.agent(.waits(at: [.init(name: "w1")]))).after(.agent(.said("Done?")))
        let kept = line.kept
        #expect(kept.map(\.data) == [.waitOpened("w1"), .message(from: .agent, text: "Done?", answers: nil)])
        #expect(Set(kept.map(\.key) + [Self.start]).count == 3, "a key of its own each, never the start's")
        #expect(kept.allSatisfy { Array($0.key.uuidString)[14] == "4" && "89AB".contains(Array($0.key.uuidString)[19]) }, "a version 4 key")
        #expect(line.step == .write(kept[0]))
        #expect(line.after(.wrote(kept[1].key, seq: 3)) == line, "in order")
        line = line.after(.wrote(kept[0].key, seq: 2)).after(.wrote(kept[0].key, seq: 2))
        #expect(line.step == .write(kept[1]), "once")
        #expect(line.after(.refused(kept[0].key)) == line, "only the entry being written")
        #expect(line.after(.refused(kept[1].key)).step == .resume, "the server will never take it: read what it holds")
        let lost = line.after(.lost)
        #expect(lost.step == nil && lost.kept.isEmpty && lost.runner == nil, "nothing more to write or give")
        #expect(lost.after(.agent(.said("more"))) == lost)
    }

    @Test func aLaunchWritesWhatWasKeptThenReadsTheWholeJournal() throws {
        let line = Line(key: Self.start).after(.started(taskID: "task_7")).after(.agent(.waits(at: [.init(name: "w1")])))
        let back = try JSONDecoder().decode(Line.self, from: JSONEncoder().encode(line))
        #expect(back.runner == nil && back.kept == line.kept && back.taskID == "task_7")
        #expect(back.step == .write(line.kept[0]))
        #expect(back.after(.resumed([.init(seq: 1, data: .unread("task.created"))], at: [])) == back, "what was kept goes first")
        #expect(back.after(.agent(.waits(at: []))) == back, "the agent isn't taken before the journal is read")
        #expect(back.after(.read([.init(seq: 1, data: .unread("task.created"))])) == back)
        let early = try JSONDecoder().decode(Line.self, from: JSONEncoder().encode(back.after(.agent(.said("early")))))
        let written = early.after(.wrote(line.kept[0].key, seq: 2))
        #expect(written.step == .resume)
        let journal: [NiruxCloud.Entry] = [.init(seq: 1, data: .unread("task.created")), .init(seq: 2, data: .waitOpened("w1"))]
        let resumed = written.after(.resumed(journal, at: []))
        #expect(resumed.kept.map(\.data) == [.message(from: .agent, text: "early", answers: nil), .waitClosed("w1", by: nil)],
                "what it said meanwhile, kept once the journal is read")
        #expect(resumed.step == .write(resumed.kept[0]))
        #expect(resumed.kept[0].key != line.kept[0].key, "keys go on where they were")
        #expect(resumed.after(.resumed(journal, at: [])) == resumed)
    }

    @Test func anOlderSaveNeverReusesAKeyTheServerHolds() throws {
        let saved = Line(key: Self.start).after(.started(taskID: "task_7"))
        let later = saved.after(.agent(.said("one"))).after(.agent(.said("two")))
        let journal: [NiruxCloud.Entry] = [.init(seq: 1, data: .unread("task.created"))]
            + later.kept.enumerated().map { .init(seq: $0.offset + 2, data: $0.element.data) }
        let back = try JSONDecoder().decode(Line.self, from: JSONEncoder().encode(saved))
        let resumed = back.after(.resumed(journal, at: [])).after(.agent(.said("three")))
        #expect(resumed.kept.map(\.data) == [.message(from: .agent, text: "three", answers: nil)])
        #expect(Set(resumed.kept.map(\.key)).isDisjoint(with: later.kept.map(\.key)), "written before the crash, after the save")
        let lost = try JSONDecoder().decode(Line.self, from: JSONEncoder().encode(saved.after(.lost)))
        #expect(lost.step == nil, "lost for good")
    }

    @Test func aKeyTheServerGaveAnotherEntryIsLeftBehind() throws {
        let created = NiruxCloud.Entry(seq: 1, data: .unread("task.created"))
        let saved = Line(key: Self.start).after(.started(taskID: "task_7"))
        var later = saved.after(.agent(.said("one")))
        later = later.after(.refused(later.kept[0].key)).after(.resumed([created], at: [])).after(.agent(.said("two")))
        later = later.after(.refused(later.kept[0].key)).after(.resumed([created], at: [])).after(.agent(.said("three")))
        let three = try #require(later.kept.first)
        let back = try JSONDecoder().decode(Line.self, from: JSONEncoder().encode(saved))
            .after(.resumed([created, .init(seq: 2, data: three.data)], at: [])).after(.agent(.said("four")))
        let four = try #require(back.kept.first)
        #expect(four.key == three.key, "two refused entries took keys and no number")
        let moved = back.after(.wrote(four.key, seq: 2))
        let next = try #require(moved.kept.first, "an entry the line had read is another one")
        #expect(moved.kept.count == 1 && next.data == four.data && next.key != four.key)
        #expect(moved.step == .write(next))
        #expect(Set(moved.after(.agent(.said("five"))).kept.map(\.key)).count == 2, "the next entry takes a key of its own")
        #expect(moved.after(.wrote(four.key, seq: 2)) == moved, "only the entry being written")
        let repeated = try JSONDecoder().decode(Line.self, from: JSONEncoder().encode(saved))
            .after(.resumed([created, .init(seq: 2, data: three.data)], at: [])).after(.agent(.said("three")))
        #expect(repeated.kept.map(\.key) == [three.key])
        let past = repeated.after(.wrote(three.key, seq: 2))
        let rekeyed = try #require(past.kept.first, "the same words under a key the server holds: an entry it had, not this one")
        #expect(past.kept.count == 1 && rekeyed.data == three.data && rekeyed.key != three.key)
        #expect(past.after(.wrote(rekeyed.key, seq: 3)).kept.isEmpty)
    }

    @Test func aStopTheServerWontOpenIsLeftOut() throws {
        let created = NiruxCloud.Entry(seq: 1, data: .unread("task.created"))
        for stop in [NiruxCloud.Runner.Stop(name: "w1"), .init(name: "r1", permission: .init(tool: "", summary: "ls"))] {
            let asked = Line(key: Self.start).after(.started(taskID: "task_7")).after(.agent(.waits(at: [stop])))
            let refused = asked.after(.refused(asked.kept[0].key)).after(.resumed([created], at: [stop]))
            #expect(refused.kept.isEmpty && refused.step == .read(after: 1), "not asked again")
            #expect(refused.after(.agent(.waits(at: [stop]))) == refused)
            let back = try JSONDecoder().decode(Line.self, from: JSONEncoder().encode(refused))
            #expect(back.after(.resumed([created], at: [stop])).kept.isEmpty, "nor after a launch")
        }
    }

    /// The server's journal: each key writes once.
    private struct Server {
        var journal: [NiruxCloud.Entry] = []
        var keys: [UUID: NiruxCloud.Entry] = [:]
        var fromTheMac: [Int] = []

        mutating func add(_ data: Data, key: UUID? = nil) {
            let entry = NiruxCloud.Entry(seq: journal.count + 1, data: data)
            if let key {
                guard keys[key] == nil else { return }
                keys[key] = entry
            }
            journal.append(entry)
        }

        func holds(_ kept: Line.Kept) -> Bool {
            keys[kept.key].map { $0.data == kept.data } ?? true
        }
    }

    /// The server, the line as the Mac keeps it, and what the agent knows.
    private struct World {
        var server = Server()
        var line = Line(key: NiruxCloudLineTests.start)
        var stops: [(name: String, permission: Bool)] = []
        var got: [String: Int] = [:]
        var met = 0
        var everKept: [Line.Kept] = []

        var asked: [NiruxCloud.Runner.Stop] {
            stops.map { .init(name: $0.name, permission: $0.permission ? .init(tool: "Bash", summary: "ls") : nil) }
        }

        mutating func tell(_ event: Line.Event) {
            line = line.after(event)
            everKept += line.kept.filter { kept in !everKept.contains(kept) }
        }

        /// The request lost on its way (0), the answer lost on its way back (1), or both through.
        mutating func perform(_ outcome: Int) {
            switch line.step {
            case .start(let key)?:
                if outcome >= 1 { server.add(.unread("task.created"), key: key) }
                if outcome >= 2 { tell(.started(taskID: "task_7")) }
            case .write(let kept)?:
                #expect(server.holds(kept), "a key writes one entry")
                if outcome >= 1, server.keys[kept.key] == nil {
                    server.fromTheMac.append(server.journal.count + 1)
                    server.add(kept.data, key: kept.key)
                }
                if outcome >= 2, let entry = server.keys[kept.key] { tell(.wrote(kept.key, seq: entry.seq)) }
            case .resume?:
                guard outcome >= 2 else { return }
                tell(.resumed(server.journal, at: asked))
                for _ in 0..<(line.runner?.toGive.count ?? 0) { give(0, quitting: false) }
            case .read(let after)?:
                if outcome >= 2 { tell(.read(Array(server.journal.dropFirst(after).prefix(3)))) }
            case nil:
                return
            }
        }

        mutating func stop(permission: Bool) {
            guard stops.count < 3 else { return }
            met += 1
            stops.append(("s\(met)", permission))
            tell(.agent(.waits(at: asked)))
        }

        /// A key at the Mac, a hook that gave up: once Nirux could give what a restart owed.
        mutating func leave(_ pick: Int) {
            guard line.runner != nil, !stops.isEmpty else { return }
            stops.remove(at: pick % stops.count)
            tell(.agent(.waits(at: asked)))
        }

        mutating func answerFromAScreen(_ pick: Int) {
            let open = NiruxCloud.openWaits(server.journal)
            guard !open.isEmpty else { return }
            let wait = open[pick % open.count]
            let permission = server.journal.contains { if case .permissionRequested(wait, _, _) = $0.data { true } else { false } }
            server.add(permission ? .permissionAnswered(wait: wait, allow: pick % 2 == 0)
                : .message(from: .user, text: "answer \(server.journal.count)", answers: wait))
        }

        mutating func give(_ pick: Int, quitting: Bool) {
            guard let offered = line.runner?.toGive, !offered.isEmpty else { return }
            let answer = offered[pick % offered.count]
            #expect(stops.contains { $0.name == answer.stop } && got[answer.stop] == nil, "once, where the agent is")
            tell(.agent(.gives(seq: answer.seq)))
            if quitting, case .text = answer.reply { return restart(quit: true) }
            got[answer.stop] = answer.seq
            stops.removeAll { $0.name == answer.stop }
            tell(.agent(.waits(at: asked)))
        }

        /// Nirux reads its line back: after a quit, the permissions are out of its reach.
        mutating func restart(quit: Bool) {
            guard let back = try? JSONDecoder().decode(Line.self, from: JSONEncoder().encode(line)) else {
                Issue.record("the line reads back")
                return
            }
            line = back
            if quit { stops.removeAll { $0.permission } }
        }
    }

    // Through lost requests, lost answers and restarts, the journal holds
    // each entry the Mac kept once, in order, and says what the agent got.
    @Test func throughFailuresAndRestartsTheJournalSaysWhatTheAgentGot() {
        var random = SeededRandom(state: 2026_12_09)
        for _ in 0..<300 {
            var world = World()
            for _ in 0..<100 {
                let pick = Int.random(in: 0..<60, using: &random)
                switch Int.random(in: 0..<12, using: &random) {
                case 0: world.stop(permission: false)
                case 1: world.stop(permission: true)
                case 2: world.leave(pick)
                case 3: world.answerFromAScreen(pick)
                case 4, 5: world.give(pick, quitting: pick % 4 == 0)
                case 6: world.restart(quit: pick % 2 == 0)
                default: world.perform(pick % 3)
                }
            }
            var rounds = 0
            while rounds < 500, !world.line.kept.isEmpty || world.line.runner?.seen != world.server.journal.count
                || world.line.runner?.toGive.isEmpty == false {
                world.perform(2)
                world.give(0, quitting: false)
                rounds += 1
            }
            #expect(rounds < 500, "everything written, read and given")
            #expect(world.server.fromTheMac.map { world.server.journal[$0 - 1].data } == world.everKept.map(\.data), "each kept entry once, in order")
            let closes = world.server.journal.compactMap { if case .waitClosed(let wait, let by) = $0.data { (wait, by) } else { nil } }
            #expect(Set(closes.map(\.0)).count == closes.count, "a wait closes once")
            for (wait, by) in closes { #expect(by == world.got[wait], "closed by what the agent got") }
            #expect(Set(NiruxCloud.openWaits(world.server.journal)) == Set(world.stops.map(\.name)), "open where the agent waits")
        }
    }
}
