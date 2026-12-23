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
        public let isLead: Bool
        public let title: String
        public let space: Space
        public let character: AgentCharacter?
        public let cli: String?
        public let status: String?
        public let taskId: String?

        enum CodingKeys: CodingKey { case source, id, title, space, character, cli, status, taskId }

        public init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            let source = try fields.decode(String.self, forKey: .source)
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
        /// All it lacks is the agents, which no Mac has shown for two minutes.
        public let isSilent: Bool

        enum CodingKeys: CodingKey { case tasks, agents, complete }

        public init(from decoder: Decoder) throws {
            typealias Rows = [Readable<NiruxCloud.TaskSummary>]
            let rows: Rows
            let all: Bool
            let silent: Bool
            if let fields = try? decoder.container(keyedBy: CodingKeys.self) {
                rows = try fields.decode(Rows.self, forKey: .tasks)
                let profiles = try fields.decode([Readable<NiruxCloud.AgentPresence>].self, forKey: .agents)
                agents = profiles.compactMap(\.value)
                let told = try fields.decodeIfPresent(Bool.self, forKey: .complete) != false
                all = told && agents.count == profiles.count
                silent = !told && profiles.isEmpty
            } else {
                rows = try Rows(from: decoder)
                agents = []
                all = true
                silent = false
            }
            tasks = rows.compactMap(\.value)
            complete = all && tasks.count == rows.count
            isSilent = silent && tasks.count == rows.count
        }
    }

    public func phoneListing() async throws -> PhoneListing {
        try await send("GET", "tasks", query: [URLQueryItem(name: "presence", value: "1")], timeout: 15)
    }
}
