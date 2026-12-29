import Foundation
@testable import NiruxCore
import Testing

struct ConversationArchiveTests {
    static let sessionID = "5d0c2a52-7a8e-4b5f-9a43-1f2e3d4c5b6a"
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    static let lines = [
        #"{"type":"custom-title","customTitle":"Cloud connect","sessionId":"s"}"#,
        #"{"parentUuid":null,"uuid":"u1","type":"user","message":{"role":"user","content":"Keep the token in the Keychain."}}"#,
        #"{"type":"api-request-blob","blob":"\#(String(repeating: "x", count: 4096))"}"#,
        #"{"parentUuid":"u1","uuid":"a1","type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"The token goes to the Keychain/login item."}]}}"#,
        #"{"parentUuid":"a1","uuid":"t1","type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"x","content":"ok"}]},"toolUseResult":{"stdout":"\#(String(repeating: "y", count: 4096))"}}"#,
        #"{"type":"queue-operation","operation":"enqueue"}"#,
        #"{"parentUuid":"t1","uuid":"at1","type":"attachment","attachment":{"type":"hook"}}"#,
        #"{"type":"pr-link","prNumber":970,"sessionId":"s"}"#,
        "not json"
    ]

    func spaceFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("archive-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func transcript(in folder: URL, modified: Date, lines: [String] = Self.lines) throws -> ConversationArchive.Transcript {
        let url = folder.appendingPathComponent("transcript-\(UUID().uuidString).jsonl")
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
        try setModified(url, modified)
        return .init(sessionID: Self.sessionID, path: url.path)
    }

    func setModified(_ url: URL, _ date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    func modified(_ url: URL) throws -> Date {
        try #require(FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)
    }

    func copiedLines(_ url: URL) throws -> [[String: Any]] {
        let data = try (Data(contentsOf: url) as NSData).decompressed(using: .lzfse) as Data
        return try String(decoding: data, as: UTF8.self).split(separator: "\n").map {
            try #require(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
    }

    @Test func aQuietTranscriptIsCopiedWithItsChainTitlesAndPullRequestOnly() throws {
        let space = try spaceFolder()
        let archive = ConversationArchive(spaceFolder: space)
        let source = try transcript(in: space, modified: Self.now - 2 * 3600)

        let pass = archive.update([source], now: Self.now)

        #expect(pass.copied == [Self.sessionID])
        let url = try #require(archive.copyURL(sessionID: Self.sessionID))
        let lines = try copiedLines(url)
        #expect(lines.map { $0["type"] as? String } == ["custom-title", "user", "assistant", "user", "attachment", "pr-link"])
        #expect(lines.allSatisfy { $0["toolUseResult"] == nil })
        let reply = try #require((lines[2]["message"] as? [String: Any])?["content"] as? [[String: Any]])
        #expect(reply.first?["text"] as? String == "The token goes to the Keychain/login item.")
        #expect(try modified(url) == modified(URL(fileURLWithPath: source.path)))
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        let folderAttributes = try FileManager.default.attributesOfItem(atPath: archive.folder.path)
        #expect(folderAttributes[.posixPermissions] as? Int == 0o700)
    }

    @Test func aCopyIsMadeAgainOnlyWhenItsTranscriptChanged() throws {
        let space = try spaceFolder()
        let archive = ConversationArchive(spaceFolder: space)
        let source = try transcript(in: space, modified: Self.now - 2 * 3600)
        #expect(archive.update([source], now: Self.now).copied == [Self.sessionID])
        #expect(archive.update([source], now: Self.now + 3600).copied.isEmpty)

        try transcript(in: space, modified: Self.now, lines: Array(Self.lines.prefix(2))).path
            .withCString { _ = rename($0, source.path) }
        #expect(archive.update([source], now: Self.now + 1800).copied.isEmpty)
        #expect(archive.update([source], now: Self.now + 3600).copied == [Self.sessionID])
        let url = try #require(archive.copyURL(sessionID: Self.sessionID))
        #expect(try copiedLines(url).count == 2)
    }

    @Test func aTranscriptStillWrittenOrPastTheRetentionIsNotCopied() throws {
        let space = try spaceFolder()
        let archive = ConversationArchive(spaceFolder: space)
        let recent = try transcript(in: space, modified: Self.now - 3599)
        let ancient = try transcript(in: space, modified: Self.now - ConversationArchive.defaultRetention - 1)
        let pass = archive.update([recent, ancient], now: Self.now)
        #expect(pass.copied.isEmpty && pass.failed.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: archive.folder.path))
    }

    @Test func onlySessionIdsNameCopiesAndLinksAreNeverRead() throws {
        let space = try spaceFolder()
        let archive = ConversationArchive(spaceFolder: space)
        let source = try transcript(in: space, modified: Self.now - 2 * 3600)
        let link = space.appendingPathComponent("link.jsonl")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: source.path)
        let pass = archive.update([
            .init(sessionID: "../escape", path: source.path),
            .init(sessionID: Self.sessionID, path: link.path)
        ], now: Self.now)
        #expect(pass.copied.isEmpty && pass.failed.isEmpty)
        #expect(archive.copyURL(sessionID: Self.sessionID.uppercased()) == archive.copyURL(sessionID: Self.sessionID))
    }

    @Test func aChainLineFoundationCantParseIsKeptWhole() throws {
        let space = try spaceFolder()
        let archive = ConversationArchive(spaceFolder: space)
        let cut = #"{"parentUuid":"u1","uuid":"x1","type":"user","message":{"role":"user","content":"ab\ud83d"}}"#
        let source = try transcript(in: space, modified: Self.now - 2 * 3600, lines: [
            Self.lines[1], cut, #"{"type":"queue-operation","content":"\ud83d"}"#
        ])
        #expect(archive.update([source], now: Self.now).copied == [Self.sessionID])
        let url = try #require(archive.copyURL(sessionID: Self.sessionID))
        let data = try (Data(contentsOf: url) as NSData).decompressed(using: .lzfse) as Data
        #expect(String(decoding: data, as: UTF8.self) == Self.lines[1] + "\n" + cut + "\n")
    }

    @Test func archiveLinesCrossChunksAndKeepOnlyTerminatedLines() throws {
        struct Lines: TranscriptLineParser {
            var rows: [Data] = []
            mutating func consume(line: Data) { rows.append(line) }
        }
        let space = try spaceFolder()
        defer { try? FileManager.default.removeItem(at: space) }
        let archive = ConversationArchive(spaceFolder: space)
        try FileManager.default.createDirectory(at: archive.folder, withIntermediateDirectories: true)
        let path = try #require(archive.copyURL(sessionID: Self.sessionID))
        let rows = [Data(repeating: 65, count: (1 << 20) - 1), Data(), Data(repeating: 66, count: (3 << 20) + 7)]
        var data = Data()
        for row in rows { data.append(row); data.append(10) }
        data.append(67)
        try (data as NSData).compressed(using: .lzfse).write(to: path)
        #expect(archive.read(sessionID: Self.sessionID, into: Lines())?.rows == rows)
    }

    @Test func aReadThatKeepsNothingDoesNotEndTheCopy() throws {
        let space = try spaceFolder()
        let archive = ConversationArchive(spaceFolder: space)
        // Longer than one read: the first keeps nothing.
        let filler = #"{"type":"api-request-blob","blob":""# + String(repeating: "x", count: 17 << 20) + #""}"#
        let source = try transcript(in: space, modified: Self.now - 2 * 3600, lines: [filler, Self.lines[1]])

        #expect(archive.update([source], now: Self.now).copied == [Self.sessionID])
        let url = try #require(archive.copyURL(sessionID: Self.sessionID))
        #expect(try copiedLines(url).map { $0["uuid"] as? String } == ["u1"])
    }

    @Test func aShorterRetentionKeepsCopiesLessAndNoneAtZero() throws {
        let space = try spaceFolder()
        let week = ConversationArchive(spaceFolder: space, retention: 7 * 86_400)
        let source = try transcript(in: space, modified: Self.now - 2 * 3600)
        #expect(week.update([source], now: Self.now).copied == [Self.sessionID])
        #expect(week.update([], now: Self.now - 2 * 3600 + 7 * 86_400).deleted == 1)

        let none = ConversationArchive(spaceFolder: space, retention: 0)
        let pass = none.update([source], now: Self.now)
        #expect(pass.copied.isEmpty && pass.failed.isEmpty)
    }

    @Test func aCopyThatCantBeWrittenFailsAndLeavesNothing() throws {
        let space = try spaceFolder()
        let archive = ConversationArchive(spaceFolder: space)
        let source = try transcript(in: space, modified: Self.now - 2 * 3600)
        try FileManager.default.createDirectory(at: archive.folder, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: archive.folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: archive.folder.path) }

        let pass = archive.update([source], now: Self.now)

        #expect(pass.failed == [Self.sessionID] && pass.copied.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: archive.folder.path).isEmpty)
    }

    @Test func aMovedSessionsCopyIsDeletedById() throws {
        let space = try spaceFolder()
        let archive = ConversationArchive(spaceFolder: space)
        _ = archive.update([try transcript(in: space, modified: Self.now - 2 * 3600)], now: Self.now)
        try Data("messages".utf8).write(to: #require(archive.messagesURL(sessionID: Self.sessionID)))
        #expect(archive.delete(sessionIDs: ["not-a-session", Self.sessionID]) == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: archive.folder.path).isEmpty)
    }

    @Test func theCopiesAreCountedAndAllGoAtOnce() throws {
        let archive = ConversationArchive(spaceFolder: try spaceFolder())
        #expect(archive.usage() == .init())
        _ = archive.update([try transcript(in: archive.folder.deletingLastPathComponent(), modified: Self.now - 2 * 3600)], now: Self.now)
        let copy = try #require(archive.copyURL(sessionID: Self.sessionID))
        let size = try #require(FileManager.default.attributesOfItem(atPath: copy.path)[.size] as? Int)
        let leftover = archive.folder.appendingPathComponent(".5d0c2a52.jsonl.lzfse.1a2b3c4d.tmp")
        try Data("cut".utf8).write(to: leftover)
        let messages = Data("messages".utf8)
        try messages.write(to: #require(archive.messagesURL(sessionID: Self.sessionID)))
        #expect(archive.usage() == .init(conversations: 1, bytes: Int64(size + messages.count)))
        try messages.write(to: #require(archive.messagesURL(sessionID: UUID().uuidString)))
        #expect(archive.usage() == .init(conversations: 2, bytes: Int64(size + 2 * messages.count)), "not copied yet")
        #expect(archive.deleteAll() == 1)
        #expect(!FileManager.default.fileExists(atPath: archive.folder.path))
    }

    @Test func copiesPastTheRetentionAreDeleted() throws {
        let space = try spaceFolder()
        let archive = ConversationArchive(spaceFolder: space)
        _ = archive.update([try transcript(in: space, modified: Self.now - 2 * 3600)], now: Self.now)
        let messages = try #require(archive.messagesURL(sessionID: Self.sessionID))
        try Data("messages".utf8).write(to: messages)
        #expect(archive.update([], now: Self.now - 2 * 3600 + ConversationArchive.defaultRetention - 1).deleted == 0)
        #expect(FileManager.default.fileExists(atPath: messages.path))
        #expect(archive.update([], now: Self.now - 2 * 3600 + ConversationArchive.defaultRetention).deleted == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: archive.folder.path).isEmpty)
    }

    @Test func whatACutCopyLeftIsDeletedAnHourAfterItsLastChange() throws {
        let archive = ConversationArchive(spaceFolder: try spaceFolder())
        try FileManager.default.createDirectory(at: archive.folder, withIntermediateDirectories: true)
        let leftover = archive.folder.appendingPathComponent(".5d0c2a52.jsonl.lzfse.1a2b3c4d.tmp")
        try Data().write(to: leftover)
        // A copy under way already has its transcript's time, and with it its creation.
        try setModified(leftover, Date() - 2 * 3600)
        #expect(archive.update([], now: Date()).deleted == 0)
        #expect(archive.update([], now: Date() + 3601).deleted == 1)
        #expect(!FileManager.default.fileExists(atPath: leftover.path))
    }

    /// A key or a type spelled with an escape is kept as Foundation reads it.
    @Test func aLineWithAnEscapedKeyOrTypeIsKeptAsFoundationReadsIt() {
        var lines = ConversationLines()
        let escapedUUID = #"{"type":"progress","\u0075uid":"u1"}"#
        let escapedType = #"{"type":"\u0073ummary","text":"s"}"#
        let other = #"{"type":"progress","data":"\u0041"}"#
        for line in [escapedUUID, escapedType, other] { lines.consume(line: Data(line.utf8)) }
        #expect(String(decoding: lines.kept, as: UTF8.self) == escapedUUID + "\n" + escapedType + "\n")
    }
}
