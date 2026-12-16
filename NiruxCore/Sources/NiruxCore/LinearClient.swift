import Foundation

/// Reads issues from Linear with a personal API key (https://linear.app/developers/graphql). The one thing it writes is
/// an issue's status.
public struct LinearClient: Sendable {
    public enum Failure: Error, Equatable {
        /// Revoked, or never a key.
        case keyRefused
        /// The key isn't allowed what was asked.
        case forbidden
        case notFound
        case rateLimited(retryAfter: TimeInterval?)
        case unavailable(status: Int)
        case answered(String)
        case unreadable
    }

    /// The Linear workspace a key opens, and whose key it is.
    public struct Account: Equatable, Sendable {
        public let workspace: String
        public let name: String
        public let user: String
    }

    static let endpoint = URL(string: "https://api.linear.app/graphql")!
    /// Under Linear's 250 a page, and far under the complexity it takes in one query.
    static let pageSize = 100

    private let key: String
    private let transport: NiruxCloudClient.Transport

    public init(key: String, transport: @escaping NiruxCloudClient.Transport = NiruxCloudClient.network) {
        self.key = key
        self.transport = transport
    }

    public func account() async throws -> Account {
        struct Read: Decodable {
            struct Viewer: Decodable { let name: String }
            struct Organization: Decodable { let name: String, urlKey: String }
            let viewer: Viewer
            let organization: Organization
        }
        let read: Read = try await send("query { viewer { name } organization { name urlKey } }", [:])
        return Account(workspace: read.organization.urlKey, name: read.organization.name, user: read.viewer.name)
    }

    /// The issue a key like "ENG-123" names today, also one it named before the issue changed team.
    public func issue(_ reference: String) async throws -> LinearIssue {
        struct Read: Decodable { let issue: LinearIssue }
        let read: Read = try await send("query($id: String!) { issue(id: $id) { \(LinearIssue.fields) } }", ["id": reference])
        return read.issue
    }

    /// The issues with these ids, archived ones too. One this key can't read is left out.
    public func issues(_ ids: [String]) async throws -> [LinearIssue] {
        struct Read: Decodable {
            struct Issues: Decodable { let nodes: [LinearIssue] }
            let issues: Issues
        }
        let query = "query($filter: IssueFilter!, $first: Int!) { issues(filter: $filter, first: $first, includeArchived: true) "
            + "{ nodes { \(LinearIssue.fields) } } }"
        var found: [LinearIssue] = []
        for start in stride(from: 0, to: ids.count, by: Self.pageSize) {
            let page = Array(ids[start..<min(start + Self.pageSize, ids.count)])
            let read: Read = try await send(query, ["filter": ["id": ["in": page]], "first": page.count])
            found += read.issues.nodes
        }
        return found
    }

    /// A team's statuses, in the order the team shows them.
    public func statuses(ofTeam id: String) async throws -> [LinearStatus] {
        struct Read: Decodable {
            struct Team: Decodable { let states: States }
            struct States: Decodable { let nodes: [LinearStatus] }
            let team: Team
        }
        let query = "query($id: String!) { team(id: $id) { states(first: \(Self.pageSize)) { nodes { id name type position } } } }"
        let read: Read = try await send(query, ["id": id])
        return read.team.states.nodes.sorted { ($0.rank, $0.position) < ($1.rank, $1.position) }
    }

    /// The issue as it is then.
    public func set(status: String, onIssue id: String) async throws -> LinearIssue {
        struct Read: Decodable {
            struct Update: Decodable { let issue: LinearIssue }
            let issueUpdate: Update
        }
        let mutation = "mutation($id: String!, $status: String!) { issueUpdate(id: $id, input: { stateId: $status }) "
            + "{ issue { \(LinearIssue.fields) } } }"
        let read: Read = try await send(mutation, ["id": id, "status": status])
        return read.issueUpdate.issue
    }

    /// What its Retry-After asks for: seconds, or a date, told from the server's own clock. Nil for anything else.
    private static func wait(_ response: HTTPURLResponse) -> TimeInterval? {
        let dates = DateFormatter()
        (dates.locale, dates.timeZone) = (Locale(identifier: "en_US_POSIX"), TimeZone(identifier: "GMT"))
        dates.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        func header(_ name: String) -> String? { response.value(forHTTPHeaderField: name)?.trimmingCharacters(in: .whitespaces) }
        guard let asked = header("Retry-After") else { return nil }
        if asked.wholeMatch(of: /[0-9]+/) != nil { return TimeInterval(asked).flatMap { $0.isFinite ? $0 : nil } }
        guard let end = dates.date(from: asked), let now = header("Date").flatMap(dates.date) else { return nil }
        return max(0, end.timeIntervalSince(now))
    }

    private struct Answer<Value: Decodable>: Decodable {
        struct Problem: Decodable {
            struct Extensions: Decodable {
                let type: String?
                let code: String?
                let userPresentableMessage: String?
            }
            let message: String
            let extensions: Extensions?

            func means(_ word: String) -> Bool {
                [extensions?.type, extensions?.code].contains { $0?.lowercased().hasPrefix(word) == true }
            }
        }
        let data: Value?
        let errors: [Problem]?
    }

    private struct Problems: Decodable { let errors: [Answer<LinearIssue>.Problem]? }

    private func send<Value: Decodable>(_ query: String, _ variables: [String: Any]) async throws -> Value {
        var request = URLRequest(url: Self.endpoint, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(key, forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["query": query, "variables": variables])
        let (data, response) = try await transport(request)
        let http = response as? HTTPURLResponse
        // Errors come with any status, 200 included, and beside data that is only part of the answer.
        let problem = (try? JSONDecoder().decode(Problems.self, from: data))?.errors?.first
        if http?.statusCode == 429 || problem?.means("ratelimited") == true {
            throw Failure.rateLimited(retryAfter: http.flatMap(Self.wait))
        }
        if http?.statusCode == 401 || problem?.means("authentication") == true { throw Failure.keyRefused }
        if problem?.means("forbidden") == true { throw Failure.forbidden }
        guard let status = http?.statusCode, status < 500 else { throw Failure.unavailable(status: http?.statusCode ?? 0) }
        if let problem {
            throw problem.message.hasPrefix("Entity not found") ? .notFound
                : Failure.answered(problem.extensions?.userPresentableMessage ?? problem.message)
        }
        guard (200..<300).contains(status) else { throw Failure.unavailable(status: status) }
        guard let value = (try? JSONDecoder().decode(Answer<Value>.self, from: data))?.data else { throw Failure.unreadable }
        return value
    }
}

/// The workspace and the key an issue's address names: https://linear.app/acme/issue/ENG-123/some-title.
public struct LinearLink: Equatable, Sendable {
    public let workspace: String
    public let key: String

    public init?(_ address: String) {
        guard let url = URL(string: address), url.scheme?.lowercased() == "https", url.host?.lowercased() == "linear.app",
              url.user == nil, url.password == nil, url.port == nil, url.pathComponents.count >= 4, url.pathComponents[2] == "issue"
        else { return nil }
        let key = url.pathComponents[3].uppercased()
        guard key.wholeMatch(of: /[A-Z][A-Z0-9]*-[0-9]+/) != nil else { return nil }
        self.workspace = url.pathComponents[1].lowercased()
        self.key = key
    }
}

/// An issue as Linear last told it, in the shape it tells it.
public struct LinearIssue: Codable, Equatable, Sendable {
    static let fields = "id identifier url title archivedAt trashed state { id name } team { id name } assignee { displayName }"

    public struct State: Codable, Equatable, Sendable {
        public let id: String, name: String

        public init(id: String, name: String) { (self.id, self.name) = (id, name) }
    }

    public struct Team: Codable, Equatable, Sendable { public let id: String, name: String }
    public struct Person: Codable, Equatable, Sendable { public let displayName: String }

    /// Stays the same when the issue changes team; the identifier doesn't.
    public let id: String
    public let identifier: String
    public let url: String
    public let title: String
    public let state: State
    public let team: Team
    public let assignee: Person?
    public let archivedAt: String?
    public let trashed: Bool?

    /// Its state, who has it and whether Linear put it away.
    public var facts: [String] {
        let end = trashed == true ? "in Linear’s trash" : archivedAt == nil ? nil : "archived"
        return [state.name, assignee?.displayName, end].compactMap { $0 }
    }
}

/// One of a team's statuses.
public struct LinearStatus: Decodable, Equatable, Sendable {
    private static let order = ["triage", "backlog", "unstarted", "started", "completed", "canceled", "duplicate"]

    public let id: String
    public let name: String
    public let type: String
    let position: Double

    public var state: LinearIssue.State { .init(id: id, name: name) }
    fileprivate var rank: Int { Self.order.firstIndex(of: type) ?? Self.order.count }
}

/// What Linear last said of a space's linked issues: a copy to read without a network, never a source.
public struct LinearReadings: Codable, Equatable, Sendable {
    public struct Reading: Codable, Equatable, Sendable {
        public let issue: LinearIssue
        public let date: Date
        /// The access that read it: no other one may show it.
        public let access: String

        public init(issue: LinearIssue, date: Date, access: String) {
            self.issue = issue
            self.date = date
            self.access = access
        }
    }

    /// By the issue's id.
    public var issues: [String: Reading] = [:]

    public init() {}

    /// Empty for a file that is missing or can't be read: the next answer writes it again.
    public init(contentsOf url: URL) {
        guard case .data(let data) = RegularFileRead.read(url, maxBytes: 4 << 20) else { return }
        self = (try? JSONDecoder().decode(Self.self, from: data)) ?? Self()
    }

    public func write(to url: URL) throws { try PrivateFileWrite.write(JSONEncoder().encode(self), to: url) }
}
