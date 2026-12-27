import Foundation

/// One line of `knowledge/uses.jsonl`: a brick reached an agent's session,
/// the user then wrote that it is wrong (a correction), or said it again
/// although it is kept. The hook receiver appends them, and memory_search;
/// the app counts them, and makes a brick a correction followed suspect.
public struct KnowledgeUse: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case got, corrected, repeated }

    public var time: TimeInterval
    public var brick: String
    public var kind: Kind
    /// The workspace of the terminal the agent runs in: its task.
    public var task: String?
    public var agent: String

    public init(time: TimeInterval, brick: String, kind: Kind, task: String?, agent: String) {
        self.time = time
        self.brick = brick
        self.kind = kind
        self.task = task
        self.agent = agent
    }

    enum CodingKeys: String, CodingKey { case time = "t", brick, kind, task, agent }

    public static let fileName = "uses.jsonl"
    public static let keptDays = 90
    static let maxFileBytes = 2_000_000

    /// Appends `uses`, unless the file is full.
    public static func append(_ uses: [KnowledgeUse], in store: KnowledgeStore) {
        let url = store.folder.appendingPathComponent(fileName)
        let lines = Data.encodeJSONLines(uses, capacityHint: uses.count * 128)
        store.locked("uses.lock", attempts: 100) {
            try? KnowledgeLog.append(lines, to: url, maxFileBytes: maxFileBytes)
        }
    }

    public static func load(in store: KnowledgeStore) -> [KnowledgeUse] {
        RegularFileRead.read(store.folder.appendingPathComponent(fileName), maxBytes: maxFileBytes + 65_536).contents.map(decoded) ?? []
    }

    private static func decoded(_ data: Data) -> [KnowledgeUse] {
        let decoder = JSONDecoder()
        var uses: [KnowledgeUse] = []
        data.forEachLine { line in
            if let use = try? decoder.decode(KnowledgeUse.self, from: line) { uses.append(use) }
        }
        return uses
    }

    /// Lines kept at most by a trim, the newest: well under the file's limit,
    /// past which nothing more is recorded.
    static let maxKeptLines = 10_000

    /// Rewrites the file without the lines past `keptDays`, and thinned past
    /// `maxKeptLines`, when it has some.
    public static func trim(in store: KnowledgeStore, now: TimeInterval) {
        store.locked("uses.lock", attempts: 300) {
            let url = store.folder.appendingPathComponent(fileName)
            guard let data = RegularFileRead.read(url, maxBytes: maxFileBytes + 65_536).contents else { return }
            let recent = KnowledgeLog.trimmed(
                data, as: KnowledgeUse.self, keys: logKeys, time: \.time, keptFor: Double(keptDays) * 86_400, maxKept: .max, now: now
            )
            let uses = decoded(recent ?? data)
            let fewer = uses.count > maxKeptLines ? Data.encodeJSONLines(thinned(uses), capacityHint: maxKeptLines * 128) : nil
            guard let left = fewer ?? recent else { return }
            try? KnowledgeStore.writePrivately(left, to: url)
        }
    }

    /// At most `maxKeptLines` of `uses`: the last time a brick reached a
    /// task tells as much as every time, and what agents got makes room for
    /// what the user said.
    static func thinned(_ uses: [KnowledgeUse]) -> [KnowledgeUse] {
        var seen = Set<[String?]>()
        let newest = uses.sorted { $0.time > $1.time }
        let got = newest.filter { $0.kind == .got && seen.insert([$0.brick, $0.task]).inserted }
        return (newest.filter { $0.kind != .got } + got).prefix(maxKeptLines).sorted { $0.time < $1.time }
    }

    static let logKeys: KnowledgeLog.Keys = [
        ("t", .time), ("brick", .string), ("kind", .word(["got", "corrected", "repeated"])), ("task", .optionalString), ("agent", .string)
    ]

    /// Per brick: the tasks it reached, and those where a correction followed.
    public static func reach(_ uses: [KnowledgeUse]) -> [String: (tasks: Int, corrections: Int)] {
        var tasks: [String: Set<String>] = [:]
        var corrected: [String: Set<String>] = [:]
        for use in uses {
            let task = use.task ?? "?"
            switch use.kind {
            case .got: tasks[use.brick, default: []].insert(task)
            case .corrected: corrected[use.brick, default: []].insert(task)
            case .repeated: break
            }
        }
        return Dictionary(uniqueKeysWithValues: Set(tasks.keys).union(corrected.keys).map {
            ($0, (tasks[$0]?.count ?? 0, corrected[$0]?.count ?? 0))
        })
    }
}

/// What the hook receiver does with a space's served bricks for one hook
/// call. The space's facts go to Claude as its session or a subagent starts,
/// to agy at a conversation's first model call. Claude's PostToolUse after
/// it read or edited a file gets the bricks about that file as additional
/// context. agy's PostToolUse sets them aside, and its next model call's
/// PreInvocation injects them; the first of a conversation also tells how to
/// keep a fact. A prompt the user typed (Claude's UserPromptSubmit, agy's
/// first model call of a turn, the last of Codex's turn) can correct a brick
/// the session got, or say a fact again. Little is read past `served.json`
/// when it is absent.
public enum KnowledgeHook {
    /// Codex's is its `notify` command, which hands it nothing.
    public enum Agent: String, Sendable { case claude, agy, codex }

    public struct Answer: Equatable {
        /// What the hook prints.
        public var output: Data?
        public var uses: [KnowledgeUse] = []

        public init(output: Data? = nil, uses: [KnowledgeUse] = []) {
            self.output = output
            self.uses = uses
        }
    }

    static let handled: [Agent: Set<String>] = [
        .claude: ["SessionStart", "SubagentStart", "PostToolUse", "UserPromptSubmit"], .agy: ["PostToolUse", "PreInvocation"],
        .codex: ["agent-turn-complete"]
    ]

    /// Claude's file tools, and the input naming their file.
    static let claudeFileTools = ["Read": "file_path", "Edit": "file_path", "MultiEdit": "file_path", "Write": "file_path",
                                  "NotebookEdit": "notebook_path"]
    /// What agy's file tools name their file with (probed on agy 1.5.18:
    /// read_file and edit_file take `Path`).
    static let agyPathArguments = ["Path", "AbsolutePath", "TargetFile", "FilePath", "File"]

    /// `typedByNirux`: a prompt Nirux typed (a Mission's, a pull request
    /// round's), never the user's correction. `howToKeep`: told once to each
    /// agy conversation the user types in.
    public static func answer(
        agent: Agent, payload: [String: Any], store: KnowledgeStore, task: String?, now: TimeInterval, macOS: Int,
        howToKeep: String? = nil, typedByNirux: (String) -> Bool = { $0.hasPrefix("[Nirux") }
    ) -> Answer {
        let event = (payload["hook_event_name"] ?? payload["hookEventName"] ?? payload["type"]) as? String
        // A compacted conversation lost what it got: it may get it again.
        if agent == .claude, event == "SessionStart", payload["source"] as? String == "compact", let session = payload["session_id"] as? String {
            let url = KnowledgeSession.url(in: store.sessionsFolder, agent: agent.rawValue, session: session, subagent: nil)
            if FileManager.default.fileExists(atPath: url.path) { _ = KnowledgeSession.update(url) { $0 = KnowledgeSession() } }
        }
        // Most hook calls are none of these: they read nothing.
        guard let event, handled[agent]?.contains(event) == true else { return Answer() }
        // Reject non-file tool calls before opening served.json.
        if agent == .claude, event == "PostToolUse" {
            guard payload["session_id"] is String,
                  let tool = payload["tool_name"] as? String,
                  let key = claudeFileTools[tool],
                  (payload["tool_input"] as? [String: Any])?[key] is String
            else { return Answer() }
        } else if agent == .agy, event == "PostToolUse" {
            guard payload["conversationId"] is String,
                  let call = payload["toolCall"] as? [String: Any],
                  (payload["error"] as? String ?? "").isEmpty,
                  let name = call["name"] as? String, name.lowercased().contains("file"),
                  let arguments = call["args"] as? [String: Any],
                  agyPathArguments.contains(where: { arguments[$0] is String })
            else { return Answer() }
        }
        let served = ServedKnowledge.read(store.servedURL) ?? ServedKnowledge(bricks: [])
        guard !served.bricks.isEmpty || (agent == .agy && event == "PreInvocation") else { return Answer() }
        func uses(_ ids: [String], _ kind: KnowledgeUse.Kind) -> [KnowledgeUse] {
            ids.map { KnowledgeUse(time: now, brick: $0, kind: kind, task: task, agent: agent.rawValue) }
        }
        /// What `prompt` says of the bricks, when the user wrote it: the facts
        /// it says again, and the bricks about files the session of `record`
        /// got that it corrects. Never a fact: every session holds them all, and
        /// what the user asked to keep goes at their word alone.
        func said(_ prompt: String, record: URL?) -> [KnowledgeUse] {
            let again = KnowledgeRepeat.named(in: prompt, among: served.bricks)
            let wrong = record == nil ? [] : KnowledgeCorrection.named(in: prompt, among: served.bricks.filter { !$0.isOfSpace })
            guard !again.isEmpty || !wrong.isEmpty, !typedByNirux(prompt.trimmingCharacters(in: .whitespacesAndNewlines)) else { return [] }
            return uses(record.map { corrected(wrong, session: $0) } ?? [], .corrected) + uses(again, .repeated)
        }
        switch (agent, event) {
        case (.claude, "SessionStart"), (.claude, "SubagentStart"):
            let subagent = payload["agent_id"] as? String
            guard let session = payload["session_id"] as? String, event == "SessionStart" || subagent != nil else { return Answer() }
            func record(_ subagent: String?) -> URL {
                KnowledgeSession.url(in: store.sessionsFolder, agent: agent.rawValue, session: session, subagent: subagent)
            }
            guard let given = KnowledgeSession.update(record(subagent), {
                KnowledgeDelivery.giveFacts(of: served, to: &$0, now: now, macOS: macOS)
            }) ?? nil else { return Answer() }
            // What its session got too is recorded: the count is per task.
            let known = subagent == nil ? [] : KnowledgeSession.delivered(at: record(nil))
            return Answer(output: claudeContext(given.text, at: event), uses: uses(given.ids.filter { !known.contains($0) }, .got))
        case (.claude, "PostToolUse"):
            guard let session = payload["session_id"] as? String, let tool = payload["tool_name"] as? String,
                  let key = claudeFileTools[tool], let named = (payload["tool_input"] as? [String: Any])?[key] as? String,
                  let file = location(of: absolute(named, cwd: payload["cwd"] as? String), in: served)
            else { return Answer() }
            let url = KnowledgeSession.url(in: store.sessionsFolder, agent: agent.rawValue, session: session, subagent: payload["agent_id"] as? String)
            guard let (picked, text) = KnowledgeSession.update(url, { session -> ([ServedKnowledge.Brick], String)? in
                let picked = KnowledgeDelivery.pick(served, anchor: file.anchor, path: file.path, session: session, now: now, macOS: macOS)
                guard !picked.isEmpty else { return nil }
                let text = KnowledgeDelivery.text(picked, about: KnowledgeDelivery.about(picked[0].name, path: file.path))
                session.bytes += KnowledgeDelivery.cost(text)
                for brick in picked { session.delivered[brick.id] = now }
                return (picked, text)
            }) ?? nil else { return Answer() }
            return Answer(output: claudeContext(text, at: event), uses: uses(picked.map(\.id), .got))
        case (.claude, "UserPromptSubmit"):
            guard let session = payload["session_id"] as? String, payload["source"] as? String != "poll_event",
                  let prompt = payload["prompt"] as? String
            else { return Answer() }
            return Answer(uses: said(prompt, record: KnowledgeSession.url(in: store.sessionsFolder, agent: agent.rawValue, session: session, subagent: nil)))
        case (.codex, _):
            return Answer(uses: (payload["input-messages"] as? [String])?.last.map { said($0, record: nil) } ?? [])
        case (.agy, "PostToolUse"):
            guard let session = payload["conversationId"] as? String, let call = payload["toolCall"] as? [String: Any],
                  (payload["error"] as? String ?? "").isEmpty,
                  let name = call["name"] as? String, name.lowercased().contains("file"),
                  let arguments = call["args"] as? [String: Any],
                  let named = agyPathArguments.lazy.compactMap({ arguments[$0] as? String }).first,
                  let file = location(of: absolute(named, cwd: payload["cwd"] as? String), in: served)
            else { return Answer() }
            let url = KnowledgeSession.url(in: store.sessionsFolder, agent: agent.rawValue, session: session, subagent: nil)
            _ = KnowledgeSession.update(url) { session in
                let picked = KnowledgeDelivery.pick(served, anchor: file.anchor, path: file.path, session: session, now: now, macOS: macOS)
                guard !picked.isEmpty else { return }
                // Kept for the model call: its lines count now, the one header
                // when it is sent.
                session.bytes += picked.map { KnowledgeDelivery.cost($0.line) + 1 }.reduce(0, +)
                session.pending += picked.map(\.id)
            }
            return Answer()
        case (.agy, "PreInvocation"):
            guard let session = payload["conversationId"] as? String else { return Answer() }
            let url = KnowledgeSession.url(in: store.sessionsFolder, agent: agent.rawValue, session: session, subagent: nil)
            // A subagent's prompt is written by the agent that started it.
            let isUsers = payload["rootConversationId"] as? String ?? session == session
            // The user may go on with a headless one: no record, so that it is told then.
            guard !served.bricks.isEmpty || howToKeep != nil else { return Answer() }
            let prompt = isUsers && payload["invocationNum"] as? Int == 0 ? payload["lastUserInput"] as? String : nil
            let heard = prompt.map { said($0, record: url) } ?? []
            // Leaves a record in any case: without one, the hook starts again.
            let given = KnowledgeSession.update(url) { session -> [(text: String, ids: [String])] in
                let told = isUsers && session.isTold != true ? howToKeep.map { (text: $0, ids: [String]()) } : nil
                if told != nil { session.isTold = true }
                let facts = KnowledgeDelivery.giveFacts(of: served, to: &session, now: now, macOS: macOS)
                let bricks = served.bricks.filter { session.pending.contains($0.id) && $0.isServed(now: now, macOS: macOS) }
                session.pending = []
                for brick in bricks { session.delivered[brick.id] = now }
                guard !bricks.isEmpty else { return [told, facts].compactMap(\.self) }
                session.bytes += KnowledgeDelivery.cost(KnowledgeDelivery.text([], about: KnowledgeDelivery.openedFiles))
                let opened = (text: KnowledgeDelivery.text(bricks, about: KnowledgeDelivery.openedFiles), ids: bricks.map(\.id))
                return [told, facts, opened].compactMap(\.self)
            } ?? []
            return Answer(output: agySteps(given.map(\.text)), uses: uses(given.flatMap(\.ids), .got) + heard)
        default:
            return Answer()
        }
    }

    /// Those of `bricks` the session got and no correction followed yet,
    /// recorded as corrected.
    private static func corrected(_ bricks: [String], session url: URL) -> [String] {
        guard !bricks.isEmpty else { return [] }
        return KnowledgeSession.update(url) { session -> [String] in
            let new = bricks.filter { session.delivered[$0] != nil && !session.corrected.contains($0) }
            session.corrected += new
            return new
        } ?? []
    }

    /// `text` as Claude's hook of `event` adds it to the conversation.
    public static func claudeContext(_ text: String, at event: String) -> Data? {
        try? JSONSerialization.data(withJSONObject: ["hookSpecificOutput": ["hookEventName": event, "additionalContext": text]])
    }

    /// `texts` as agy's hook adds them, each a system message; nil for none.
    public static func agySteps(_ texts: [String]) -> Data? {
        guard !texts.isEmpty else { return nil }
        return try? JSONSerialization.data(withJSONObject: ["injectSteps": texts.map { ["systemMessage": ["systemMessage": $0]] }])
    }

    static func absolute(_ path: String, cwd: String?) -> String {
        path.hasPrefix("/") || cwd == nil ? path : (cwd! as NSString).appendingPathComponent(path)
    }

    /// The anchor of a served brick `path` is in, and its path there.
    static func location(of path: String, in served: ServedKnowledge) -> (anchor: String, path: String)? {
        guard path.hasPrefix("/") else { return nil }
        let anchors = Set(served.bricks.map(\.anchor))
        if anchors.contains(where: { $0.hasPrefix("git:") }), let found = KnowledgeLocation.repository(of: path), anchors.contains(found.anchor) {
            return found
        }
        return KnowledgeLocation.folder(of: path, among: Array(anchors))
    }
}
