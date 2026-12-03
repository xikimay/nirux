import AppKit
import NiruxCore

// MARK: - Bringing back conversations (plan item 5 of "Nirux, the essentials")

extension NiruxShellView {
    /// What the import list is made from, read off the main thread.
    struct FoundConversations: Sendable {
        let scan: FirstRunScan
        /// How the history will keep each conversation, by `importID`.
        let records: [String: AgentSessionRecord]
        let openClaudeSessions: Set<String>
        let codexRunning: Bool
        let now: Date
    }

    /// The import list of `scan` (the Bonjour screen's), else of a scan
    /// made now: the Claude and Codex conversations of the last 7 days that
    /// Nirux doesn't have, by repository. Each one checked becomes a task:
    /// the session history records it, then Resume brings back its
    /// checkout and resumes its agent there.
    func showConversationImport(scan: FirstRunScan? = nil) {
        if let panel = conversationImportPanel { return panel.focus() }
        guard let window else { return }
        let panel = ConversationImportPanel()
        conversationImportPanel = panel
        panel.onDismiss = { [weak self, weak panel] in
            if self?.conversationImportPanel === panel { self?.conversationImportPanel = nil }
        }
        panel.show(attachedTo: window)
        Self.findConversations(home: sideEffects.homeDirectory(), scan: scan) { [weak self, weak panel] found in
            guard let self, let panel, panel.isVisible else { return }
            self.load(found, into: panel)
        }
    }

    nonisolated static func findConversations(
        home: String, scan: FirstRunScan?, completion: @escaping @MainActor @Sendable (FoundConversations) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            let now = Date()
            let open = ConversationImport.openClaudeSessions(home: home, files: .default) { pid, startedAt in
                ProcessInstance.running(pid: pid).map { startedAt.timeIntervalSince1970 >= $0.startedAt - 1 } ?? false
            }
            let scan = scan ?? FirstRunScan.reading(home: home, now: now, files: .default)
            let records = scan.conversations.compactMap { conversation in
                AgentSessionRecord.imported(conversation).map { (importID(of: conversation), $0) }
            }
            let found = FoundConversations(
                scan: scan, records: Dictionary(records, uniquingKeysWith: { first, _ in first }), openClaudeSessions: open,
                codexRunning: ProcessSnapshot().hasProcess(named: CodingAgent.codex.rawValue), now: now
            )
            DispatchQueue.main.async { @MainActor in completion(found) }
        }
    }

    private func load(_ found: FoundConversations, into panel: ConversationImportPanel) {
        let holders = agentSessionHolders(snapshot: ProcessSnapshot())
        let list = ConversationImport.list(
            found.scan,
            isKnown: { conversation in
                let agent = CodingAgent(rawValue: conversation.agent.rawValue)
                return agent.map { sessionLedger.session(agent: $0, sessionID: conversation.sessionID) != nil } == true
                    || HeldAgentSession.find(conversation.sessionID, in: holders) != nil
            },
            openClaudeSessions: found.openClaudeSessions, codexRunning: found.codexRunning, now: found.now
        )
        let sections = list.groups.map { group in
            ConversationImportPanel.Section(
                title: group.repository.map { ($0 as NSString).lastPathComponent } ?? "No Repository",
                toolTip: group.repository?.abbreviatedPath(),
                rows: group.rows.compactMap { row in
                    found.records[Self.importID(of: row.conversation)].map { Self.importRow(row, record: $0, now: found.now) }
                }
            )
        }
        let unavailable = list.rows.filter { $0.availability != .ready }.count
        let count = list.rows.count
        panel.load(sections, status: (count == 1 ? "1 conversation" : "\(count) conversations") + " from the last 7 days"
            + (unavailable > 0 ? " · \(unavailable) can’t come in now" : ""))
        panel.onImport = { [weak self] ids in
            self?.importConversations(ids.compactMap { found.records[$0] })
        }
    }

    nonisolated private static func importID(of conversation: FirstRunScan.Conversation) -> String {
        conversation.agent.rawValue + ":" + conversation.sessionID
    }

    /// "Claude · 2 h ago · feat/x · ~/code/web", or why it can't come in.
    private static func importRow(_ row: ConversationImport.Row, record: AgentSessionRecord, now: Date) -> ConversationImportPanel.Row {
        let conversation = row.conversation
        let title = SessionHistory.title(of: record)
        let when = [record.agent.name, SessionHistory.ago(now.timeIntervalSince(conversation.lastActivity))]
            + [conversation.branch].compactMap { $0 == title ? nil : $0 }
        let unavailable: String?
        switch row.availability {
        case .ready: unavailable = nil
        case .openElsewhere:
            let open = conversation.agent == .codex ? "May still be open in another terminal" : "Open in another terminal"
            unavailable = open + ": quit it there to bring it here"
        case .noFolder: unavailable = "Its folder is gone, and no repository holds it"
        }
        let gone = conversation.folderExists ? [] : ["folder gone, comes back from its repository"]
        let detail = unavailable.map { [$0] + when } ?? when + gone + [conversation.folder.abbreviatedPath()]
        return ConversationImportPanel.Row(
            id: importID(of: conversation), title: title, detail: detail.joined(separator: " · "),
            unavailable: unavailable, isPreselected: row.isPreselected
        )
    }

    /// Each conversation goes to its repository's space, born from it when
    /// no space has it (as ⌘N does), else to the default space.
    func importConversations(_ records: [AgentSessionRecord]) {
        var repositories: [String?] = []
        for repository in records.map(\.checkout?.mainCheckout) where !repositories.contains(repository) {
            repositories.append(repository)
        }
        for repository in repositories {
            let group = records.filter { $0.checkout?.mainCheckout == repository }
            importSpace(for: repository) { [weak self] spaceID in
                guard let self else { return }
                for record in group {
                    sessionLedger.importSession(record, spaceID: spaceID)
                    resumeSession(record, spaceID: spaceID, asTask: true)
                }
            }
        }
    }

    private func importSpace(for repository: String?, completion: @escaping @MainActor @Sendable (String) -> Void) {
        guard let repository else { return completion(WorkspaceProfile.defaultID) }
        Self.pickAnchor(repository, asRepository: true) { [weak self] pick in
            guard let self, case .anchor(let anchor) = pick, let key = anchor.key else { return completion(WorkspaceProfile.defaultID) }
            if let owner = workspaceStore.profile(anchoring: key) { return completion(owner.id) }
            let name = emptySpace(named: anchor.name)?.name ?? workspaceStore.uniqueProfileName(anchor.name)
            completion(placeNewRepository(NewTask.NewRepository(anchor: anchor, spaceName: name, joining: nil)) ?? WorkspaceProfile.defaultID)
        }
    }
}
