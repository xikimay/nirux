import AppKit
import NiruxCore

// MARK: - Bringing back conversations (plan item 5 of "Nirux, the essentials")

extension NiruxShellView {
    /// What the import list is made from, read off the main thread.
    struct FoundConversations: Sendable {
        let scan: FirstRunScan
        /// How the history will keep each conversation, by `importID`.
        let records: [String: AgentSessionRecord]
        let worktrees: [ConversationImport.Worktree]
        let openClaudeSessions: Set<String>
        /// See `ConversationImport.list`.
        let codexHeldFiles: Set<String>?
        let now: Date
    }

    /// The import list of `scan` (the Bonjour screen's), else of a scan
    /// made now: the Claude and Codex conversations of the last 7 days that
    /// Nirux doesn't have, and the other worktrees of their repositories, by
    /// repository. Each one checked becomes a task: Resume brings back its
    /// checkout and resumes its agent there, and the session history
    /// records it; a worktree without a conversation opens as it is.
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
                guard kill(pid, 0) == 0 || errno == EPERM else { return false }
                // A pid a later process took holds nothing; one the kernel
                // can't describe may.
                return ProcessInstance.running(pid: pid).map { startedAt.timeIntervalSince1970 >= $0.startedAt - 1 } ?? true
            }
            let scan = scan ?? FirstRunScan.reading(home: home, now: now, files: .default)
            let worktrees = ConversationImport.worktrees(of: scan, home: home, now: now, files: .default)
            let records = scan.conversations.compactMap { conversation in
                let root = ConversationImport.checkoutRoot(of: conversation, home: home, files: .default)
                return AgentSessionRecord.imported(conversation, checkoutRoot: root).map { (importID(of: conversation), $0) }
            } + worktrees.compactMap { worktree in
                worktree.conversation.flatMap { conversation in
                    AgentSessionRecord.imported(conversation, checkoutRoot: worktree.path).map { (importID(of: conversation), $0) }
                }
            }
            let found = FoundConversations(
                scan: scan, records: Dictionary(records, uniquingKeysWith: { first, _ in first }), worktrees: worktrees,
                openClaudeSessions: open, codexHeldFiles: filesCodexHolds(), now: now
            )
            DispatchQueue.main.async { @MainActor in completion(found) }
        }
    }

    /// What running Codex processes hold open: each holds its thread's
    /// rollout as long as it runs, idle or not (seen with `lsof` on Codex
    /// 0.171 app-servers idle for 12 days). Nil when the process table, or
    /// a Codex of this account or root still running, can't be read.
    nonisolated static func filesCodexHolds() -> Set<String>? {
        // An npm install runs the native `codex` under node; older ones
        // named it after the platform (`codex-aarch64-apple-darwin`).
        filesHeld(byProcessesNamed: { $0.lowercased().hasPrefix(CodingAgent.codex.rawValue) })
    }

    /// What the processes `named` matches hold open; nil when the process
    /// table, or one of them of this account or root still running, can't
    /// be read.
    nonisolated static func filesHeld(byProcessesNamed named: (String) -> Bool) -> Set<String>? {
        let snapshot = ProcessSnapshot()
        guard !snapshot.isEmpty else { return nil }
        var held: Set<String> = []
        for pid in snapshot.pids(named: named) {
            if let paths = OpenFiles.paths(of: pid) {
                held.formUnion(paths)
            } else if kill(pid, 0) == 0 || errno == EPERM, !runsAsAnotherAccount(pid) {
                return nil
            }
        }
        return held
    }

    /// Run by another account than this one and root: it can't write this
    /// account's rollouts (the home folder is the account's own, the files
    /// its own and 0644). Not when the kernel won't say.
    nonisolated private static func runsAsAnotherAccount(_ pid: pid_t) -> Bool {
        guard let uid = LocalListeners.bsdInfo(of: pid)?.pbsi_uid else { return false }
        return uid != 0 && uid != getuid()
    }

    /// The conversations and worktrees Nirux has no session or workspace
    /// of, and whether each can come in.
    private func importList(_ found: FoundConversations) -> ConversationImport {
        let holders = agentSessionHolders(snapshot: ProcessSnapshot())
        let folders = Set(workspaces.filter { !$0.isClosing }.map(\.cwd)
            + profiles.flatMap { sessionLedger.sessions(inSpace: $0.id, matching: .init(includesUnprompted: true)) }.compactMap(\.cwd))
        let knownFolders = folders.map(\.comparablePath)
        return ConversationImport.list(
            found.scan, worktrees: found.worktrees,
            isKnown: { conversation in
                let agent = CodingAgent(rawValue: conversation.agent.rawValue)
                return agent.map { sessionLedger.session(agent: $0, sessionID: conversation.sessionID) != nil } == true
                    || HeldAgentSession.find(conversation.sessionID, in: holders) != nil
            },
            isKnownFolder: { worktree in
                let place = worktree.comparablePath
                return knownFolders.contains { ProjectBoard.contains(place, $0) }
            },
            openClaudeSessions: found.openClaudeSessions, codexHeldFiles: found.codexHeldFiles, now: found.now
        )
    }

    private func load(_ found: FoundConversations, into panel: ConversationImportPanel) {
        let list = importList(found)
        let sections = list.groups.map { group in
            ConversationImportPanel.Section(
                title: group.repository.map { ($0 as NSString).lastPathComponent } ?? "No Repository",
                toolTip: group.repository?.abbreviatedPath(),
                rows: group.rows.compactMap { row in
                    found.records[Self.importID(of: row.conversation)].map {
                        Self.importRow(row, record: $0, codexUnreadable: found.codexHeldFiles == nil, now: found.now)
                    }
                } + group.worktrees.map { Self.importRow($0, now: found.now) }
            )
        }
        let count = list.rows.count
        let worktrees = list.groups.flatMap(\.worktrees)
        let open = list.rows.filter { $0.availability == .openElsewhere }.count + worktrees.filter { $0.availability == .openElsewhere }.count
        let gone = list.rows.filter { $0.availability == .noFolder }.count
        let quiet = worktrees.filter(\.isQuiet).count
        let status = (count == 0 && !worktrees.isEmpty ? [] : [(count == 1 ? "1 conversation" : "\(count) conversations") + " from the last 7 days"])
            + (worktrees.isEmpty ? [] : [worktrees.count == 1 ? "1 worktree" : "\(worktrees.count) worktrees"])
            + (open > 0 ? ["\(open) open elsewhere"] : []) + (gone > 0 ? ["\(gone) with no folder left"] : [])
            + (quiet > 0 ? ["\(quiet) without activity for 30 days"] : [])
        panel.load(
            sections, status: status.joined(separator: " · "),
            emptyText: found.scan.conversations.isEmpty
                ? "No Claude Code or Codex conversation in the last 7 days."
                : "Every conversation of the last 7 days, and every worktree of their repositories, is in Nirux already."
        )
        let home = sideEffects.homeDirectory()
        panel.onImport = { [weak self] ids in
            // Read again: one may have been opened elsewhere meanwhile.
            Self.findConversations(home: home, scan: found.scan) { [weak self] again in
                guard let self else { return }
                let list = importList(again)
                let conversations = list.rows.filter { $0.availability == .ready }.map(\.conversation)
                let worktrees = list.groups.flatMap(\.worktrees).filter { $0.availability == .ready }.map(\.worktree)
                let ready = Set(conversations.map(Self.importID(of:)) + worktrees.map(Self.importID(of:)))
                let chosen = Set(ids.filter(ready.contains))
                if chosen.count < ids.count {
                    let left = ids.count - chosen.count
                    showToast((left == 1 ? "1 conversation or worktree" : "\(left) conversations or worktrees") + " checked can’t come in now: left out")
                }
                let records = conversations.filter { chosen.contains(Self.importID(of: $0)) }
                    + worktrees.filter { chosen.contains(Self.importID(of: $0)) }.compactMap(\.conversation)
                importConversations(
                    records.compactMap { again.records[Self.importID(of: $0)] },
                    folders: worktrees.filter { chosen.contains(Self.importID(of: $0)) && $0.conversation == nil }
                )
            }
        }
    }

    nonisolated private static func importID(of conversation: FirstRunScan.Conversation) -> String {
        conversation.agent.rawValue + ":" + conversation.sessionID
    }

    /// With its conversation: one found since the list opened isn't the
    /// one the row showed.
    private static func importID(of worktree: ConversationImport.Worktree) -> String {
        "worktree:" + worktree.path + (worktree.conversation.map { ":" + $0.sessionID } ?? "")
    }

    /// "Worktree · 12 days ago · Claude “Plan” · ~/code/web.feat-x" (the
    /// conversation's branch when it isn't the worktree's), or why
    /// it can't come in; "No activity for 40 days" first when quiet.
    private static func importRow(_ row: ConversationImport.WorktreeRow, now: Date) -> ConversationImportPanel.Row {
        let worktree = row.worktree
        let days = worktree.lastActivity.map { Int(now.timeIntervalSince($0) / 86_400) }
        let quiet = row.isQuiet ? [days.map { "No activity for \($0) days" } ?? "No activity found"] : []
        let when = row.isQuiet ? [] : worktree.lastActivity.map { [SessionHistory.ago(now.timeIntervalSince($0))] } ?? []
        let conversation = worktree.conversation.map { conversation in
            conversation.agent.rawValue.capitalized + (conversation.title.map { " “\($0)”" } ?? " conversation")
                + (conversation.branch.map { $0 == worktree.branch ? "" : " on \($0)" } ?? "")
        } ?? "no conversation found"
        let unavailable = row.availability == .ready ? nil : "Its conversation is open in another terminal: quit it there, then open this list again"
        let detail = [unavailable].compactMap { $0 } + quiet + ["Worktree"] + when + [conversation, worktree.path.abbreviatedPath()]
        return ConversationImportPanel.Row(
            id: importID(of: worktree), title: worktree.branch ?? (worktree.path as NSString).lastPathComponent,
            detail: detail.joined(separator: " · "), unavailable: unavailable, isPreselected: false
        )
    }

    /// "Claude · 2 h ago · feat/x · ~/code/web", or why it can't come in.
    private static func importRow(
        _ row: ConversationImport.Row, record: AgentSessionRecord, codexUnreadable: Bool, now: Date
    ) -> ConversationImportPanel.Row {
        let conversation = row.conversation
        let title = SessionHistory.title(of: record)
        let when = [record.agent.name, SessionHistory.ago(now.timeIntervalSince(conversation.lastActivity))]
            + [conversation.branch].compactMap { $0 == title ? nil : $0 }
        let unavailable: String?
        switch row.availability {
        case .ready: unavailable = nil
        case .openElsewhere:
            unavailable = conversation.agent == .codex && codexUnreadable
                ? "May still be open: Nirux can’t see which conversations Codex holds"
                : "Open in another terminal or app: quit it there, then open this list again"
        case .noFolder: unavailable = "Its folder is gone, and no repository holds it"
        }
        let gone = conversation.folderExists ? [] : [record.checkout.map(Self.whereGoneFolderResumes) ?? "folder gone"]
        let detail = unavailable.map { [$0] + when } ?? when + gone + [conversation.folder.abbreviatedPath()]
        return ConversationImportPanel.Row(
            id: importID(of: conversation), title: title, detail: detail.joined(separator: " · "),
            unavailable: unavailable, isPreselected: row.isPreselected
        )
    }

    private static func whereGoneFolderResumes(_ checkout: AgentSessionRecord.Checkout) -> String {
        if AgentSessionResume.isSamePath(checkout.worktreeRoot, checkout.mainCheckout ?? "") {
            return "folder gone, resumes in the main checkout"
        }
        return FileManager.default.fileExists(atPath: checkout.worktreeRoot)
            ? "folder gone, resumes in its worktree" : "folder gone, its worktree comes back"
    }

    /// Each conversation resumes in its repository's space, born from it
    /// as its workspace opens when no space has it (as ⌘N does), else in
    /// the default space; the history records it as its agent starts. Each
    /// of `folders` (a worktree without a conversation) opens there as it is.
    func importConversations(_ records: [AgentSessionRecord], folders: [ConversationImport.Worktree] = []) {
        for worktree in folders {
            // Another import, or ⌘N, may have opened it meanwhile.
            let place = worktree.path.comparablePath
            let isOpen: @MainActor @Sendable () -> Bool = { [weak self] in
                self?.workspaces.contains { !$0.isClosing && ProjectBoard.contains(place, $0.cwd.comparablePath) } ?? true
            }
            importSpace(for: worktree.repository, unless: isOpen) { [weak self] spaceID in
                self?.addWorkspace(title: worktree.branch ?? (worktree.path as NSString).lastPathComponent, cwd: worktree.path, profileID: spaceID)
            }
        }
        for record in records {
            resumeSession(record, spaceID: WorkspaceProfile.defaultID) { [weak self] open in
                self?.importSpace(for: record.checkout?.mainCheckout, completion: open)
            }
        }
    }

    /// Neither space nor `completion` when `isOpen` says, as the space is
    /// picked, that what it would open is open already.
    private func importSpace(
        for repository: String?, unless isOpen: @escaping @MainActor @Sendable () -> Bool = { false },
        completion: @escaping @MainActor @Sendable (String) -> Void
    ) {
        guard let repository else {
            if !isOpen() { completion(WorkspaceProfile.defaultID) }
            return
        }
        Self.pickAnchor(repository, asRepository: true) { [weak self] pick in
            guard let self, !isOpen() else { return }
            guard case .anchor(let anchor) = pick, let key = anchor.key else { return completion(WorkspaceProfile.defaultID) }
            if let owner = workspaceStore.profile(anchoring: key) { return completion(owner.id) }
            let name = emptySpace(named: anchor.name)?.name ?? workspaceStore.uniqueProfileName(anchor.name)
            completion(placeNewRepository(NewTask.NewRepository(anchor: anchor, spaceName: name, joining: nil)) ?? WorkspaceProfile.defaultID)
        }
    }
}
