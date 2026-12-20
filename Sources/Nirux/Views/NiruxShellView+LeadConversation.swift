import Foundation
import NiruxCore
import os

@MainActor
final class LeadConversations {
    struct Withdrawal: Codable {
        let server: URL
        let generation: UUID
        let space: String
        var task: String?
        var lastAnswer: Int?
        var directAttempts: Set<UUID>?

        var file: URL { Persistence.stateDirectory.appending(path: "CloudLead/\(generation.uuidString)") }

        func save() throws { try PrivateFileWrite.write(JSONEncoder().encode(self), to: file) }
    }

    @MainActor final class Share {
        let destination: NiruxShellView.LeadDestination
        let scope: NiruxCloud.LeadScope
        let phone: String
        let line: UUID
        let startedAt: TimeInterval
        var through: TimeInterval
        var codexInputs: [String] = []
        /// Codex worked when sharing began and wasn't idle since: it may
        /// answer a prompt from before, and its words stay on the Mac.
        var mayAnswerOlder = false
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        var withdrawal: Withdrawal
        var question: String?

        func recordAttempt(_ id: UUID) throws -> Bool {
            var intent = withdrawal
            var attempts = intent.directAttempts ?? []
            guard attempts.insert(id).inserted else { return false }
            intent.directAttempts = attempts
            try intent.save()
            withdrawal = intent
            return true
        }

        init(destination: NiruxShellView.LeadDestination, scope: NiruxCloud.LeadScope, phone: String, line: UUID, withdrawal: Withdrawal) {
            self.destination = destination
            self.scope = scope
            self.phone = phone
            self.line = line
            self.withdrawal = withdrawal
            startedAt = Date().timeIntervalSince1970
            through = startedAt
        }
    }

    var active: [String: Share] = [:]
    var pending: [String: UUID] = [:]
    var supported: Set<URL> = []
    var removing: Set<UUID> = []
    var retry: [UUID: Date] = [:]
    var withdrawals: [UUID: Withdrawal] = [:]

    func restore() {
        let directory = Persistence.stateDirectory.appending(path: "CloudLead")
        for file in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [] {
            guard let item = try? JSONDecoder().decode(Withdrawal.self, from: Data(contentsOf: file)),
                  file.lastPathComponent == item.generation.uuidString else { continue }
            withdrawals[item.generation] = item
        }
    }
}

extension NiruxShellView {
    func shareLead(
        in space: String, server: URL,
        choose: ([NiruxCloud.Device], String, URL) -> NiruxCloud.Device?
    ) async -> String? {
        let center = cloudJournalCenter
        let shares = center.leads
        guard shares.pending[space] == nil, !shares.withdrawals.values.contains(where: { $0.space == space }) else {
            return "Wait for the previous sharing change to finish."
        }
        guard let lead = leadWorkspace(inSpace: space), let intended = leadDestination(lead, snapshot: readsProcesses()),
              lead.cloudJournal == nil else {
            return "Start a Claude or Codex Lead in this space. Once Nirux identifies the session, try again. Antigravity "
                + "(agy) supports the card only."
        }
        let generation = UUID()
        let line = UUID()
        let target = UUID()
        shares.pending[space] = generation
        defer {
            if shares.pending[space] == generation { shares.pending[space] = nil }
            followCloudJournalsAway(soon: true)
        }
        func current() throws {
            guard !Task.isCancelled, shares.pending[space] == generation, Self.currentCloudServer() == server,
                  lead.cloudJournal == nil, leadDestination(lead, snapshot: readsProcesses()) == intended else { throw CancellationError() }
        }
        do {
            try current()
            let token = try await Task.detached { [read = sideEffects.cloudToken] in try read(server) }.value
            guard let token else { return "Connect to Nirux Cloud first." }
            try current()
            let client = NiruxCloudClient(server: server, token: token, transport: sideEffects.cloudTransport)
            let capabilities = try await client.capabilities()
            try current()
            guard capabilities.offersLeadConversations else { return "This server doesn’t support Lead threads." }
            let phones = Self.leadPhones(try await client.devices())
            try current()
            guard !phones.isEmpty else { return "Pair an iPhone in Settings › Nirux Cloud › Devices first." }
            guard let phone = choose(phones, intended.space.name, server), phones.contains(phone) else { return nil }
            try current()
            let checked = try await client.device(phone.id)
            try current()
            guard checked == phone, checked.state == .approved else { return "Pairing changed. Choose a paired iPhone again." }
            let presence = try center.presence[server] ?? CloudPresence(server: server)
            center.presence[server] = presence
            let secret = try presence.leadSecret()
            let start = NiruxCloud.LeadStart(
                secret: secret, device: phone.id, space: intended.space, id: CloudPresence.leadID(spaceID: space, server: server),
                generation: generation, line: line, agent: intended.agent, target: target
            )
            // A lost creation response or a restart can only withdraw this generation.
            var withdrawal = LeadConversations.Withdrawal(server: server, generation: generation, space: space)
            try withdrawal.save()
            shares.withdrawals[generation] = withdrawal
            let row = try await client.startLead(start)
            try current()
            guard let scope = NiruxCloud.LeadScope(row, device: phone.id),
                  !workspaces.contains(where: { $0.cloudJournal?.line.taskID == row.id || $0.cloudTask?.id == row.id }) else {
                return "The server returned a conflicting conversation."
            }
            withdrawal.task = row.id
            let share = LeadConversations.Share(destination: intended, scope: scope, phone: phone.leadLabel, line: line, withdrawal: withdrawal)
            if let pty = lead.leadTerminal?.pty, let front = pty.foregroundProcess(snapshot: readsProcesses()) {
                share.mayAnswerOlder = pty.saysItsTurnRuns(front)
            }
            center.server = (server, Date())
            shares.active[space] = share
            shares.supported.insert(server)
            center.noteThreads(capabilities, of: server)
            center.protocols[server] = capabilities.version
            presence.supported = capabilities.agentPresence == 1
            let binding = CloudJournal.Conversation(worker: intended.worker, session: intended.session, target: target, process: intended.process)
            lead.cloudJournal = CloudJournal(
                server: server, title: Self.leadTitle, agent: intended.agent,
                line: NiruxCloud.Line(key: line).after(.launched(keys: UUID())).after(.started(taskID: row.id)), conversation: binding,
                leadGeneration: generation
            )
            return nil
        } catch is CancellationError {
            return "The Lead or server changed. Choose the iPhone again."
        } catch {
            return "Couldn’t confirm sharing. Check this server and the iPhone pairing."
        }
    }

    func stopSharingLead(in space: String) {
        let center = cloudJournalCenter
        center.leads.pending[space] = nil
        guard let share = center.leads.active.removeValue(forKey: space) else { return }
        share.cancelled.withLock { $0 = true }
        if let lead = workspaces.first(where: { $0.cloudJournal?.line.key == share.line }) { lead.cloudJournal = nil }
        center.mail[share.line] = nil
        center.reads[share.line.uuidString] = nil
        center.retryAt[share.line.uuidString] = nil
        settleLeadWithdrawals(now: Date())
        if let pane = spaceSettings, pane.spaceID == space { pane.defaults.refreshConversation() }
        followCloudJournalsAway(soon: true)
    }

    func stopSharingLeads() {
        let shares = cloudJournalCenter.leads
        shares.pending.removeAll()
        for space in shares.active.keys { stopSharingLead(in: space) }
        shares.supported.removeAll()
    }

    func leadShare(_ task: WorkspaceState, journal: CloudJournal) -> LeadConversations.Share? {
        let center = cloudJournalCenter
        guard let share = center.leads.active[task.profileID], share.line == journal.line.key,
              task.cloudJournal?.line.key == share.line, task.cloudJournal?.line.isLost == false,
              journal.server == share.withdrawal.server, journal.line.taskID == share.scope.task,
              journal.leadGeneration == share.scope.access.generation, task.cloudJournal?.leadGeneration == journal.leadGeneration,
              journal.conversation?.target == share.scope.access.target, task.cloudJournal?.conversation == journal.conversation,
              journal.conversation?.worker == share.destination.worker, journal.conversation?.session == share.destination.session,
              journal.conversation?.process == share.destination.process, journal.agent == share.destination.agent,
              journal.server == Self.currentCloudServer(), center.leads.supported.contains(journal.server),
              center.turnedDown[journal.server] == nil,
              leadDestination(task, snapshot: readsProcesses()) == share.destination else { return nil }
        return share
    }

    func leadClient(_ client: NiruxCloudClient, task: WorkspaceState, journal: CloudJournal) -> NiruxCloudClient? {
        guard client.server == journal.server, let share = leadShare(task, journal: journal), let source = cloudJournalCenter.presence[client.server],
              let secret = try? source.leadSecret() else { return nil }
        return client.forLead(share.scope, secret: secret) { [weak self, weak task] in
            try await MainActor.run {
                guard let self, let task, self.leadShare(task, journal: journal) === share else { throw CancellationError() }
            }
        }
    }
}

extension NiruxShellView {
    func syncLead(_ task: WorkspaceState, journal: CloudJournal, client: NiruxCloudClient, snapshot: ProcessSnapshot, now: Date) {
        guard let share = cloudJournalCenter.leads.active[task.profileID],
              case .foreground(let column, let pty, let front)? = cloudAgent(in: task, snapshot: snapshot),
              front.instance == share.destination.process else { return }
        // Codex tells no end of a turn stopped with Esc.
        if max(share.through, pty.agentTurnInterruptedAt) > share.startedAt, !pty.saysItsTurnRuns(front) { share.mayAnswerOlder = false }
        let turn = cloudTurnEnd(of: column, pty: pty, foreground: front, snapshot: snapshot)
        let stop = turn.map { Self.cloudTurnStop($0.at) }
        let waits = stop.flatMap { $0 == share.question ? [NiruxCloud.Runner.Stop(name: $0)] : nil } ?? []
        let working = journal.agent == .codex ? pty.programStatus(of: front)?.state == .working : pty.cachedAgentState == .working
        let status: NiruxCloud.Status = working ? .working : waits.isEmpty ? .idle : .needsYou
        let line = journal.line.after(.agent(.waits(at: waits))).after(.agent(.status(status)))
        task.cloudJournal?.line = line
        syncDirect(in: task, agent: .foreground(column, pty, front), snapshot: snapshot, client: client, now: now)
        performCloudStep(of: line.key, client: client, waitsSince: waits.isEmpty ? nil : turn?.at, now: now)
    }

    func leadSaid(_ words: TurnEndText.FinalWords, session: String?, column: ColumnState, lead: WorkspaceState) {
        let snapshot = readsProcesses()
        guard let journal = lead.cloudJournal, let share = leadShare(lead, journal: journal),
              session == share.destination.session, column === lead.leadTerminal,
              case .foreground(_, let pty, let front)? = cloudAgent(in: lead, snapshot: snapshot),
              front.instance == share.destination.process else { return }
        let ended: TimeInterval?
        if journal.agent == .claude {
            guard pty.agentTurnEmitter == front.instance else { return }
            ended = pty.agentLastTurnEndedAt
        } else {
            ended = pty.codexTurnEnd(of: share.destination.session)
        }
        guard let ended, ended > share.through else { return }
        let since = share.through
        share.through = ended
        share.question = nil
        if journal.agent == .claude {
            guard let prompt = pty.userPromptRead(by: ended), prompt.at > since, prompt.sentAt > share.startedAt else { return }
        } else {
            guard let input = pty.codexInput else { return }
            if let index = share.codexInputs.firstIndex(of: input.digest) {
                share.codexInputs.remove(at: index)
            } else {
                guard !share.mayAnswerOlder, !input.isByNirux, let submit = pty.lastUserSubmit, submit > since, submit <= ended else { return }
            }
        }
        guard !words.heldSecret, let text = Self.sharedLeadMessage(words.text) else { return }
        if TurnProse.asksForReply(text) { share.question = Self.cloudTurnStop(ended) }
        lead.cloudJournal?.line = journal.line.after(.agent(.said(text)))
    }

    static func sharedLeadMessage(_ words: String) -> String? {
        let text = CloudReplyPictures.shared(words).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !HistorySearch.holdsSecretInAnyCase(text),
              !["[Nirux]", "NIRUX_", "<system-reminder", "<INSTRUCTIONS>", "/Users/", ".codex-handover.md",
                "-----BEGIN", "--mission ", "<developer", "<system>", "<environment_context>", "<permissions instructions>",
                "AGENTS.md instructions", "Authorization: Bearer", "file://", "/private/var/", "/home/"].contains(where: text.localizedCaseInsensitiveContains) else { return nil }
        return text
    }
}
