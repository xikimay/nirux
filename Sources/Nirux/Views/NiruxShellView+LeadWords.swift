import AppKit

// MARK: - ⌘N to the Lead (docs/design/spaces.md, "One door: ⌘N")

/// What the user said to a Lead from ⌘N, until its prompt takes it.
struct LeadWords: Codable, Equatable {
    let id: String
    let text: String
    /// The task on screen it may be about.
    let onScreen: String?
    let saidAt: TimeInterval

    /// As the Lead, whose last turn ended at `turnEndedAt`, reads it.
    func signed(turnEndedAt: TimeInterval) -> String {
        let source = ["From ⌘N", saidAt < turnEndedAt ? "sent before your last message" : nil, onScreen.map { "with “\($0)” on screen" }]
        return text + "\n\n(" + source.compactMap(\.self).joined(separator: ", ") + ".)"
    }
}

/// They wait for the Lead's prompt as a squad's mail does, saved, and are typed there as the user's.
extension NiruxShellView {
    /// The space's Lead and its column, if its agent, running or at rest, takes messages.
    /// Not one that asked something before a relaunch: resumed, it would read them as the answer.
    func leadTakingWords(inSpace spaceID: String) -> (workspace: WorkspaceState, column: ColumnState)? {
        let snapshot = ProcessSnapshot()
        guard let lead = leadWorkspace(inSpace: spaceID), let column = lead.leadTerminal, column.deferredAgent?.asked == nil,
              column.runningOrDeferredAgent(snapshot: snapshot)?.receivesMissionMessages == true,
              !column.runsUnprovableCodex(snapshot: snapshot) else { return nil }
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
        let asks = column.pty.map { $0.agentQuestion(foreground: $0.foregroundProcess(snapshot: ProcessSnapshot())) != nil } == true
        showToast(
            resting.map { Self.restingText($0, title: lead.title) + "It gets your message then." }
                ?? (isGoingIn(words, to: lead) ? "Sent to the Lead"
                    : "The Lead gets your message once \(asks ? "you answer its question" : "its prompt is free")")
        )
        return true
    }

    /// Being typed, or handed to its Codex, or read.
    private func isGoingIn(_ words: LeadWords, to lead: WorkspaceState) -> Bool {
        !lead.wordsToGive.contains(words) || missionWaits.typing.contains(words.id)
            || lead.columns.contains { missionWaits.codexQueuing.contains($0.id) }
    }

    /// One at a time: the next waits for the turn this one starts.
    func queueLeadWords() {
        pendingLeadNotices.removeAll(where: \.isFromUser)
        for lead in workspaces where lead.isLead && !lead.isClosing {
            guard let words = lead.wordsToGive.first, !isGoingIn(words, to: lead),
                  let column = leadTakingWords(inSpace: lead.profileID)?.column, let agentUUID = column.agentUUID else { continue }
            let notice = LeadNotice(
                id: words.id, workspaceID: lead.id, agentUUID: agentUUID, text: words.signed(turnEndedAt: column.pty?.agentLastTurnEndedAt ?? 0),
                queuedAt: words.saidAt, lifetime: .infinity, isFromUser: true
            )
            if missionWaits.tries[notice.waitID, default: 0] < Self.missionTypingTries { pendingLeadNotices.append(notice) } else {
                giveBackWords(of: lead) { $0 == words }
                showToast("Codex didn't take your message. Its text is back in ⌘N.")
            }
        }
    }

    /// A squad that waits for the user holds its mail; a question to the user, the words that would seem to answer it.
    func holds(_ notice: LeadNotice, in workspace: WorkspaceState, _ column: ColumnState, foreground: ForegroundProcess?) -> Bool {
        workspace.squad?.holds(notice.id) == true || (notice.isFromUser && column.pty?.agentQuestion(foreground: foreground) != nil)
    }

    /// What its agent didn't read goes back to the space's next ⌘N sheet.
    func giveBackWords(of lead: WorkspaceState, where isUnread: (LeadWords) -> Bool = { _ in true }) {
        let unread = lead.wordsToGive.filter(isUnread)
        guard !unread.isEmpty else { return }
        lead.wordsToGive.removeAll(where: unread.contains)
        newTaskDrafts[lead.profileID, default: []] += unread.map(\.text)
    }

    /// The same for all the words in `spaceID` no Lead can take: its agent gone or replaced, its space deleted.
    func giveBackStrandedWords(inSpace spaceID: String) {
        let taking = leadTakingWords(inSpace: spaceID)?.workspace
        for lead in workspaces where lead.profileID == spaceID && lead !== taking { giveBackWords(of: lead) { !isGoingIn($0, to: lead) } }
    }
}
