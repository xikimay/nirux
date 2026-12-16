import Foundation
import NiruxCore
import Testing

/// When Nirux sets the status of a Linear issue, and when it asks first.
struct LinearSyncTests {
    private func issue(_ status: String, team: String = "t1", id: String = "a1", more: String = "") throws -> LinearIssue {
        try JSONDecoder().decode(LinearIssue.self, from: Data("""
            {"id":"\(id)","identifier":"DEM-12","url":"https://linear.app/demo/issue/DEM-12","title":"Pair",\
            "state":{"id":"\(status)","name":"\(status)"},"team":{"id":"\(team)","name":"Demo"}\(more)}
            """.utf8))
    }

    private func status(_ id: String) -> LinearIssue.State { .init(id: id, name: id) }
    private var sync: LinearSync {
        var sync = LinearSync()
        sync.turnOn([.build: status("doing"), .delivered: status("done")], forTeam: "t1", in: "demo")
        return sync
    }

    @Test func onlyAStageReachedSinceIsSentAndOnce() throws {
        var sync = sync
        #expect(LinearSync().step(for: try issue("todo"), at: .build) == .none, "off until the user turns it on")
        #expect(sync.step(for: try issue("todo"), at: .brief) == .agree, "turning it on sends nothing")
        sync.agree(on: try issue("todo"), at: .brief)
        #expect(sync.step(for: try issue("todo"), at: .brief) == .none)
        #expect(sync.step(for: try issue("other"), at: .brief) == .none, "what someone changes there stays")
        #expect(sync.step(for: try issue("todo"), at: .build) == .send(status("doing")))
        #expect(sync.step(for: try issue("doing"), at: .build) == .agree, "sent already, or set by someone")
        sync.agree(on: try issue("doing"), at: .build)
        #expect(sync.step(for: try issue("doing"), at: .build) == .none)
        #expect(sync.step(for: try issue("doing"), at: .proof) == .none, "this stage says nothing")
        #expect(sync.step(for: try issue("doing"), at: .delivered) == .send(status("done")))
    }

    @Test func aStatusSomeoneChangedIsTheUsersToSettle() throws {
        var sync = sync
        sync.agree(on: try issue("todo"), at: .brief)
        let canceled = try issue("canceled")
        #expect(sync.step(for: canceled, at: .proof) == .none)
        #expect(sync.step(for: canceled, at: .build) == .conflict(status("doing")))
        var kept = sync
        kept.agree(on: canceled, at: .build)
        #expect(kept.step(for: canceled, at: .build) == .none)
        #expect(kept.step(for: canceled, at: .delivered) == .send(status("done")))
        sync.overrule(canceled)
        #expect(sync.step(for: canceled, at: .build) == .send(status("doing")))
        #expect(sync.step(for: try issue("duplicate"), at: .build) == .conflict(status("doing")), "changed again since")
    }

    private func linkedTask() throws -> ProductTask {
        var register = ProductRegister()
        let id = UUID()
        try register.add(.init(title: "Pair", linearURL: "https://linear.app/demo/issue/DEM-12"), id: id, at: Date())
        return try #require(register.item(id))
    }

    @Test func aStatusSetWithoutAnAnswerIsNoOneElsesChange() throws {
        let task = try linkedTask()
        let source = LinearSync.Source(task, access: "first")
        var sync = sync
        sync.agree(on: try issue("todo"), at: .brief)
        sync.ask(status("doing"), of: try issue("todo"), requestID: UUID(), from: source)
        #expect(sync.step(for: try issue("doing"), at: .delivered, from: source) == .send(status("done")))
        #expect(sync.step(for: try issue("doing"), at: .delivered, from: .init(task, access: "second")) == .conflict(status("done")))
        #expect(sync.step(for: try issue("todo"), at: .delivered) == .send(status("done")), "it never arrived")
        #expect(sync.step(for: try issue("canceled"), at: .delivered) == .conflict(status("done")))
        sync.agree(on: try issue("doing"), at: .build)
        #expect(sync.step(for: try issue("todo"), at: .delivered) == .conflict(status("done")))
    }

    @Test func aRefusalOnlyClearsTheMatchingAttempt() throws {
        let todo = try issue("todo"), doing = try issue("doing")
        let first = UUID(), second = UUID()
        let task = try linkedTask()
        let source = LinearSync.Source(task, access: "one")
        var sync = sync
        sync.agree(on: todo, at: .brief)
        let agreed = sync
        sync.ask(status("doing"), of: todo, requestID: first, from: source)
        sync.ask(status("doing"), of: todo, requestID: second, from: source)
        var current = try JSONDecoder().decode(LinearSync.self, from: JSONEncoder().encode(sync))
        let stale = current.refuse(first, of: todo, from: source)
        let otherTeam = current.refuse(second, of: try issue("todo", team: "t2"), from: source)
        let otherIssue = current.refuse(second, of: try issue("todo", id: "b2"), from: source)
        let otherAccess = current.refuse(second, of: todo, from: .init(task, access: "two"))
        #expect(!stale && !otherTeam && !otherIssue && !otherAccess)
        #expect(current == sync)
        let refused = current.refuse(second, of: todo, from: source)
        #expect(refused)
        #expect(current == agreed)
        #expect(current.step(for: doing, at: .delivered, from: source) == .conflict(status("done")))
        let repeated = current.refuse(second, of: todo, from: source)
        sync.turnOff(team: "t1")
        let stopped = sync.refuse(second, of: todo, from: source)
        #expect(!repeated && !stopped)
        #expect(sync == LinearSync())
    }

    @Test func anIssuePutAwayIsLeftAloneAndOneThatChangedTeamStartsAgain() throws {
        var sync = sync
        sync.turnOn([.build: status("wip")], forTeam: "t2", in: "other")
        sync.agree(on: try issue("todo"), at: .brief)
        #expect(sync.step(for: try issue("todo", more: #","archivedAt":"2026-12-01""#), at: .build) == .none)
        #expect(sync.step(for: try issue("todo", more: #","trashed":true"#), at: .build) == .none)
        #expect(sync.step(for: try issue("open", team: "t2"), at: .build) == .agree)
        #expect(sync.step(for: try issue("open", team: "t3"), at: .build) == .none)
    }

    @Test func turnedOffItForgetsWhatItAgreedOn() throws {
        let todo = try issue("todo"), theirs = try issue("open", team: "t2", id: "b2")
        var on = sync
        on.turnOn([.build: status("wip")], forTeam: "t2", in: "other")
        on.agree(on: todo, at: .brief)
        on.agree(on: theirs, at: .brief)
        var team = on, workspace = on
        team.turnOff(team: "t1")
        workspace.turnOff(workspace: "demo")
        for var off in [team, workspace] {
            #expect(off.step(for: todo, at: .build) == .none)
            #expect(off.step(for: theirs, at: .build) == .send(status("wip")), "the other team goes on")
            off.turnOn([.build: status("doing")], forTeam: "t1", in: "demo")
            #expect(off.step(for: todo, at: .build) == .agree, "on again, it sends nothing")
        }
        var again = on
        again.turnOn([.build: status("doing")], forTeam: "t1", in: "demo")
        #expect(again.step(for: todo, at: .build) == .agree)
        on.keep(["b2"])
        #expect(on.step(for: todo, at: .build) == .agree)
        #expect(on.step(for: theirs, at: .build) == .send(status("wip")))
    }

    @Test func itIsKeptAndAnUnreadableFileIsOff() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("linear-sync-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        var sync = sync
        sync.agree(on: try issue("todo"), at: .brief)
        try sync.write(to: url)
        #expect(LinearSync(contentsOf: url) == sync)
        try Data("{".utf8).write(to: url)
        #expect(LinearSync(contentsOf: url) == LinearSync())
    }
}
