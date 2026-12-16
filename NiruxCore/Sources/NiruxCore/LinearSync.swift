import Foundation

/// What a space tells Linear of its tasks: their stage, for the teams the user turned it on for, and nothing else.
///
/// Linear owns the issue and its status. Nirux checks the stage and the last status both agreed on before sending.
public struct LinearSync: Codable, Equatable, Sendable {
    public typealias Stage = ProductTask.Stage
    public typealias Status = LinearIssue.State

    public struct Team: Codable, Equatable, Sendable {
        public let workspace: String
        /// A stage without a status says nothing.
        public let says: [Stage: Status]
    }

    /// The access and the particular link that may rely on an unanswered write.
    public struct Source: Codable, Equatable, Sendable {
        let task: UUID
        let generation: Int?
        public let access: String

        public init(_ task: ProductTask, access: String) {
            self.task = task.id
            generation = task.linearLinkGeneration
            self.access = access
        }
    }

    struct Agreement: Codable, Equatable, Sendable {
        let team: String
        let stage: Stage
        /// The status's id.
        let status: String
        /// The one Nirux last asked for, which Linear may have set without Nirux hearing of it.
        var asked: String?
        var requestID: UUID?
        var source: Source?
    }

    public enum Step: Equatable, Sendable {
        case none
        /// Nothing to send: what Linear says now goes with this stage.
        case agree
        case send(Status)
        /// Someone changed the status in Linear, and Nirux would say this one.
        case conflict(Status)
    }

    /// By team id.
    public private(set) var teams: [String: Team] = [:]
    /// By issue id.
    private var agreements: [String: Agreement] = [:]

    public init() {}

    /// Off for a file that is missing or can't be read.
    public init(contentsOf url: URL) {
        guard case .data(let data) = RegularFileRead.read(url, maxBytes: 4 << 20) else { return }
        self = (try? JSONDecoder().decode(Self.self, from: data)) ?? Self()
    }

    public func write(to url: URL) throws { try PrivateFileWrite.write(JSONEncoder().encode(self), to: url) }

    /// What Linear says then is taken as agreed: turning it on sends nothing.
    public mutating func turnOn(_ says: [Stage: Status], forTeam team: String, in workspace: String) {
        turnOff(team: team)
        teams[team] = Team(workspace: workspace, says: says)
    }

    public mutating func turnOff(team: String) {
        teams[team] = nil
        agreements = agreements.filter { $0.value.team != team }
    }

    public mutating func turnOff(workspace: String) {
        teams.filter { $0.value.workspace == workspace }.keys.forEach { turnOff(team: $0) }
    }

    public func step(for issue: LinearIssue, at stage: Stage, from source: Source? = nil) -> Step {
        guard let team = teams[issue.team.id], issue.archivedAt == nil, issue.trashed != true else { return .none }
        // Statuses belong to a team: an issue that changed team starts again.
        guard let last = agreements[issue.id], last.team == issue.team.id else { return .agree }
        if let old = last.source, let source, (old.task, old.generation) != (source.task, source.generation) { return .agree }
        guard last.stage != stage, let status = team.says[stage] else { return .none }
        if status.id == issue.state.id { return .agree }
        let possiblySent = last.source == source && last.asked == issue.state.id
        return last.status == issue.state.id || possiblySent ? .send(status) : .conflict(status)
    }

    public mutating func agree(on issue: LinearIssue, at stage: Stage) {
        agreements[issue.id] = Agreement(team: issue.team.id, stage: stage, status: issue.state.id)
    }

    /// To keep before the request leaves: its answer can be lost.
    public mutating func ask(_ status: Status, of issue: LinearIssue, requestID: UUID, from source: Source) {
        guard let last = agreements[issue.id], last.team == issue.team.id else { return }
        agreements[issue.id] = Agreement(
            team: last.team, stage: last.stage, status: issue.state.id, asked: status.id, requestID: requestID, source: source
        )
    }

    /// Two attempts can have the same issue, status and stage. A refusal settles only its own attempt.
    public mutating func refuse(_ requestID: UUID, of issue: LinearIssue, from source: Source) -> Bool {
        guard let last = agreements[issue.id], last.team == issue.team.id,
              last.requestID == requestID, last.source == source else { return false }
        agreements[issue.id] = Agreement(team: last.team, stage: last.stage, status: last.status)
        return true
    }

    /// What Linear says of `issue` may be replaced by the stage reached since.
    public mutating func overrule(_ issue: LinearIssue) {
        guard let last = agreements[issue.id] else { return }
        agreements[issue.id] = Agreement(team: last.team, stage: last.stage, status: issue.state.id)
    }

    /// Forgets the issues no task names anymore.
    public mutating func keep(_ issues: Set<String>) { agreements = agreements.filter { issues.contains($0.key) } }
}

extension LinearSync {
    /// Work started, work handed in, work done.
    public static func suggestion(among statuses: [LinearStatus]) -> [Stage: Status] {
        let started = statuses.filter { $0.type == "started" }
        var says: [Stage: Status] = [:]
        says[.build] = started.first?.state
        says[.proof] = started.dropFirst().last?.state
        says[.delivered] = statuses.first { $0.type == "completed" }?.state
        return says
    }
}

extension ProductTask {
    /// Removing and restoring the same URL starts a new link in the task's journal.
    public var linearLinkGeneration: Int? {
        events.lastIndex { if case .linked = $0.change { true } else { false } }
    }
}

extension ProductTask.Stage: Codable, CodingKeyRepresentable {}
