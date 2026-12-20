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
        var agyReader: TranscriptLineReader<AgyLeadReply>?
        var replyProblem: String?
        /// When Codex was first seen out of a turn: until then it may answer
        /// a prompt from before sharing, and its words stay on the Mac.
        var idleAt: TimeInterval?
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

    struct Approval {
        let server: URL
        let destination: NiruxShellView.LeadDestination
        let generation = UUID()
        var cancelled = false
    }

    var active: [String: Share] = [:]
    var pending: [String: Approval] = [:]
    var capabilities: [URL: NiruxCloudClient.Capabilities] = [:]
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
    func noteLeadSupport(_ capabilities: NiruxCloudClient.Capabilities, on server: URL) {
        let shares = cloudJournalCenter.leads
        shares.capabilities[server] = capabilities
        for (space, approval) in shares.pending where approval.server == server && !capabilities.offersLeadConversation(for: approval.destination.agent) {
            shares.pending[space]?.cancelled = true
        }
        for (space, share) in shares.active where share.withdrawal.server == server && !capabilities.offersLeadConversation(for: share.destination.agent) {
            stopSharingLead(in: space, problem: "This server no longer supports \(share.destination.agent.name) Lead threads. Update Nirux Cloud.")
        }
    }

    func shareLead(
        in space: String, server: URL,
        choose: ([NiruxCloud.Device], String, URL) -> NiruxCloud.Device?
    ) async -> String? {
        let center = cloudJournalCenter
        let shares = center.leads
        guard shares.active[space] == nil else { return "This Lead already has a shared thread." }
        guard shares.pending[space] == nil, !shares.withdrawals.values.contains(where: { $0.space == space }) else {
            return "Wait for the previous sharing change to finish."
        }
        guard let lead = leadWorkspace(inSpace: space) else { return "Start a Lead in this space first." }
        guard lead.cloudJournal == nil else { return "This Lead already has a Cloud journal." }
        let intended: LeadDestination
        do { intended = try leadDestination(lead, snapshot: readsProcesses()) }
        catch { return error.reason }
        let approval = LeadConversations.Approval(server: server, destination: intended)
        let generation = approval.generation
        let line = UUID()
        let target = UUID()
        shares.pending[space] = approval
        defer {
            if shares.pending[space]?.generation == generation { shares.pending[space] = nil }
            followCloudJournalsAway(soon: true)
        }
        func current() throws {
            guard !Task.isCancelled, let pending = shares.pending[space], pending.generation == generation, !pending.cancelled,
                  Self.currentCloudServer() == server,
                  lead.cloudJournal == nil, (try? leadDestination(lead, snapshot: readsProcesses())) == intended else { throw CancellationError() }
        }
        do {
            try current()
            let token = try await Task.detached { [read = sideEffects.cloudToken] in try read(server) }.value
            guard let token else { return "Connect to Nirux Cloud first." }
            try current()
            let client = NiruxCloudClient(server: server, token: token, transport: sideEffects.cloudTransport)
            let capabilities = try await client.capabilities()
            try current()
            noteLeadSupport(capabilities, on: server)
            guard capabilities.offersLeadConversations else { return "Update Nirux Cloud to a server that supports Lead threads." }
            guard capabilities.offersLeadConversation(for: intended.agent) else {
                return "This server doesn’t support Antigravity Lead threads. Update Nirux Cloud, then try again."
            }
            let phones = Self.leadPhones(try await client.devices())
            try current()
            guard !phones.isEmpty else { return "Pair an iPhone in Settings › Nirux Cloud › Devices first." }
            guard let phone = choose(phones, intended.space.name, server) else { return nil }
            guard phones.contains(phone) else { return "Pairing changed. Choose a paired iPhone again." }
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
            if intended.agent == .agy {
                let path = agyTranscript(of: intended.session)
                share.agyReader = TranscriptLineReader(path: path, tailBytes: FileManager.default.fileExists(atPath: path) ? 1 : nil)
                _ = share.agyReader?.readAppended()
            } else if let pty = lead.leadTerminal?.pty, let front = pty.foregroundProcess(snapshot: readsProcesses()), !pty.saysItsTurnRuns(front) {
                share.idleAt = share.startedAt
            }
            center.server = (server, Date())
            shares.active[space] = share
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
            return "Couldn’t confirm sharing. " + NiruxCloud.diagnosis(of: error, server: server)
        }
    }

    func stopSharingLead(in space: String, problem: String? = nil) {
        let center = cloudJournalCenter
        // Keep the generation held until an in-flight creation returns, so its DELETE cannot overtake the POST.
        center.leads.pending[space]?.cancelled = true
        guard let share = center.leads.active.removeValue(forKey: space) else { return }
        share.cancelled.withLock { $0 = true }
        if let lead = workspaces.first(where: { $0.cloudJournal?.line.key == share.line }) { lead.cloudJournal = nil }
        center.mail[share.line] = nil
        center.reads[share.line.uuidString] = nil
        center.retryAt[share.line.uuidString] = nil
        settleLeadWithdrawals(now: Date())
        if let pane = spaceSettings, pane.spaceID == space { pane.defaults.refreshConversation(problem: problem) }
        followCloudJournalsAway(soon: true)
    }

    func stopSharingLeads() {
        let shares = cloudJournalCenter.leads
        for space in shares.pending.keys { shares.pending[space]?.cancelled = true }
        for space in shares.active.keys { stopSharingLead(in: space) }
        shares.capabilities.removeAll()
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
              journal.server == Self.currentCloudServer(), center.leads.capabilities[journal.server]?.offersLeadConversation(for: journal.agent) == true,
              center.turnedDown[journal.server] == nil,
              (try? leadDestination(task, snapshot: readsProcesses())) == share.destination else { return nil }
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
        var line = journal.line
        if journal.agent == .agy {
            line = agyLeadLine(journal, share: share, pty: pty)
        } else if share.idleAt == nil, !pty.saysItsTurnRuns(front) {
            share.idleAt = Date().timeIntervalSince1970
        }
        let turn = leadTurnEnd(of: column, pty: pty, foreground: front, snapshot: snapshot)
        let stop = turn.map { Self.cloudTurnStop($0) }
        let waits = stop.flatMap { $0 == share.question ? [NiruxCloud.Runner.Stop(name: $0)] : nil } ?? []
        let reported = pty.programStatus(of: front)?.state
        let working = journal.agent == .claude ? pty.cachedAgentState == .working : reported == .working
        let needsYou = !waits.isEmpty || journal.agent == .agy && reported == .blocked
        let status: NiruxCloud.Status = working ? .working : needsYou ? .needsYou : .idle
        line = line.after(.agent(.waits(at: waits))).after(.agent(.status(status)))
        task.cloudJournal?.line = line
        syncDirect(in: task, agent: .foreground(column, pty, front), snapshot: snapshot, client: client, now: now)
        performCloudStep(of: line.key, client: client, waitsSince: waits.isEmpty ? nil : turn, now: now)
    }

    func leadTurnEnd(
        of column: ColumnState, pty: PtySession, foreground: ForegroundProcess, snapshot: ProcessSnapshot
    ) -> TimeInterval? {
        guard foreground.interactiveAgent == .agy else {
            return cloudTurnEnd(of: column, pty: pty, foreground: foreground, snapshot: snapshot)?.at
        }
        guard let turn = pty.agyTurn, turn.process == foreground.instance, turn.ended == .done,
              pty.lastUserSubmit == turn.startedAt, !pty.saysItsTurnRuns(foreground) else { return nil }
        return turn.saidAt
    }

    func agyLeadLine(_ journal: CloudJournal, share: LeadConversations.Share, pty: PtySession) -> NiruxCloud.Line {
        guard let turn = pty.agyTurn, turn.process == share.destination.process, turn.saidAt > share.through,
              share.agyReader?.readAppended(budget: Self.cloudStepBudget) == true, let end = turn.ended else { return journal.line }
        defer {
            share.through = turn.saidAt
            share.agyReader?.parser = AgyLeadReply()
        }
        share.question = nil
        guard end == .done, turn.startedAt > share.through, pty.lastUserSubmit == turn.startedAt else { return journal.line }
        let reply = share.agyReader?.parser.reply(in: turn)
        let text = reply.flatMap(Self.sharedLeadMessage).flatMap { TurnEndText.excerpt($0) }
        if reply == nil {
            share.replyProblem = "Nirux couldn’t verify the last Antigravity reply in the conversation log. Check it on this Mac."
        } else {
            share.replyProblem = text == nil ? "The privacy filter kept the last Antigravity reply on this Mac." : nil
        }
        if let pane = spaceSettings, pane.spaceID == share.withdrawal.space { pane.defaults.refreshConversation() }
        guard let text else { return journal.line }
        if TurnProse.asksForReply(text) { share.question = Self.cloudTurnStop(turn.saidAt) }
        return journal.line.after(.agent(.said(text)))
    }

    func leadSaid(_ words: TurnEndText.FinalWords, session: String?, column: ColumnState, lead: WorkspaceState) {
        let snapshot = readsProcesses()
        guard let journal = lead.cloudJournal, journal.agent != .agy, let share = leadShare(lead, journal: journal),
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
                guard let idleAt = share.idleAt, !input.isByNirux, let submit = pty.lastUserSubmit,
                      submit > max(since, idleAt), submit <= ended else { return }
            }
        }
        guard !words.heldSecret, let text = Self.sharedLeadMessage(words.text) else { return }
        if TurnProse.asksForReply(text) { share.question = Self.cloudTurnStop(ended) }
        lead.cloudJournal?.line = journal.line.after(.agent(.said(text)))
    }

    static func sharedLeadMessage(_ words: String) -> String? {
        let text = CloudReplyPictures.shared(words).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !HistorySearch.holdsSecretInAnyCase(text),
              !["[Nirux]", MissionPromptText.prefix, "NIRUX_", "<USER_REQUEST>", "<ADDITIONAL_METADATA>",
                "<system-reminder", "<INSTRUCTIONS>", "/Users/", ".codex-handover.md",
                "-----BEGIN", "--mission ", "<developer", "<system>", "<environment_context>", "<permissions instructions>",
                "AGENTS.md instructions", "Authorization: Bearer", "file://", "/private/var/", "/home/"].contains(where: text.localizedCaseInsensitiveContains) else { return nil }
        return text
    }
}
