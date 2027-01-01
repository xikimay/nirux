import Foundation

/// A product task (docs/design/product.md): a promise and what proves it kept. The task is its journal: every change
/// is an event added at its end, by `ProductRegister.record` for a person, the Lead or an agent, by `settle` for what
/// Nirux reads. What the task says of itself is read from them in order, and nobody sets a status.
public struct ProductTask: Identifiable, Equatable, Sendable {
    public typealias Author = TaskThread.Author
    public typealias Problem = ProductRegister.Problem
    public typealias Brief = ProductRegister.Brief
    public typealias Check = ProductRegister.Check

    public let id: UUID
    public let number: Int
    public private(set) var events: [Event] = []

    public private(set) var brief = Brief(title: "")
    /// False for a brief the Lead proposed, until the user takes it or writes in it.
    public private(set) var isTaken = false
    public private(set) var requestKey: String?
    public private(set) var launches: [Launch] = []
    public var isEngaged: Bool { isTaken || !sessions.isEmpty }
    public private(set) var prerequisites: [UUID] = []
    private struct BeforeLinks: Equatable, Sendable {
        let sessions: [ProductRegister.Session]
        let verdicts: [String: Check]
        let pulls: [PullRequest]
    }
    private var beforeLinks: [BeforeLinks] = []
    public var canUndoLinks: Bool { !beforeLinks.isEmpty && !isClosed }

    public private(set) var suggestions: [ProductRegister.Session] = []
    public private(set) var sessions: [ProductRegister.Session] = []
    public private(set) var pullRequests: [PullRequest] = []
    /// Polling progress is saved alongside the journal. An unchanged answer adds no event.
    public internal(set) var checkDates: [String: Date] = [:]
    public private(set) var delivery: ProductRegister.Delivery?
    public private(set) var isDropped = false
    /// The Linear issue its link names, once Nirux read it there.
    public private(set) var issue: Issue?
    /// What a person last said of each criterion's text, while it speaks for the task as it is.
    private(set) var verdicts: [String: Check] = [:]

    init(id: UUID, number: Int, events: [Event]) {
        self.id = id
        self.number = number
        for event in events { apply(event) }
    }

    public struct Event: Codable, Equatable, Sendable {
        public let date: Date
        public let by: Author
        public let change: Change
    }

    public enum Change: Codable, Equatable, Sendable {
        case created
        case brief(title: String, detail: String, criteria: [Criterion])
        case priority(to: ProductRegister.Priority)
        /// Empty once unlinked.
        case linked(url: String)
        case after(tasks: [UUID])
        case taken
        case session(id: String, title: String)
        case requested(key: String)
        case reserved(Launch)
        case suggested(ProductRegister.Session)
        case declined(session: String)
        case associated([ProductRegister.Session])
        case revertedLinks
        case revision(url: String, sha: String, checks: [TestRun])
        case nightly(url: String, build: Int)
        case checked(criterion: String, passed: Bool, seen: Witness)
        case pullRequest(number: Int, url: String, standing: PullRequest.Standing, mergedAt: Date?, sources: Set<String>? = nil)
        /// Code merged after the check: the criterion is asked again.
        case again(criterion: String)
        case headChanged(criterion: String)
        case delivered(version: String)
        /// A dropped task comes back with its proofs; a delivered one has every criterion asked again.
        case reopened(why: String)
        case dropped(why: String)
        case note(text: String)
        /// What the session's agent learned.
        case learned(session: String, text: String)
        /// The issue the link names. Its id stays when its key and address change.
        case identified(id: String, key: String, url: String)
    }

    public struct Launch: Codable, Equatable, Sendable {
        public let key: String
        public let signature: String
        public let workspace: String
    }

    public struct TestRun: Codable, Equatable, Sendable {
        public enum Result: String, Codable, Sendable {
            case pending, failed, skipped, passed, cancelled, neutral

            public var blocksAfterMerge: Bool {
                switch self {
                case .pending, .failed, .cancelled: true
                case .passed, .skipped, .neutral: false
                }
            }
        }
        public let name: String
        public let result: Result
        public let run: Int?

        public init(_ name: String, _ result: Result, run: Int? = nil) {
            self.name = name
            self.result = result
            self.run = run
        }
    }

    public struct Issue: Equatable, Sendable {
        public let id: String
        public let key: String
        public let url: String
    }

    public struct Criterion: Codable, Equatable, Sendable, ExpressibleByStringLiteral {
        public enum Means: String, Codable, CaseIterable, Sendable {
            /// A person says what they saw.
            case attestation
            /// Nirux reads it: a pull request of its sessions merged and none is open.
            case merged
            /// Nirux reads it: a nightly carries all they merged.
            case nightly
        }

        /// What tells it from the task's others.
        public var text: String
        public var means: Means

        public init(_ text: String, means: Means = .attestation) {
            self.text = text
            self.means = means
        }

        public init(stringLiteral text: String) { self.init(text) }
    }

    /// What a person saw, and on what.
    public struct Witness: Codable, Equatable, Sendable {
        public var note: String
        public var build: String
        public var device: String

        public init(note: String, build: String = "", device: String = "") {
            self.note = note
            self.build = build
            self.device = device
        }
    }

    public struct PullRequest: Equatable, Sendable {
        public enum Standing: String, Codable, Sendable {
            case open, closed, merged
            /// A nightly carries it.
            case carried
        }

        public let number: Int
        /// What tells it from the others: a space has several repositories.
        public let url: String
        public let firstSeen: Date
        var sources: Set<String> = []
        public internal(set) var standing: Standing
        /// GitHub's word; without it, when Nirux saw an open one merged. Nil for one first seen merged at no known time.
        public internal(set) var mergedAt: Date?

        public internal(set) var head: String?
        public internal(set) var tests: [TestRun] = []
        public internal(set) var build: Int?

        public var isMerged: Bool { standing == .merged || standing == .carried }
        var repository: Substring { url.prefix(upTo: url.range(of: "/pull/")?.lowerBound ?? url.endIndex) }

        /// A merge is final: nothing but a nightly follows it.
        func takes(_ next: Standing) -> Bool {
            switch standing {
            case .open, .closed: next != standing
            case .merged: next == .carried
            case .carried: false
            }
        }
    }

    public enum Stage: String, Sendable, CaseIterable {
        case brief, build, proof, delivered
    }

    /// The date of what schema 1 kept without one.
    static let undated = Date(timeIntervalSince1970: 0)

    private mutating func apply(_ event: Event) {
        events.append(event)
        switch event.change {
        case .suggested, .declined, .associated, .revertedLinks, .note, .learned, .identified, .priority, .linked, .pullRequest, .again, .headChanged, .revision, .nightly: break
        default: beforeLinks.removeAll()
        }
        switch event.change {
        case .created: break
        case .brief(let title, let detail, let criteria):
            (brief.title, brief.detail, brief.criteria) = (title, detail, criteria)
            verdicts = [:]
        case .priority(let priority): brief.priority = priority
        case .linked(let url):
            brief.linearURL = url
            issue = nil
        case .identified(let id, let key, let url): issue = Issue(id: id, key: key, url: url)
        case .after(let tasks):
            prerequisites = tasks
            verdicts = [:]
        case .taken: isTaken = true
        case .requested(let key): requestKey = key
        case .reserved(let launch): launches.append(launch)
        case .suggested(let session): suggestions.append(session)
        case .declined(let id): suggestions.removeAll { $0.id == id }
        case .associated(let links):
            let ids = Set(links.map(\.id))
            suggestions.removeAll { ids.contains($0.id) }
            beforeLinks.append(.init(sessions: sessions, verdicts: verdicts, pulls: pullRequests))
            sessions += links
            verdicts = [:]
        case .revertedLinks:
            if let previous = beforeLinks.popLast() {
                sessions = previous.sessions
                let kept = Set(sessions.map(\.id))
                let original = Set(previous.pulls.map(\.url))
                // With no recorded source, any remaining session could have brought the new PR.
                pullRequests.removeAll { pull in
                    guard !original.contains(pull.url) else { return false }
                    return pull.sources.isEmpty ? kept.isEmpty : pull.sources.isDisjoint(with: kept)
                }
                let retained = Set(pullRequests.map(\.url))
                checkDates = checkDates.filter { retained.contains($0.key) }
                verdicts = pullRequests == previous.pulls ? previous.verdicts : [:]
            }
        case .revision(let url, let sha, let checks):
            if let index = pullRequests.firstIndex(where: { $0.url == url }) {
                if pullRequests[index].head != sha { checkDates[url] = nil }
                pullRequests[index].head = sha
                pullRequests[index].tests = checks
            }
        case .nightly(let url, let build):
            if let index = pullRequests.firstIndex(where: { $0.url == url }) { pullRequests[index].build = build }
        case .session(let id, let title):
            suggestions.removeAll { $0.id == id }
            sessions.append(.init(id: id, title: title))
            verdicts = [:]
        case .checked(let criterion, let passed, let seen):
            verdicts[criterion] = Check(criterion: criterion, passed: passed, seen: seen, date: event.date)
        case .pullRequest(let number, let url, let standing, let mergedAt, let sources):
            let index = pullRequests.firstIndex { $0.url == url } ?? pullRequests.endIndex
            let isNew = index == pullRequests.endIndex
            if isNew { pullRequests.append(PullRequest(number: number, url: url, firstSeen: event.date, standing: standing)) }
            if let sources { pullRequests[index].sources.formUnion(sources) }
            guard isNew || pullRequests[index].standing != standing else { break }
            if !pullRequests[index].isMerged { checkDates[url] = nil }
            pullRequests[index].standing = standing
            if pullRequests[index].isMerged {
                pullRequests[index].mergedAt = pullRequests[index].mergedAt ?? mergedAt ?? (isNew ? nil : event.date)
            }
        case .again(let criterion), .headChanged(let criterion): verdicts[criterion] = nil
        case .delivered(let version): delivery = .init(version: version, date: event.date)
        case .reopened:
            if delivery != nil { verdicts = [:] }
            (delivery, isDropped) = (nil, false)
        case .dropped: isDropped = true
        case .note, .learned: break
        }
        if event.by == .user, event.change.isWriting { isTaken = true }
    }

    mutating func add(_ change: Change, by author: Author, at date: Date) {
        apply(Event(date: date, by: author, change: change))
    }
}

extension ProductTask.Event {
    /// A note changes nothing of the task.
    fileprivate var rewrites: Bool {
        switch change {
        case .note, .learned: false
        case .session, .associated, .revertedLinks: true
        default: by != .nirux
        }
    }
}

extension ProductTask.Change {
    /// The user's own makes the brief theirs.
    fileprivate var isWriting: Bool {
        switch self {
        case .created, .brief: true
        default: false
        }
    }
}

extension ProductTask: Codable {
    private enum CodingKeys: String, CodingKey {
        case id, number, events, checkDates
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let events = try container.decode([Event].self, forKey: .events)
        guard events.first?.change == .created else {
            throw DecodingError.dataCorruptedError(forKey: .events, in: container, debugDescription: "A journal starts with its creation.")
        }
        self.init(id: try container.decode(UUID.self, forKey: .id), number: try container.decode(Int.self, forKey: .number), events: events)
        checkDates = try container.decodeIfPresent([String: Date].self, forKey: .checkDates) ?? [:]
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(number, forKey: .number)
        try container.encode(events, forKey: .events)
        if !checkDates.isEmpty { try container.encode(checkDates, forKey: .checkDates) }
    }
}

// MARK: - What it says of itself

extension ProductTask {
    public var reference: String { "P-\(number)" }
    private static let dayPrefix = "product-"
    public var dayID: String { Self.dayPrefix + id.uuidString }
    public static func productID(forDayID id: String) -> UUID? {
        guard id.hasPrefix(dayPrefix) else { return nil }
        return UUID(uuidString: String(id.dropFirst(dayPrefix.count)))
    }

    public var isClosed: Bool { delivery != nil || isDropped }

    /// The criteria a person checks.
    public var attestations: [Criterion] { brief.criteria.filter { $0.means == .attestation } }

    /// Every check, whatever it says of the task today.
    public var checks: [Check] {
        events.compactMap { event in
            guard case .checked(let criterion, let passed, let seen) = event.change else { return nil }
            return Check(criterion: criterion, passed: passed, seen: seen, date: event.date)
        }
    }

    /// What a person's checks say together: the failed one, or the last once every attestation passed.
    public var check: Check? {
        let said = attestations.map(verdict)
        if let failed = said.compactMap({ $0 }).first(where: { !$0.passed }) { return failed }
        return said.contains(nil) ? nil : said.compactMap { $0 }.max { $0.date < $1.date }
    }

    /// The criterion to check next: one that failed, then one nobody checked.
    public var unchecked: Criterion? {
        attestations.first { verdict(on: $0)?.passed == false } ?? attestations.first { verdict(on: $0) == nil }
    }

    /// Its sessions' pull requests merged, and none is open.
    public var isMerged: Bool { pullRequests.contains(where: \.isMerged) && !pullRequests.contains { $0.standing == .open } }

    /// What Nirux still has to read, once a person checked the rest.
    public var awaited: Criterion? { unchecked == nil ? brief.criteria.first { !holds($0) } : nil }

    /// What happened to the work: which Linear issue its link names says nothing of it.
    public var course: [Event] {
        events.filter { if case .identified = $0.change { false } else { true } }
    }

    /// Whether someone changed it since `read`: what Nirux notes of its pull requests is nobody's change.
    public func isRewritten(since read: Self) -> Bool {
        events.filter(\.rewrites) != read.events.filter(\.rewrites)
    }

    public func verdict(on criterion: Criterion) -> Check? { verdicts[criterion.text] }

    public func holds(_ criterion: Criterion) -> Bool {
        switch criterion.means {
        case .attestation: verdict(on: criterion)?.passed == true
        case .merged: isMerged
        case .nightly: isMerged && isCarried
        }
    }

    /// A nightly carries all its repository merged before: one merged into another pull request's branch is in no
    /// changelog. A train can merge several in the same second, which doesn't say which came first.
    private var isCarried: Bool {
        let shipped = Dictionary(grouping: pullRequests.filter { $0.standing == .carried }, by: \.repository)
            .mapValues { $0.compactMap(\.mergedAt).max() ?? .distantPast }
        return !shipped.isEmpty && pullRequests.filter { $0.standing == .merged }.allSatisfy { merged in
            shipped[merged.repository].map { (merged.mergedAt ?? merged.firstSeen) < $0 } ?? true
        }
    }

    /// Everything the brief asks for holds: a person may confirm the delivery.
    public var isProven: Bool { !brief.criteria.isEmpty && brief.criteria.allSatisfy(holds) }

    /// A merge leads to Proof, a failed check back to Build.
    public var stage: Stage {
        if delivery != nil { return .delivered }
        if check?.passed ?? isMerged { return .proof }
        return sessions.isEmpty && checks.isEmpty ? .brief : .build
    }

    public var delegation: String {
        [brief.title, delegationDetail].compactMap { $0 }.joined(separator: "\n\n")
    }

    public var delegationDetail: String? {
        var parts = [brief.detail]
        let asked = brief.criteria.map(\.text)
        if !asked.isEmpty { parts.append((asked.count == 1 ? "Delivery criterion\n" : "Delivery criteria\n") + asked.joined(separator: "\n")) }
        let failed = attestations.compactMap(verdict).filter { !$0.passed }
        if !failed.isEmpty { parts.append("Failed verification\n" + failed.map(\.seen.note).joined(separator: "\n")) }
        let text = parts.filter { !$0.isEmpty }.joined(separator: "\n\n")
        return text.isEmpty ? nil : text
    }

    public func matches(_ query: String) -> Bool {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty || ([reference, brief.title, brief.detail, brief.linearURL, issue?.key ?? ""] + brief.criteria.map(\.text))
            .contains { $0.localizedCaseInsensitiveContains(term) }
    }
}
