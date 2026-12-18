import Foundation

/// A read-only view of the session and its Product tasks. Git actions still use WorkspaceState.prInfo.
struct SessionPullRequests {
    struct Key: Hashable, Sendable {
        let repository: GitHubRepository
        let number: Int

        var repositoryName: String {
            repository.host == GitHub.host ? repository.ownerAndName : "\(repository.host)/\(repository.ownerAndName)"
        }

        var url: String { "https://\(repository.host)/\(repository.ownerAndName)/pull/\(number)" }

        init?(_ address: String, number: Int? = nil) {
            guard let pull = CIFailure.pullRequest(url: address), pull.number > 0,
                  number == nil || number == pull.number,
                  let repository = GitHubRepository(pullRequestURL: address),
                  GitHubRepository.isValid(ownerAndName: repository.ownerAndName)
            else { return nil }
            self.repository = repository
            self.number = pull.number
            guard address.lowercased() == url else { return nil }
        }
    }

    enum Status: String, Codable, Sendable, CaseIterable {
        case conflict, failed, changes, blocked, cancelled, stale, review, pending, open, draft, passed, merged, closed

        var label: String {
            switch self {
            case .failed: "CI failed"
            case .cancelled: "CI cancelled"
            case .changes: "Changes requested"
            case .stale: "CI stale"
            case .pending: "CI running"
            case .passed: "CI passed"
            default: rawValue.capitalized
            }
        }

        var priority: Int { Self.allCases.firstIndex(of: self) ?? Self.allCases.count }
        var needsAttention: Bool { [.conflict, .failed, .changes, .blocked].contains(self) }
        var isCI: Bool { [.passed, .failed, .cancelled, .pending].contains(self) }
        var isFinal: Bool { self == .merged || self == .closed }

        static func status(_ info: PRInfo) -> Self {
            if info.state == .merged { return .merged }
            if info.state == .closed { return .closed }
            if info.mergeable == "CONFLICTING" { return .conflict }
            let checks = info.checks.map(CIStatusTool.standing)
            if checks.contains(.failed) { return .failed }
            if checks.contains(.cancelled) { return .cancelled }
            if info.ciStatus == "FAILURE" { return .failed }
            if info.reviewDecision == "CHANGES_REQUESTED" { return .changes }
            if info.ciStatus == "PENDING" { return .pending }
            if info.isDraft { return .draft }
            if info.reviewDecision == "REVIEW_REQUIRED" { return .review }
            if ["BLOCKED", "DIRTY"].contains(info.mergeStateStatus) { return .blocked }
            return checks.contains(.passed) ? .passed : .open
        }

        static func status(_ pull: ProductTask.PullRequest) -> Self {
            if pull.isMerged { return .merged }
            if pull.standing == .closed { return .closed }
            guard GitHub.objectID(pull.head) != nil else { return .open }
            let results = pull.tests.map(\.result)
            if results.contains(.failed) { return .failed }
            if results.contains(.cancelled) { return .cancelled }
            if results.contains(.pending) { return .pending }
            return results.contains(.passed) ? .passed : .open
        }
    }

    struct Observation: Codable, Equatable, Sendable {
        let space: String
        let url: String
        let branch: String
        let head: String?
        let status: Status
        let date: Date
        var linked: Bool

        init?(_ info: PRInfo, space: String, branch: String, date: Date, linked: Bool) {
            guard let key = Key(info.url, number: info.number) else { return nil }
            self.space = space
            url = key.url
            self.branch = branch
            head = GitHub.objectID(info.headRefOid)
            let result = Status.status(info)
            status = head == nil && result.isCI ? .stale : result
            self.date = date
            self.linked = linked
        }
    }

    struct Reading {
        let key: Key
        var status: Status
        var date: Date?
        var head: String?
        var branch: String?
        var source: String
        var failed = false

        var address: String { "\(key.repositoryName) #\(key.number)" }

        func isCached(at now: Date) -> Bool {
            failed || date.map { now.timeIntervalSince($0) > 300 } ?? true
        }

        func precedes(_ other: Self) -> Bool {
            (status.priority, key.url) < (other.status.priority, other.key.url)
        }
    }

    struct Task {
        let title: String
        let sessions: [String]
        let pulls: [Reading]

        init(_ task: ProductTask) {
            title = "\(task.reference) · \(task.brief.title)"
            sessions = task.sessions.map(\.id)
            var dates: [String: Date] = [:]
            var revisions: [String: (head: String, failed: Bool, date: Date)] = [:]
            for event in task.events {
                switch event.change {
                case .pullRequest(_, let url, _, _, _): dates[url] = event.date
                case .revision(let url, let head, let tests):
                    // An all-skipped run cannot clear or redate a failure on this commit.
                    if let last = revisions[url], last.failed, last.head == head,
                       tests.allSatisfy({ $0.result == .skipped || $0.result == .neutral }) { continue }
                    revisions[url] = (head, tests.contains { $0.result == .failed }, event.date)
                default: break
                }
            }
            pulls = task.pullRequests.compactMap { pull in
                guard let key = Key(pull.url, number: pull.number) else { return nil }
                let head = GitHub.objectID(pull.head)
                var status = Status.status(pull)
                var date = dates[pull.url] ?? pull.firstSeen
                if pull.standing == .open, head != nil, let revision = revisions[pull.url], revision.head == pull.head {
                    date = revision.date
                    if revision.failed { status = .failed }
                }
                return Reading(key: key, status: status, date: date, head: head, source: "Product")
            }
        }
    }

    struct Summary: Hashable {
        let count: Int
        let repository: String
        let number: Int
        let status: Status
        let cached: Bool
    }

    struct Group {
        let title: String
        let pulls: [Reading]
    }

    let groups: [Group]
    let count: Int
    let current: Key?
    let linked: Set<Key>
    let observed: Set<Key>

    func summary(at date: Date) -> Summary? {
        guard let first = groups.first?.pulls.first, count > 1 || current == nil else { return nil }
        let repo = first.key.repository
        let ambiguous = groups.contains { group in
            group.pulls.contains { $0.key.repository.name == repo.name && $0.key.repository != repo }
        }
        return Summary(count: count, repository: ambiguous ? first.key.repositoryName : repo.name, number: first.key.number,
                       status: first.status, cached: !first.status.isFinal && first.isCached(at: date))
    }

    init(session: String, tasks: [Task], history: [String: [AgentSessionRecord.PullRequest]],
         saved: [Observation], live: [String: Reading]) {
        current = live[session]?.key
        linked = Set(saved.filter(\.linked).compactMap { Key($0.url) })
        var readings: [Key: Reading] = [:]
        func include(_ new: Reading) {
            guard let old = readings[new.key] else { readings[new.key] = new; return }
            let newer = (new.date ?? .distantPast) > (old.date ?? .distantPast)
            let merged = old.status == .merged || new.status == .merged
            let useNew = merged && old.status != new.status ? new.status == .merged : newer
            var latest = useNew ? new : old
            let previous = useNew ? old : new
            // A bare open state carries no checks. Keep dated evidence only on the same revision.
            if latest.status == .open, previous.status.isCI, latest.head != nil, latest.head == previous.head {
                latest = previous
            }
            latest.branch = latest.branch ?? old.branch ?? new.branch
            readings[new.key] = latest
        }
        func addSession(_ id: String) -> Set<Key> {
            var keys = Set<Key>()
            for pull in history[id] ?? [] {
                guard let key = Key(pull.url, number: pull.number), let state = GitHub.PullRequestState(pull.state) else { continue }
                keys.insert(key)
                let status: Status = state == .merged ? .merged : state == .closed ? .closed : .open
                include(Reading(key: key, status: status, source: "History"))
            }
            if let reading = live[id] { keys.insert(reading.key); include(reading) }
            return keys
        }
        var own = addSession(session)
        for record in saved {
            guard let key = Key(record.url) else { continue }
            own.insert(key)
            include(Reading(key: key, status: record.status, date: record.date, head: record.head,
                            branch: record.branch, source: "Saved"))
        }
        observed = own
        var remaining = own
        var sections: [(String, Set<Key>)] = []
        for task in tasks where task.sessions.contains(session) {
            var keys = Set(task.pulls.map(\.key))
            task.pulls.forEach(include)
            for sibling in task.sessions where sibling != session { keys.formUnion(addSession(sibling)) }
            sections.append((task.title, keys))
            remaining.subtract(keys)
        }
        sections.append(("This session", remaining))
        count = readings.count
        groups = sections.compactMap { title, keys -> Group? in
            let pulls = keys.compactMap { readings[$0] }.sorted { $0.precedes($1) }
            return pulls.isEmpty ? nil : Group(title: title, pulls: pulls)
        }.sorted { $0.pulls[0].precedes($1.pulls[0]) }
    }
}

extension SessionPullRequests {
    static func verify(_ key: Key, space: String, date: Date, read: GitHub.CLI.Runner) -> Observation? {
        guard key.repository.host == GitHub.host else { return nil }
        let call = GitHub.CLI.Call(["pr", "view", key.url, "--json", CIStatusTool.fields])
        guard let data = try? read(call).flatMap(\.result).get(),
              let candidate = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let info = PRDetect.pullRequestInfo(from: candidate), Key(info.url, number: info.number) == key,
              GitHub.objectID(info.headRefOid) != nil,
              let branch = candidate["headRefName"] as? String, !branch.isEmpty else { return nil }
        return Observation(info, space: space, branch: branch, date: date, linked: true)
    }
}
