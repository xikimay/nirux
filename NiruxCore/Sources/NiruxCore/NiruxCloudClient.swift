import Foundation

/// The API of a nirux-cloud server, through Cloudflare Access.
public struct NiruxCloudClient: Sendable {
    /// Sends a request and hands back the answer as it came.
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    /// Sends a request and hands each line of a 2xx answer to `line` as it
    /// comes; the answer, with the body of one that isn't 2xx.
    public typealias Follow = @Sendable (URLRequest, _ line: (String) async throws -> Void) async throws -> (URLResponse, Data)

    public let server: URL
    public let token: NiruxCloud.ServiceToken
    /// A paired phone's `DeviceToken`: Access lets the phones' service
    /// token in, the server only with it.
    public let bearer: String?
    let transport: Transport
    private let follower: Follow

    public init(
        server: URL, token: NiruxCloud.ServiceToken, bearer: String? = nil, transport: @escaping Transport = NiruxCloudClient.network,
        follow: @escaping Follow = NiruxCloudClient.following
    ) {
        self.server = server
        self.token = token
        self.bearer = bearer
        self.transport = transport
        self.follower = follow
    }

    /// The tasks this Nirux can read; one it can't (a newer server's) is left out.
    public func tasks() async throws -> [NiruxCloud.TaskSummary] {
        try await taskListing().tasks
    }

    /// Missing tasks can be forgotten only when every row was understood.
    public func taskListing() async throws -> (tasks: [NiruxCloud.TaskSummary], complete: Bool) {
        let listed: [Readable<NiruxCloud.TaskSummary>] = try await send("GET", "tasks", timeout: 15)
        let tasks = listed.compactMap(\.value).filter { !$0.requiresLeadAccess }
        return (tasks, tasks.count == listed.count)
    }

    /// Ownership checks need a complete list, including tasks Settings could skip.
    public func handoffTasks() async throws -> [NiruxCloud.TaskSummary] {
        let tasks: [NiruxCloud.TaskSummary] = try await send("GET", "tasks", timeout: 15)
        guard !tasks.contains(where: \.requiresLeadAccess) else { throw Failure.unreadable("Unexpected Lead in task list") }
        return tasks
    }

    /// The protocol the server speaks: 2 with waits and tasks the Mac
    /// runs, 1 for a server from before it said (it answers 404).
    public func protocolVersion() async throws -> Int {
        try await capabilities().version
    }

    public struct Capabilities: Decodable, Sendable {
        public let version: Int
        public let agentPresence: Int?
        public let phones: Bool?
        public let directMessagesV1: Bool?
        /// Whether a phone may stop the turn a Mac offers: a server from
        /// before refuses a Mac that names one.
        public let directInterruptV1: Bool?
        public let directHoldingV1: Bool?
        public let leadConversationV1: Bool?
        public let agyLeadConversationV1: Bool?
        public let macStartsV1: Bool?
        /// Whether an Antigravity profile keeps the thread it names: a server
        /// from before hides both.
        public let agyThreadsV1: Bool?
        /// Whether it keeps a copy of a session for a machine to go on with.
        public let copiesV1: Bool?
        /// The same for Codex's sessions and Antigravity's: a server from before keeps Claude's only.
        public let codexCopiesV1, agyCopiesV1: Bool?
        /// Whether sessions can start on machines of the server.
        public let machinesV1: Bool?
        public var liveScreen: String?

        public var copiedAgents: [NiruxCloud.Agent] {
            guard copiesV1 == true else { return [] }
            return [.claude] + (codexCopiesV1 == true ? [.codex] : []) + (agyCopiesV1 == true ? [.agy] : [])
        }

        public var offersLiveScreen: Bool {
            liveScreen == LiveScreenGrant.protocolName && phones == true && directMessagesV1 == true && directInterruptV1 == true
        }

        public var offersLeadConversations: Bool {
            version == 7 && phones == true && directMessagesV1 == true && leadConversationV1 == true
        }

        public func offersLeadConversation(for agent: NiruxCloud.Agent) -> Bool {
            offersLeadConversations && (agent != .agy || agyLeadConversationV1 == true)
        }
    }

    public func capabilities() async throws -> Capabilities {
        do {
            return try await send("GET", "protocol", timeout: 15)
        } catch Failure.answered(status: 404, _) {
            // A 404 is also what any other site answers: only a server
            // that lists its tasks is an older nirux-cloud.
            _ = try await tasks()
            return Capabilities(version: 1, agentPresence: nil, phones: nil, directMessagesV1: nil, directInterruptV1: nil,
                                directHoldingV1: nil, leadConversationV1: nil, agyLeadConversationV1: nil, macStartsV1: nil, agyThreadsV1: nil,
                                copiesV1: nil, codexCopiesV1: nil, agyCopiesV1: nil, machinesV1: nil)
        }
    }

    /// The journal's entries after number `after`, 500 at most.
    public func journal(_ taskID: String, after: Int) async throws -> [NiruxCloud.Entry] {
        try await send("GET", "tasks/\(taskID)/journal", query: [URLQueryItem(name: "after", value: String(after))])
    }

    /// The journal after number `after`, page after page until an empty
    /// one: the whole of it is what `Runner.resuming` starts on.
    public func wholeJournal(_ taskID: String, after start: Int = 0) async throws -> [NiruxCloud.Entry] {
        var read: [NiruxCloud.Entry] = []
        while true {
            let after = read.last?.seq ?? start
            let page = try await journal(taskID, after: after).filter { $0.seq > after }
            guard !page.isEmpty else { return read }
            read += page
        }
    }

    /// Writes `data` in the journal of a task this Mac runs, once per
    /// `key`; the entry's number. A key writes one entry: the server
    /// answers a key it knows with the entry it wrote then, and this
    /// throws `keyTaken` when that is another one (the task's own start
    /// key included). The server answers 409 once the task is no longer
    /// the Mac's.
    public func append(_ data: NiruxCloud.EntryData, to taskID: String, key: UUID) async throws -> Int {
        struct Written: Encodable {
            let key: String
            let from = NiruxCloud.Side.mac
            let data: NiruxCloud.EntryData
        }
        let entry: NiruxCloud.Entry = try await send(
            "POST", "tasks/\(taskID)/journal", body: Written(key: key.uuidString.lowercased(), data: data)
        )
        guard entry.data == data else { throw Failure.keyTaken }
        return entry.seq
    }

    /// The import records its Claude session in the task journal before acknowledging it.
    public func importedSession(_ taskID: String) async throws -> String? {
        try await wholeJournal(taskID).lazy.compactMap { if case .session(let id) = $0.data { id } else { nil } }.first
    }

    private struct Created: Decodable {
        struct Task: Decodable { let id: String }
        let task: Task
    }

    /// The new task's id on the server.
    public func importTask(_ task: NiruxCloud.ImportTask) async throws -> String {
        let created: Created = try await send("POST", "tasks/import", body: task)
        return created.task.id
    }

    /// Starts a task this Mac runs, in the server's journal from its first
    /// entry; the same `key` gives the same task back. Its id on the server.
    public func startOnMac(
        title: String, agent: NiruxCloud.Agent, workspace: NiruxCloud.Workspace, key: UUID
    ) async throws -> String {
        struct Start: Encodable {
            let title: String
            let agent: NiruxCloud.Agent
            let workspace: NiruxCloud.Workspace
            let owner = NiruxCloud.Side.mac
            let key: String
        }
        let created: Created = try await send(
            "POST", "tasks", body: Start(title: title, agent: agent, workspace: workspace, key: key.uuidString.lowercased())
        )
        return created.task.id
    }

    /// Asks for the task: its owner stops its agent, then hands it over. The number of the journal entry that asks.
    public func request(_ taskID: String, side: NiruxCloud.Side) async throws -> Int {
        struct Recorded: Decodable { let seq: Int }
        let asked: Recorded = try await send("POST", "tasks/\(taskID)/request", body: ["side": side])
        return asked.seq
    }

    /// The conversation `side` holds once the task is its own; the server
    /// answers 409 before.
    /// `asCopy`: its code as a copy's, over a commit of origin.
    public func session(_ taskID: String, side: NiruxCloud.Side, asCopy: Bool = false) async throws -> NiruxCloud.Session? {
        struct Held: Decodable { let session: NiruxCloud.Session? }
        let query = [URLQueryItem(name: "side", value: side.rawValue)] + (asCopy ? [URLQueryItem(name: "code", value: "1")] : [])
        let held: Held = try await send("GET", "tasks/\(taskID)/session", query: query)
        return held.session
    }

    func send<Answer: Decodable>(
        _ method: String, _ path: String, query: [URLQueryItem] = [], body: (any Encodable)? = nil, timeout: TimeInterval = 60
    ) async throws -> Answer {
        let (data, response) = try await transport(try request(method, path, query: query, body: body, timeout: timeout))
        try Self.check(response, data)
        do {
            return try JSONDecoder().decode(Answer.self, from: data)
        } catch {
            throw Failure.unreadable(Failure.reason(error))
        }
    }

    /// Sends a request the server answers without a body.
    func perform(_ method: String, _ path: String, body: (any Encodable)? = nil) async throws {
        let (data, response) = try await transport(try request(method, path, query: [], body: body, timeout: 60))
        try Self.check(response, data)
    }

    /// Hands each entry of a task's journal after number `after` to `each`
    /// as the server writes it, until the server or the network ends the
    /// stream, or the task writes nothing for `idle` seconds
    /// (`URLError.timedOut`): Cloudflare cuts a silent stream at 100.
    public func follow(
        _ taskID: String, after: Int, idle: TimeInterval = 90, each: (NiruxCloud.Entry) async throws -> Void
    ) async throws {
        var request = try request(
            "GET", "tasks/\(taskID)/events", query: [URLQueryItem(name: "after", value: String(after))], body: nil, timeout: idle
        )
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let (response, body) = try await follower(request) { line in
            // Each entry is one data line, its JSON holding its number. One that can't be read ends the
            // stream: skipped, it would be lost, since reading on starts after the last entry handed.
            guard line.hasPrefix("data:") else { return }
            try await each(try JSONDecoder().decode(NiruxCloud.Entry.self, from: Data(line.dropFirst(5).utf8)))
        }
        try Self.check(response, body)
    }

    func request(
        _ method: String, _ path: String, query: [URLQueryItem], body: (any Encodable)?, timeout: TimeInterval
    ) throws -> URLRequest {
        let url = server.appending(path: path)
        var request = URLRequest(url: query.isEmpty ? url : url.appending(queryItems: query), timeoutInterval: timeout)
        request.httpMethod = method
        if path == "leads" || path == "protocol" { request.cachePolicy = .reloadIgnoringLocalCacheData }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = try JSONEncoder().encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        request.setValue(token.clientID, forHTTPHeaderField: "CF-Access-Client-Id")
        request.setValue(token.clientSecret, forHTTPHeaderField: "CF-Access-Client-Secret")
        if let bearer { request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
        return request
    }

    static func check(_ response: URLResponse, _ body: Data) throws {
        guard let http = response as? HTTPURLResponse else { throw Failure.notHTTP }
        guard (200..<300).contains(http.statusCode) else {
            throw Failure(status: http.statusCode, location: http.value(forHTTPHeaderField: "Location"), body: body)
        }
    }

    /// Why no machine takes a session.
    public enum Refusal: String, Decodable, Sendable {
        case macHeard = "mac-heard", newerCopy = "newer-copy", noCopy = "no-copy", notTheMacs = "not-the-macs"
        case machineAway = "machine-away", agentNotReady = "agent-not-ready"
        case notOffered = "not-offered", noRepository = "no-repository", idUsed = "id-used"
    }

    public enum Failure: LocalizedError, Equatable {
        /// Access sent its sign-in page: no Service Auth policy of the
        /// server's application lets the token in.
        case signInAsked
        /// Access refused the token, saying nothing the API would.
        case refused
        /// The API turned the request down, with its reason when it gave one.
        case answered(status: Int, reason: String?)
        /// Turned down for a reason this app knows, and in the server's words.
        case turnedDown(Refusal, String)
        /// Not an answer of nirux-cloud's API, and why.
        case unreadable(String)
        /// Something other than HTTP answered.
        case notHTTP
        /// The key had already written another entry.
        case keyTaken

        init(status: Int, location: String?, body: Data) {
            struct Reason: Decodable { let error: String }
            struct Known: Decodable { let reason: Refusal }
            let reason = (try? JSONDecoder().decode(Reason.self, from: body))?.error
            let signIn = location.flatMap(URL.init(string:)).map {
                $0.host?.hasSuffix(".cloudflareaccess.com") == true || $0.path.hasPrefix("/cdn-cgi/access/")
            }
            if (300..<400).contains(status), signIn == true {
                self = .signInAsked
            } else if [401, 403].contains(status), reason == nil {
                self = .refused
            } else if status == 409, let reason, let known = try? JSONDecoder().decode(Known.self, from: body) {
                self = .turnedDown(known.reason, reason)
            } else {
                self = .answered(status: status, reason: reason)
            }
        }

        /// Access denied entry, or the import route rejected the body before creating the task.
        public var saysTheTaskWasNotTaken: Bool {
            switch self {
            case .signInAsked, .refused: true
            case .answered(let status, let reason): status == 400 && reason != nil
            case .turnedDown, .unreadable, .notHTTP, .keyTaken: false
            }
        }

        public var isConflict: Bool {
            switch self {
            case .turnedDown, .answered(status: 409, _): true
            default: false
            }
        }

        /// What didn't decode, and where.
        static func reason(_ error: Error) -> String {
            guard let decoding = error as? DecodingError else { return error.localizedDescription }
            let context: DecodingError.Context
            switch decoding {
            case .keyNotFound(let key, let found): return "no \(key.stringValue)" + located(found.codingPath)
            case .typeMismatch(_, let found), .valueNotFound(_, let found), .dataCorrupted(let found): context = found
            @unknown default: return String(describing: decoding)
            }
            return context.debugDescription + located(context.codingPath)
        }

        private static func located(_ path: [CodingKey]) -> String {
            path.isEmpty ? "" : " at " + path.map { $0.intValue.map(String.init) ?? $0.stringValue }.joined(separator: ".")
        }

        public var errorDescription: String? {
            switch self {
            case .signInAsked:
                "Cloudflare Access asked for a sign-in: add a Service Auth policy with this token to the server’s application."
            case .refused:
                "Cloudflare Access refused the service token."
            case .answered(let status, let reason):
                reason.map { String(localized: "The server answered \(String(status)): \($0).") }
                    ?? String(localized: "The server answered \(String(status)).")
            case .turnedDown(_, let words):
                Self.answered(status: 409, reason: words).errorDescription
            case .unreadable(let reason):
                String(localized: "The answer isn’t one of a nirux-cloud server (\(reason)).")
            case .notHTTP:
                String(localized: "Nirux got no HTTP answer from the server.")
            case .keyTaken:
                String(localized: "The server holds another entry under this key.")
            }
        }
    }

    struct Readable<Value: Decodable>: Decodable {
        let value: Value?
        init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
    }

    /// Never following a redirect: Access's sign-in page reads as a refusal,
    /// not as the page it leads to.
    public static func transport(over session: URLSession) -> Transport {
        { request in try await session.data(for: request, delegate: StayOnServer()) }
    }

    /// Keeps no cookie, cache or credential: each request gets in with its
    /// own token, never on the CF_Authorization cookie an earlier one got.
    public static var stateless: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return configuration
    }

    /// `transport(over:)` for an answer read line by line, split on LF
    /// alone as server-sent events are: `bytes.lines` also splits on
    /// U+2028, which JSON leaves raw in a string.
    public static func follow(over session: URLSession) -> Follow {
        { request, line in
            let (bytes, response) = try await session.bytes(for: request, delegate: StayOnServer())
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return (response, try await bytes.reduce(into: Data()) { $0.append($1) })
            }
            var read = Data()
            for try await byte in bytes {
                guard byte == UInt8(ascii: "\n") else {
                    read.append(byte)
                    continue
                }
                try await line(String(decoding: read.last == UInt8(ascii: "\r") ? read.dropLast() : read, as: UTF8.self))
                read.removeAll(keepingCapacity: true)
            }
            return (response, Data())
        }
    }

    public static let network = transport(over: URLSession(configuration: stateless))
    public static let following = follow(over: URLSession(configuration: stateless))
}

extension NiruxCloud {
    /// "nirux.example.com": the address without its scheme.
    public static func name(_ server: URL) -> String {
        String(server.absoluteString.dropFirst((server.scheme?.count ?? 0) + 3))
    }

    /// What `error`, from a request to `server`, means, and what to check.
    public static func diagnosis(of error: Error, server: URL) -> String {
        let name = name(server)
        if let failure = error as? NiruxCloudClient.Failure {
            switch failure {
            case .signInAsked:
                return "Cloudflare Access asked for a sign-in instead of taking the service token. Check the Client ID and the "
                    + "Client Secret (Cloudflare shows a secret only once: make a new token if in doubt), and that \(name)’s Access "
                    + "application has a policy with the Service Auth action that includes this token."
            case .refused:
                return "Cloudflare Access refused the service token: it may have expired or been revoked (Zero Trust › Access › "
                    + "Service credentials), or a policy of \(name)’s Access application blocks it."
            case .answered(403, "Cloudflare Access refused this request"):
                return "\(name) refused this token. Once phones are set up there, it lets in only the tokens whose Client IDs "
                    + "NIRUX_MAC_CLIENT_ID and NIRUX_PHONES_CLIENT_ID name: after making a new token, set its Client ID there too "
                    + "(nirux-cloud’s deploy/README.md, Phones)."
            case .answered(let status, nil) where status == 404:
                return String(localized: """
                    \(name) has no nirux-cloud API at this address (it answered 404): use the hostname your Cloudflare Tunnel \
                    sends to the server’s api service.
                    """)
            case .answered(let status, _) where [502, 503, 504].contains(status) || (520...530).contains(status):
                return String(localized: """
                    Cloudflare reached no server behind \(name) (HTTP \(String(status))): the tunnel or the server is down. On the \
                    server, check that its containers run (docker compose ps).
                    """)
            case .unreadable, .notHTTP:
                return String(localized: "\(name) answered, but not as a nirux-cloud server: check the address. \(failure.errorDescription ?? "")")
            case .answered, .turnedDown, .keyTaken:
                return failure.errorDescription ?? ""
            }
        }
        guard let url = error as? URLError else { return error.localizedDescription }
        switch url.code {
        case .cannotFindHost, .dnsLookupFailed:
            return String(localized: "No server answers to \(server.host ?? name): check the address.")
        case .notConnectedToInternet:
            return "This Mac is offline."
        case .cannotConnectToHost, .timedOut, .networkConnectionLost:
            return String(localized: "\(name) didn’t answer: check the address and the network, and that the server runs.")
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid,
             .serverCertificateHasUnknownRoot, .clientCertificateRejected:
            return String(localized: "The secure connection to \(name) failed: \(url.localizedDescription)")
        default:
            return url.localizedDescription
        }
    }
}

final class StayOnServer: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}

extension NiruxCloud {
    public struct Picture: Codable, Identifiable, Equatable, Sendable {
        public static let firstProtocol = 7
        public static let perMessage = 4
        public static let maxBytes = 1_000_000
        public static let maxSide = 2_000

        /// Leave room for the private file references in an 8,000-scalar Mac prompt.
        public static let maxCaption = 7_600

        public static func captionFits(_ text: String) -> Bool {
            text.unicodeScalars.prefix(maxCaption + 1).count <= maxCaption
        }

        public enum Format: String, Codable, Sendable {
            case jpeg = "image/jpeg"
            case png = "image/png"
            case gif = "image/gif"
            case webp = "image/webp"

            public var fileExtension: String { String(rawValue.dropFirst("image/".count)) }
        }

        public let id: UUID
        public let format: Format
        public let bytes: Data

        public init?(id: UUID, format: Format, bytes: Data) {
            guard !bytes.isEmpty, bytes.count <= Self.maxBytes else { return nil }
            self.id = id
            self.format = format
            self.bytes = bytes
        }
    }
}

extension NiruxCloudClient {
    public func upload(_ image: NiruxCloud.Picture, to taskID: String) async throws {
        var request = try request("PUT", Self.imagePath(image.id, of: taskID), query: [], body: nil, timeout: 30)
        request.setValue(image.format.rawValue, forHTTPHeaderField: "Content-Type")
        request.httpBody = image.bytes
        let (body, response) = try await transport(request)
        try Self.check(response, body)
    }

    public func image(_ id: UUID, of taskID: String) async throws -> NiruxCloud.Picture {
        var request = try request("GET", Self.imagePath(id, of: taskID), query: [], body: nil, timeout: 20)
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        let (body, response) = try await transport(request)
        try Self.check(response, body)
        guard let format = response.mimeType.flatMap(NiruxCloud.Picture.Format.init(rawValue:)),
              let image = NiruxCloud.Picture(id: id, format: format, bytes: body) else {
            throw Failure.unreadable("the reply’s image is missing, too large or in an unknown format")
        }
        return image
    }

    private static func imagePath(_ id: UUID, of taskID: String) -> String {
        "tasks/\(taskID)/images/\(id.uuidString.lowercased())"
    }
}

extension NiruxCloudClient.Capabilities {
    private enum LeadAgentKeys: CodingKey { case agyLeadConversationV1 }

    private enum Keys: CodingKey { case version, agentPresence, phones, directMessagesV1, directInterruptV1, directHoldingV1,
        leadConversationV1, macStartsV1, agyThreadsV1, copiesV1, codexCopiesV1, agyCopiesV1, machinesV1, liveScreen }

    public init(from decoder: Decoder) throws {
        let data = try decoder.container(keyedBy: Keys.self)
        version = try data.decode(Int.self, forKey: .version)
        agentPresence = try data.decodeIfPresent(Int.self, forKey: .agentPresence)
        phones = try? data.decode(Bool.self, forKey: .phones)
        directMessagesV1 = try data.decodeIfPresent(Bool.self, forKey: .directMessagesV1)
        directInterruptV1 = try? data.decode(Bool.self, forKey: .directInterruptV1)
        directHoldingV1 = try? data.decode(Bool.self, forKey: .directHoldingV1)
        leadConversationV1 = try? data.decode(Bool.self, forKey: .leadConversationV1)
        agyLeadConversationV1 = try? decoder.container(keyedBy: LeadAgentKeys.self).decode(Bool.self, forKey: .agyLeadConversationV1)
        macStartsV1 = try? data.decode(Bool.self, forKey: .macStartsV1)
        liveScreen = try? data.decode(String.self, forKey: .liveScreen)
        agyThreadsV1 = try? data.decode(Bool.self, forKey: .agyThreadsV1)
        copiesV1 = try? data.decode(Bool.self, forKey: .copiesV1)
        codexCopiesV1 = try? data.decode(Bool.self, forKey: .codexCopiesV1)
        agyCopiesV1 = try? data.decode(Bool.self, forKey: .agyCopiesV1)
        machinesV1 = try? data.decode(Bool.self, forKey: .machinesV1)
    }
}
