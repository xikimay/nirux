import CryptoKit
import Foundation

/// A fact of a space in one sentence, attached to proofs that a machine
/// checks again without a model (docs/design/knowledge-bricks.md). Never
/// edited: when a proof stops holding, the brick closes and a new one
/// replaces it. Its file keeps only what never changes; what does (checks,
/// closing, suspicion, use) lives in `KnowledgeState`.
public struct KnowledgeBrick: Codable, Equatable, Sendable {
    public var sentence: String
    /// A few words naming what it is about ("backing layer"): what a brick
    /// replacing it shares, and what a user's correction would name.
    public var subject: String
    public var scope: Scope
    public var proofs: [Proof]
    /// The macOS major version it was validated on, for a fact macOS may
    /// change: on another major it expires until someone reconfirms it.
    public var macOS: Int?
    /// The brick it replaces.
    public var replaces: String?
    /// The bricks it rests on: when one stops being served, it is flagged.
    public var restsOn: [String]?
    /// Who proposed it, as shown ("the Lead").
    public var proposedBy: String?
    /// When the user validated it; nil while it is only proposed.
    public var validatedAt: TimeInterval?

    public init(
        sentence: String, subject: String, scope: Scope, proofs: [Proof], macOS: Int? = nil, replaces: String? = nil,
        restsOn: [String]? = nil, proposedBy: String? = nil, validatedAt: TimeInterval? = nil
    ) {
        self.sentence = sentence
        self.subject = subject
        self.scope = scope
        self.proofs = proofs
        self.macOS = macOS
        self.replaces = replaces
        self.restsOn = restsOn
        self.proposedBy = proposedBy
        self.validatedAt = validatedAt
    }

    /// What the files of a repository or folder it concerns.
    public struct Scope: Codable, Equatable, Sendable {
        /// The space anchor's key: `git:<common git dir>` or `folder:<path>`.
        public var anchor: String
        /// The repository's or folder's name, as shown.
        public var name: String
        /// Relative to the checkout's top or the folder: a file, a folder
        /// (its files), or a pattern with `*`, `**` and `?`.
        public var paths: [String]

        public init(anchor: String, name: String, paths: [String]) {
            self.anchor = anchor
            self.name = name
            self.paths = paths
        }

        /// The whole space: a fact about no repository, folder or file.
        public static let space = Scope(anchor: "space", name: "this space", paths: [])
        public var isSpace: Bool { anchor == Self.space.anchor }
    }

    /// The content a brick is known by: the same fact on the same proofs is
    /// the same brick, whoever proposed it and whenever.
    public var id: String {
        struct Content: Encodable {
            let sentence: String, subject: String, scope: Scope, proofs: [Proof], macOS: Int?, replaces: String?, restsOn: [String]?
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = (try? encoder.encode(Content(
            sentence: sentence, subject: subject, scope: scope, proofs: proofs, macOS: macOS, replaces: replaces,
            restsOn: restsOn.flatMap { $0.isEmpty ? nil : $0 }
        ))) ?? Data()
        return "b-" + SHA256.hash(data: data).prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    public static let secretProblem = "This looks like a password or a key: Nirux keeps none."

    /// What it says, and the words that prove it.
    public var words: [String] {
        let quotes = proofs.compactMap { proof -> String? in
            switch proof {
            case .said(let quote, _), .typed(let quote, _): quote
            default: nil
            }
        }
        return [sentence, subject] + quotes
    }

    /// Whether some proof is checked again: without one, the brick expires.
    public var isRechecked: Bool { proofs.contains(where: \.isRechecked) }
}

// MARK: - Proofs

/// Something outside the base that shows the fact, and how a machine sees
/// it still holds. Only declarative checks: nothing a brick carries runs.
public enum Proof: Equatable, Sendable {
    /// A pull request merged into the base branch.
    case pullRequest(Int)
    /// A commit on the base branch.
    case commit(String)
    /// A file at the base branch's tip.
    case file(path: String)
    /// Words a file holds at the base branch's tip, line breaks and comment
    /// marks aside.
    case text(path: String, text: String)
    /// A committed test, by its function's name.
    case test(path: String, name: String)
    /// Words a web page shows.
    case page(url: String, quote: String)
    /// What an agent says the user said, on a day (YYYY-MM-DD).
    case said(quote: String, day: String)
    /// What the user typed to an agent: Nirux found it there itself.
    case typed(quote: String, day: String)
    /// The user wrote the brick's sentence in Knowledge.
    case written(day: String)
    /// A picture or a PDF the user gave, copied beside the bricks.
    case document(name: String, sha256: String)

    /// Checked again at each merge, or each day for a page. The others prove
    /// the fact was true, not that it still is.
    public var isRechecked: Bool {
        switch self {
        case .file, .text, .test, .page: return true
        case .pullRequest, .commit, .said, .typed, .written, .document: return false
        }
    }

    /// Read in the base branch's history, which a folder doesn't have.
    public var readsHistory: Bool {
        switch self {
        case .pullRequest, .commit: return true
        case .file, .text, .test, .page, .said, .typed, .written, .document: return false
        }
    }

    /// What Nirux saw when it checked it; nil when no check exists.
    public var finding: String? {
        switch self {
        case .pullRequest: return "merged"
        case .commit: return "in the history"
        case .file: return "file found"
        case .text, .page: return "text found"
        case .test: return "test found"
        case .typed: return "typed by you"
        case .written: return "written by you"
        case .document: return "copy kept"
        case .said: return nil
        }
    }

    /// As a brick's card names it.
    public var label: String {
        switch self {
        case .pullRequest(let number): return "PR #\(number)"
        case .commit(let sha): return "commit \(sha.prefix(7))"
        case .file(let path): return path
        case .text(let path, let text): return "“\(Self.clipped(text, 40))” in \((path as NSString).lastPathComponent)"
        case .test(let path, let name): return "test \(name) in \((path as NSString).lastPathComponent)"
        case .page(let url, _): return "page " + (URL(string: url)?.host ?? url)
        case .said(_, let day), .typed(_, let day), .written(let day): return "you, \(day)"
        case .document(let name, _): return name
        }
    }

    /// As an agent reads it, to whom "you" is itself.
    public var cited: String {
        switch self {
        case .said(_, let day), .typed(_, let day), .written(let day): return "the user, \(day)"
        case .document: return "a picture or PDF of theirs"
        case .pullRequest, .commit, .file, .text, .test, .page: return label
        }
    }

    static func clipped(_ text: String, _ limit: Int) -> String {
        text.count <= limit ? text : String(text.prefix(limit - 1)) + "…"
    }
}

extension Proof: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind, number, sha, path, text, name, url, quote, day, sha256
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func string(_ key: CodingKeys) throws -> String { try container.decode(String.self, forKey: key) }
        switch try string(.kind) {
        case "pullRequest": self = .pullRequest(try container.decode(Int.self, forKey: .number))
        case "commit": self = .commit(try string(.sha))
        case "file": self = .file(path: try string(.path))
        case "text": self = .text(path: try string(.path), text: try string(.text))
        case "test": self = .test(path: try string(.path), name: try string(.name))
        case "page": self = .page(url: try string(.url), quote: try string(.quote))
        case "said": self = .said(quote: try string(.quote), day: try string(.day))
        case "typed": self = .typed(quote: try string(.quote), day: try string(.day))
        case "written": self = .written(day: try string(.day))
        case "document": self = .document(name: try string(.name), sha256: try string(.sha256))
        case let kind: throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "Unknown proof \(kind)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .pullRequest(let number):
            try container.encode("pullRequest", forKey: .kind)
            try container.encode(number, forKey: .number)
        case .commit(let sha):
            try container.encode("commit", forKey: .kind)
            try container.encode(sha, forKey: .sha)
        case .file(let path):
            try container.encode("file", forKey: .kind)
            try container.encode(path, forKey: .path)
        case .text(let path, let text):
            try container.encode("text", forKey: .kind)
            try container.encode(path, forKey: .path)
            try container.encode(text, forKey: .text)
        case .test(let path, let name):
            try container.encode("test", forKey: .kind)
            try container.encode(path, forKey: .path)
            try container.encode(name, forKey: .name)
        case .page(let url, let quote):
            try container.encode("page", forKey: .kind)
            try container.encode(url, forKey: .url)
            try container.encode(quote, forKey: .quote)
        case .said(let quote, let day):
            try container.encode("said", forKey: .kind)
            try container.encode(quote, forKey: .quote)
            try container.encode(day, forKey: .day)
        case .typed(let quote, let day):
            try container.encode("typed", forKey: .kind)
            try container.encode(quote, forKey: .quote)
            try container.encode(day, forKey: .day)
        case .written(let day):
            try container.encode("written", forKey: .kind)
            try container.encode(day, forKey: .day)
        case .document(let name, let sha256):
            try container.encode("document", forKey: .kind)
            try container.encode(name, forKey: .name)
            try container.encode(sha256, forKey: .sha256)
        }
    }
}

// MARK: - What a brick may hold

extension KnowledgeBrick {
    public static let maxSentenceLength = 300
    public static let maxSubjectLength = 60
    public static let maxPaths = 10
    public static let maxProofs = 6
    public static let maxQuoteLength = 300
    public static let maxBases = 5
    public static let maxDocumentNameLength = 120

    /// Why it can't be a brick, or nil: one sentence, a subject, the files
    /// it concerns, at least one proof, each well formed.
    public var problem: String? {
        if let problem = Self.lineProblem(sentence, name: "sentence", range: 10...Self.maxSentenceLength) { return problem }
        if !Self.isOneSentence(sentence) {
            return "sentence must be one sentence: put another fact in a brick of its own."
        }
        if let problem = Self.lineProblem(subject, name: "subject", range: 2...Self.maxSubjectLength) { return problem }
        guard scope.isSpace ? scope.paths.isEmpty : (1...Self.maxPaths).contains(scope.paths.count) else {
            return "paths must name 1 to \(Self.maxPaths) files or folders."
        }
        if let path = scope.paths.first(where: { !Self.isRelativePath($0) }) {
            return "“\(path)” must be a path relative to the repository’s top, without “..”."
        }
        guard (1...Self.maxProofs).contains(proofs.count) else { return "A brick needs 1 to \(Self.maxProofs) proofs." }
        if let bases = restsOn {
            guard bases.count <= Self.maxBases, bases.allSatisfy(KnowledgeLinks.isBrickID), Set(bases).count == bases.count else {
                return "rests_on names at most \(Self.maxBases) bricks by their ids (b-…), each once."
            }
            if let replaced = replaces, bases.contains(replaced) {
                return "A brick can't rest on the brick it replaces."
            }
        }
        for proof in proofs {
            if let problem = Self.problem(of: proof) { return problem }
        }
        return nil
    }

    static let abbreviations: Set<String> = ["etc", "vs", "cf", "approx", "incl", "eg", "ie", "ex", "resp", "fig", "no", "nr", "dr", "mr", "mrs", "st"]

    /// No end of a sentence before a capital, but a period after an
    /// abbreviation ("e.g.", "etc.") or a number ("macOS 15.").
    static func isOneSentence(_ text: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: #"(\S+)([.!?;])\s+\p{Lu}"#) else { return true }
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        return matches.allSatisfy { match in
            guard let tokenRange = Range(match.range(at: 1), in: text), let markRange = Range(match.range(at: 2), in: text),
                  text[markRange] == "." else { return false }
            let token = text[tokenRange].trimmingCharacters(in: CharacterSet(charactersIn: "(\"'“‘"))
            return token.contains(".") || token.allSatisfy({ $0.isNumber || $0 == "." }) || abbreviations.contains(token.lowercased())
        }
    }

    static func problem(of proof: Proof) -> String? {
        switch proof {
        case .pullRequest(let number):
            return number > 0 ? nil : "A pull request proof needs its number."
        case .commit(let sha):
            return sha.range(of: "^[0-9a-f]{7,40}$", options: .regularExpression) != nil ? nil : "A commit proof needs a hex SHA."
        case .file(let path):
            return isRelativePath(path) ? nil : "“\(path)” must be a path relative to the repository’s top."
        case .text(let path, let text):
            return isRelativePath(path) ? lineProblem(text, name: "A file proof’s text", range: 3...maxQuoteLength)
                : "“\(path)” must be a path relative to the repository’s top."
        case .test(let path, let name):
            guard isRelativePath(path) else { return "“\(path)” must be a path relative to the repository’s top." }
            return name.range(of: #"^[A-Za-z_][A-Za-z0-9_]{0,120}$"#, options: .regularExpression) != nil
                ? nil : "A test proof needs the test function’s name."
        case .page(let url, let quote):
            guard let parsed = URL(string: url), parsed.scheme == "https", parsed.host?.isEmpty == false else {
                return "A page proof needs an https URL."
            }
            return lineProblem(quote, name: "A page proof’s quote", range: 10...maxQuoteLength)
        case .said(let quote, let day), .typed(let quote, let day):
            return isDay(day) ? lineProblem(quote, name: "The user’s words", range: 3...maxQuoteLength) : "The user’s words need their day as YYYY-MM-DD."
        case .written(let day):
            return isDay(day) ? nil : "What the user wrote needs its day as YYYY-MM-DD."
        case .document(let name, let sha256):
            return sha256.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil
                ? lineProblem(name, name: "A document’s name", range: 1...maxDocumentNameLength) : "A document needs its SHA-256."
        }
    }

    private static func isDay(_ day: String) -> Bool {
        day.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil
    }

    private static func lineProblem(_ text: String, name: String, range: ClosedRange<Int>) -> String? {
        guard range.contains(text.count), !text.contains(where: \.isNewline),
              text.trimmingCharacters(in: .whitespaces) == text
        else { return "\(name) must be one line of \(range.lowerBound) to \(range.upperBound) characters." }
        return nil
    }

    static func isRelativePath(_ path: String) -> Bool {
        !path.isEmpty && path.count <= 200 && !path.hasPrefix("/") && !path.contains("\0")
            && !path.split(separator: "/").contains("..") && !path.contains(where: \.isNewline)
    }
}
