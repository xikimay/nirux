import Foundation
@testable import NiruxCore
import Testing

struct NiruxCloudLineTests {
    typealias Line = NiruxCloud.Line
    typealias Data = NiruxCloud.EntryData

    /// Its last four bytes say 0, as the first entry's would without the turned byte.
    private static let start = UUID(uuid: (0x0B, 0x8C, 0x5A, 0x0E, 0x6A, 0x0B, 0x4F, 0x0E, 0x9D, 0x53, 0x0C, 0x1D, 0x00, 0x00, 0x00, 0x00))

    /// A line launched with the first key base.
    static func line() -> Line { Line(key: start).after(.launched(keys: base(0))) }

    /// The `n`th launch's key base, as the app would draw it.
    static func base(_ n: Int) -> UUID {
        UUID(uuid: (UInt8(truncatingIfNeeded: n >> 8), UInt8(truncatingIfNeeded: n), 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, 0))
    }

    @Test func aLineStartsOnceThenWritesEachEntryOnceInOrder() {
        var line = Line(key: Self.start)
        #expect(line.step == .launch && line.after(.agent(.said("early"))) == line, "keys first")
        line = line.after(.launched(keys: Self.base(0)))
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
        #expect(line.after(.wrote(kept[1].key)) == line, "in order")
        line = line.after(.wrote(kept[0].key)).after(.wrote(kept[0].key))
        #expect(line.step == .write(kept[1]), "once")
        #expect(line.after(.refused(kept[0].key)) == line, "only the entry being written")
        #expect(line.after(.refused(kept[1].key)).step == .read(after: 0), "the server will never take it: the line goes on")
        let lost = line.after(.lost)
        #expect(lost.step == nil && lost.kept.isEmpty && lost.runner == nil, "nothing more to write or give")
        #expect(lost.after(.agent(.said("more"))) == lost)
    }

    @Test func aLaunchWritesWhatWasKeptThenReadsTheWholeJournal() throws {
        let line = Self.line().after(.started(taskID: "task_7")).after(.agent(.waits(at: [.init(name: "w1")])))
        let back = try JSONDecoder().decode(Line.self, from: JSONEncoder().encode(line))
        #expect(back.runner == nil && back.kept == line.kept && back.taskID == "task_7")
        #expect(back.step == .launch && back.after(.agent(.said("early"))) == back, "keys first")
        #expect(back.after(.resumed([.init(seq: 1, data: .unread("task.created"))], at: [])) == back, "nothing before them")
        let launched = back.after(.launched(keys: Self.base(1)))
        #expect(launched.after(.launched(keys: Self.base(2))) == launched, "once")
        #expect(launched.step == .write(line.kept[0]))
        #expect(launched.after(.resumed([.init(seq: 1, data: .unread("task.created"))], at: [])) == launched, "what was kept goes first")
        #expect(launched.after(.agent(.waits(at: []))) == launched, "the agent isn't taken before the journal is read")
        #expect(launched.after(.read([.init(seq: 1, data: .unread("task.created"))])) == launched)
        let early = launched.after(.agent(.said("early")))
        let said = try #require(early.kept.last)
        #expect(early.kept.map(\.data) == [line.kept[0].data, .message(from: .agent, text: "early", answers: nil)], "what it says, kept at once")
        #expect(said.key != line.kept[0].key, "a new run, keys of its own")
        let written = early.after(.wrote(line.kept[0].key)).after(.wrote(said.key))
        #expect(written.step == .resume)
        let journal: [NiruxCloud.Entry] = [
            .init(seq: 1, data: .unread("task.created")), .init(seq: 2, data: .waitOpened("w1")), .init(seq: 3, data: said.data),
        ]
        let resumed = written.after(.resumed(journal, at: []))
        #expect(resumed.kept.map(\.data) == [.waitClosed("w1", by: nil)])
        #expect(resumed.step == .write(resumed.kept[0]))
        #expect(resumed.after(.resumed(journal, at: [])) == resumed)
    }

    @Test func noSaveHoweverOldNamesAKeyAgain() throws {
        let saved = try JSONEncoder().encode(Self.line().after(.started(taskID: "task_7")))
        let back = try JSONDecoder().decode(Line.self, from: saved)
        #expect(back.after(.resumed([.init(seq: 1, data: .unread("task.created"))], at: [])) == back, "nothing before its keys")
        let runs = try (1...3).map { run in
            try JSONDecoder().decode(Line.self, from: saved).after(.launched(keys: Self.base(run))).after(.agent(.said("ok")))
        }
        #expect(runs.allSatisfy { $0.kept.map(\.data) == [.message(from: .agent, text: "ok", answers: nil)] })
        let keys = runs.compactMap(\.kept.first?.key)
        #expect(Set(keys + [Self.start]).count == 4, "each launch from the same save, keys of its own")
        #expect(keys.allSatisfy { Array($0.uuidString)[14] == "4" && "89AB".contains(Array($0.uuidString)[19]) }, "a version 4 key")
        let lost = try JSONDecoder().decode(Line.self, from: JSONEncoder().encode(Self.line().after(.lost)))
        #expect(lost.step == nil, "lost for good")
    }

    @Test func aLineKeepsItsNewestStatusSpaceMessagesAndOpenWaitWhileItCantWrite() {
        var line = Self.line().after(.started(taskID: "task_7"))
        for turn in 0..<30 {
            line = line.after(.agent(.status(turn.isMultiple(of: 2) ? .working : .idle))).after(.agent(.said("turn \(turn)")))
                .after(.agent(.space(.init(id: "sp1", name: "Space \(turn)", order: turn))))
                .after(.agent(.waits(at: [.init(name: "w\(turn)")])))
        }
        #expect(line.kept.first?.data == .status("working"), "the first, maybe on its way, stays")
        let rest = line.kept.dropFirst()
        #expect(rest.filter { if case .status = $0.data { true } else { false } }.map(\.data) == [.status("idle")], "the newest status wins")
        #expect(rest.filter { if case .space = $0.data { true } else { false } }.map(\.data) == [.space(.init(id: "sp1", name: "Space 29", order: 29))])
        #expect(rest.compactMap { if case .message(_, let text, _, _) = $0.data { text } else { nil } } == (10..<30).map { "turn \($0)" })
        #expect(rest.filter { if case .waitOpened = $0.data { true } else if case .waitClosed = $0.data { true } else { false } }
            .map(\.data) == [.waitOpened("w29")], "a wait opened and closed unseen never shows")
    }

    @Test func aFailureSaysWhatItMeansForTheLine() throws {
        typealias Failure = NiruxCloudClient.Failure
        let kept = try #require(Self.line().after(.started(taskID: "task_7")).after(.agent(.said("ok"))).kept.first)
        let write = Line.Step.write(kept)
        #expect(Line.Event(failing: write, with: Failure.answered(status: 400, reason: "text too long")) == .refused(kept.key))
        #expect(Line.Event(failing: write, with: Failure.keyTaken) == .refused(kept.key))
        for status in [413, 422] {
            #expect(Line.Event(failing: write, with: Failure.answered(status: status, reason: nil)) == .refused(kept.key), "never taken: \(status)")
        }
        #expect(Line.Event(failing: write, with: Failure.answered(status: 409, reason: "not the owner")) == .lost)
        #expect(Line.Event(failing: .read(after: 3), with: Failure.answered(status: 404, reason: "task not found")) == .lost)
        for status in [400, 413, 422] {
            #expect(Line.Event(failing: .start(key: Self.start), with: Failure.answered(status: status, reason: "bad title")) == .lost, "never started: \(status)")
        }
        let retried: [Error] = [
            Failure.answered(status: 400, reason: nil), Failure.answered(status: 404, reason: nil), Failure.answered(status: 401, reason: nil),
            Failure.answered(status: 429, reason: nil),
            Failure.answered(status: 503, reason: nil),
            Failure.notHTTP, Failure.unreadable("no seq"), Failure.signInAsked, URLError(.timedOut),
        ]
        #expect(retried.allSatisfy { Line.Event(failing: write, with: $0) == nil }, "a step to perform again")
        #expect(Line.Event(failing: .resume, with: Failure.answered(status: 400, reason: "bad")) == nil)
        #expect(Line.Event(failing: .start(key: Self.start), with: Failure.answered(status: 400, reason: nil)) == nil, "not the API's own answer")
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
        /// The runner's writes before the line has a chance to trim them.
        var everKept: [Line.Kept] = []
        var launches = 0
        var entriesThisLaunch = 0

        var asked: [NiruxCloud.Runner.Stop] {
            stops.map { .init(name: $0.name, permission: $0.permission ? .init(tool: "Bash", summary: "ls") : nil) }
        }

        mutating func tell(_ event: Line.Event) {
            let writes: [Data]
            switch event {
            case .agent(let event) where line.step != .launch:
                if let runner = line.runner {
                    writes = runner.after(event).write
                } else if case .said = event {
                    writes = NiruxCloud.Runner().after(event).write
                } else {
                    writes = []
                }
            case .resumed(let journal, let stops):
                writes = NiruxCloud.Runner.resuming(journal, at: stops).write
            default: writes = []
            }
            for data in writes {
                let key = Line.key(NiruxCloudLineTests.base(launches), entriesThisLaunch)
                everKept.append(.init(key: key, data: data))
                entriesThisLaunch += 1
            }
            line = line.after(event)
        }

        /// The request lost on its way (0), the answer lost on its way back (1), or both through.
        mutating func perform(_ outcome: Int) {
            switch line.step {
            case .launch?:
                launches += 1
                entriesThisLaunch = 0
                tell(.launched(keys: NiruxCloudLineTests.base(launches)))
            case .start(let key)?:
                if outcome >= 1 { server.add(.unread("task.created"), key: key) }
                if outcome >= 2 { tell(.started(taskID: "task_7")) }
            case .write(let kept)?:
                #expect(server.holds(kept), "a key writes one entry")
                if outcome >= 1, server.keys[kept.key] == nil {
                    server.fromTheMac.append(server.journal.count + 1)
                    server.add(kept.data, key: kept.key)
                }
                if outcome >= 2 { tell(.wrote(kept.key)) }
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

        func checkUnwrittenEntries() {
            let unwritten = everKept.filter { server.keys[$0.key] == nil }.map(\.data)
            let unanswered = Set(unwritten.compactMap { if case .waitClosed(let wait, nil) = $0 { wait } else { nil } })
            let opens = Set(unwritten.compactMap { entry -> String? in
                switch entry {
                case .waitOpened(let wait), .permissionRequested(let wait, _, _): wait
                default: nil
                }
            })
            #expect(opens == unanswered)
            var newestStatus: Data?
            var newerMessages = 0
            for entry in everKept.reversed() {
                let written = server.keys[entry.key] != nil
                switch entry.data {
                case .status:
                    #expect(written || newestStatus != nil)
                    if newestStatus == nil { newestStatus = entry.data }
                case .message:
                    #expect(written || newerMessages >= Line.maxKeptMessages)
                    newerMessages += 1
                case .waitOpened, .permissionRequested, .waitClosed(_, nil): break
                default: #expect(written)
                }
            }
            let lastStatus = server.journal.last { if case .status = $0.data { true } else { false } }
            #expect(lastStatus?.data == newestStatus)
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
                switch Int.random(in: 0..<14, using: &random) {
                case 0: world.stop(permission: false)
                case 1: world.stop(permission: true)
                case 2: world.leave(pick)
                case 3: world.answerFromAScreen(pick)
                case 4, 5: world.give(pick, quitting: pick % 4 == 0)
                case 6: world.restart(quit: pick % 2 == 0)
                case 7: world.tell(.agent(.status([.working, .idle, .needsYou][pick % 3])))
                case 8:
                    for _ in 0...pick % 8 { world.tell(.agent(.said("message \(world.everKept.count)"))) }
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
            world.checkUnwrittenEntries()
            let written = world.everKept.filter { world.server.keys[$0.key] != nil }
            #expect(world.server.fromTheMac.map { world.server.journal[$0 - 1].data } == written.map(\.data), "each kept entry at most once, in order")
            let closes = world.server.journal.compactMap { if case .waitClosed(let wait, let by) = $0.data { (wait, by) } else { nil } }
            #expect(Set(closes.map(\.0)).count == closes.count, "a wait closes once")
            for (wait, by) in closes { #expect(by == world.got[wait], "closed by what the agent got") }
            #expect(Set(NiruxCloud.openWaits(world.server.journal)) == Set(world.stops.map(\.name)), "open where the agent waits")
        }
    }
}
