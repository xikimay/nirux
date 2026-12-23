import Foundation

extension NiruxCloud {
    public struct SharedAgent: Encodable, Equatable, Sendable {
        /// A separate identity namespace keeps a Lead card out of workspace-to-journal associations.
        public static let leadPrefix = "lead-"
        public let id: String
        public let title: String
        public let space: Space
        public let character: AgentCharacter?
        public let cli: String?
        public let status: String?
        public let journal: String?
        public let thread: Bool?
        public let resumeTarget: UUID?

        public init(
            id: String, title: String, space: Space, character: AgentCharacter?, cli: String?, status: Status?,
            journal: String?, thread: Bool, resumeTarget: UUID? = nil
        ) {
            self.id = id
            self.title = taskTitle(title)
            self.space = space
            self.character = character
            self.cli = cli
            self.status = status?.rawValue
            self.journal = journal
            self.thread = thread && journal != nil ? true : nil
            self.resumeTarget = journal != nil && status == .stopped && !thread ? resumeTarget : nil
        }
    }

    public struct AgentPresence: Decodable, Equatable, Sendable, Identifiable {
        public let id: String
        /// The Mac's, as in a start listing.
        public let source: String
        /// The Mac hasn't been heard for two minutes: `status` is the last it told.
        public let isAway: Bool
        public let heardAt: Date?
        public let isLead: Bool
        public let title: String
        public let space: Space
        public let character: AgentCharacter?
        public let cli: String?
        public let status: String?
        public let taskId: String?

        enum CodingKeys: CodingKey { case source, away, seenAt, id, title, space, character, cli, status, taskId }

        public init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            source = try fields.decode(String.self, forKey: .source)
            isAway = try fields.decodeIfPresent(Bool.self, forKey: .away) == true
            heardAt = try fields.decodeIfPresent(String.self, forKey: .seenAt).flatMap(ISO8601Timestamp.date)
            let workspace = try fields.decode(String.self, forKey: .id)
            guard !source.isEmpty, !source.contains(":"), !workspace.isEmpty else {
                throw DecodingError.dataCorruptedError(forKey: .id, in: fields, debugDescription: "Invalid agent identity")
            }
            id = "agent:\(source):\(workspace)"
            space = try fields.decode(Space.self, forKey: .space)
            isLead = workspace.hasPrefix(SharedAgent.leadPrefix)
            if isLead {
                title = "Lead"
                character = nil
                cli = nil
                status = nil
                taskId = nil
                return
            }
            title = try fields.decode(String.self, forKey: .title)
            character = try? fields.decode(AgentCharacter.self, forKey: .character)
            cli = try fields.decodeIfPresent(String.self, forKey: .cli)
            status = try fields.decodeIfPresent(String.self, forKey: .status)
            taskId = try fields.decodeIfPresent(String.self, forKey: .taskId)
        }

        public var agentName: String {
            if isLead { return "Read-only" }
            return switch cli {
            case "grok": "Grok"
            case "gemini": "Gemini"
            case "opencode": "OpenCode"
            default: cli.flatMap(Agent.init(rawValue:))?.name ?? "Unknown CLI"
            }
        }

        public func matches(_ query: String) -> Bool {
            let words = [title, space.name, agentName, "Agent", "on your Mac"]
            return query.split(whereSeparator: \.isWhitespace).allSatisfy { word in words.contains { $0.localizedStandardContains(word) } }
        }
    }
}

extension NiruxCloudClient {
    public func publish(
        _ agents: [NiruxCloud.SharedAgent], ordinary: [String], journalOnly: [String] = [], source: String, secret: String, revision: Int
    ) async throws {
        struct Snapshot: Encodable {
            let secret: String
            let revision: Int
            let agents: [NiruxCloud.SharedAgent]
            let ordinary: [String]
            let journalOnly: [String]?
        }
        struct Receipt: Decodable { let revision: Int }
        let receipt: Receipt = try await send(
            "PUT", "agents/\(source)", body: Snapshot(
                secret: secret, revision: revision, agents: agents, ordinary: ordinary, journalOnly: journalOnly.isEmpty ? nil : journalOnly
            ), timeout: 15
        )
        guard receipt.revision == revision else { throw Failure.unreadable("Wrong presence revision") }
    }

    public struct PhoneListing: Decodable, Sendable {
        public let tasks: [NiruxCloud.TaskSummary]
        public let agents: [NiruxCloud.AgentPresence]
        public let complete: Bool
        public let silence: Silence?

        /// No Mac of these agents has been heard for two minutes.
        public enum Silence: Equatable, Sendable {
            /// Of a server that lists none of them then.
            case agentsMissing
            case agentsAway(lastHeard: NiruxCloud.AgentPresence)
        }

        enum CodingKeys: CodingKey { case tasks, agents, complete }

        public init(from decoder: Decoder) throws {
            let fields = try? decoder.container(keyedBy: CodingKeys.self)
            let rows = try fields?.decode([Readable<NiruxCloud.TaskSummary>].self, forKey: .tasks) ?? .init(from: decoder)
            let profiles = try fields?.decode([Readable<NiruxCloud.AgentPresence>].self, forKey: .agents) ?? []
            let isWhole = try fields?.decodeIfPresent(Bool.self, forKey: .complete) ?? true
            tasks = rows.compactMap(\.value)
            agents = profiles.compactMap(\.value)
            let isReadable = tasks.count == rows.count && agents.count == profiles.count
            complete = isWhole && isReadable
            let lastAway = agents.allSatisfy(\.isAway) ? agents.max { ($0.heardAt ?? .distantPast) < ($1.heardAt ?? .distantPast) } : nil
            // Why: "away" would hide that this version can't read some of the list.
            silence = !isReadable ? nil : agents.isEmpty && !isWhole ? .agentsMissing : lastAway.map(Silence.agentsAway)
        }
    }

    public func phoneListing() async throws -> PhoneListing {
        try await send("GET", "tasks", query: ["presence", "away"].map { URLQueryItem(name: $0, value: "1") }, timeout: 15)
    }
}
