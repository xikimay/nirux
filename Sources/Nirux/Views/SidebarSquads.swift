import AppKit

/// No messages, private questions, roles or conversation IDs go into the group summary.
struct SidebarSquad: Hashable {
    struct Member: Hashable {
        let columnID: UUID
        let agentUUID: String
        let name: String
        let character: AgentCharacter
        let keptID: String?
        let isWorking: Bool
        let isSelected: Bool
        let needsReconnect: Bool
    }

    static func reconnectHelp(_ name: String) -> String {
        "Reconnect needed. Resume \(name)’s original conversation in this terminal. Squad messages are held."
    }

    let members: [Member]
    let folded: Bool
    let hasQuestion: Bool
    let isPaused: Bool
    let reachedLimit: Bool
    let unread: Int
    var needsAttention = 0
    var budgets = 0

    var selectedMember: Member? { members.first(where: \.isSelected) }
    var columns: [Member] { members.filter { $0.keptID == nil } }
    var alerts: Bool { hasQuestion || reachedLimit || needsAttention > 0 }

    var detail: String {
        var parts: [String] = []
        if hasQuestion { parts.append("Question") }
        if reachedLimit { parts.append("Paused at \(Squad.longestTalk)") }
        else if isPaused { parts.append("Paused") }
        if unread > 0 { parts.append("\(unread) unread") }
        if folded, let selectedMember { parts.append(selectedMember.name) }
        if folded, needsAttention > 0 { parts.append(needsAttention == 1 ? "1 needs attention" : "\(needsAttention) need attention") }
        let working = members.count(where: \.isWorking)
        if working > 0 { parts.append("\(working) working") }
        if budgets > 0 { parts.append("\(budgets) over budget") }
        return parts.isEmpty ? "Shared thread" : parts.joined(separator: " · ")
    }
}

/// A projection of one sidebar snapshot. Store order and the indices on real cards never change.
struct SidebarSquadListing {
    let groups: [WorkspaceInfo]
    let residents: [WorkspaceInfo]
    let owners: Set<String>
    let parent: [String: String]
    let foldedSelection: WorkspaceInfo?

    @MainActor init(_ infos: [WorkspaceInfo]) {
        let available = infos.filter { $0.isResident && !$0.isInactive && !$0.isLead && $0.squad == nil }
        let headers = infos.filter { $0.squad != nil && !$0.isInactive && !$0.isLead }
        owners = Set(headers.map(\.id))
        var rows: [WorkspaceInfo] = []
        var parent: [String: String] = [:]
        var selection: WorkspaceInfo?
        if !headers.isEmpty {
            let byID = Dictionary(available.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for var header in headers {
                guard var squad = header.squad else { continue }
                var children: [WorkspaceInfo] = []
                for member in squad.members {
                    guard let id = member.keptID, parent[id] == nil, var row = byID[id], row.profileID == header.profileID else { continue }
                    parent[id] = header.id
                    row.squadMember = member
                    if row.usage?.isOverBudget == true { squad.budgets += 1 }
                    if row.asksUser || row.railState == .waiting || row.last?.isNew == true || member.needsReconnect {
                        squad.needsAttention += 1
                    }
                    children.append(row)
                }
                header.squad = squad
                rows.append(header)
                if !squad.folded { rows += children }
                else if children.contains(where: \.isActive) { selection = header }
            }
        }
        groups = rows
        self.parent = parent
        residents = available.filter { parent[$0.id] == nil }
        foldedSelection = selection
    }

    func keptMember(_ id: String) -> (owner: String, seat: SidebarSquad.Member)? {
        guard let owner = parent[id], let group = groups.first(where: { $0.id == owner })?.squad,
              let seat = group.members.first(where: { $0.keptID == id }) else { return nil }
        return (owner, seat)
    }

    func ordered(_ ids: [String], keeping active: String?) -> [String] {
        guard !owners.isEmpty else { return ids }
        let grouped = groups.map(\.id)
        var order = grouped
        if let active, let owner = parent[active], !grouped.contains(active), let index = order.firstIndex(of: owner) {
            order.insert(active, at: index + 1)
        }
        let present = Set(ids)
        return order.filter(present.contains) + ids.filter { !owners.contains($0) && parent[$0] == nil }
    }
}
