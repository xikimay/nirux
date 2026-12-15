import Foundation
@testable import NiruxCore
import Testing

struct NiruxCloudRoleTests {
    private let agent = NiruxCloud.Role(.agent, character: .init(shape: .shield, light: .coral))

    @Test func aRoleIsWrittenOnlyWhenItChangesIncludingAfterARestart() throws {
        let start = NiruxCloud.Runner()
        #expect(start.after(.role(nil)).write.isEmpty)
        let kept = start.after(.role(agent))
        #expect(kept.write == [.role(agent)])
        #expect(kept.runner.after(.role(agent)).write.isEmpty)
        let journal = [NiruxCloud.Entry(seq: 1, data: .role(agent))]
        let resumed = NiruxCloud.Runner.resuming(journal, at: []).runner
        #expect(resumed.after(.role(agent)).write.isEmpty)
        let cleared = resumed.after(.role(nil))
        #expect(cleared.write == [.role(nil)])
        let again = NiruxCloud.Runner.resuming(journal + [.init(seq: 2, data: .role(nil))], at: []).runner
        #expect(again.after(.role(nil)).write.isEmpty)
        #expect(again.after(.role(agent)).write == [.role(agent)])
    }

    @Test func changingACharacterOfflineKeepsOnlyTheLatestBehindTheEntryInFlight() {
        let line = NiruxCloudLineTests.line().after(.agent(.role(agent)))
            .after(.agent(.role(nil))).after(.agent(.role(.init(.lead))))
        #expect(line.kept.map(\.data) == [.role(agent), .role(.init(.lead))])
    }

    private func restoredLine() throws -> NiruxCloud.Line {
        let line = NiruxCloudLineTests.line().after(.started(taskID: "task_1"))
        return try JSONDecoder().decode(NiruxCloud.Line.self, from: JSONEncoder().encode(line))
            .after(.launched(keys: UUID()))
    }

    @Test func anIdleJournalCanPublishItsRoleWithoutAnnouncingAnotherTerminal() throws {
        let line = try restoredLine()
        #expect(line.after(.agent(.role(agent))) == line)
        let read = line.after(.readRole([.init(seq: 1, data: .status("idle"))]))
        let changed = read.after(.agent(.speaks(7))).after(.agent(.status(.working)))
            .after(.agent(.role(agent))).after(.agent(.role(agent)))
        #expect(changed.kept.map(\.data) == [.role(agent)])
        #expect(changed.runner == nil)
    }

    @Test func readingTheRoleAloneLeavesPermissionsAndAnswersForTheOriginalRunner() throws {
        let restored = try restoredLine()
        var journal: [NiruxCloud.Entry] = [
            .init(seq: 1, data: .role(agent)),
            .init(seq: 2, data: .permissionRequested(wait: "p", tool: "Read", summary: "file")),
            .init(seq: 3, data: .permissionAnswered(wait: "p", allow: false))
        ]
        let waiting = restored.after(.readRole(journal))
        #expect(waiting.runner == nil && waiting.step == .resume)
        #expect(waiting.after(.agent(.role(agent))) == waiting)
        #expect(waiting.after(.agent(.waits(at: []))) == waiting)
        let changed = waiting.after(.agent(.role(nil)))
        #expect(changed.kept.map(\.data) == [.role(nil)])
        let key = try #require(changed.kept.first?.key)
        let written = changed.after(.wrote(key))
        #expect(!written.needsRoleRead && written.runner == nil)
        #expect(written.after(.agent(.role(nil))) == written)
        journal.append(.init(seq: 4, data: .role(nil)))
        let resumed = written.after(.resumed(journal, at: [.init(name: "p", permission: .init(tool: "Read", summary: "file"))]))
        #expect(resumed.runner?.toGive == [.init(seq: 3, stop: "p", reply: .permission(allow: false))])
        #expect(resumed.after(.agent(.role(nil))).kept.isEmpty)
    }

    @Test func theJournalNamesTheCharacterAndClearsItWithAnExplicitNull() throws {
        for role in [agent, .init(.lead), nil] {
            let entry = NiruxCloud.EntryData.role(role)
            let json = try JSONEncoder().encode(entry)
            let object = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
            #expect(object["type"] as? String == "task.role")
            let data = try #require(object["data"] as? [String: Any])
            if role == nil { #expect(data["role"] is NSNull) }
            #expect(try JSONDecoder().decode(NiruxCloud.EntryData.self, from: json) == entry)
        }
    }

    @Test func aPhoneCanReadTasksWithOrWithoutACharacterItKnows() throws {
        func task(_ role: String) throws -> NiruxCloud.TaskSummary {
            let json = #"{"id":"task_1","title":"Books","owner":"mac","wanted":"mac"\#(role)}"#
            return try JSONDecoder().decode(NiruxCloud.TaskSummary.self, from: Data(json.utf8))
        }
        #expect(try task("").role == nil)
        #expect(try task(#","role":{"kind":"lead"}"#).matches("books lead"))
        #expect(try task(#","role":{"kind":"agent","character":{"shape":"shield","light":"coral"}}"#).role == agent)
        #expect(try task(#","role":{"kind":"agent","character":{"shape":"future","light":"sky"}}"#).role == .init(.agent))
        #expect(try task(#","role":{"kind":"future"}"#).role == nil)
    }
}
