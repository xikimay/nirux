import CryptoKit
import Foundation

/// What the hook receiver hands agents, compiled by the app from the open
/// bricks each time their state changes: `<space dir>/knowledge/served.json`,
/// absent while nothing is served (the space's switch off, no open brick).
public struct ServedKnowledge: Codable, Equatable, Sendable {
    public static let fileName = "served.json"
    public static let maxBytes = 256 * 1024

    public var bricks: [Brick]

    public init(bricks: [Brick]) {
        self.bricks = bricks
    }

    public struct Brick: Codable, Equatable, Sendable {
        public var id: String
        public var sentence: String
        public var subject: String
        public var anchor: String
        public var name: String
        public var paths: [String]
        /// Its proofs, as its card names them.
        public var proof: String
        /// Not served from then on, unless the app compiles it again.
        public var servedUntil: TimeInterval?
        /// The macOS major version it holds on, when macOS may change it.
        public var macOS: Int?
        /// The brick it took the place of, then the one that one did…
        public var replaces: [String]?

        public init(
            id: String, sentence: String, subject: String, anchor: String, name: String, paths: [String], proof: String,
            servedUntil: TimeInterval? = nil, macOS: Int? = nil, replaces: [String]? = nil
        ) {
            self.id = id
            self.sentence = sentence
            self.subject = subject
            self.anchor = anchor
            self.name = name
            self.paths = paths
            self.proof = proof
            self.servedUntil = servedUntil
            self.macOS = macOS
            self.replaces = replaces
        }

        /// A fact of the space, which no file brings.
        public var isOfSpace: Bool { anchor == KnowledgeBrick.Scope.space.anchor }

        public func isServed(now: TimeInterval, macOS current: Int) -> Bool {
            (servedUntil.map { now < $0 } ?? true) && (macOS.map { $0 == current } ?? true)
        }

        /// What an agent reads of it: one line, with the id it names it by.
        public var line: String { "- [\(id)] \(sentence) (proof: \(proof))" }
    }

    /// The open bricks of `loaded`, oldest first.
    public static func compile(_ loaded: KnowledgeStore.Loaded, now: TimeInterval, macOS: Int) -> ServedKnowledge {
        var chains: [String: KnowledgeStore.Loaded.Chain] = [:]
        var memo: [String: (until: TimeInterval?, macOS: Int?)] = [:]
        return ServedKnowledge(bricks: loaded.ordered.compactMap { id, brick in
            guard loaded.chain(of: id, now: now, macOS: macOS, cache: &chains)?.status.isServed == true else { return nil }
            let bounds = loaded.servedBounds(of: id, now: now, macOS: macOS, chains: &chains, memo: &memo)
            let replaced = Array(sequence(first: id) { loaded.bricks[$0]?.replaces }.dropFirst())
            return Brick(
                id: id, sentence: brick.sentence, subject: brick.subject, anchor: brick.scope.anchor, name: brick.scope.name,
                paths: brick.scope.paths, proof: brick.proofs.map(\.cited).joined(separator: " · "),
                // A brick resting on others stops with the first of them.
                servedUntil: bounds.until, macOS: bounds.macOS, replaces: replaced.isEmpty ? nil : replaced
            )
        })
    }

    public static func read(_ url: URL) -> ServedKnowledge? {
        RegularFileRead.read(url, maxBytes: maxBytes).contents.flatMap { try? JSONDecoder().decode(ServedKnowledge.self, from: $0) }
    }
}

// MARK: - Which bricks an agent gets

public enum KnowledgeDelivery {
    /// What a session gets at most, in UTF-8 bytes: about 750 tokens.
    public static let budget = 3_000
    /// What the space's facts leave of it to the bricks about files.
    static let filesShare = 1_000

    /// The served bricks about `path` (relative to `anchor`'s top) that
    /// `session` hasn't had, oldest first, while they fit what is left of
    /// the budget with the header.
    public static func pick(
        _ served: ServedKnowledge, anchor: String, path: String, session: KnowledgeSession, now: TimeInterval, macOS: Int
    ) -> [ServedKnowledge.Brick] {
        let name = served.bricks.first { $0.anchor == anchor }?.name ?? ""
        return pick(served, anchor: anchor, paths: [path], header: header(about: about(name, path: path)), session: session, now: now, macOS: macOS)
    }

    /// The served bricks about any of `paths`, for an agent that gets them
    /// at its start (Codex), within what `session` leaves of the budget.
    public static func pick(
        _ served: ServedKnowledge, anchor: String, paths: [String], session: KnowledgeSession, now: TimeInterval, macOS: Int
    ) -> [ServedKnowledge.Brick] {
        pick(served, anchor: anchor, paths: paths, header: header(about: branchFiles), session: session, now: now, macOS: macOS)
    }

    /// Gives `session` the facts of the space it hasn't had, the newest
    /// first, while they fit what is left of the budget and of their share
    /// of it; nil for none. One that takes the place of a fact it holds comes
    /// first, room or not: it would go on with what no longer stands.
    public static func giveFacts(
        of served: ServedKnowledge, to session: inout KnowledgeSession, now: TimeInterval, macOS: Int
    ) -> (text: String, ids: [String])? {
        let due = served.bricks.filter { $0.isOfSpace && $0.isServed(now: now, macOS: macOS) && session.delivered[$0.id] == nil }
        let changed = due.reversed().compactMap { brick in session.held(replacedBy: brick).map { (id: brick.id, old: $0, line: brick.line) } }
        var given: [(id: String, line: String)] = changed.map { ($0.id, $0.line + " It replaces [\($0.old)].") }
        let share = served.bricks.allSatisfy(\.isOfSpace) ? budget : budget - filesShare
        var room = min(budget - session.bytes, share - (session.factBytes ?? 0)) - cost(factsHeader) - cost(leftOut(due.count)) - 1
        for line in given.map(\.line) { room -= cost(line) + 1 }
        for brick in due.reversed() where !given.contains(where: { $0.id == brick.id }) {
            guard cost(brick.line) + 1 <= room else { continue }
            room -= cost(brick.line) + 1
            given.append((brick.id, brick.line))
        }
        guard !given.isEmpty else { return nil }
        let text = ([factsHeader] + given.map(\.line) + (given.count < due.count ? [leftOut(due.count - given.count)] : [])).joined(separator: "\n")
        session.bytes += cost(text)
        session.factBytes = (session.factBytes ?? 0) + cost(text)
        for fact in changed { session.replace(fact.old, by: fact.id) }
        for fact in given { session.delivered[fact.id] = now }
        return (text, given.map(\.id))
    }

    static let factsHeader = "What this space knows, from Nirux: facts the user asked its agents to keep, or validated. What the user says now comes first."
    static func leftOut(_ count: Int) -> String { "\(count) more didn't fit: memory_search, where you have it, finds them." }

    private static func pick(
        _ served: ServedKnowledge, anchor: String, paths: [String], header: String, session: KnowledgeSession, now: TimeInterval, macOS: Int
    ) -> [ServedKnowledge.Brick] {
        var room = budget - session.bytes - header.utf8.count
        var picked: [ServedKnowledge.Brick] = []
        for brick in served.bricks where brick.anchor == anchor && brick.isServed(now: now, macOS: macOS)
            && session.delivered[brick.id] == nil && !session.pending.contains(brick.id)
            && brick.paths.contains(where: { pattern in paths.contains { KnowledgePath.matches(pattern, $0) } }) {
            let cost = brick.line.utf8.count + 1
            guard cost <= room else { continue }
            room -= cost
            picked.append(brick)
        }
        return picked
    }

    /// What an agent reads, for bricks about `about`: a file
    /// (`about(_:path:)`), the files it just opened, its branch's.
    public static func text(_ bricks: [ServedKnowledge.Brick], about: String) -> String {
        ([header(about: about)] + bricks.map(\.line)).joined(separator: "\n")
    }

    public static let openedFiles = "the files you just opened"
    public static let branchFiles = "the files this branch changes"

    /// A file of a repository, as a header names it.
    public static func about(_ name: String, path: String) -> String { (name.isEmpty ? "" : name + "/") + path }

    static func header(about: String) -> String {
        "Nirux space knowledge about \(about): facts the user validated, their proofs rechecked by Nirux."
    }

    /// What `text` takes of a session's budget.
    public static func cost(_ text: String) -> Int { text.utf8.count }
}

// MARK: - Paths

/// A brick's paths against a file's, both relative to the same top.
public enum KnowledgePath {
    /// A pattern without wildcards names a file, or a folder and what it
    /// holds; `*` and `?` stay within a name, `**` spans folders.
    public static func matches(_ pattern: String, _ path: String) -> Bool {
        var pat = pattern
        var pth = path
        return pat.withUTF8 { pBuf in
            pth.withUTF8 { sBuf in
                guard isPrintableASCII(pBuf), isPrintableASCII(sBuf) else { return matchesByExpression(pattern, path) }
                let pStart = (pBuf.count >= 2 && pBuf[0] == 0x2E && pBuf[1] == 0x2F) ? 2 : 0
                let pSlice = UnsafeBufferPointer(rebasing: pBuf[pStart...])
                guard pSlice.contains(where: { $0 == 0x2A || $0 == 0x3F }) else {
                    let fLen = (pSlice.count > 0 && pSlice[pSlice.count - 1] == 0x2F) ? pSlice.count - 1 : pSlice.count
                    guard sBuf.count == fLen || (sBuf.count > fLen && sBuf[fLen] == 0x2F) else { return false }
                    return fLen == 0 || memcmp(sBuf.baseAddress!, pSlice.baseAddress!, fLen) == 0
                }
                return matchASCII(pattern: pSlice, path: sBuf) ?? matchesByExpression(pattern, path)
            }
        }
    }

    private static func isPrintableASCII(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        bytes.allSatisfy { (0x20...0x7E).contains($0) }
    }

    /// Main's matcher, by Characters and an ICU expression: for what holds
    /// a control character or anything past ASCII ("." and "$" treat a line
    /// break apart, and a mark joins the character before it).
    static func matchesByExpression(_ pattern: String, _ path: String) -> Bool {
        let pattern = pattern.hasPrefix("./") ? String(pattern.dropFirst(2)) : pattern
        guard pattern.contains(where: { "*?".contains($0) }) else {
            let folder = pattern.hasSuffix("/") ? String(pattern.dropLast()) : pattern
            return path == folder || path.hasPrefix(folder + "/")
        }
        guard let regex = try? NSRegularExpression(pattern: "^" + expression(pattern) + "$") else { return false }
        return regex.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)) != nil
    }

    private enum Token {
        case byte(UInt8)
        case qmark       // [^/]
        case star        // [^/]*
        case any         // .*
        case dirAny      // (?:.*/)?
        case dirAnyLoop  // internal state after entering dirAny
    }

    /// Strict O(N) bitmask NFA for ASCII glob patterns up to 127 states; nil if longer.
    private static func matchASCII(pattern: UnsafeBufferPointer<UInt8>, path: UnsafeBufferPointer<UInt8>) -> Bool? {
        var states: [Token] = []
        states.reserveCapacity(pattern.count + 2)
        var i = 0
        while i < pattern.count {
            let b = pattern[i]
            if b == 0x2A {
                if i + 1 < pattern.count && pattern[i + 1] == 0x2A {
                    i += 2
                    if i < pattern.count && pattern[i] == 0x2F {
                        i += 1
                        states.append(.dirAny)
                        states.append(.dirAnyLoop)
                    } else {
                        states.append(.any)
                    }
                } else {
                    i += 1
                    states.append(.star)
                }
            } else if b == 0x3F {
                i += 1
                states.append(.qmark)
            } else {
                i += 1
                states.append(.byte(b))
            }
        }
        if pattern.count > 0 && pattern[pattern.count - 1] == 0x2F {
            states.append(.any)
        }
        let accept = states.count
        guard accept < 128 else { return nil }

        @inline(__always) func bit(_ idx: Int) -> (UInt64, UInt64) {
            idx < 64 ? (1 &<< idx, 0) : (0, 1 &<< (idx - 64))
        }
        @inline(__always) func test(_ mask: (UInt64, UInt64), _ idx: Int) -> Bool {
            idx < 64 ? (mask.0 & (1 &<< idx)) != 0 : (mask.1 & (1 &<< (idx - 64))) != 0
        }
        @inline(__always) func add(_ mask: inout (UInt64, UInt64), _ idx: Int) {
            let b = bit(idx); mask.0 |= b.0; mask.1 |= b.1
        }
        func close(_ seed: (UInt64, UInt64)) -> (UInt64, UInt64) {
            var cur = seed
            var idx = 0
            while idx < accept {
                if test(cur, idx) {
                    switch states[idx] {
                    case .star, .any:
                        add(&cur, idx + 1)
                    case .dirAny:
                        add(&cur, idx + 1) // dirAnyLoop
                        add(&cur, idx + 2) // empty prefix
                    default:
                        break
                    }
                }
                idx += 1
            }
            return cur
        }

        var current = close((1, 0))
        for ch in path {
            var next: (UInt64, UInt64) = (0, 0)
            var idx = 0
            while idx < accept {
                if test(current, idx) {
                    switch states[idx] {
                    case .byte(let target):
                        if ch == target { add(&next, idx + 1) }
                    case .qmark:
                        if ch != 0x2F { add(&next, idx + 1) }
                    case .star:
                        if ch != 0x2F { add(&next, idx) }
                    case .any:
                        add(&next, idx)
                    case .dirAny:
                        break
                    case .dirAnyLoop:
                        add(&next, idx)
                        if ch == 0x2F { add(&next, idx + 1) }
                    }
                }
                idx += 1
            }
            if next.0 == 0 && next.1 == 0 { return false }
            current = close(next)
        }
        return test(current, accept)
    }

    private static func expression(_ pattern: String) -> String {
        var result = ""
        var characters = Array(pattern)[...]
        while let character = characters.popFirst() {
            switch character {
            case "*" where characters.first == "*":
                characters.removeFirst()
                if characters.first == "/" {
                    characters.removeFirst()
                    result += "(?:.*/)?"
                } else {
                    result += ".*"
                }
            case "*": result += "[^/]*"
            case "?": result += "[^/]"
            default: result += NSRegularExpression.escapedPattern(for: String(character))
            }
        }
        // A folder pattern ("Views/**/") holds what is under it.
        return pattern.hasSuffix("/") ? result + ".*" : result
    }
}

// MARK: - Where a file is

public enum KnowledgeLocation {
    /// The anchor key of the repository `path` (absolute) is in, and its
    /// path from the checkout's top: read from `.git` up the folders, as git
    /// finds it, without running git. A linked worktree's `.git` file names
    /// its git dir, whose `commondir` names the repository's.
    public static func repository(of path: String) -> (anchor: String, path: String)? {
        let file = URL(fileURLWithPath: path).standardizedFileURL
        var folder = resolved(file.deletingLastPathComponent().path)
        var rest = [file.lastPathComponent]
        for _ in 0..<64 {
            let dotGit = folder + "/.git"
            var info = stat()
            if lstat(dotGit, &info) == 0 {
                let common: String?
                switch info.st_mode & S_IFMT {
                case S_IFDIR: common = resolved(dotGit)
                case S_IFREG: common = commonDir(ofGitFile: dotGit, in: folder)
                default: common = nil
                }
                guard let common else { return nil }
                return ("git:" + common, rest.reversed().joined(separator: "/"))
            }
            guard folder != "/", !folder.isEmpty else { return nil }
            rest.append((folder as NSString).lastPathComponent)
            folder = (folder as NSString).deletingLastPathComponent
        }
        return nil
    }

    /// `path` inside one of the served folder anchors, and its path there.
    public static func folder(of path: String, among anchors: [String]) -> (anchor: String, path: String)? {
        let file = URL(fileURLWithPath: path).standardizedFileURL
        let full = resolved(file.deletingLastPathComponent().path) + "/" + file.lastPathComponent
        for anchor in anchors where anchor.hasPrefix("folder:") {
            let root = String(anchor.dropFirst("folder:".count))
            if full.hasPrefix(root + "/") { return (anchor, String(full.dropFirst(root.count + 1))) }
        }
        return nil
    }

    private static func commonDir(ofGitFile url: String, in folder: String) -> String? {
        guard let data = RegularFileRead.read(URL(fileURLWithPath: url), maxBytes: 4096).contents,
              let text = String(data: data, encoding: .utf8),
              let line = text.split(whereSeparator: \.isNewline).first, line.hasPrefix("gitdir:")
        else { return nil }
        let named = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        let gitDir = resolved(named.hasPrefix("/") ? named : folder + "/" + named)
        guard let common = RegularFileRead.read(URL(fileURLWithPath: gitDir + "/commondir"), maxBytes: 4096).contents
            .flatMap({ String(data: $0, encoding: .utf8) })?.trimmingCharacters(in: .whitespacesAndNewlines), !common.isEmpty
        else { return gitDir }
        return resolved(common.hasPrefix("/") ? common : gitDir + "/" + common)
    }

    /// With symlinks resolved, as anchors keep paths.
    static func resolved(_ path: String) -> String {
        guard let real = realpath(path, nil) else { return URL(fileURLWithPath: path).standardizedFileURL.path }
        defer { free(real) }
        return String(cString: real)
    }
}

// MARK: - What a session got

/// What one agent session got of the space's bricks:
/// `sessions/<key>.json`, which the hook receiver changes under a lock.
public struct KnowledgeSession: Codable, Equatable, Sendable {
    /// Brick ids, and when each reached the session.
    public var delivered: [String: TimeInterval] = [:]
    /// Bricks waiting for the agent's next model call (agy).
    public var pending: [String] = []
    /// Bricks a correction followed.
    public var corrected: [String] = []
    public var bytes = 0
    /// Those the space's facts took of `bytes`.
    var factBytes: Int?
    /// Facts it got, by the id of the one it got in their place.
    var replaced: [String: String]?
    /// It was told how to keep a fact (agy).
    var isTold: Bool?

    public init() {}

    /// The fact it holds whose place `brick` takes: one it replaces, or the
    /// one that had replaced it, until the user undid that.
    func held(replacedBy brick: ServedKnowledge.Brick) -> String? {
        ([brick.id] + (brick.replaces ?? [])).lazy.map { replaced?[$0] ?? $0 }.first { delivered[$0] != nil }
    }

    mutating func replace(_ old: String, by new: String) {
        delivered[old] = nil
        replaced = (replaced ?? [:]).filter { $0.key != new }.merging([old: new]) { $1 }
    }

    /// The file of an agy conversation, by the ID its hook command reads
    /// (AgentHookInstaller).
    public static func agyName(_ conversation: String) -> String { "agy-\(conversation).json" }

    /// The file of a session: one per agent conversation and subagent.
    public static func url(in folder: URL, agent: String, session: String, subagent: String?) -> URL {
        if agent == KnowledgeHook.Agent.agy.rawValue, UUID(uuidString: session) != nil { return folder.appendingPathComponent(agyName(session)) }
        let key = [agent, session, subagent ?? ""].joined(separator: "\n")
        let name = SHA256.hash(data: Data(key.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return folder.appendingPathComponent(name + ".json")
    }

    /// What the session of the record at `url` got, as last written.
    static func delivered(at url: URL) -> Set<String> {
        let session = RegularFileRead.read(url, maxBytes: maxBytes).contents.flatMap { try? JSONDecoder().decode(KnowledgeSession.self, from: $0) }
        return Set((session?.delivered ?? [:]).keys)
    }

    private static let maxBytes = 64 * 1024

    /// Runs `change` on the session's record with the file locked, and
    /// writes what it leaves. Nil when the file can't be had within a
    /// second: a hook never waits long.
    public static func update<T>(_ url: URL, _ change: (inout KnowledgeSession) -> T) -> T? {
        let folder = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var locked = false
        for _ in 0..<100 {
            if flock(descriptor, LOCK_EX | LOCK_NB) == 0 { locked = true; break }
            usleep(10_000)
        }
        guard locked else { return nil }
        defer { flock(descriptor, LOCK_UN) }
        // A session still at work keeps its record past the 7-day sweep.
        futimes(descriptor, nil)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= maxBytes else { return nil }
        var data = Data(count: Int(info.st_size))
        let read = data.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, Int(info.st_size), 0) }
        guard read == Int(info.st_size) else { return nil }
        var session = (try? JSONDecoder().decode(KnowledgeSession.self, from: data)) ?? KnowledgeSession()
        let before = session
        let result = change(&session)
        guard session != before, let encoded = try? JSONEncoder().encode(session) else { return result }
        let written = encoded.withUnsafeBytes { pwrite(descriptor, $0.baseAddress, encoded.count, 0) }
        guard written == encoded.count, ftruncate(descriptor, off_t(encoded.count)) == 0 else { return nil }
        return result
    }
}

// MARK: - Corrections

public enum KnowledgeCorrection {
    /// Words that say a fact is wrong, folded; never a plain negation, which
    /// ordinary instructions hold ("the layer is not updating, fix it").
    static let cues: Set<String> = [
        "wrong", "incorrect", "mistaken", "mistake", "untrue", "faux", "fausse", "erreur", "errone", "erronee", "inexact", "inexacte"
    ]
    static let noes: Set<String> = ["no", "non", "nope", "nah"]

    /// The bricks whose subject a sentence of `prompt` that corrects names,
    /// whole words, in any case and accent. Conservative by design: a missed
    /// correction costs less than knowledge taken away by a misread
    /// instruction.
    public static func named(in prompt: String, among bricks: [ServedKnowledge.Brick]) -> [String] {
        let correcting = sentences(correctingIn: prompt)
        return bricks.filter { brick in
            let subject = folded(brick.subject).trimmingCharacters(in: .whitespaces)
            return subject.count > 2 && correcting.contains { $0.contains(" \(subject) ") }
        }.map(\.id)
    }

    /// The sentences of `prompt`, folded, that say something is wrong: one
    /// holding a cue word, one opening on "No," or "Non,", or one right after
    /// a sentence that is only that.
    static func sentences(correctingIn prompt: String) -> [String] {
        var correcting: [String] = []
        var afterNo = false
        for sentence in prompt.components(separatedBy: CharacterSet(charactersIn: ".!?;\n")) {
            let trimmed = sentence.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let words = folded(trimmed)
            let tokens = words.split(separator: " ").map(String.init)
            let opensOnNo = trimmed.range(of: #"^(no|non|nope|nah)\s*[,:—–-]"#, options: [.regularExpression, .caseInsensitive]) != nil
            if afterNo || opensOnNo || tokens.contains(where: cues.contains) { correcting.append(words) }
            afterNo = tokens.count == 1 && noes.contains(tokens[0])
        }
        return correcting
    }

    /// `text`'s words one space apart, with a space at each end.
    static func folded(_ text: String) -> String { " " + words(of: text).joined(separator: " ") + " " }

    /// Lowercased, without accents: each run of letters and digits.
    static func words(of text: String) -> [String] {
        let plain = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        return plain.unicodeScalars.split { !CharacterSet.alphanumerics.contains($0) }.map { String(String.UnicodeScalarView($0)) }
    }
}

// MARK: - Facts said again

public enum KnowledgeRepeat {
    /// The space's facts a line of `prompt` says again, denying as many
    /// times as they do: all the words of one that hold a digit, and two
    /// thirds of those with the ones of four letters and more; every one in
    /// a prompt that corrects ("No, …"), where the word that misses may be
    /// the one that changed. One told in other words isn't seen.
    public static func named(in prompt: String, among bricks: [ServedKnowledge.Brick]) -> [String] {
        let corrects = !KnowledgeCorrection.sentences(correctingIn: prompt).isEmpty
        let facts = bricks.filter(\.isOfSpace).map { brick in
            let words = Set(KnowledgeCorrection.words(of: brick.sentence))
            let values = words.filter { $0.contains(where: \.isNumber) }
            return (id: brick.id, values: values, telling: values.union(words.filter { $0.count > 3 }), denials: denials(brick.sentence))
        }
        let lines = prompt.components(separatedBy: .newlines).map { (text: $0, words: Set(KnowledgeCorrection.words(of: $0))) }
        return facts.filter { fact in
            fact.telling.count > 1 && lines.contains { line in
                let missing = fact.telling.subtracting(line.words)
                return missing.isDisjoint(with: fact.values) && (corrects ? missing.isEmpty : 3 * missing.count <= fact.telling.count)
                    && denials(line.text) == fact.denials
            }
        }.map(\.id)
    }

    private static func denials(_ text: String) -> Int {
        KeepPhrases.denials(in: text) + KnowledgeCorrection.words(of: text).count(where: KnowledgeCorrection.cues.contains)
    }
}
