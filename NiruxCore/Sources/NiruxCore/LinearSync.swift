import Foundation

/// What a space tells Linear of its tasks: their stage, for the teams the user turned it on for, and nothing else.
///
/// Linear owns the issue and its status. Nirux keeps what both last agreed on, sends only a stage reached since, and only
/// over the status it knew: anything else is a conflict, which the user settles.
public struct LinearSync: Codable, Equatable, Sendable {
    public typealias Stage = ProductTask.Stage
    public typealias Status = LinearIssue.State

    public struct Team: Codable, Equatable, Sendable {
        let workspace: String
        /// A stage without a status says nothing.
        public let says: [Stage: Status]
    }

    struct Agreement: Codable, Equatable, Sendable {
        let team: String
        let stage: Stage
        /// The status's id.
        let status: String
        /// The one Nirux last asked for, which Linear may have set without Nirux hearing of it.
        var asked: String?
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

    public func step(for issue: LinearIssue, at stage: Stage) -> Step {
        guard let team = teams[issue.team.id], issue.archivedAt == nil, issue.trashed != true else { return .none }
        // Statuses belong to a team: an issue that changed team starts again.
        guard let last = agreements[issue.id], last.team == issue.team.id else { return .agree }
        guard last.stage != stage, let status = team.says[stage] else { return .none }
        if status.id == issue.state.id { return .agree }
        return [last.status, last.asked].contains(issue.state.id) ? .send(status) : .conflict(status)
    }

    public mutating func agree(on issue: LinearIssue, at stage: Stage) {
        agreements[issue.id] = Agreement(team: issue.team.id, stage: stage, status: issue.state.id)
    }

    /// To keep before the request leaves: its answer can be lost.
    public mutating func ask(_ status: Status, of issue: LinearIssue) {
        overrule(issue)
        agreements[issue.id]?.asked = status.id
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

extension ProductTask.Stage: Codable, CodingKeyRepresentable {}
