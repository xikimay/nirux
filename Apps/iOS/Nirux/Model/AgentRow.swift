import Foundation
import NiruxCore

struct AgentBinding: Hashable, Sendable {
    let server: URL
    let device: String
    let agentID: String
    let space: String?
    let taskID: String
    let visit: UUID?
}

enum AgentRow: Identifiable {
    case journal(String, NiruxCloud.TaskSummary)
    case card(NiruxCloud.AgentPresence)

    var id: String {
        switch self {
        case .journal(let id, _): id
        case .card(let card): card.id
        }
    }

    struct DisplayID: Hashable {
        let agent: String
        let space: String?
    }

    var displayID: DisplayID { .init(agent: id, space: isLead ? space?.id : nil) }

    var task: NiruxCloud.TaskSummary? {
        if case .journal(_, let task) = self { task } else { nil }
    }

    var isLead: Bool {
        if case .card(let card) = self { card.isLead } else { task?.role?.kind == .lead }
    }

    var title: String {
        switch self {
        case .journal(_, let task): task.title
        case .card(let card): card.title
        }
    }

    var agentName: String {
        switch self {
        case .journal(_, let task): task.agentName
        case .card(let card): card.agentName
        }
    }

    var space: NiruxCloud.Space? {
        switch self {
        case .journal(_, let task): task.space
        case .card(let card): card.space
        }
    }

    var character: AgentCharacter? {
        switch self {
        case .journal(_, let task): task.role?.character
        case .card(let card): card.character
        }
    }
}

struct PhoneSessions {
    let tasks: [NiruxCloud.TaskSummary]
    let cards: [NiruxCloud.AgentPresence]
    let identities: [String: String]
    /// The threads of the agents whose Mac isn't heard.
    let away: Set<String>
    let scopes: [String: NiruxCloud.LeadScope]

    init(
        _ listing: NiruxCloudClient.PhoneListing?, leads: [NiruxCloud.TaskSummary] = [], device: String = "",
        known: [String: NiruxCloud.LeadScope] = [:], retired: Set<String> = []
    ) {
        let rows = listing?.tasks ?? []
        let profilesOnMac = listing?.agents ?? []
        let byTask = Dictionary(grouping: rows, by: \.id)
        let privateIDs = Set(rows.filter(\.requiresLeadAccess).map(\.id)).union(leads.map(\.id)).union(known.keys)
        let profiles = Dictionary(grouping: profilesOnMac) { AgentRow.card($0).displayID }
        let links = Dictionary(grouping: profilesOnMac.compactMap(\.taskId), by: { $0 })
        var linked: [String: NiruxCloud.AgentPresence] = [:]
        var cards: [NiruxCloud.AgentPresence] = []
        for agent in profilesOnMac where profiles[AgentRow.card(agent).displayID]?.count == 1 {
            guard let id = agent.taskId, let rows = byTask[id] else {
                cards.append(agent)
                continue
            }
            guard !privateIDs.contains(id) else { continue }
            guard rows.count == 1, links[id]?.count == 1, let task = rows.first,
                  task.space?.id == agent.space.id, task.owner == task.wanted,
                  let cli = agent.cli, task.agent == cli, NiruxCloud.Agent(rawValue: cli) != nil else {
                cards.append(agent)
                continue
            }
            linked[id] = agent
        }
        var seen: Set<String> = []
        let ordinary = rows.compactMap { row -> NiruxCloud.TaskSummary? in
            guard !privateIDs.contains(row.id), seen.insert(row.id).inserted else { return nil }
            guard let profile = linked[row.id] else { return links[row.id] == nil ? row : nil }
            var task = row
            task.title = profile.title
            task.space = profile.space
            task.role = .init(.agent, character: profile.character)
            return task
        }
        let bindings = leads.compactMap(\.leadConversationV1)
        var scopes: [String: NiruxCloud.LeadScope] = [:]
        var identities = linked.mapValues(\.id)
        let shared = leads.filter { row in
            guard let scope = NiruxCloud.LeadScope(row, device: device),
                  byTask[row.id] == nil, links[row.id] == nil, !retired.contains(row.id),
                  !known.values.contains(where: {
                      $0.task != row.id && ($0.access.generation == scope.access.generation || $0.access.target == scope.access.target)
                  }),
                  known[row.id].map({ $0 == scope }) ?? true,
                  leads.count(where: { $0.id == row.id || $0.space?.id == scope.space }) == 1,
                  bindings.count(where: {
                      $0.generation == scope.access.generation || $0.target == scope.access.target
                  }) == 1 else { return false }
            identities[row.id] = scope.access.identity
            scopes[row.id] = scope
            return true
        }
        self.cards = cards
        let silent = Set(profilesOnMac.filter(\.isAway).map(\.source))
        away = Set(linked.filter(\.value.isAway).keys).union(scopes.filter { silent.contains($0.value.access.source) }.keys)
        self.identities = identities
        self.scopes = scopes
        tasks = ordinary + shared
    }
}
