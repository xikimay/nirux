import AppKit

// MARK: - ⌘N to the Lead (docs/design/spaces.md, "One door: ⌘N")

/// What the user said to a Lead from ⌘N, until its prompt takes it.
struct LeadWords: Codable, Equatable {
    let id: String
    let text: String
    /// The task on screen it may be about.
    let onScreen: String?
    let saidAt: TimeInterval

    var signed: String {
        text + "\n\n(From ⌘N" + (onScreen.map { ", with “\($0)” on screen" } ?? "") + ".)"
    }
}

/// They wait for the Lead's prompt as a squad's mail does, saved, and are typed there as the user's.
extension NiruxShellView {
    /// The space's Lead and its agent's column, running or at rest, if that agent takes messages.
    func leadTakingWords(inSpace spaceID: String) -> (workspace: WorkspaceState, column: ColumnState)? {
        guard let end = leadMissionParent(inSpace: spaceID), let lead = workspaces.first(where: { $0.id == end.workspaceID }),
              let column = lead.columns.first(where: { $0.agentUUID == end.agentUUID }),
              column.runningOrDeferredAgent(snapshot: ProcessSnapshot())?.receivesMissionMessages == true else { return nil }
        return (lead, column)
    }

    /// False when no Lead can take them any more.
    func tellLead(_ text: String, onScreen: String?, inSpace spaceID: String) -> Bool {
        guard let (lead, column) = leadTakingWords(inSpace: spaceID) else { return false }
        let words = LeadWords(id: UUID().uuidString, text: text, onScreen: onScreen, saidAt: sideEffects.wallNow().timeIntervalSince1970)
        lead.wordsToGive.append(words)
        noteUserWords(toAgent: column.agentUUID, in: lead)
        typeMissionMessages()
        let resting = resumeResting(column, in: lead)
        saveState()
        updateSidebar()
        let isOnItsWay = !lead.wordsToGive.contains(words) || missionWaits.typing.contains(words.id) || missionWaits.codexQueuing.contains(column.id)
        showToast(
            resting.map { Self.restingText($0, title: lead.title) + "It gets your message then." }
                ?? (isOnItsWay ? "Sent to the Lead" : "The Lead gets your message once its prompt is free")
        )
        return true
    }

    /// One at a time: the next waits for the turn this one starts.
    func queueLeadWords() {
        let waiting = Set(pendingLeadNotices.map(\.id)).union(missionWaits.typing)
        for lead in workspaces where lead.isLead && !lead.isClosing {
            guard let words = lead.wordsToGive.first, !waiting.contains(words.id),
                  let agentUUID = leadTakingWords(inSpace: lead.profileID)?.column.agentUUID else { continue }
            pendingLeadNotices.append(LeadNotice(
                id: words.id, workspaceID: lead.id, agentUUID: agentUUID, text: words.signed, queuedAt: words.saidAt,
                lifetime: .infinity, isFromUser: true
            ))
        }
    }

    /// What its agent didn't read goes back to the space's ⌘N sheet.
    func giveBackWords(of lead: WorkspaceState, where isUnread: (LeadWords) -> Bool = { _ in true }) {
        let unread = lead.wordsToGive.filter(isUnread)
        guard !unread.isEmpty else { return }
        lead.wordsToGive.removeAll(where: isUnread)
        let kept = [newTaskDrafts[lead.profileID]].compactMap(\.self) + unread.map(\.text)
        newTaskDrafts[lead.profileID] = kept.joined(separator: "\n\n")
    }
}
