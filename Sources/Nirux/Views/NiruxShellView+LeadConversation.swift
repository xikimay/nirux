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
        static let movedNotice = "The Lead is in another conversation now. It may not know what was said above."

        let destination: NiruxShellView.LeadDestination
        let scope: NiruxCloud.LeadScope
        let line: UUID
        /// The conversation the thread was last in.
        let followed: String
        /// Messages sent to that one: none goes to the Lead's current one.
        var outdated: Set<UUID> = []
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

        /// `line`, which has just read `journal` back: the thread says once that the Lead changed conversation.
        func takesUp(_ line: NiruxCloud.Line, after journal: [NiruxCloud.Entry]) -> NiruxCloud.Line {
            guard line.runner != nil, followed != destination.session else { return line }
            outdated = Set(journal.compactMap { if case .direct(let message) = $0.data { message.id } else { nil } })
            let said = journal.compactMap { entry -> String? in
                switch entry.data {
                case .message(_, let text, _, _): text
                case .direct(let message): message.text
                default: nil
                }
            }
            guard let last = said.last, last != Self.movedNotice else { return line }
            return line.after(.agent(.said(Self.movedNotice)))
        }

        init(destination: NiruxShellView.LeadDestination, thread: LeadShareConsent.SharedThread, withdrawal: Withdrawal) {
            self.destination = destination
            scope = thread.scope
            line = thread.line.key
            followed = thread.session
            self.withdrawal = withdrawal
            startedAt = Date().timeIntervalSince1970
            through = startedAt
        }
    }

    /// A share on its way.
    struct Approval {
        let server: URL
        let destination: NiruxShellView.LeadDestination
        let consent: LeadShareConsent?
        let generation: UUID
        var cancelled = false
    }

    /// The user's yes by space, saved with the settings.
    var consents: [String: LeadShareConsent] = [:]
    /// The Leads whose thread is in use now; a consent without one is paused.
    var active: [String: Share] = [:]
    var pending: [String: Approval] = [:]
    var capabilities: [URL: NiruxCloudClient.Capabilities] = [:]
    var removing: Set<UUID> = []
    var retry: [UUID: Date] = [:]
    /// The last failure to share a paused Lead again, and when to try next.
    var setbacks: [String: (problem: String, next: Date)] = [:]
    var withdrawals: [UUID: Withdrawal] = [:]

    private var held: Set<UUID> {
        Set(pending.values.map(\.generation)).union(consents.values.compactMap { $0.thread?.scope.access.generation })
    }

    /// The generations to remove from their server.
    var ended: [Withdrawal] {
        let held = held
        return withdrawals.values.filter { !held.contains($0.generation) }
    }

    /// What the last run left. A thread without its withdrawal was removed: its yes ended with it.
    func restore(_ saved: [String: LeadShareConsent]) {
        let directory = Persistence.stateDirectory.appending(path: "CloudLead")
        for file in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [] {
            guard let item = try? JSONDecoder().decode(Withdrawal.self, from: Data(contentsOf: file)),
                  file.lastPathComponent == item.generation.uuidString else { continue }
            withdrawals[item.generation] = item
        }
        consents = saved.filter { _, consent in consent.thread.map { withdrawals[$0.scope.access.generation] != nil } ?? true }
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
            pauseLeadShare(in: space)
        }
    }

    /// The user's yes to the iPhone `choose` returns; why the Lead isn't shared, else nil.
    func shareLead(
        in space: String, server: URL,
        choose: ([NiruxCloud.Device], String, URL) -> NiruxCloud.Device?
    ) async -> String? {
        let center = cloudJournalCenter
        let shares = center.leads
        guard shares.consents[space] == nil else { return "This Lead already has a shared thread." }
        guard shares.pending[space] == nil, !shares.ended.contains(where: { $0.space == space }) else {
            return "Wait for the previous sharing change to finish."
        }
        guard let lead = leadWorkspace(inSpace: space) else { return "Start a Lead in this space first." }
        guard lead.cloudJournal == nil else { return "This Lead already has a Cloud journal." }
        let intended: LeadDestination
        do { intended = try leadDestination(lead, snapshot: readsProcesses()) }
        catch { return error.reason }
        let approval = LeadConversations.Approval(server: server, destination: intended, consent: nil, generation: UUID())
        shares.pending[space] = approval
        defer { settle(approval, in: space) }
        do {
            try check(approval, of: lead)
            let token = try await Task.detached { [read = sideEffects.cloudToken] in try read(server) }.value
            guard let token else { return "Connect to Nirux Cloud first." }
            try check(approval, of: lead)
            let client = NiruxCloudClient(server: server, token: token, transport: sideEffects.cloudTransport)
            let capabilities = try await client.capabilities()
            try check(approval, of: lead)
            noteLeadSupport(capabilities, on: server)
            guard capabilities.offersLeadConversations else { return "Update Nirux Cloud to a server that supports Lead threads." }
            guard capabilities.offersLeadConversation(for: intended.agent) else {
                return "This server doesn’t support Antigravity Lead threads. Update Nirux Cloud, then try again."
            }
            let phones = Self.leadPhones(try await client.devices())
            try check(approval, of: lead)
            guard !phones.isEmpty else { return "Pair an iPhone in Settings › Nirux Cloud › Devices first." }
            guard let named = cloudSpace(of: lead)?.name, let phone = choose(phones, named, server) else { return nil }
            guard phones.contains(phone) else { return "Pairing changed. Choose a paired iPhone again." }
            try check(approval, of: lead)
            let checked = Self.leadPhones(try await client.devices())
            try check(approval, of: lead)
            guard checked.contains(phone) else { return "Pairing changed. Choose a paired iPhone again." }
            let thread = try await startLeadThread(approval, of: lead, on: phone, client: client)
            shares.consents[space] = LeadShareConsent(server: server, device: phone.id, label: phone.leadLabel, thread: thread)
            guard saveState() else {
                shares.consents[space] = nil
                return "Nirux couldn’t save this choice. Check the disk, then try again."
            }
            center.server = (server, Date())
            center.noteThreads(capabilities, of: server)
            center.protocols[server] = capabilities.version
            center.presence[server]?.supported = capabilities.agentPresence == 1
            attach(thread, to: lead, at: intended)
            return nil
        } catch is CancellationError {
            return "The Lead or server changed. Choose the iPhone again."
        } catch let error as LeadUnavailable {
            return error.reason
        } catch {
            return "Couldn’t confirm sharing. " + NiruxCloud.diagnosis(of: error, server: server)
        }
    }

    /// Shares a paused Lead again on the user's yes, once Nirux identifies it and the server still lists the pairing.
    func resumeLeadShare(in space: String, client: NiruxCloudClient, snapshot: ProcessSnapshot, now: Date) {
        let center = cloudJournalCenter
        let shares = center.leads
        guard let consent = shares.consents[space], shares.active[space] == nil, shares.pending[space] == nil,
              shares.setbacks[space].map({ $0.next <= now }) ?? true,
              let lead = leadWorkspace(inSpace: space), lead.cloudJournal == nil,
              let destination = try? leadDestination(lead, snapshot: snapshot),
              shares.capabilities[consent.server]?.offersLeadConversation(for: destination.agent) == true else { return }
        // The server ties a thread to one agent.
        if let thread = consent.thread, thread.scope.agent != destination.agent.rawValue { return withdrawLeadThread(in: space) }
        guard !shares.ended.contains(where: { $0.space == space }) else { return }
        let approval = LeadConversations.Approval(
            server: consent.server, destination: destination, consent: consent, generation: consent.thread?.scope.access.generation ?? UUID()
        )
        shares.pending[space] = approval
        Task {
            defer { settle(approval, in: space) }
            do {
                let phones = Self.leadPhones(try await client.devices())
                try check(approval, of: lead)
                guard let phone = phones.first(where: { $0.id == consent.device }) else {
                    return stopSharingLead(in: space, problem: "\(consent.label) is no longer paired. Choose an iPhone again.")
                }
                var thread = consent.thread
                if thread == nil { thread = try await startLeadThread(approval, of: lead, on: phone, client: client) }
                guard let thread else { return }
                shares.setbacks[space] = nil
                shares.consents[space] = LeadShareConsent(server: consent.server, device: phone.id, label: phone.leadLabel, thread: thread)
                if shares.consents[space] != consent { saveState() }
                attach(thread, to: lead, at: destination)
            } catch is CancellationError {
            } catch {
                _ = noteTurnedDown(error, sentWith: client.token, to: client.server)
                let problem = (error as? LeadUnavailable)?.reason ?? NiruxCloud.diagnosis(of: error, server: client.server)
                shares.setbacks[space] = (problem, Date().addingTimeInterval(center.retryDelay))
            }
        }
    }

    private func check(_ approval: LeadConversations.Approval, of lead: WorkspaceState) throws {
        let shares = cloudJournalCenter.leads
        guard !Task.isCancelled, let pending = shares.pending[lead.profileID], pending.generation == approval.generation, !pending.cancelled,
              Self.currentCloudServer() == approval.server, shares.consents[lead.profileID] == approval.consent, lead.cloudJournal == nil,
              (try? leadDestination(lead, snapshot: readsProcesses())) == approval.destination else { throw CancellationError() }
    }

    private func settle(_ approval: LeadConversations.Approval, in space: String) {
        let shares = cloudJournalCenter.leads
        if shares.pending[space]?.generation == approval.generation { shares.pending[space] = nil }
        refreshLeadSharing(in: space)
        followCloudJournalsAway(soon: true)
    }

    private func startLeadThread(
        _ approval: LeadConversations.Approval, of lead: WorkspaceState, on phone: NiruxCloud.Device, client: NiruxCloudClient
    ) async throws -> LeadShareConsent.SharedThread {
        let center = cloudJournalCenter
        let (server, generation, line) = (approval.server, approval.generation, UUID())
        guard let space = cloudSpace(of: lead) else { throw CancellationError() }
        let presence = try center.presence[server] ?? CloudPresence(server: server)
        center.presence[server] = presence
        let start = NiruxCloud.LeadStart(
            secret: try presence.leadSecret(), device: phone.id, space: space,
            id: CloudPresence.leadID(spaceID: lead.profileID, server: server),
            generation: generation, line: line, agent: approval.destination.agent, target: UUID()
        )
        // A lost creation response or a restart can only withdraw this generation.
        let withdrawal = LeadConversations.Withdrawal(server: server, generation: generation, space: lead.profileID)
        try withdrawal.save()
        center.leads.withdrawals[generation] = withdrawal
        let row = try await client.startLead(start)
        try check(approval, of: lead)
        guard let scope = NiruxCloud.LeadScope(row, device: phone.id),
              !workspaces.contains(where: { $0.cloudJournal?.line.taskID == row.id || $0.cloudTask?.id == row.id }) else {
            throw LeadUnavailable(reason: "The server returned a conflicting conversation.")
        }
        center.leads.withdrawals[generation]?.task = row.id
        return .init(
            scope: scope, line: NiruxCloud.Line(key: line).after(.launched(keys: UUID())).after(.started(taskID: row.id)),
            session: approval.destination.session
        )
    }

    private func attach(_ thread: LeadShareConsent.SharedThread, to lead: WorkspaceState, at destination: LeadDestination) {
        let shares = cloudJournalCenter.leads
        let access = thread.scope.access
        guard let withdrawal = shares.withdrawals[access.generation] else { return }
        let share = LeadConversations.Share(destination: destination, thread: thread, withdrawal: withdrawal)
        if destination.agent == .agy {
            let path = agyTranscript(of: destination.session)
            share.agyReader = TranscriptLineReader(path: path, tailBytes: FileManager.default.fileExists(atPath: path) ? 1 : nil)
            _ = share.agyReader?.readAppended()
        } else if let pty = lead.leadTerminal?.pty, let front = pty.foregroundProcess(snapshot: readsProcesses()), !pty.saysItsTurnRuns(front) {
            share.idleAt = share.startedAt
        }
        shares.active[lead.profileID] = share
        let box = cloudJournalCenter.mail[thread.line.key] ?? DirectMailbox(receipt: thread.receipt)
        box.next = .distantPast
        if box.watch?.process != destination.process { box.watch = nil }
        cloudJournalCenter.mail[thread.line.key] = box
        lead.cloudJournal = CloudJournal(
            server: withdrawal.server, title: Self.leadTitle, agent: destination.agent, line: thread.line.after(.launched(keys: UUID())),
            conversation: .init(worker: destination.worker, session: destination.session, target: access.target, process: destination.process),
            leadGeneration: access.generation
        )
    }

    /// Stops delivery at once. The yes and its thread stay for `resumeLeadShare`.
    func pauseLeadShare(in space: String) {
        let center = cloudJournalCenter
        // Keep the generation held until an in-flight creation returns, so its DELETE cannot overtake the POST.
        center.leads.pending[space]?.cancelled = true
        guard let share = center.leads.active.removeValue(forKey: space) else { return }
        share.cancelled.withLock { $0 = true }
        center.leads.withdrawals[share.withdrawal.generation] = share.withdrawal
        if let lead = cloudTask(holding: share.line), let line = lead.cloudJournal?.line {
            center.leads.consents[space]?.thread?.line = line.readBack
            lead.cloudJournal = nil
        }
        center.reads[share.line.uuidString] = nil
        center.retryAt[share.line.uuidString] = nil
        refreshLeadSharing(in: space)
        followCloudJournalsAway(soon: true)
    }

    func pauseLeadShares() {
        let shares = cloudJournalCenter.leads
        for space in Set(shares.pending.keys).union(shares.active.keys) { pauseLeadShare(in: space) }
        shares.capabilities.removeAll()
    }

    /// The server closed the thread: another opens if the pairing still holds.
    func replaceLeadThread(in space: String) {
        let center = cloudJournalCenter
        pauseLeadShare(in: space)
        center.leads.setbacks[space] = ("Nirux Cloud closed the thread.", Date().addingTimeInterval(center.retryDelay))
        withdrawLeadThread(in: space)
    }

    private func withdrawLeadThread(in space: String) {
        let center = cloudJournalCenter
        if let line = center.leads.consents[space]?.thread?.line.key { center.mail[line] = nil }
        center.leads.consents[space]?.thread = nil
        saveState()
        settleLeadWithdrawals(now: Date())
    }

    /// Ends the user's yes: nothing more reaches the Lead, and its thread leaves the server.
    func stopSharingLead(in space: String, problem: String? = nil) {
        let shares = cloudJournalCenter.leads
        pauseLeadShare(in: space)
        shares.setbacks[space] = nil
        guard let ended = shares.consents.removeValue(forKey: space) else { return }
        if let line = ended.thread?.line.key { cloudJournalCenter.mail[line] = nil }
        let isSaved = saveState()
        settleLeadWithdrawals(now: Date())
        refreshLeadSharing(in: space, problem: isSaved ? problem : "Sharing is off, but Nirux couldn’t save it. Check the disk before you quit.")
        followCloudJournalsAway(soon: true)
    }

    func stopSharingLeads() {
        let shares = cloudJournalCenter.leads
        for space in Set(shares.pending.keys).union(shares.consents.keys) { stopSharingLead(in: space) }
        shares.capabilities.removeAll()
    }

    private func refreshLeadSharing(in space: String, problem: String? = nil) {
        if let pane = spaceSettings, pane.spaceID == space { pane.defaults.refreshConversation(problem: problem) }
    }

    /// What a save keeps of the user's yes, each thread as its line stands now.
    var savedLeadShares: [String: LeadShareConsent]? {
        let center = cloudJournalCenter
        guard !center.leads.consents.isEmpty else { return nil }
        return center.leads.consents.mapValues { consent in
            guard var thread = consent.thread else { return consent }
            if let line = cloudJournal(thread.line.key)?.line { thread.line = line.readBack }
            // A delivery under way stands as refused until its paste.
            if let box = center.mail[thread.line.key] { thread.receipt = box.busy && box.receipt?.state == .refused ? nil : box.receipt }
            var saved = consent
            saved.thread = thread
            return saved
        }
    }

    /// Nothing sent to the Lead's former conversation waits any more.
    func leadFollowsItsConversation(_ share: LeadConversations.Share) {
        let (shares, space) = (cloudJournalCenter.leads, share.withdrawal.space)
        share.outdated = []
        guard shares.consents[space]?.thread.map({ $0.session != share.destination.session }) == true else { return }
        shares.consents[space]?.thread?.session = share.destination.session
        saveState()
    }

    /// Why `space`'s Lead isn't shared now, though the user's yes stands; nil while it is.
    func leadSharePause(in space: String) -> String? {
        let shares = cloudJournalCenter.leads
        guard let consent = shares.consents[space], shares.active[space] == nil else { return nil }
        guard let lead = leadWorkspace(inSpace: space) else { return "Start a Lead in this space first." }
        do {
            let agent = try leadDestination(lead, snapshot: readsProcesses()).agent
            if shares.capabilities[consent.server].map({ !$0.offersLeadConversation(for: agent) }) == true {
                return "This server no longer supports \(agent.name) Lead threads. Update Nirux Cloud."
            }
            return cloudProblem(on: consent.server, token: cloudJournalCenter.tokens[consent.server]?.answer)
                ?? shares.setbacks[space]?.problem ?? "Reconnecting…"
        } catch { return error.reason }
    }

    /// Not proof enough to deliver: `leadShare(_:journal:)` is.
    func leadShare(on line: UUID) -> LeadConversations.Share? {
        cloudJournalCenter.leads.active.values.first { $0.line == line }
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
        // An answer on its way to the agent closes its question itself.
        if !cloudJournalCenter.pasting.contains(line.key) { line = line.after(.agent(.waits(at: waits))) }
        line = line.after(.agent(.status(status)))
        task.cloudJournal?.line = line
        // Until its journal is read back, which messages are for this conversation isn't known.
        if line.runner != nil { syncDirect(in: task, agent: .foreground(column, pty, front), snapshot: snapshot, client: client, now: now) }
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
