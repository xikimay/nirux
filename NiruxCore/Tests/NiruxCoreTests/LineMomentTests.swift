import Foundation
@testable import NiruxCore
import Testing

struct LineMomentTests {
    static let file = "/repo/Sources/Util/Keychain.swift"
    static let written = "        if let state = Persistence.stateDirectoryOverride(in: environment) {"
    static let at = "2026-11-29T03:05:12.345Z"
    // swiftlint:disable:next force_try
    static let time = try! Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(at)

    static func line(_ object: [String: Any]) -> String {
        // swiftlint:disable:next force_try
        String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
    }

    static func prompt(_ text: String) -> String {
        line(["type": "user", "uuid": UUID().uuidString, "message": ["role": "user", "content": text]])
    }

    static func toolResult() -> String {
        line([
            "type": "user", "uuid": UUID().uuidString,
            "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "t", "content": "ok"]]]
        ])
    }

    static func reply(_ block: [String: Any], uuid: String = UUID().uuidString, at time: String = at, sidechain: Bool = false) -> String {
        line([
            "type": "assistant", "uuid": uuid, "timestamp": time, "isSidechain": sidechain,
            "message": ["role": "assistant", "content": [block]]
        ])
    }

    static func said(_ text: String) -> [String: Any] { ["type": "text", "text": text] }
    static func thought(_ text: String) -> [String: Any] { ["type": "thinking", "thinking": text, "signature": "s"] }
    static func call(_ name: String, _ input: [String: Any]) -> [String: Any] { ["type": "tool_use", "id": "t", "name": name, "input": input] }
    static func edit(_ new: String, old: String = "let a = 1") -> [String: Any] {
        call("Edit", ["file_path": file, "old_string": old, "new_string": new])
    }

    /// A command that holds the line without writing it.
    static var mention: [String: Any] { call("Bash", ["command": "grep -n -F '\(written)' \(path)"]) }

    static let path = "Sources/Util/Keychain.swift"

    static let roots = ["/repo", "/elsewhere/repo.feat"]

    func search(_ lines: [String], target: String = Self.written, before: Date? = Self.time + 3600) -> LineMomentSearch {
        var search = LineMomentSearch(targets: [.init(line: 23, text: target, path: Self.path, before: before)], roots: Self.roots)
        for line in lines { search.consume(line: Data(line.utf8)) }
        return search
    }

    @Test func aLineIsFoundAtTheEditThatWroteItWithTheWordsJustBefore() {
        let found = search([
            Self.prompt("Address the Lead's review"),
            Self.reply(Self.thought("Tests may not set NIRUX_STATE_DIR, so the item gets keyed on the state folder.")),
            Self.reply(Self.said("Keying the Keychain item on the state folder.")),
            Self.reply(Self.edit(Self.written.trimmingCharacters(in: .whitespaces)), uuid: "w1"),
            Self.toolResult()
        ]).found
        #expect(found[23] == LineMoment(
            messageID: "w1", time: Self.time, quote: "Keying the Keychain item on the state folder.", quoteIsThinking: false
        ))
    }

    @Test func wordsBelongToTheirTurnAndThinkingCountsWhenItCameLast() {
        let silent = search([
            Self.prompt("one"), Self.reply(Self.said("Words of the first turn.")), Self.toolResult(),
            Self.prompt("two"), Self.reply(Self.call("Write", ["file_path": Self.file, "content": "import Foundation\n" + Self.written]))
        ]).found[23]
        #expect(silent?.quote == nil)
        let thinking = search([
            Self.prompt("one"), Self.reply(Self.said("Looking.")), Self.reply(Self.thought("The state folder keys it.")),
            Self.reply(Self.edit(Self.written))
        ]).found[23]
        #expect(thinking?.quote == "The state folder keys it." && thinking?.quoteIsThinking == true)
    }

    @Test func aWriteAfterTheCommitOrAnEditThatKeptTheLineDoesNotCount() {
        #expect(search([Self.prompt("p"), Self.reply(Self.edit(Self.written))], before: Self.time - 3600).found.isEmpty)
        #expect(search([Self.prompt("p"), Self.reply(Self.edit(Self.written + "\n    return nil", old: Self.written))]).found.isEmpty)
        #expect(search([Self.prompt("p"), Self.reply(Self.edit(Self.written))], before: nil).found[23] != nil)
    }

    @Test func theFirstWriteIsKeptAndACommandThatOnlyHoldsTheLineIsNoWrite() {
        let found = search([
            Self.prompt("one"), Self.reply(Self.edit(Self.written), uuid: "first", at: "2026-11-29T01:00:00.000Z"), Self.toolResult(),
            Self.prompt("two"), Self.reply(Self.edit(Self.written), uuid: "second", at: "2026-11-29T02:00:00.000Z"), Self.toolResult(),
            Self.prompt("three"), Self.reply(Self.mention, uuid: "grep")
        ]).found[23]
        #expect(found?.messageID == "first" && found?.turns == 2)
        let elsewhere = [
            "grep -n -F '\(Self.written)' \(Self.path) | tee /tmp/hits.txt",
            "python3 -c \"assert '\(Self.written)' in open('\(Self.path)').read(); open('/tmp/ok', 'w')\"",
            "printf '%s\\n' '\(Self.written)' > /tmp/Keychain.swift.out # \(Self.path)"
        ]
        for command in [Self.mention] + elsewhere.map({ Self.call("Bash", ["command": $0]) }) {
            #expect(search([Self.prompt("one"), Self.reply(command)]).found.isEmpty, "\(command)")
        }
        let redirect = Self.call("Bash", ["command": "printf '%s\\n' '\(Self.written)' >> \(Self.path)"])
        #expect(search([Self.prompt("one"), Self.reply(redirect, uuid: "printf")]).found[23]?.messageID == "printf")
    }

    @Test func aLineIsFoundOnlyWhole() {
        #expect(search([Self.prompt("p"), Self.reply(Self.edit(Self.written + " // and more"))]).found.isEmpty)
        let shorter = String(Self.written.dropLast(2))
        #expect(search([Self.prompt("p"), Self.reply(Self.edit(Self.written))], target: shorter).found.isEmpty)
        // An edit that only took words out of the line wrote it.
        let edit = Self.edit(Self.written, old: "        public " + Self.written.trimmingCharacters(in: .whitespaces))
        #expect(search([Self.prompt("p"), Self.reply(edit, uuid: "trim")]).found[23]?.messageID == "trim")
    }

    @Test func aScriptQuotingTheLineWithEscapesFindsIt() {
        let target = #"let name = "a\nb" + suffix"#
        let code = #"await edit('Sources/Util/Keychain.swift', 'x', 'let name = \"a\\nb\" + suffix\nreturn name')"#
        let found = search([Self.prompt("p"), Self.reply(Self.call("REPL", ["code": code]), uuid: "script")], target: target).found[23]
        #expect(found?.messageID == "script")
        // In a file's own text, `\n` is code, in a heredoc too.
        let edited = search([Self.prompt("p"), Self.reply(Self.edit(target), uuid: "edit")], target: target).found[23]
        #expect(edited?.messageID == "edit")
        let heredoc = Self.call("Bash", ["command": "cat > \(Self.path) <<'EOF'\nimport Foundation\n\(target)\nEOF"])
        #expect(search([Self.prompt("p"), Self.reply(heredoc, uuid: "cat")], target: target).found[23]?.messageID == "cat")
    }

    @Test func aScriptCanWriteBothWholeAndQuotedLinesInOneCall() {
        let quoted = "let secondValue = 42"
        let target = [Self.written, quoted, quoted + "0"].enumerated().map {
            LineMomentSearch.Target(line: $0.offset, text: $0.element, path: Self.path, before: nil)
        }
        let script = "cat >> \(Self.path) <<'END'\n\(Self.written)\nEND\nprintf '%s' '\(quoted)' >> \(Self.path)"
        var search = LineMomentSearch(targets: target, roots: Self.roots)
        search.consume(line: Data(Self.reply(Self.call("Bash", ["command": script])).utf8))
        #expect(Set(search.found.keys) == [0, 1])
    }

    @Test func aScriptWritingThroughAVariableOrATemplateIsAWrite() {
        let writes = [
            "const f = '/repo/\(Self.path)'; await edit(f, 'x', '\(Self.written)')",
            "await write(`${W}/\(Self.path)`, '\(Self.written)')",
            "p = Path('\(Self.path)'); p.write_text('\(Self.written)')"
        ]
        for code in writes {
            #expect(search([Self.prompt("p"), Self.reply(Self.call("REPL", ["code": code]), uuid: "s")]).found[23]?.messageID == "s", "\(code)")
        }
        let others = [
            "const text = await file('/repo/\(Self.path)').text(); console.log('\(Self.written)')",
            "await edit('/repo/packages/a/\(Self.path)', 'x', '\(Self.written)')"
        ]
        for code in others {
            #expect(search([Self.prompt("p"), Self.reply(Self.call("REPL", ["code": code]))]).found.isEmpty, "\(code)")
        }
    }

    @Test func onlyCallsNamingTheFileLongEnoughLinesAndTheMainConversationAreRead() {
        let others = [
            "/repo/Other.swift", "/repo/Sources/Other/Keychain.swift", "/repo/MySources/Util/Keychain.swift",
            "/repo/packages/a/Sources/Util/Keychain.swift", "/unknown/checkout/Sources/Util/Keychain.swift"
        ]
        for other in others {
            #expect(search([Self.prompt("p"), Self.reply(Self.call("Write", ["file_path": other, "content": Self.written]))]).found.isEmpty)
        }
        let worktree = Self.call("Write", ["file_path": "/elsewhere/repo.feat/" + Self.path, "content": Self.written])
        #expect(search([Self.prompt("p"), Self.reply(worktree)]).found[23] != nil)
        #expect(search([Self.prompt("p"), Self.reply(Self.edit("    return nil"))], target: "    return nil").found.isEmpty)
        #expect(search([Self.prompt("p"), Self.reply(Self.edit(Self.written), sidechain: true)]).found.isEmpty)
    }

    @Test func aMomentTakesThePullRequestLinkedFirstAfterIt() {
        let link = { (number: Int) in
            Self.line(["type": "pr-link", "prNumber": number, "prUrl": "https://github.com/o/r/pull/\(number)", "sessionId": "s"])
        }
        // Claude links a pull request after each push: the write's is the next one.
        let found = search([link(970), Self.prompt("review"), Self.reply(Self.edit(Self.written)), Self.toolResult(), link(983), link(984)])
        #expect(found.found[23]?.pullRequest?.number == 983 && found.pullRequests.map(\.number) == [970, 983, 984])
        // None after it: the session's only one, else none.
        #expect(search([link(970), Self.prompt("p"), Self.reply(Self.edit(Self.written))]).found[23]?.pullRequest?.number == 970)
        let two = search([link(970), link(971), Self.prompt("p"), Self.reply(Self.edit(Self.written))]).found[23]
        #expect(two != nil && two?.pullRequest == nil)
    }

    @Test func aFailedEditWroteNothingAndAFailedScriptCountsOnlyAlone() {
        func result(failed: Bool) -> String {
            Self.line(["type": "user", "uuid": UUID().uuidString, "message": ["role": "user", "content": [
                ["type": "tool_result", "tool_use_id": "t", "content": failed ? "String to replace not found in file." : "ok", "is_error": failed]
            ]]])
        }
        #expect(search([Self.prompt("p"), Self.reply(Self.edit(Self.written)), result(failed: true)]).found.isEmpty)
        // It may have written before it threw.
        let script = Self.call("REPL", ["code": "await edit('/repo/\(Self.path)', 'x', '\(Self.written)'); throw new Error('a test failed')"])
        #expect(search([Self.prompt("p"), Self.reply(script, uuid: "s"), result(failed: true)]).found[23]?.messageID == "s")
        let again = search([
            Self.prompt("p"), Self.reply(script, uuid: "s"), result(failed: true),
            Self.prompt("again"), Self.reply(Self.edit(Self.written), uuid: "e"), result(failed: false)
        ])
        #expect(again.found[23]?.messageID == "e")
    }

    @Test func aScriptsEditDoesNotWriteTheTextItKeepsOrReplaces() {
        let keeps = "await edit('/repo/\(Self.path)', '\(Self.written)', '\(Self.written)\\n        return state')"
        let removes = "await edit('/repo/\(Self.path)', [['\(Self.written)', '']])"
        for code in [keeps, removes] {
            #expect(search([Self.prompt("p"), Self.reply(Self.call("REPL", ["code": code]))]).found.isEmpty, "\(code)")
        }
    }

    @Test func theSessionsTitlesAndPullRequestAreRead() {
        let found = search([
            Self.line(["type": "ai-title", "aiTitle": "Cloud token", "sessionId": "s"]),
            Self.line(["type": "pr-link", "prNumber": 970, "prUrl": "https://github.com/o/r/pull/970", "sessionId": "s"])
        ])
        #expect(found.title == "Cloud token" && found.pullRequests.first?.number == 970)
        var named = found
        named.consume(line: Data(Self.line(["type": "custom-title", "customTitle": "Cloud connect", "sessionId": "s"]).utf8))
        #expect(named.title == "Cloud connect" && named.pullRequests.first?.url == "https://github.com/o/r/pull/970")
    }

    @Test func aLongReadStopsOnceCancelled() throws {
        let space = FileManager.default.temporaryDirectory.appendingPathComponent("moment-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: space, withIntermediateDirectories: true)
        let transcript = space.appendingPathComponent("t.jsonl")
        let filler = Self.line(["type": "progress", "data": String(repeating: "x", count: 1000)])
        let lines = Array(repeating: filler, count: 1500) + [Self.prompt("p"), Self.reply(Self.edit(Self.written))]
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: transcript)
        let archive = ConversationArchive(spaceFolder: space)
        let search = LineMomentSearch(targets: [.init(line: 23, text: Self.written, path: Self.path, before: nil)], roots: Self.roots)
        #expect(archive.read(sessionID: UUID().uuidString, transcriptPath: transcript.path, into: search)?.found[23] != nil)
        var asked = 0
        #expect(archive.read(sessionID: UUID().uuidString, transcriptPath: transcript.path, into: search, isCancelled: {
            asked += 1
            return asked > 1
        }) == nil)
    }

    @Test func aMomentsModelAndContextAreRead() {
        let usage: [String: Any] = ["input_tokens": 3, "cache_creation_input_tokens": 1_200, "cache_read_input_tokens": 80_000, "output_tokens": 50]
        var context = MomentContext(messageID: "w1")
        for line in [
            Self.reply(Self.said("Before."), uuid: "w0"),
            Self.line(["type": "assistant", "uuid": "w1", "message": ["role": "assistant", "model": "claude-opus-5-5", "usage": usage, "content": []]])
        ] { context.consume(line: Data(line.utf8)) }
        #expect(context.model == "claude-opus-5-5" && context.contextTokens == 81_253)
    }

    @Test func aKeptCopyIsReadLikeItsTranscript() throws {
        let space = FileManager.default.temporaryDirectory.appendingPathComponent("moment-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: space, withIntermediateDirectories: true)
        let transcript = space.appendingPathComponent("t.jsonl")
        let lines = [Self.prompt("p"), Self.reply(Self.said("Why.")), Self.reply(Self.edit(Self.written), uuid: "w1")]
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: transcript)
        try FileManager.default.setAttributes([.modificationDate: Date() - 7200], ofItemAtPath: transcript.path)
        let archive = ConversationArchive(spaceFolder: space)
        let sessionID = "5d0c2a52-7a8e-4b5f-9a43-1f2e3d4c5b6a"
        _ = archive.update([.init(sessionID: sessionID, path: transcript.path)], now: Date())

        let target = LineMomentSearch.Target(line: 23, text: Self.written, path: Self.path, before: nil)
        let read = archive.read(sessionID: sessionID, into: LineMomentSearch(targets: [target], roots: Self.roots))
        #expect(read?.found[23]?.quote == "Why.")
        #expect(archive.read(sessionID: UUID().uuidString, into: LineMomentSearch()) == nil)

        // The transcript once it changed since its copy; the copy once it's gone.
        let later = "let later = Persistence.stateDirectoryOverride(in: other)"
        let search = LineMomentSearch(targets: [
            .init(line: 23, text: Self.written, path: Self.path, before: nil), .init(line: 30, text: later, path: Self.path, before: nil)
        ], roots: Self.roots)
        #expect(archive.read(sessionID: sessionID, transcriptPath: transcript.path, into: search)?.found.keys.sorted() == [23])
        #expect(archive.read(sessionID: sessionID, transcriptPath: transcript.path, into: search, isCancelled: { true }) == nil)
        // A damaged copy as old as its transcript: the transcript.
        let copy = space.appendingPathComponent("conversations/\(sessionID).jsonl.lzfse")
        let kept = try Data(contentsOf: copy)
        let keptDate = try #require(try copy.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        try Data("damaged".utf8).write(to: copy)
        try FileManager.default.setAttributes([.modificationDate: keptDate], ofItemAtPath: copy.path)
        #expect(archive.read(sessionID: sessionID, into: LineMomentSearch()) == nil)
        #expect(archive.read(sessionID: sessionID, transcriptPath: transcript.path, into: search)?.found.keys.sorted() == [23])
        try kept.write(to: copy)
        try FileManager.default.setAttributes([.modificationDate: keptDate], ofItemAtPath: copy.path)
        let handle = try FileHandle(forWritingTo: transcript)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((Self.prompt("again") + "\n" + Self.reply(Self.edit(later)) + "\n").utf8))
        try handle.close()
        #expect(archive.read(sessionID: sessionID, transcriptPath: transcript.path, into: search)?.found.keys.sorted() == [23, 30])
        try FileManager.default.removeItem(at: transcript)
        #expect(archive.read(sessionID: sessionID, transcriptPath: transcript.path, into: search)?.found.keys.sorted() == [23])
        #expect(archive.read(sessionID: UUID().uuidString, transcriptPath: transcript.path, into: search) == nil)

        // Written out again for a resume: the conversation's lines, private.
        #expect(archive.restore(sessionID: sessionID, to: transcript))
        #expect(try String(contentsOf: transcript, encoding: .utf8) == lines.joined(separator: "\n") + "\n")
        #expect(try FileManager.default.attributesOfItem(atPath: transcript.path)[.posixPermissions] as? Int == 0o600)
        #expect(!archive.restore(sessionID: UUID().uuidString, to: space.appendingPathComponent("none.jsonl")))
        #expect(!FileManager.default.fileExists(atPath: space.appendingPathComponent("none.jsonl").path))
        // A copy that can't be read whole leaves what was there.
        try Data("kept".utf8).write(to: transcript)
        #expect(!archive.restore(sessionID: UUID().uuidString, to: transcript))
        #expect(try String(contentsOf: transcript, encoding: .utf8) == "kept")
    }

    /// A reply's time, with a fraction or none, as ISO8601FormatStyle with
    /// fractions reads it.
    @Test func aReplyTimeIsReadAsTheFractionalStyleReadsIt() {
        var random = SeededRandom(state: 3)
        let style = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        for _ in 0..<5_000 {
            let fraction = (0..<Int.random(in: 0...7, using: &random)).map { _ in String(Int.random(in: 0...9, using: &random)) }.joined()
            let fields = [Int.random(in: 1900...2200, using: &random), Int.random(in: 1...13, using: &random), Int.random(in: 1...31, using: &random),
                          Int.random(in: 0...24, using: &random), Int.random(in: 0...59, using: &random), Int.random(in: 0...60, using: &random)]
            let text = String(format: "%04ld-%02ld-%02ldT%02ld:%02ld:%02ld", fields[0], fields[1], fields[2], fields[3], fields[4], fields[5])
                + (fraction.isEmpty ? "" : "." + fraction) + "Z"
            #expect(LineMomentSearch.parseTimestamp(text) == (try? style.parse(text)), "\(text)")
        }
    }
}
