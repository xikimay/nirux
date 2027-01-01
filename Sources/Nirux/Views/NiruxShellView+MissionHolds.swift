import Foundation
import NiruxCore

/// One uninterrupted wait at a column's prompt. A change of reason or of
/// oldest message doesn't buy a second alert.
struct MissionHold {
    struct Record: Codable, Equatable, Sendable {
        enum Event: String, Codable { case began, changed, alerted, ended }
        let at: TimeInterval
        let since: TimeInterval
        let agent: String
        let event: Event
        let reason: String
        let endedBy: String?
    }

    static let history = SpaceLog<Record>(fileName: "mission-holds.jsonl", keptDays: 30, maxFileBytes: 4_000_000) { $0.at }
    static let alertAge: TimeInterval = 10 * 60

    let spaceID: String
    let agent: String
    let since: TimeInterval
    var messages: Set<String>
    var refusal: AgentPromptRefusal?
    var alerted = false
    var ring: (line: UUID, name: String)?

    func record(_ event: Record.Event, at now: TimeInterval, endedBy: String? = nil) -> Record {
        Record(at: now, since: since, agent: agent, event: event, reason: refusal?.rawValue ?? "typingFailed", endedBy: endedBy)
    }

    @MainActor func endReason(in store: MissionStore, now: TimeInterval) -> String {
        for mission in store.missions {
            for event in mission.allEvents where messages.contains(event.id) {
                if event.withdrawn == true { return "withdrawn" }
                if event.retiredAt != nil { return "retired" }
                if event.parentTypedAt != nil || event.childConsumedAt != nil { return "delivered" }
                if event.handedToUserAt != nil { return "handedToUser" }
                if event.parentConsumedAt != nil { return "answered" }
                if event.expiredAt != nil || (event.kind == .instruction && now >= event.instructionDeadline) { return "expired" }
                if [.question, .completed].contains(event.kind), now - event.timestamp >= MissionEventCLI.parentMessageLifetime { return "expired" }
            }
        }
        return "noLongerPending"
    }

    /// The phone previews a reply wait only if the closing sentence asks a question.
    static func advice(_ refusal: AgentPromptRefusal?, agent: CodingAgent) -> String {
        switch refusal {
        case .draft: "There may be a draft. Can you send or clear it on the Mac?"
        case .dialog: "A dialog may be open. Can you answer it on the Mac?"
        case .offer: "Claude Code is showing an offer. Can you answer it on the Mac?"
        case .failedTurn: "The last turn failed. Can you retry it on the Mac?"
        case .noClaude: "\(agent.productName) isn't running here. Can you reopen it on the Mac?"
        case .noPromptYet: "\(agent.productName) hasn't reported a ready prompt. Can you check its terminal on the Mac?"
        case .noConversation: "Nirux can't identify the Codex conversation. Can you send a prompt on the Mac?"
        case .verdict, .working: "The turn hasn't finished. Can you check the terminal on the Mac?"
        case .restarted: "The agent restarted. Can you check the conversation on the Mac?"
        case nil: "Nirux couldn't deliver it. Can you check the terminal and send a prompt on the Mac?"
        }
    }
}

extension NiruxShellView {
    func checkMissionHold(
        column: ColumnState, messages: [WaitingMessage], refusal: AgentPromptRefusal?, now: TimeInterval, snapshot: ProcessSnapshot
    ) {
        guard let oldest = messages.min(by: { $0.sentAt < $1.sentAt }), let place = liveColumn(where: { $0 === column }) else { return }
        let ids = Set(messages.map(\.id))
        let task = place.workspace
        let id = column.id
        let agent = column.agentUUID ?? id.uuidString
        if let prior = missionWaits.holds[id], prior.agent != agent || prior.messages.isDisjoint(with: ids) {
            endMissionHold(id, at: now, by: "noLongerPending")
        }
        var hold = missionWaits.holds[id] ?? MissionHold(
            spaceID: task.profileID, agent: agent,
            since: max(oldest.sentAt, missionWaits.lastUnblockedAt[id] ?? oldest.sentAt), messages: ids, refusal: refusal
        )
        if missionWaits.holds[id] == nil {
            sideEffects.recordMissionHold(hold.spaceID, hold.record(.began, at: now))
        } else if hold.refusal != refusal {
            hold.refusal = refusal
            sideEffects.recordMissionHold(hold.spaceID, hold.record(.changed, at: now))
        }
        hold.messages = ids
        if !hold.alerted, now - hold.since >= MissionHold.alertAge {
            hold.alerted = true
            let time = ProjectBoard.clockTime(Date(timeIntervalSince1970: hold.since), now: Date(timeIntervalSince1970: now))
            let advice = MissionHold.advice(refusal, agent: oldest.agent)
            let body = "A message has been waiting since \(time). \(advice)"
            sideEffects.notifyMissionHold(task.id, task.title, place.columnIndex, body)
            sideEffects.recordMissionHold(hold.spaceID, hold.record(.alerted, at: now))
            let recipient = task.isLead ? "the Lead" : "this task"
            let text = "Nirux has held a message for \(recipient) since \(time). Replies here are discarded. \(advice)"
            hold.ring = ringForMissionHold(in: task, messages: messages, text: text, snapshot: snapshot)
        }
        missionWaits.holds[id] = hold
    }

    func endMissionHold(_ id: UUID, at now: TimeInterval, by cause: String) {
        guard let hold = missionWaits.holds.removeValue(forKey: id) else { return }
        sideEffects.recordMissionHold(hold.spaceID, hold.record(.ended, at: now, endedBy: cause))
        if let ring = hold.ring, var journal = cloudJournal(ring.line) {
            journal.closeMissionAlert(ring.name)
            updateCloudJournal(journal)
        }
    }

    private func ringForMissionHold(
        in task: WorkspaceState, messages: [WaitingMessage], text: String, snapshot: ProcessSnapshot
    ) -> (line: UUID, name: String)? {
        // Lead threads never ring. Only the sending task's own shared
        // journal may carry the notice, without the Lead's title or text.
        let target: WorkspaceState?
        if task.isLead {
            target = messages.sorted { $0.sentAt < $1.sentAt }.lazy.compactMap { message in
                self.workspaces.first { $0.id == message.sender && $0.cloudJournal != nil && self.showsInCloud($0) == true }
            }.first
        } else {
            target = task
        }
        guard let target, showsInCloud(target) == true, var journal = target.cloudJournal,
              journal.leadGeneration == nil, journal.line.runner != nil, !cloudJournalCenter.pasting.contains(journal.line.key),
              case .foreground(_, let pty, let front) = cloudAgent(in: target, snapshot: snapshot),
              pty.cachedAgentState != .working, !pty.saysItWorks(front) else { return nil }
        let name = CloudJournal.missionAlertPrefix + UUID().uuidString
        journal.openMissionAlert(name, text: text)
        target.cloudJournal = journal
        return (journal.line.key, name)
    }
}
