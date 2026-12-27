import Foundation
@testable import NiruxCore
import Testing

/// SplitMix64: the same values for a seed on every run.
struct SeededRandom: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

struct KnowledgeHookTests {
    /// A repository with a brick about its views served, and a worktree.
    struct Space {
        let store: KnowledgeStore
        let checkout: URL
        let anchor: String

        init() throws {
            let root = KnowledgeLocationTestsSupport.resolved(FileManager.default.temporaryDirectory.appendingPathComponent("kh-\(UUID().uuidString)"))
            checkout = root.appendingPathComponent("repo")
            try FileManager.default.createDirectory(at: checkout.appendingPathComponent(".git"), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: checkout.appendingPathComponent("Sources/Views"), withIntermediateDirectories: true)
            anchor = "git:" + checkout.appendingPathComponent(".git").path
            store = KnowledgeStore(spaceFolder: root.appendingPathComponent("space"))
            try store.writeServed(ServedKnowledge(bricks: [
                .init(id: "b-views", sentence: "AppKit rewrites a view's backing layer at each layout.", subject: "backing layer",
                      anchor: anchor, name: "repo", paths: ["Sources/Views/**"], proof: "PR #582"),
                .init(id: "b-model", sentence: "The model never imports AppKit, the core check refuses it.", subject: "core boundary",
                      anchor: anchor, name: "repo", paths: ["Sources/Model/"], proof: "scripts/check-core-boundary.sh")
            ]))
        }

        func path(_ relative: String) -> String { checkout.appendingPathComponent(relative).path }
    }

    static func claudeRead(_ path: String, session: String = "s1", tool: String = "Read", event: String = "PostToolUse") -> [String: Any] {
        ["hook_event_name": event, "session_id": session, "tool_name": tool, "tool_input": ["file_path": path], "cwd": "/"]
    }

    func context(_ answer: KnowledgeHook.Answer) -> String? {
        guard let output = answer.output, let json = try? JSONSerialization.jsonObject(with: output) as? [String: Any],
              let specific = json["hookSpecificOutput"] as? [String: Any], specific["hookEventName"] as? String == "PostToolUse"
        else { return nil }
        return specific["additionalContext"] as? String
    }

    @Test func claudeGetsABrickAfterReadingAFileItConcernsOncePerSession() throws {
        let space = try Space()
        let first = KnowledgeHook.answer(agent: .claude, payload: Self.claudeRead(space.path("Sources/Views/Glass.swift")),
                                         store: space.store, task: "w1", now: 10, macOS: 27)
        let text = try #require(context(first))
        #expect(text.contains("AppKit rewrites a view's backing layer at each layout. (proof: PR #582)"))
        #expect(text.contains("repo/Sources/Views/Glass.swift"))
        #expect(!text.contains("core check"))
        #expect(first.uses == [KnowledgeUse(time: 10, brick: "b-views", kind: .got, task: "w1", agent: "claude")])
        let again = KnowledgeHook.answer(agent: .claude, payload: Self.claudeRead(space.path("Sources/Views/Other.swift"), tool: "Edit"),
                                         store: space.store, task: "w1", now: 11, macOS: 27)
        #expect(again == KnowledgeHook.Answer())
        let otherSession = KnowledgeHook.answer(agent: .claude, payload: Self.claudeRead(space.path("Sources/Views/Glass.swift"), session: "s2"),
                                                store: space.store, task: "w1", now: 12, macOS: 27)
        #expect(context(otherSession) != nil)
    }

    @Test func otherToolsFailedCallsAndOtherFilesBringNothing() throws {
        let space = try Space()
        for payload in [
            Self.claudeRead(space.path("Sources/Views/Glass.swift"), tool: "Grep"),
            Self.claudeRead(space.path("Sources/Views/Glass.swift"), event: "PostToolUseFailure"),
            Self.claudeRead(space.path("README.md")),
            Self.claudeRead("/elsewhere/Sources/Views/Glass.swift")
        ] {
            #expect(KnowledgeHook.answer(agent: .claude, payload: payload, store: space.store, task: nil, now: 0, macOS: 27) == KnowledgeHook.Answer())
        }
        try space.store.writeServed(nil)
        #expect(KnowledgeHook.answer(agent: .claude, payload: Self.claudeRead(space.path("Sources/Views/Glass.swift")),
                                     store: space.store, task: nil, now: 0, macOS: 27) == KnowledgeHook.Answer())
    }

    @Test func aPromptTheUserTypesOnABricksSubjectAfterItArrivedIsACorrection() throws {
        let space = try Space()
        func prompt(_ text: String, source: String? = nil) -> KnowledgeHook.Answer {
            var payload: [String: Any] = ["hook_event_name": "UserPromptSubmit", "session_id": "s1", "prompt": text]
            payload["source"] = source
            return KnowledgeHook.answer(agent: .claude, payload: payload, store: space.store, task: "w1", now: 20, macOS: 27)
        }
        #expect(prompt("the backing layer is wrong").uses.isEmpty)
        _ = KnowledgeHook.answer(agent: .claude, payload: Self.claudeRead(space.path("Sources/Views/Glass.swift")),
                                 store: space.store, task: "w1", now: 10, macOS: 27)
        #expect(prompt("[Nirux Mission] the backing layer answer").uses.isEmpty)
        #expect(prompt("the backing layer is wrong", source: "poll_event").uses.isEmpty)
        #expect(prompt("Non, le backing layer ne marche pas comme ça").uses
            == [KnowledgeUse(time: 20, brick: "b-views", kind: .corrected, task: "w1", agent: "claude")])
        #expect(prompt("backing layer again").uses.isEmpty)
        #expect(prompt("The backing layer is wrong").uses.isEmpty, "once per conversation")
    }

    @Test func aCompactedConversationMayGetItsBricksAgain() throws {
        let space = try Space()
        let read = Self.claudeRead(space.path("Sources/Views/Glass.swift"))
        #expect(context(KnowledgeHook.answer(agent: .claude, payload: read, store: space.store, task: nil, now: 1, macOS: 27)) != nil)
        #expect(KnowledgeHook.answer(agent: .claude, payload: read, store: space.store, task: nil, now: 2, macOS: 27) == KnowledgeHook.Answer())
        let resumed: [String: Any] = ["hook_event_name": "SessionStart", "session_id": "s1", "source": "resume"]
        _ = KnowledgeHook.answer(agent: .claude, payload: resumed, store: space.store, task: nil, now: 3, macOS: 27)
        #expect(KnowledgeHook.answer(agent: .claude, payload: read, store: space.store, task: nil, now: 4, macOS: 27) == KnowledgeHook.Answer())
        let compacted: [String: Any] = ["hook_event_name": "SessionStart", "session_id": "s1", "source": "compact"]
        #expect(KnowledgeHook.answer(agent: .claude, payload: compacted, store: space.store, task: nil, now: 5, macOS: 27) == KnowledgeHook.Answer())
        #expect(context(KnowledgeHook.answer(agent: .claude, payload: read, store: space.store, task: nil, now: 6, macOS: 27)) != nil)
    }

    @Test func agyGetsTheBricksOfTheFilesItOpenedAtItsNextModelCall() throws {
        let space = try Space()
        let read: [String: Any] = [
            "hookEventName": "PostToolUse", "conversationId": "c1", "error": "",
            "toolCall": ["name": "read_file", "args": ["Path": space.path("Sources/Views/Glass.swift")]]
        ]
        #expect(KnowledgeHook.answer(agent: .agy, payload: read, store: space.store, task: "w2", now: 1, macOS: 27) == KnowledgeHook.Answer())
        let call: [String: Any] = ["hookEventName": "PreInvocation", "conversationId": "c1", "invocationNum": 1]
        let injected = KnowledgeHook.answer(agent: .agy, payload: call, store: space.store, task: "w2", now: 2, macOS: 27)
        let json = try #require(injected.output.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        let step = try #require((json["injectSteps"] as? [[String: Any]])?.first?["systemMessage"] as? [String: Any])
        #expect((step["systemMessage"] as? String)?.contains("backing layer at each layout") == true)
        #expect(injected.uses.map(\.brick) == ["b-views"])
        #expect(KnowledgeHook.answer(agent: .agy, payload: call, store: space.store, task: "w2", now: 3, macOS: 27) == KnowledgeHook.Answer())
        #expect(KnowledgeHook.answer(agent: .agy, payload: read, store: space.store, task: "w2", now: 4, macOS: 27) == KnowledgeHook.Answer())
        #expect(KnowledgeHook.answer(agent: .agy, payload: call, store: space.store, task: "w2", now: 5, macOS: 27) == KnowledgeHook.Answer())
        let turn: [String: Any] = ["hookEventName": "PreInvocation", "conversationId": "c1", "invocationNum": 0,
                                   "lastUserInput": "no, the BACKING layer is fine"]
        #expect(KnowledgeHook.answer(agent: .agy, payload: turn, store: space.store, task: "w2", now: 6, macOS: 27).uses.map(\.kind) == [.corrected])
    }

    @Test func usesCountTasksNotDeliveries() throws {
        let space = try Space()
        try FileManager.default.createDirectory(at: space.store.folder, withIntermediateDirectories: true)
        KnowledgeUse.append([
            .init(time: 1, brick: "b-1", kind: .got, task: "w1", agent: "claude"),
            .init(time: 2, brick: "b-1", kind: .got, task: "w1", agent: "claude"),
            .init(time: 3, brick: "b-1", kind: .got, task: "w2", agent: "agy"),
            .init(time: 4, brick: "b-1", kind: .corrected, task: "w2", agent: "agy")
        ], in: space.store)
        let reach = KnowledgeUse.reach(KnowledgeUse.load(in: space.store))
        #expect(reach["b-1"]?.tasks == 2)
        #expect(reach["b-1"]?.corrections == 1)
        KnowledgeUse.trim(in: space.store, now: 2.5 + Double(KnowledgeUse.keptDays) * 86_400)
        #expect(KnowledgeUse.load(in: space.store).map(\.time) == [3, 4])
    }

    /// A busy space's log keeps what the user said, and each task once.
    @Test func aFullUseLogDropsWhatTellsNothingNew() throws {
        let space = try Space()
        func trimmed(_ uses: [KnowledgeUse]) throws -> [KnowledgeUse] {
            let url = space.store.folder.appendingPathComponent(KnowledgeUse.fileName)
            try KnowledgeStore.writePrivately(Data.encodeJSONLines(uses, capacityHint: uses.count * 128), to: url)
            KnowledgeUse.trim(in: space.store, now: 100_000)
            return KnowledgeUse.load(in: space.store)
        }
        let said = KnowledgeUse(time: 1, brick: "b-1", kind: .repeated, task: "w1", agent: "claude")
        func got(_ count: Int, tasks: Int) -> [KnowledgeUse] {
            (0..<count).map { KnowledgeUse(time: 2 + Double($0), brick: "b-1", kind: .got, task: "w\($0 % tasks)", agent: "claude") }
        }
        let same = got(KnowledgeUse.maxKeptLines, tasks: 2)
        #expect(try trimmed([said] + same) == [said] + same.suffix(2))
        let others = got(KnowledgeUse.maxKeptLines, tasks: KnowledgeUse.maxKeptLines)
        #expect(try trimmed([said] + others) == [said] + others.dropFirst())
        #expect(try trimmed(Array(same)) == same, "with room, as it was")
    }

    /// A key of a log line: its right value first, then odd ones.
    struct LogKey {
        let name: String
        let values: [[UInt8]]

        init(_ name: String, _ values: [String], bytes: [[UInt8]] = []) {
            self.name = name
            self.values = values.map { Array($0.utf8) } + bytes
        }
    }

    static let oddStrings: [[UInt8]] = [
        [0x22, 0x62, 0xFF, 0x22], [0x22, 0xC0, 0x80, 0x22], [0x22, 0xED, 0xA0, 0x80, 0x22], [0x22, 0xF4, 0x90, 0x80, 0x80, 0x22],
        [0x22, 0x61, 0x09, 0x62, 0x22], [0x22, 0x00, 0x22], [0x22, 0xC3, 0xA9, 0x22], [0x22, 0x65, 0xCC, 0x81, 0x22]
    ]

    static let oddTimes = [
        "1", "-0", "1700000000.25", "1.7e9", "01", "1.", "-.5", "1.e5", "1E400", "-1e400", "123456789012345678901234",
        "1234567890123456789", "\"1700000000\"", "null", "true", " 1700000000 ", "0x10", "+5", "Infinity", "NaN"
    ]

    /// Lines built from \`keys\` with values left out, given twice, odd, among
    /// other keys, in another order or framed oddly.
    static func logLines(_ keys: [LogKey], count: Int, seed: UInt64) -> [Data] {
        var random = SeededRandom(state: seed)
        let extras = [#""x":1"#, #""x":{"y":[1,2e5,null,"z"]}"#, #""x":1e400"#, #""T":1"#, #""x":"\u0041""#,
                      #""x":"# + String(repeating: "[", count: 70) + String(repeating: "]", count: 70)].map { Array($0.utf8) }
            + [Array(#""x":"#.utf8) + [0x22, 0xFF, 0x22], Array(#""\u0074":1700000000"#.utf8)]
        let frames: [([UInt8], [UInt8])] = [([0x20], [0x20]), ([0xEF, 0xBB, 0xBF], []), ([], [0x0D]), ([], Array(" x".utf8)), ([], [0x7D]), ([0x5B], [0x5D])]
        return (0..<count).map { _ in
            var fields: [[UInt8]] = []
            for key in keys {
                let roll = Int.random(in: 0..<40, using: &random)
                if roll == 0 { continue }
                let value = roll > 3 ? key.values[0] : key.values.randomElement(using: &random)!
                fields.append(Array("\"\(key.name)\":".utf8) + value)
                if Int.random(in: 0..<40, using: &random) == 0 {
                    fields.append(Array("\"\(key.name)\":".utf8) + key.values.randomElement(using: &random)!)
                }
            }
            if Int.random(in: 0..<8, using: &random) == 0 { fields.append(extras.randomElement(using: &random)!) }
            if Int.random(in: 0..<4, using: &random) == 0 { fields.shuffle(using: &random) }
            let separator = Int.random(in: 0..<6, using: &random) == 0 ? Array(" , ".utf8) : [0x2C]
            let frame = Int.random(in: 0..<10, using: &random) == 0 ? frames.randomElement(using: &random)! : ([], [])
            let body = fields.enumerated().flatMap { $0.offset == 0 ? $0.element : separator + $0.element }
            return Data(frame.0 + [0x7B] + body + [0x7D] + frame.1)
        }
    }

    /// The trim against decoding every line, keeping the recent newest and
    /// encoding them again; each line read without JSONDecoder against it.
    func expectTrimAsDecoding<Entry: Codable & Equatable>(
        _ type: Entry.Type, lines: [Data], logKeys: KnowledgeLog.Keys, time: KeyPath<Entry, TimeInterval>,
        file: String, keptDays: Int, maxKept: Int, trim: (KnowledgeStore, TimeInterval) -> Void
    ) throws {
        let decoder = JSONDecoder()
        var fast = 0
        for line in lines {
            guard let stamp = KnowledgeLog.time(of: line, logKeys) else { continue }
            fast += 1
            let decoded = try? decoder.decode(Entry.self, from: line)
            #expect(decoded?[keyPath: time] == stamp, "\(String(decoding: line, as: UTF8.self))")
        }
        #expect(fast > lines.count / 10 && fast < lines.count, "\(fast) of \(lines.count) read without JSONDecoder")

        let space = try Space()
        try FileManager.default.createDirectory(at: space.store.folder, withIntermediateDirectories: true)
        let url = space.store.folder.appendingPathComponent(file)
        let written = Data(lines.joined(separator: [0x0A]))
        try written.write(to: url)
        let now = 1_700_000_000 + 10.0
        trim(space.store, now)

        let all = lines.compactMap { try? decoder.decode(Entry.self, from: $0) }
        let kept = all.filter { now - $0[keyPath: time] < Double(keptDays) * 86_400 }.suffix(maxKept)
        let after = try Data(contentsOf: url)
        guard kept.count < all.count else {
            #expect(after == written)
            return
        }
        let expected = kept.compactMap { try? JSONEncoder().encode($0) }.map { try? decoder.decode(Entry.self, from: $0) }
        #expect(after.split(separator: 0x0A).map { try? decoder.decode(Entry.self, from: $0) } == expected)
    }

    @Test func theUseLogTrimKeepsWhatJSONDecoderReads() throws {
        let strings = Self.oddStrings
        let keys = [
            LogKey("t", ["1700000000"] + Self.oddTimes),
            LogKey("brick", [#""b-1""#, #""b\/1""#, #""b\u00e9""#, #""\uD800""#, "5", "null"], bytes: strings),
            LogKey("kind", [#""got""#, #""corrected""#, #""repeated""#, #""Got""#, #""g\u006ft""#, "null", "1"]),
            LogKey("task", [#""w1""#, "null", "5", #""w\u0031""#], bytes: strings),
            LogKey("agent", [#""claude""#, "null", #""""#, "[]"], bytes: strings)
        ]
        try expectTrimAsDecoding(
            KnowledgeUse.self, lines: Self.logLines(keys, count: 4_000, seed: 1), logKeys: KnowledgeUse.logKeys, time: \.time,
            file: KnowledgeUse.fileName, keptDays: KnowledgeUse.keptDays, maxKept: KnowledgeUse.maxKeptLines
        ) { KnowledgeUse.trim(in: $0, now: $1) }
    }

    @Test func theFlagLogTrimKeepsWhatJSONDecoderReads() throws {
        let strings = Self.oddStrings
        let keys = [
            LogKey("id", [#""f-1""#, #""f\u0031""#, "1", "null"], bytes: strings),
            LogKey("t", ["1700000000"] + Self.oddTimes),
            LogKey("kind", [#""gap""#, #""error""#, #""contradiction""#, #""environment""#, #""Gap""#, "null"]),
            LogKey("brick", [#""b-1""#, "null", "2"], bytes: strings),
            LogKey("about", [#""layers""#, #""a\nb""#, "null"], bytes: strings),
            LogKey("text", [#""it moved""#, #""\u00e9""#, "{}"], bytes: strings),
            LogKey("evidence", [##""#582""##, "null", "false"], bytes: strings),
            LogKey("task", [#""w1""#, "null"], bytes: strings)
        ]
        try expectTrimAsDecoding(
            KnowledgeFlag.self, lines: Self.logLines(keys, count: 4_000, seed: 2), logKeys: KnowledgeFlag.logKeys, time: \.time,
            file: KnowledgeFlag.fileName, keptDays: KnowledgeFlag.keptDays, maxKept: KnowledgeFlag.maxKept
        ) { KnowledgeFlag.trim(in: $0, now: $1) }
    }

    /// A line JSONDecoder refuses takes none of the kept places.
    @Test func aFullLogWithADamagedLineKeepsEveryGoodLine() throws {
        let space = try Space()
        try FileManager.default.createDirectory(at: space.store.folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        let damaged = { (prefix: String, suffix: String) in Data(prefix.utf8) + Data([0xFF]) + Data(suffix.utf8) }

        let uses = try (0..<KnowledgeUse.maxKeptLines).map {
            try encoder.encode(KnowledgeUse(time: 100 + Double($0), brick: "b", kind: .got, task: "w", agent: "claude"))
        } + [damaged(#"{"t":200000,"brick":"b"#, #"","kind":"got","agent":"claude"}"#)]
        try Data(uses.joined(separator: [0x0A])).write(to: space.store.folder.appendingPathComponent(KnowledgeUse.fileName))
        KnowledgeUse.trim(in: space.store, now: 300_000)
        #expect(KnowledgeUse.load(in: space.store).count == KnowledgeUse.maxKeptLines)

        let flags = try (0..<KnowledgeFlag.maxKept).map {
            try encoder.encode(KnowledgeFlag(time: 100 + Double($0), kind: .gap, brick: nil, about: "a", text: "t", evidence: nil, task: "w"))
        } + [damaged(#"{"id":"f-1","t":200000,"kind":"gap","about":"a"#, #"","text":"t"}"#)]
        try Data(flags.joined(separator: [0x0A])).write(to: space.store.folder.appendingPathComponent(KnowledgeFlag.fileName))
        KnowledgeFlag.trim(in: space.store, now: 300_000)
        #expect(KnowledgeFlag.load(in: space.store).count == KnowledgeFlag.maxKept)
    }
}
