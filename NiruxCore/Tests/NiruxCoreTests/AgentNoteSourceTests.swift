import Foundation
@testable import NiruxCore
import Testing

struct AgentNoteSourceTests {
    @Test func theDeliveredWakeNamesItsReasonOrPeer() {
        let own = AgentWake(at: 50, reason: "harvest")
        let look = AgentWake(at: 60, reason: "deliveries", every: .morning)
        let question = AgentQuestion(id: "q", to: "orchard", toName: "Orchard", agentUUID: nil, subject: "Pears", fields: [],
                                     askedAt: 60, waitsForUser: false)
        func context(_ talk: AgentWake.Talk, peer: String?) -> String? {
            AgentNoteSource.Context(wake: .talk(talk, at: 70), peer: peer)?.words
        }
        #expect(AgentNoteSource.Context(wake: own, peer: nil)?.words == "during the wake for “harvest”")
        #expect(AgentNoteSource.Context(wake: look, peer: nil)?.words == "while keeping an eye on “deliveries”")
        #expect(context(.question(question, from: "grove"), peer: "Grove") == "while answering “Grove”")
        #expect(context(.outcome(question, .answered([])), peer: "Orchard") == "while following up on “Orchard”’s answer")
        #expect(context(.outcome(question, .noAnswer), peer: "Orchard") == nil)
        #expect(context(.question(question, from: "gone"), peer: nil) == nil)
    }

    @Test func receiptsLoseDeletedNotesAndKeepTheNewestWrites() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("memory")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func note(_ name: String, at time: TimeInterval) throws -> AgentNoteSource.Revision {
            let file = folder.appendingPathComponent(name)
            let bytes = Data(name.utf8)
            try bytes.write(to: file)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: time)], ofItemAtPath: file.path)
            let revision = try #require(AgentNoteSource.Revision(file: file, bytes: bytes))
            try AgentNoteSource(revision: revision, sessionID: "one", agentName: "Vale", context: nil, filePath: file.path).save(in: root)
            return revision
        }
        let gone = try note("gone.md", at: 400)
        try FileManager.default.removeItem(at: folder.appendingPathComponent("gone.md"))
        let newest = try note("newest.md", at: 300)
        let oldest = try note("oldest.md", at: 100)
        let middle = try note("middle.md", at: 200)
        #expect(AgentNoteSource.read(gone, in: root) == nil)
        let offline = root.appendingPathComponent("offline")
        try FileManager.default.moveItem(at: folder, to: offline)
        AgentNoteSource.prune(in: root)
        try FileManager.default.moveItem(at: offline, to: folder)
        let restored = try #require(AgentNoteSource.Revision(file: folder.appendingPathComponent("newest.md"), bytes: Data("newest.md".utf8)))
        #expect(AgentNoteSource.read(restored, in: root)?.sessionID == "one")
        AgentNoteSource.prune(in: root, limit: 2)
        #expect(AgentNoteSource.read(oldest, in: root) == nil)
        #expect(AgentNoteSource.read(middle, in: root) != nil)
        #expect(AgentNoteSource.read(newest, in: root) != nil)
    }

    @Test func theSourceBelongsToOneRevisionAcrossReads() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let state = root.appendingPathComponent("state")
        let file = root.appendingPathComponent("note.md")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data("Twelve pears".utf8)
        try bytes.write(to: file)
        let learned: TimeInterval = 1_796_331_600 - 13 * 3_600
        func setDate(_ time: TimeInterval) throws {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: time)], ofItemAtPath: file.path)
        }
        func revision(_ data: Data) throws -> AgentNoteSource.Revision {
            try #require(AgentNoteSource.Revision(file: file, bytes: data))
        }
        try setDate(learned)
        let first = try revision(bytes)
        #expect(AgentNoteSource.read(first, in: state) == nil)
        let source = AgentNoteSource(revision: first, sessionID: "one", agentName: "Grove", context: nil)
        try source.save(in: state)
        #expect(AgentNoteSource.read(first, in: state) == source)
        let line = source.line(now: learned + 600, timeZone: try #require(TimeZone(identifier: "Europe/Paris")), locale: Locale(identifier: "en_US"))
        #expect(line.hasPrefix("Learned today 9:00") && line.hasSuffix("AM · in a conversation with “Grove”"))
        try setDate(learned + 10)
        #expect(try AgentNoteSource.read(revision(bytes), in: state) == nil)
        let changed = Data("Eleven pears".utf8)
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: changed)
        try handle.close()
        try setDate(learned)
        #expect(try AgentNoteSource.read(revision(changed), in: state) == nil)
        try bytes.write(to: file, options: .atomic)
        try setDate(learned)
        #expect(try AgentNoteSource.read(revision(bytes), in: state) == nil)

        try setDate(learned + 10)
        let second = try revision(bytes)
        let edit = AgentNoteSource(revision: second, sessionID: "two", agentName: "Vale", context: .wake("count pears"))
        try edit.save(in: state)
        try source.save(in: state)
        #expect(AgentNoteSource.read(second, in: state) == edit, "a late write cannot replace a newer receipt")
        let rival = AgentNoteSource(revision: second, sessionID: "three", agentName: "Elm", context: nil)
        try rival.save(in: state)
        try edit.save(in: state)
        #expect(AgentNoteSource.read(second, in: state) == nil, "two writers claim the same revision")
    }
}
