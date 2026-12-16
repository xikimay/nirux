import Foundation
import NiruxCore

struct AgentBinding: Hashable, Sendable {
    let server: URL
    let device: String
    let agentID: String
    let taskID: String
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

    var task: NiruxCloud.TaskSummary? {
        if case .journal(_, let task) = self { task } else { nil }
    }

    var isLead: Bool {
        if case .card(let card) = self { card.isLead } else { false }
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

    init(_ listing: NiruxCloudClient.PhoneListing) {
        let byTask = Dictionary(grouping: listing.tasks, by: \.id)
        let privateIDs = Set(listing.tasks.filter { $0.role?.kind == .lead }.map(\.id))
        let profiles = Dictionary(grouping: listing.agents, by: \.id)
        let links = Dictionary(grouping: listing.agents.compactMap(\.taskId), by: { $0 })
        var linked: [String: NiruxCloud.AgentPresence] = [:]
        var cards: [NiruxCloud.AgentPresence] = []
        for agent in listing.agents where profiles[agent.id]?.count == 1 {
            guard let id = agent.taskId, let rows = byTask[id] else {
                cards.append(agent)
                continue
            }
            guard !privateIDs.contains(id) else { continue }
            guard rows.count == 1, links[id]?.count == 1, let task = rows.first,
                  task.space?.id == agent.space.id, task.owner == task.wanted,
                  let cli = agent.cli, task.agent == cli, ["claude", "codex"].contains(cli) else {
                cards.append(agent)
                continue
            }
            linked[id] = agent
        }
        var seen: Set<String> = []
        tasks = listing.tasks.compactMap { row in
            guard !privateIDs.contains(row.id), seen.insert(row.id).inserted else { return nil }
            guard let profile = linked[row.id] else { return links[row.id] == nil ? row : nil }
            var task = row
            task.title = profile.title
            task.space = profile.space
            task.role = .init(.agent, character: profile.character)
            return task
        }
        self.cards = cards
        identities = linked.mapValues(\.id)
    }
}
