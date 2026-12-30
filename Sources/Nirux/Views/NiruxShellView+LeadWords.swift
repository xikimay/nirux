import AppKit

// MARK: - ⌘N to the Lead (docs/design/spaces.md, "One door: ⌘N")

/// What the user said to a Lead from ⌘N, until its prompt takes it.
struct LeadWords: Codable, Equatable {
    let id: String
    let text: String
    /// The task on screen it may be about.
    let onScreen: String?
    /// Said while the Lead wasn't waiting for it: no answer to what the Lead last said.
    let isNoAnswer: Bool
    let saidAt: TimeInterval

    var signed: String {
        let source = ["From ⌘N", isNoAnswer ? "not an answer to your last message" : nil, onScreen.map { "with “\($0)” on screen" }]
        return text + "\n\n(" + source.compactMap(\.self).joined(separator: ", ") + ".)"
    }
}

/// They wait for the Lead's prompt as a squad's mail does, saved, and are typed there as the user's.
extension NiruxShellView {
    /// The space's Lead and its agent's column, running or at rest, if that agent takes messages.
    func leadTakingWords(inSpace spaceID: String) -> (workspace: WorkspaceState, column: ColumnState)? {
        let snapshot = ProcessSnapshot()
        guard let end = leadMissionParent(inSpace: spaceID), let lead = workspaces.first(where: { $0.id == end.workspaceID }),
              let column = lead.columns.first(where: { $0.agentUUID == end.agentUUID }),
              column.runningOrDeferredAgent(snapshot: snapshot)?.receivesMissionMessages == true,
              !column.runsUnprovableCodex(snapshot: snapshot) else { return nil }
        return (lead, column)
    }

    /// False when no Lead can take them any more.
    func tellLead(_ text: String, onScreen: String?, inSpace spaceID: String) -> Bool {
        guard let (lead, column) = leadTakingWords(inSpace: spaceID) else { return false }
        let now = sideEffects.wallNow().timeIntervalSince1970
        let snapshot = ProcessSnapshot(), front = column.pty?.foregroundProcess(snapshot: snapshot)
        let refusal = front?.interactiveAgent == .codex ? column.codexMissionRefusal(runningSince: now, snapshot: snapshot)
            : column.pty?.missionPromptRefusal(runningSince: now, snapshot: snapshot, agent: front?.interactiveAgent ?? .claude)
        let asks = column.pty?.agentQuestion(foreground: front) != nil || column.deferredAgent?.asked != nil
        let words = LeadWords(id: UUID().uuidString, text: text, onScreen: onScreen, isNoAnswer: refusal != nil || asks, saidAt: now)
        lead.wordsToGive.append(words)
        noteUserWords(toAgent: column.agentUUID, in: lead)
        typeMissionMessages()
        let resting = resumeForWords(column, in: lead)
        saveState()
        updateSidebar()
        let isOnItsWay = !lead.wordsToGive.contains(words) || missionWaits.typing.contains(words.id) || missionWaits.codexQueuing.contains(column.id)
        showToast(
            resting.map { Self.restingText($0, title: lead.title) + "It gets your message then." }
                ?? (isOnItsWay ? "Sent to the Lead" : "The Lead gets your message once \(asks ? "you answer its question" : "its prompt is free")")
        )
        return true
    }

    /// At launch too, after the user's Quit as well.
    func resumeLeadsWithWords() {
        for lead in workspaces where lead.isLead && !lead.wordsToGive.isEmpty {
            if let column = leadTakingWords(inSpace: lead.profileID)?.column { resumeForWords(column, in: lead) }
        }
    }

    /// One that asked the user something keeps it on its row until they open it.
    @discardableResult
    private func resumeForWords(_ column: ColumnState, in lead: WorkspaceState) -> RestingRecipient? {
        column.deferredAgent?.asked == nil ? resumeResting(column, in: lead) : nil
    }

    /// One at a time: the next waits for the turn this one starts.
    func queueLeadWords() {
        for notice in pendingLeadNotices where notice.isFromUser && missionWaits.tries[notice.waitID, default: 0] >= Self.missionTypingTries {
            guard let lead = workspaces.first(where: { $0.id == notice.workspaceID }) else { continue }
            giveBackWords(of: lead) { $0.id == notice.id }
            showToast("Codex didn't take your message. Its text is back in ⌘N.")
        }
        let waiting = Set(pendingLeadNotices.map(\.id)).union(missionWaits.typing)
        for lead in workspaces where !lead.wordsToGive.isEmpty && !lead.isClosing {
            // Its space deleted, it leads no more.
            guard lead.isLead else {
                giveBackWords(of: lead) { !missionWaits.typing.contains($0.id) }
                continue
            }
            guard let words = lead.wordsToGive.first, !waiting.contains(words.id),
                  let agentUUID = leadTakingWords(inSpace: lead.profileID)?.column.agentUUID else { continue }
            pendingLeadNotices.append(LeadNotice(
                id: words.id, workspaceID: lead.id, agentUUID: agentUUID, text: words.signed, queuedAt: words.saidAt,
                lifetime: .infinity, isFromUser: true
            ))
        }
    }

    /// A squad that waits for the user holds its mail; a question to the user, the words that would seem to answer it.
    func holds(_ notice: LeadNotice, in workspace: WorkspaceState, _ column: ColumnState, foreground: ForegroundProcess?) -> Bool {
        workspace.squad?.holds(notice.id) == true || (notice.isFromUser && column.pty?.agentQuestion(foreground: foreground) != nil)
    }

    /// What its agent didn't read goes back to the space's ⌘N sheet.
    func giveBackWords(of lead: WorkspaceState, where isUnread: (LeadWords) -> Bool = { _ in true }) {
        let unread = lead.wordsToGive.filter(isUnread)
        guard !unread.isEmpty else { return }
        lead.wordsToGive.removeAll(where: unread.contains)
        pendingLeadNotices.removeAll { notice in unread.contains { $0.id == notice.id } }
        newTaskDrafts[lead.profileID, default: []] += unread.map(\.text)
        saveState()
    }
}
