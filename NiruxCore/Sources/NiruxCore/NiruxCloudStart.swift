import Foundation

extension NiruxCloud {
    /// What a paired iPhone may start on this Mac (packages/protocol's StartOffer).
    public struct StartOffer: Codable, Equatable, Sendable {
        public struct Place: Codable, Equatable, Sendable {
            public let id: String
            public let name: String
            /// Nil when no machine could clone it, and to a server without `machinesV1`, which refuses the field.
            public let repository: Repository?

            public init(id: String, name: String, repository: Repository? = nil) {
                self.id = id
                self.name = name
                self.repository = repository
            }
        }

        public struct Repository: Codable, Equatable, Sendable {
            public let url: String
            /// The one a new session starts from.
            public let branch: String

            public init(url: String, branch: String) {
                self.url = url
                self.branch = branch
            }
        }

        public struct Space: Codable, Equatable, Sendable {
            public let id: String
            public let name: String
            public let order: Int
            /// Where a session can start, the default first; none: a new folder.
            public let places: [Place]
            /// The default first.
            public let agents: [Agent]

            public init(_ space: NiruxCloud.Space, places: [Place], agents: [Agent]) {
                id = space.id
                name = space.name
                order = space.order
                self.places = places
                self.agents = agents
            }
        }

        public let on: Bool
        /// The Mac's.
        public let name: String
        public let spaces: [Space]?

        /// `spaces` nil: the Mac's switch is off.
        public init(name: String, spaces: [Space]?) {
            on = spaces != nil
            self.name = name
            self.spaces = spaces
        }

        public func takes(_ request: StartRequest) -> Bool {
            spaces?.contains { space in
                space.id == request.space && space.agents.contains(request.agent)
                    && (request.place == nil ? space.places.isEmpty : space.places.contains { $0.id == request.place })
            } == true
        }
    }

    public struct StartRequest: Codable, Equatable, Sendable {
        public let id: UUID
        /// The Mac it names, as `SharedAgent`s' source.
        public let source: String
        public let space: String
        public let place: String?
        public let agent: Agent
        /// The machine to start on; nil: the Mac itself.
        public let machine: String?
        public let text: String

        public init(id: UUID, source: String, space: String, place: String?, agent: Agent, machine: String? = nil, text: String) {
            self.id = id
            self.source = source
            self.space = space
            self.place = place
            self.agent = agent
            self.machine = machine
            self.text = text
        }
    }

    public enum StartEnd: Codable, Equatable, Sendable {
        case started
        case refused(String)
        /// Begun, and no one can say whether a session came of it.
        case uncertain
    }

    /// The server's last word on a request.
    public struct StartReceipt: Codable, Equatable, Sendable {
        public enum State: String, Codable, Sendable { case queued, claimed, started, refused, uncertain, cancelled, expired }

        public let id: UUID
        public let state: State
        /// The session's, once the Mac shares it.
        public let taskId: String?
        public let detail: String?

        public init(id: UUID, state: State, taskId: String? = nil, detail: String? = nil) {
            self.id = id
            self.state = state
            self.taskId = taskId
            self.detail = detail
        }
    }

    public struct StartListing: Decodable, Equatable, Sendable {
        public struct Mac: Decodable, Equatable, Sendable {
            public let source: String
            /// Whether it can take a request now.
            public let active: Bool
            public let seenAt: String?
            public let offer: StartOffer

            public var heardAt: Date? { seenAt.flatMap(ISO8601Timestamp.date) }
        }

        /// The last heard first.
        public let macs: [Mac]
        /// None from a server without `machinesV1`.
        public let machines: [Machine]
        /// This phone's.
        public let starts: [StartReceipt]

        enum CodingKeys: CodingKey { case macs, machines, starts }

        public init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            macs = try fields.decode([Mac].self, forKey: .macs)
            machines = try fields.decodeIfPresent([NiruxCloudClient.Readable<Machine>].self, forKey: .machines)?.compactMap(\.value) ?? []
            starts = try fields.decode([StartReceipt].self, forKey: .starts)
        }
    }

    /// Whatever runs the server's sessions: another Mac or any other computer.
    public struct Machine: Decodable, Equatable, Sendable, Identifiable {
        public let id: String
        public let name: String
        /// Its own words for its system, to show and never to compare.
        public let system: String
        /// Those that can take a session now.
        public let agents: [Agent]
        /// Why each of the others can't.
        public let troubles: [String]
        public let active: Bool

        enum CodingKeys: CodingKey { case id, name, system, agents, active }

        public init(from decoder: Decoder) throws {
            struct Runner: Decodable {
                let agent: Agent
                let ready: Bool
                let detail: String?
            }
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            id = try fields.decode(String.self, forKey: .id)
            name = try fields.decode(String.self, forKey: .name)
            system = try fields.decode(String.self, forKey: .system)
            active = try fields.decode(Bool.self, forKey: .active)
            let runners = try fields.decode([NiruxCloudClient.Readable<Runner>].self, forKey: .agents).compactMap(\.value)
            agents = runners.filter(\.ready).map(\.agent)
            troubles = runners.filter { !$0.ready }.compactMap(\.detail)
        }
    }

    /// `fitted`, without the control characters a server turns down.
    public static func plain(_ text: String, to limit: Int = 200) -> String {
        fitted(String(String.UnicodeScalarView(text.unicodeScalars.map { $0.properties.generalCategory == .control ? " " : $0 })), to: limit)
    }
}

/// The Mac's side of the sessions a paired iPhone starts. `secret` proves which Mac speaks.
extension NiruxCloudClient {
    private struct StartReply: Decodable {
        let head: NiruxCloud.StartRequest?
        let granted: Bool?
    }

    /// Publishes `offer`; the oldest request waiting for this Mac. The server keeps the offer of the highest `revision`.
    public func pollStarts(_ offer: NiruxCloud.StartOffer, revision: Int, secret: String) async throws -> NiruxCloud.StartRequest? {
        struct Poll: Encodable {
            let type = "poll"
            let revision: Int
            let offer: NiruxCloud.StartOffer
        }
        return try await answerStarts(Poll(revision: revision, offer: offer), secret: secret).head
    }

    /// Whether the server gave `id` to this Mac: once, whatever is asked again.
    public func takeStart(_ id: UUID, secret: String) async throws -> Bool {
        do {
            return try await answerStarts(["type": "take", "id": id.uuidString], secret: secret).granted == true
        } catch Failure.answered(status: 409, _) {
            return false
        }
    }

    /// A start the server closed already keeps its own end.
    public func finishStart(_ id: UUID, _ end: NiruxCloud.StartEnd, secret: String) async throws {
        var body = ["type": "finish", "id": id.uuidString]
        switch end {
        case .started: body["state"] = "started"
        case .uncertain: body["state"] = "uncertain"
        case .refused(let why):
            body["state"] = "refused"
            let detail = NiruxCloud.plain(why, to: 500)
            if !detail.isEmpty { body["detail"] = detail }
        }
        do {
            _ = try await answerStarts(body, secret: secret)
        } catch Failure.answered(status: 409, _) {}
    }

    private func answerStarts(_ body: any Encodable, secret: String) async throws -> StartReply {
        var request = try request("POST", "starts/mac", query: [], body: body, timeout: 15)
        request.setValue(secret, forHTTPHeaderField: "X-Nirux-Source")
        let (data, response) = try await transport(request)
        try Self.check(response, data)
        do {
            return try JSONDecoder().decode(StartReply.self, from: data)
        } catch {
            throw Failure.unreadable(Failure.reason(error))
        }
    }
}

/// A paired phone's side.
extension NiruxCloudClient {
    public func starts() async throws -> NiruxCloud.StartListing { try await send("GET", "starts", timeout: 15) }

    /// The same `request` sent again starts nothing more.
    public func start(_ request: NiruxCloud.StartRequest) async throws -> NiruxCloud.StartReceipt {
        struct Send: Encodable {
            let type = "send"
            let start: NiruxCloud.StartRequest
        }
        return try await send("POST", "starts", body: Send(start: request), timeout: 15)
    }

    /// Reserves `id` too when the server never had it: a late copy starts nothing.
    public func cancelStart(_ id: UUID) async throws -> NiruxCloud.StartReceipt {
        try await send("POST", "starts", body: ["type": "cancel", "id": id.uuidString], timeout: 15)
    }
}
