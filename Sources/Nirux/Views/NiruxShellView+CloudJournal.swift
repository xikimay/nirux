import AppKit
import NiruxCore
import os

// MARK: - Tasks shown in Nirux Cloud (docs/nirux-cloud.md)

/// What the shell keeps between heartbeats for the tasks it shows in Nirux
/// Cloud.
@MainActor
final class CloudJournalCenter {
    struct Sharing: Equatable {
        let tasks: Bool?
        let profiles: Bool
        let leadID: String?
    }
    var settings: [String: FileBackedValue<Sharing>] = [:]
    /// Settings › Nirux Cloud's server, read again each minute: it is in
    /// the state file.
    var server: (url: URL?, readAt: Date)?
    /// Settings › Nirux Cloud, "Show all my spaces": read at launch, set by
    /// Settings.
    var showsAllSpaces = false
    /// Each server's token as the Keychain last answered, asked again each
    /// minute: nil without one.
    var tokens: [URL: (answer: Result<NiruxCloud.ServiceToken?, Error>, readAt: Date)] = [:]
    var tokenReads: [URL: Task<Void, Never>] = [:]
    /// The token Access turned down, per server: nothing goes there with it
    /// until `until`.
    var turnedDown: [URL: (token: NiruxCloud.ServiceToken, until: Date)] = [:]
    /// The protocol each server speaks; tasks a Mac runs need 2.
    var protocols: [URL: Int] = [:]
    var presence: [URL: CloudPresence] = [:]
    let leads = LeadConversations()
    /// Settings › Nirux Cloud, "Let paired iPhones start sessions": the
    /// server it was turned on for.
    var startsServer: URL?
    var starts: [URL: CloudStarts] = [:]
    let copies = CloudCopies()
    var startRepositories = StartRepositories()
    /// Since when each session an iPhone started waits for its agent, and
    /// when its terminal last ran something else.
    var launching: [UUID: (since: Date, busyAt: Date)] = [:]
    /// How long its shell may stay alone, and the whole wait last; tests
    /// make them short.
    var launchDelay: TimeInterval = 30
    var launchLimit: TimeInterval = 900
    var directServers: Set<URL> = []
    /// Those where a phone can stop a turn (`directInterruptV1`): they take why a message was refused too.
    var stopServers: Set<URL> = []
    var screenServers: Set<URL> = []
    /// A poll can keep a message claimed while Antigravity's hook waits.
    var holdingServers: Set<URL> = []
    /// Those that show Antigravity's threads (`agyThreadsV1`).
    var agyServers: Set<URL> = []
    var mail: [UUID: DirectMailbox] = [:]
    var protocolRequests: [URL: UUID] = [:]
    var protocolRefresh: [URL: (next: Date, profileSpaces: Set<String>)] = [:]
    /// The next sync while Nirux is in the background, and the activity
    /// that keeps App Nap from putting off one due soon.
    var awayTick: (id: UUID, at: Date, activity: NSObjectProtocol?)?
    /// Lines whose step is on its way.
    var performing: Set<String> = []
    /// Lines whose answer is on its way: pasted, or handed to Codex.
    var pasting: Set<UUID> = []
    var pictures: [UUID: CloudReplyPictures] = [:]
    /// When a failed request may go again, per line or server.
    var retryAt: [String: Date] = [:]
    /// How long a failed step waits; tests make it short.
    var retryDelay: TimeInterval = 30
    /// When each line's journal is read next, for the turn end its agent
    /// waits at (`since`, when it ended).
    var reads: [String: (since: TimeInterval, next: Date)] = [:]
    /// The column each line follows and its agent, as its last sync found
    /// them in the foreground there.
    var workers: [UUID: (column: UUID, agent: ForegroundProcess)] = [:]
    /// Where each line reads its Claude's steps, from a server that takes
    /// them on.
    var stepReaders: [UUID: CloudStepReader] = [:]
    /// Journals of tasks off the server's page, written until they say the
    /// task stopped there; saved with the state.
    var retiring: [CloudJournal] = []
    /// Workspaces that are no tasks: the folder they were in, and when.
    var notTasks: [String: (cwd: String, at: Date)] = [:]

    func recheck(_ server: URL) {
        tokenReads.removeValue(forKey: server)?.cancel()
        tokens[server] = nil
        turnedDown[server] = nil
        protocolRequests[server] = nil
        protocolRefresh[server] = nil
        protocols[server] = nil
        presence[server]?.supported = false
        directServers.remove(server)
        stopServers.remove(server)
        screenServers.remove(server)
        holdingServers.remove(server)
        agyServers.remove(server)
        leads.capabilities[server] = nil
        starts[server]?.supported = false
        retryAt[server.absoluteString] = nil
    }

    /// What `server` does with a task's thread.
    func noteThreads(_ capabilities: NiruxCloudClient.Capabilities, of server: URL) {
        if capabilities.offersLiveScreen { screenServers.insert(server) } else { screenServers.remove(server) }
        if capabilities.directMessagesV1 == true { directServers.insert(server) } else { directServers.remove(server) }
        if capabilities.directInterruptV1 == true { stopServers.insert(server) } else { stopServers.remove(server) }
        if capabilities.directHoldingV1 == true { holdingServers.insert(server) } else { holdingServers.remove(server) }
        if capabilities.agyThreadsV1 == true { agyServers.insert(server) } else { agyServers.remove(server) }
        copies.note(server, keepsCopiesOf: capabilities.copiedAgents)
    }
}

/// Each Claude Code, Codex or Antigravity task of a space with "Show tasks
/// in Nirux Cloud" on keeps a line to its journal on the server (`NiruxCloud.Line`):
/// where its agent stands, what it says at a turn's end, and the words any
/// screen answers, once it can take them: typed at Claude's prompt, handed
/// to Codex's own queue. Antigravity's is read there only.
extension NiruxShellView {
    static let cloudJournalLogger = Logger(subsystem: "com.xikimay.nirux", category: "cloudJournal")

    func showsTasksInCloud(inSpace spaceID: String) -> Bool? {
        cloudSharing(inSpace: spaceID).tasks
    }

    func cloudSharing(inSpace spaceID: String) -> CloudJournalCenter.Sharing {
        if let setting = cloudJournalCenter.settings[spaceID] { return setting.value }
        guard let store = SpaceDefaultsStore(spaceID: spaceID) else { return .init(tasks: false, profiles: false, leadID: nil) }
        let setting = FileBackedValue<CloudJournalCenter.Sharing>(url: store.fileURL, read: { _ in
            let loaded = store.load()
            let hasUnknownValue = if case .readOnly(.unknownSettings(let names)) = loaded.status {
                names.contains(SpaceDefaults.CodingKeys.cloudJournal.rawValue)
            } else { false }
            return .init(
                tasks: loaded.isRead && !hasUnknownValue ? loaded.defaults.showsTasksInCloud : nil,
                profiles: loaded.isRead && loaded.defaults.cloudAgentProfiles == true,
                leadID: loaded.status == .loaded && loaded.defaults.hasTeam ? loaded.defaults.cloudLeadProfileID : nil
            )
        }, write: { _, _ in })
        cloudJournalCenter.settings[spaceID] = setting
        return setting.value
    }

    /// Whether `workspace` shows in Nirux Cloud: nil while its space's
    /// switch can't be read.
    func showsInCloud(_ workspace: WorkspaceState) -> Bool? {
        // Why: a move alone isn't enough. Send Online shows one before the user said yes, and is recorded with the yes.
        if workspace.isLead || workspace.isClosing || workspace.cloudTask != nil { return false }
        return cloudJournalCenter.showsAllSpaces ? true : showsTasksInCloud(inSpace: workspace.profileID)
    }

    /// Each heartbeat, each task shown says where its agent stands, gives
    /// the answer it can give now, and performs its next step.
    func syncCloudJournals(snapshot: ProcessSnapshot) {
        let now = Date()
        let shares = cloudJournalCenter.leads
        settleLeadWithdrawals(now: now)
        syncCloudStartsLeft(now: now)
        showCloudCopyNotice()
        withdrawStaleCopiesOffer()
        let shown = workspaces.filter { showsInCloud($0) == true }
        // Unknown while the state can't be read: nothing moves.
        guard let server = shown.isEmpty && shares.consents.isEmpty && !needsCloudPresence && !needsCloudStarts ? .some(nil) : cloudJournalServer(now: now) else { return }
        // Another server set, or none: the task starts over there. A switch
        // that can't be read leaves it as it is.
        for (space, consent) in shares.consents {
            guard consent.server == server, hasTeam(inSpace: space), let lead = leadWorkspace(inSpace: space) else {
                stopSharingLead(in: space)
                continue
            }
            guard let share = shares.active[space] else { continue }
            if lead.cloudJournal?.line.isLost == true { replaceLeadThread(in: space); continue }
            guard lead.id == share.destination.workspace, lead.cloudJournal?.line.key == share.line, !lead.isInactive,
                  snapshot.isEmpty || snapshot.contains(share.destination.process) else {
                pauseLeadShare(in: space)
                continue
            }
            if !snapshot.isEmpty, let front = lead.leadTerminal?.pty?.foregroundProcess(snapshot: snapshot),
               front.interactiveAgent != nil, (try? leadDestination(lead, snapshot: snapshot)) != share.destination {
                pauseLeadShare(in: space)
            }
        }
        for workspace in workspaces {
            guard let journal = workspace.cloudJournal else { continue }
            if workspace.isLead, shares.active[workspace.profileID]?.line == journal.line.key { continue }
            if journal.pendingPaste != nil, journal.ownerExited(in: snapshot) {
                workspace.cloudJournal?.pendingPaste = nil
            }
            guard let isShown = showsInCloud(workspace), workspace.cloudTask?.departure == nil else { continue }
            withdrawHanded(in: workspace, journal: journal)
            let copies = cloudJournalCenter.copies, key = journal.line.key
            let isLeftOut = journal.agent == .agy && !copies.departed.contains(key)
                && (cloudJournalCenter.protocols[journal.server] != nil && !cloudJournalCenter.agyServers.contains(journal.server)
                    || hasLeftAgy(workspace, snapshot: snapshot))
            if isLeftOut { copies.ended.insert(key) } else { copies.ended.remove(key) }
            guard !isShown || journal.server != server || isLeftOut && !mustRemoveCopy(of: journal) else { continue }
            retireCloudJournal(of: workspace)
        }
        settleRetiringCloudJournals(now: now)
        let client = server.flatMap { cloudJournalClient(for: $0, now: now) }
        if shown.isEmpty || server.flatMap({ cloudJournalCenter.tokenReads[$0] }) == nil {
            reconcileScreenLinks(shown.isEmpty ? nil : client)
        }
        let speaks = server.flatMap { server in client.map { speaksMacTasks(server, client: $0, now: now) } } ?? false
        journalFinalMessages((!shown.isEmpty || !shares.consents.isEmpty) && (server.map {
            cloudJournalCenter.turnedDown[$0] == nil && cloudJournalCenter.protocols[$0].map { $0 >= 2 } ?? true
        } ?? false))
        // A process table that couldn't be read would read as Claude gone.
        guard speaks, let server, let client else { return }
        syncCloudStarts(server: server, client: client, now: now)
        defer { syncCloudPresence(server: server, client: client, snapshot: snapshot, now: now) }
        guard !snapshot.isEmpty else { return }
        for space in shares.consents.keys {
            resumeLeadShare(in: space, client: client, snapshot: snapshot, now: now)
            if let lead = leadWorkspace(inSpace: space), let journal = lead.cloudJournal,
               let bound = leadClient(client, task: lead, journal: journal) {
                syncLead(lead, journal: journal, client: bound, snapshot: snapshot, now: now)
            }
        }
        let takesSpaces = cloudJournalCenter.protocols[server].map { $0 >= 3 } ?? false
        let takesRoles = (cloudJournalCenter.protocols[server] ?? 0) >= NiruxCloud.Role.firstProtocol
        let takesSteps = takesCloudSteps(server)
        for workspace in shown {
            if let journal = workspace.cloudJournal, hasDeparted(journal, client: client, now: now) {
                followDeparture(of: workspace, snapshot: snapshot)
                continue
            }
            if let journal = workspace.cloudJournal { removeCloudCopy(of: journal, client: client, now: now) }
            guard let agent = cloudAgent(in: workspace, snapshot: snapshot) else { continue }
            if case .stopped = agent, awaitsLaunch(workspace, snapshot: snapshot, now: now) { continue }
            let started: NiruxCloud.Agent
            if let journal = workspace.cloudJournal {
                started = journal.agent
            } else {
                guard case .foreground(_, _, let front) = agent, let named = front.interactiveAgent.flatMap({ NiruxCloud.Agent(rawValue: $0.rawValue) }),
                      named != .agy || cloudJournalCenter.agyServers.contains(server), isCloudTask(workspace, now: now) else { continue }
                started = named
            }
            var line = workspace.cloudJournal?.line ?? NiruxCloud.Line(key: UUID())
            if line.step == .launch { line = line.after(.launched(keys: UUID())) }
            guard !cloudJournalCenter.pasting.contains(line.key) else { continue }
            if (cloudJournalCenter.protocols[server] ?? 0) >= NiruxCloud.Picture.firstProtocol {
                line = line.after(.agent(.speaks(Self.cloudProtocol)))
            }
            var owner = workspace.cloudJournal?.questionOwner
            var pending = workspace.cloudJournal?.pendingPaste
            var waitsSince: TimeInterval?
            switch agent {
            case .foreground(let column, let pty, let foreground):
                if takesSteps { line = cloudSteps(after: line, of: column, pty: pty, foreground: foreground, snapshot: snapshot, in: workspace) }
                let turnEnd = cloudTurnEnd(of: column, pty: pty, foreground: foreground, snapshot: snapshot)
                let stops = turnEnd.map { [NiruxCloud.Runner.Stop(name: Self.cloudTurnStop($0.at))] } ?? []
                let heldStop = pending == nil ? nil : line.runner?.waits.first { !$0.hasPrefix(CloudJournal.missionAlertPrefix) }
                let journalStops = (heldStop.map { [NiruxCloud.Runner.Stop(name: $0)] } ?? stops) + (workspace.cloudJournal?.missionAlerts ?? [])
                for event in cloudAgentEvents(of: column, pty: pty, foreground: foreground, at: journalStops) {
                    line = line.after(.agent(event))
                }
                if let turnEnd, heldStop == nil || heldStop == stops.first?.name, let shellPID = pty.shellPID {
                    waitsSince = turnEnd.at
                    owner = CloudJournal.QuestionOwner(shellPID: shellPID, process: turnEnd.by, turnEndedAt: turnEnd.at)
                } else if started == .agy {
                    owner = pty.shellPID.map { CloudJournal.QuestionOwner(shellPID: $0, process: foreground.instance) }
                } else { owner?.turnEndedAt = nil }
            case .stopped:
                pending = nil
                owner = nil
                line = line.after(.agent(.waits(at: []))).after(.agent(.status(.stopped)))
            case .returned, .away:
                if line.runner?.waits.isEmpty == false { waitsSince = owner?.turnEndedAt }
            }
            if takesRoles { line = line.after(.agent(.role(Self.cloudRole(of: workspace)))) }
            if takesSpaces, let space = cloudSpace(of: workspace) { line = line.after(.agent(.space(space))) }
            if let end = waitsSince, let answer = line.runner?.toGive.first(where: { $0.stop == Self.cloudTurnStop(end) }) {
                if case .text(let text, let images) = answer.reply, !images.isEmpty, !NiruxCloud.Picture.captionFits(text) {
                    cloudJournalCenter.pictures[line.key] = .tooLong(stop: answer.stop)
                    line = line.after(.agent(.skips(seq: answer.seq)))
                } else if CloudReplyPictures.words(answer.reply) == nil {
                    line = line.after(.agent(.skips(seq: answer.seq)))
                } else if started != .codex || pending == nil,
                          case .text(_, let images) = answer.reply, !images.isEmpty,
                          let taskID = line.taskID {
                    fetchPictures(images, for: answer.seq, on: line.key, task: taskID, client: client, now: now)
                }
            } else if case .tooLong(let stop) = cloudJournalCenter.pictures[line.key] {
                if line.runner?.waits.contains(stop) != true { cloudJournalCenter.pictures[line.key] = nil }
            } else {
                cloudJournalCenter.pictures[line.key] = nil
            }
            cloudJournalCenter.workers[line.key] = if case .foreground(let column, _, let front) = agent { (column.id, front) } else { nil }
            workspace.cloudJournal = CloudJournal(
                server: server, title: workspace.title, agent: started, line: line, questionOwner: owner, pendingPaste: pending, cwd: workspace.cwd,
                conversation: workspace.cloudJournal?.conversation, copy: workspace.cloudJournal?.copy ?? .init()
            )
            if case .foreground(let column, let pty, let foreground) = agent {
                switch foreground.interactiveAgent {
                case .codex?: queueCloudAnswer(in: workspace, column: column, heartbeat: snapshot)
                case .claude?: giveCloudAnswer(in: workspace, pty: pty, foreground: foreground, heartbeat: snapshot)
                default: break
                }
            }
            if cloudJournalCenter.directServers.contains(server) {
                syncDirect(in: workspace, agent: agent, snapshot: snapshot, client: client, now: now)
            }
            let worker: CloudCopyWorker? = if case .foreground(let column, let pty, let foreground) = agent { (column, pty, foreground) } else { nil }
            let copied = worker.flatMap { turnEndToCopy(of: workspace, from: $0, snapshot: snapshot) }
            performCloudStep(of: line.key, client: client, waitsSince: waitsSince ?? copied, now: now)
            if let worker, let copied { leaveCloudCopy(of: workspace, from: worker, waitingSince: copied, client: client, now: now) }
        }
    }

    func cloudAnswerWait(_ task: WorkspaceState, snapshot: ProcessSnapshot) -> SidebarCloudLine? {
        guard !task.isLead, let journal = task.cloudJournal, !journal.ownerExited(in: snapshot) else { return nil }
        if journal.pendingPaste != nil, journal.line.runner == nil {
            let headline = journal.agent == .codex ? "Answer from Nirux Cloud may be in Codex’s queue" : "Answer from Nirux Cloud may be partly pasted"
            return SidebarCloudLine(mark: .needsYou, place: CloudSettingsPane.name(journal.server),
                                    headline: headline, detail: "waiting for Nirux Cloud", tone: .needsYou)
        }
        guard let owner = journal.questionOwner, let answers = journal.line.runner?.toGive else { return nil }
        if case .tooLong(let stop) = cloudJournalCenter.pictures[journal.line.key],
           journal.line.runner?.waits.contains(stop) == true, !answers.contains(where: { $0.stop == stop }) {
            return SidebarCloudLine(mark: .needsYou, place: CloudSettingsPane.name(journal.server), headline: "Image reply too long",
                                    detail: "Not delivered. Answer on this Mac.", tone: .needsYou)
        }
        guard !answers.isEmpty else { return nil }
        func waiting(_ reason: String) -> SidebarCloudLine {
            SidebarCloudLine(mark: .needsYou, place: CloudSettingsPane.name(journal.server),
                             headline: "Answer from Nirux Cloud waits", detail: reason, tone: .needsYou)
        }
        let name = CodingAgent(rawValue: journal.agent.rawValue)?.name ?? journal.agent.rawValue
        guard !snapshot.isEmpty else { return waiting("Waiting to identify the terminal reader") }
        guard let agent = cloudAgent(in: task, snapshot: snapshot), let pty = agent.column?.pty else {
            return waiting("Waiting to confirm \(name)’s turn")
        }
        if case .failed(let seq, _) = cloudJournalCenter.pictures[journal.line.key], answers.contains(where: { $0.seq == seq }) {
            return waiting("Couldn’t load the images. Retrying…")
        }
        if journal.agent == .codex {
            switch agent {
            case .foreground:
                guard cloudJournalCenter.pasting.contains(journal.line.key) else { return nil }
                return SidebarCloudLine(mark: .needsYou, place: CloudSettingsPane.name(journal.server), headline: "Handing the answer from Nirux Cloud to Codex")
            case .away: return waiting("Bring the original \(name) to the foreground")
            case .returned, .stopped: return nil
            }
        }
        if journal.pendingPaste != nil, pty.dialogWaitsForKeys { return waiting("Finish the terminal dialog") }
        guard let endedAt = owner.turnEndedAt else {
            return waiting("Waiting to confirm \(name)’s turn")
        }
        guard let answer = answers.first(where: { $0.stop == Self.cloudTurnStop(endedAt) }) else { return nil }
        guard cloudWords(for: answer, on: journal.line.key) != nil else { return nil }
        let again = journal.pendingPaste == answer.seq
        if cloudJournalCenter.pasting.contains(journal.line.key) {
            return SidebarCloudLine(mark: .needsYou, place: CloudSettingsPane.name(journal.server), headline: "Pasting answer from Nirux Cloud")
        }
        switch agent {
        case .foreground, .returned:
            if sideEffects.sharesTerminalInput(snapshot, owner.process) { return waiting("Waiting for exclusive terminal input") }
            if pty.dialogWaitsForKeys { return waiting("Finish the terminal dialog") }
            if pty.isPasting { return waiting("Another paste is in progress") }
        case .away:
            if pty.foregroundProcess(snapshot: snapshot)?.interactiveAgent != nil { return waiting("Bring the original \(name) to the foreground") }
        case .stopped: return nil
        }
        if case .foreground = agent, (!again && !pty.cloudAnswerNeedsClick(at: agent.front)) || !pty.isCurrentTurnEnd(endedAt) { return nil }
        let headline = again ? "Answer from Nirux Cloud may be partly pasted"
            : pty.showsClaudeOffer(of: agent.front) ? "Claude’s offer holds an answer from Nirux Cloud" : "Answer from Nirux Cloud waits"
        return SidebarCloudLine(mark: .needsYou, place: CloudSettingsPane.name(journal.server), headline: headline,
                                detail: again ? "Paste again" : "Paste it", tone: .needsYou,
                                answer: CloudAnswerLink(journal: journal.line.key, sequence: answer.seq, again: again))
    }

    /// What a task's agent said at the end of a turn of `conversation`.
    func cloudJournalSaid(_ words: TurnEndText.FinalWords, of conversation: String?, by column: ColumnState, in workspace: WorkspaceState) {
        if workspace.isLead || workspace.cloudJournal?.leadGeneration != nil { return leadSaid(words, session: conversation, column: column, lead: workspace) }
        guard let journal = workspace.cloudJournal, showsInCloud(workspace) == true else { return }
        let snapshot = readsProcesses()
        guard case .foreground(let worker, let pty, let front)? = cloudAgent(in: workspace, snapshot: snapshot), worker === column else { return }
        let ownsTurn = switch front.interactiveAgent {
        case .claude?: pty.agentTurnEmitter != nil
        case .codex?: conversation != nil && conversation == worker.provenCodexSessionID(of: front)
        default: false
        }
        guard ownsTurn else { return }
        let line = journal.line
        let done = takesCloudSteps(journal.server) ? cloudSteps(after: line, of: worker, pty: pty, foreground: front, snapshot: snapshot, in: workspace) : line
        workspace.cloudJournal?.line = done.after(.agent(.said(CloudReplyPictures.shared(words.text))))
    }

    private func takesCloudSteps(_ server: URL) -> Bool {
        cloudJournalCenter.protocols[server].map { $0 >= 4 } ?? false
    }

    /// `line` after what its agent did since the last read: from where
    /// its transcript ended when first read, or from the start of one that
    /// wasn't written yet (a new conversation).
    private func cloudSteps(
        after line: NiruxCloud.Line, of column: ColumnState, pty: PtySession, foreground: ForegroundProcess, snapshot: ProcessSnapshot,
        in workspace: WorkspaceState
    ) -> NiruxCloud.Line {
        let center = cloudJournalCenter
        let held = center.stepReaders[line.key]
        let found: CloudStepReader?
        switch foreground.interactiveAgent {
        case .claude?:
            // One byte back: the first read skips only the newline that ends the last line.
            found = pty.transcriptPath.map { path in
                held.flatMap { $0.path == path ? $0 : nil } ?? CloudStepReader(
                    path: path, parser: CloudStepParser(cwd: workspace.cwd, home: NSHomeDirectory()),
                    tailBytes: FileManager.default.fileExists(atPath: path) ? 1 : nil
                )
            }
        case .codex?:
            found = codexStepReader(of: column, codex: foreground, held: held, snapshot: snapshot, in: workspace)
        case .agy?:
            found = agyStepReader(of: column, agy: foreground, held: held, in: workspace)
        default:
            found = nil
        }
        guard var reader = found else { return line }
        let readThrough = reader.readAppended(budget: Self.cloudStepBudget)
        // Antigravity hands Nirux no final message: its transcript has it before `done` comes.
        let ended = foreground.interactiveAgent == .agy && readThrough && pty.agyTurn?.process == foreground.instance ? pty.agyTurn?.ended : nil
        let said = ended.flatMap { reader.parser.endTurn(answered: $0 == .done) }
            .flatMap { TurnEndText.excerpt(TranscriptLastMessage.withholdingSecrets($0).text) }
        let steps = reader.parser.takeSteps(readThrough: readThrough)
        center.stepReaders[line.key] = reader
        let done = line.after(.agent(.did(steps)))
        return said.map { done.after(.agent(.said(CloudReplyPictures.shared($0)))) } ?? done
    }

    /// Antigravity said its turn is over: its answer is taken before another
    /// turn can follow it in the transcript.
    func journalAgyTurnEnd(in workspace: WorkspaceState) {
        guard let journal = workspace.cloudJournal, journal.agent == .agy else { return }
        if workspace.isLead || journal.leadGeneration != nil {
            guard let share = leadShare(workspace, journal: journal), let pty = workspace.leadTerminal?.pty else { return }
            workspace.cloudJournal?.line = agyLeadLine(journal, share: share, pty: pty)
            return
        }
        guard showsInCloud(workspace) == true, takesCloudSteps(journal.server) else { return }
        let snapshot = readsProcesses()
        guard case .foreground(let column, let pty, let agy)? = cloudAgent(in: workspace, snapshot: snapshot) else { return }
        workspace.cloudJournal?.line = cloudSteps(after: journal.line, of: column, pty: pty, foreground: agy, snapshot: snapshot, in: workspace)
    }

    /// Whether Claude or Codex runs where Antigravity did, and it is gone,
    /// not suspended: the task's thread starts over.
    private func hasLeftAgy(_ task: WorkspaceState, snapshot: ProcessSnapshot) -> Bool {
        guard let front = taskWorker(task, snapshot: snapshot)?.pty?.foregroundProcess(snapshot: snapshot)?.interactiveAgent,
              [.claude, .codex].contains(front) else { return false }
        return task.cloudJournal?.questionOwner.map { !snapshot.contains($0.process) } ?? true
    }

    /// The reader of the transcript of the conversation `agy` runs, for its
    /// latest turn. A conversation taken up with `--continue` is known only
    /// once that turn is over.
    private func agyStepReader(
        of column: ColumnState, agy: ForegroundProcess, held: CloudStepReader?, in workspace: WorkspaceState
    ) -> CloudStepReader? {
        guard let id = conversation(of: column, foreground: agy), UUID(uuidString: id) != nil else { return nil }
        let path = agyTranscript(of: id)
        let parser = CloudStepParser(agent: .agy, cwd: workspace.cwd, home: sideEffects.homeDirectory(), turnsSince: agy.instance.startedAt)
        // Another `agy` in its place: turns may have run elsewhere meanwhile.
        if let held, held.path == path, held.parser.turnsSince == parser.turnsSince { return held }
        return CloudStepReader(path: path, parser: parser, tailBytes: nil)
    }

    func agyTranscript(of conversation: String) -> String {
        sideEffects.homeDirectory() + "/.gemini/antigravity-cli/brain/\(conversation)/.system_generated/logs/transcript_full.jsonl"
    }

    /// The reader of the rollout of `codex`'s thread, a file it holds open
    /// (an npm install: the native `codex` it runs): the proven thread's, or
    /// before Codex proves one (at its first turn's end) the oldest it
    /// holds. A file it started is read from the start of its latest turn;
    /// one it took up (a resumed thread), from where it ended.
    private func codexStepReader(
        of column: ColumnState, codex: ForegroundProcess, held: CloudStepReader?, snapshot: ProcessSnapshot, in workspace: WorkspaceState
    ) -> CloudStepReader? {
        let thread = column.provenCodexSessionID(of: codex)
        func isRollout(_ path: String) -> Bool { thread.map { path.hasSuffix("-" + $0 + ".jsonl") } ?? true }
        let rollouts = Self.rollouts(heldBy: codex.instance, in: snapshot).filter(isRollout)
        guard let path = rollouts.min(by: { ($0 as NSString).lastPathComponent < ($1 as NSString).lastPathComponent }) else { return nil }
        if let held, held.path == path { return held }
        let created = (try? FileManager.default.attributesOfItem(atPath: path))?[.creationDate] as? Date
        let started = created.map { $0.timeIntervalSince1970 >= codex.instance.startedAt } ?? false
        return CloudStepReader(
            path: path, parser: CloudStepParser(agent: .codex, cwd: workspace.cwd, home: NSHomeDirectory()), tailBytes: started ? nil : 1
        )
    }

    /// The rollouts `codex` holds open, or under an npm install the native
    /// `codex` it runs; not those its commands open.
    nonisolated static func rollouts(heldBy codex: ProcessInstance, in snapshot: ProcessSnapshot) -> [String] {
        snapshot.tree(of: codex.pid)
            .filter { $0.process == codex || $0.name.lowercased().hasPrefix(CodingAgent.codex.rawValue) }
            .flatMap { OpenFiles.paths(of: $0.process.pid) ?? [] }
            .filter { ($0 as NSString).lastPathComponent.hasPrefix("rollout-") && $0.hasSuffix(".jsonl") }
    }

    /// Transcript bytes one read takes, at most: a long catch-up goes on at
    /// the next heartbeat.
    static let cloudStepBudget = 4 * 1024 * 1024

    /// A task off the server's page (closed, sent online, its space's
    /// switch off) or whose journal is on a server no longer set: its
    /// journal retires there.
    func retireCloudJournal(of workspace: WorkspaceState) {
        guard var journal = workspace.cloudJournal else { return }
        if workspace.isLead || journal.leadGeneration != nil {
            if let space = cloudJournalCenter.leads.active.first(where: { $0.value.line == journal.line.key })?.key {
                pauseLeadShare(in: space)
            }
            workspace.cloudJournal = nil
            return
        }
        workspace.cloudJournal = nil
        leaveCloudLine(journal.line.key)
        journal.retiredAt = Date()
        cloudJournalCenter.retiring.append(journal)
    }

    /// What this run kept for the line `key`, which no agent here speaks on any more.
    func leaveCloudLine(_ key: UUID) {
        if let box = cloudJournalCenter.mail[key] { takeBack(in: box) }
        cloudJournalCenter.stepReaders[key] = nil
        cloudJournalCenter.workers[key] = nil
        cloudJournalCenter.pictures[key] = nil
        cloudJournalCenter.copies.forget(key)
    }

    func settleLeadWithdrawals(now: Date) {
        let center = cloudJournalCenter
        let shares = center.leads
        for item in shares.ended where !shares.removing.contains(item.generation) {
            let key = item.generation
            guard shares.retry[key] ?? .distantPast <= now, let client = cloudJournalClient(for: item.server, now: now),
                  let presence = try? center.presence[item.server] ?? CloudPresence(server: item.server),
                  let secret = try? presence.leadSecret() else { continue }
            shares.removing.insert(key)
            Task {
                defer { shares.removing.remove(key) }
                do {
                    try await client.revokeLead(key, secret: secret)
                    try FileManager.default.removeItem(at: item.file)
                    shares.withdrawals[key] = nil
                    shares.retry[key] = nil
                    if let pane = spaceSettings, pane.spaceID == item.space { pane.defaults.refreshConversation() }
                } catch {
                    shares.retry[key] = Date().addingTimeInterval(center.retryDelay)
                }
            }
        }
    }

    /// Each journal retiring closes its open question unanswered and says
    /// its task stopped, once read back. It goes once nothing is left to
    /// write, or a week after it retired, and the server removed its
    /// session's copy; at once when Settings › Nirux Cloud holds no token.
    private func settleRetiringCloudJournals(now: Date) {
        let center = cloudJournalCenter
        var steps: [(key: UUID, client: NiruxCloudClient)] = []
        center.retiring = center.retiring.compactMap { journal in
            guard !center.pasting.contains(journal.line.key) else { return journal }
            var journal = journal
            journal.pendingPaste = nil
            for event in [NiruxCloud.Runner.Event.waits(at: []), .status(.stopped)] { journal.line = journal.line.after(.agent(event)) }
            let id = journal.line.key.uuidString
            let hasLeft = switch journal.line.step {
            // A start may have reached the server, its answer lost.
            case .write?, .resume?, .start?: true
            case .read?, .launch?, nil: center.performing.contains(id)
            }
            let client = cloudJournalClient(for: journal.server, now: now)
            let hasNoToken = if case .success(nil)? = center.tokens[journal.server]?.answer { true } else { false }
            let hasExpired = journal.retiredAt.map { now.timeIntervalSince($0) >= 7 * 86_400 } ?? false
            let revoking = journal.conversation != nil && journal.line.taskID != nil && !journal.line.isLost
            if revoking, let client, !hasExpired { revokeDirect(journal, client: client, now: now) }
            let hasCopy = mustRemoveCopy(of: journal) && !hasNoToken
            if hasCopy, let client { removeCloudCopy(of: journal, client: client, now: now) }
            guard hasLeft || revoking, !hasNoToken, !hasExpired else {
                center.mail[journal.line.key] = nil
                center.reads[id] = nil
                center.retryAt[id] = nil
                guard !hasCopy else { return journal }
                if hasLeft, hasExpired { Self.cloudJournalLogger.notice("a task's journal unwritten for a week: dropped") }
                return nil
            }
            if let client { steps.append((journal.line.key, client)) }
            return journal
        }
        for step in steps { performCloudStep(of: step.key, client: step.client, waitsSince: nil, now: now) }
    }

    /// The journal whose line is `key`: a task's, or one retiring.
    func cloudJournal(_ key: UUID) -> CloudJournal? {
        workspaces.lazy.compactMap(\.cloudJournal).first { $0.line.key == key }
            ?? cloudJournalCenter.retiring.first { $0.line.key == key }
    }

    func cloudTask(holding key: UUID) -> WorkspaceState? {
        workspaces.first { $0.cloudJournal?.line.key == key }
    }

    func updateCloudJournal(_ journal: CloudJournal) {
        let key = journal.line.key
        if let task = cloudTask(holding: key) { task.cloudJournal = journal }
        else if let index = cloudJournalCenter.retiring.firstIndex(where: { $0.line.key == key }) { cloudJournalCenter.retiring[index] = journal }
    }

    /// `task`'s space as the server's page groups it, in the sidebar's order.
    func cloudSpace(of task: WorkspaceState) -> NiruxCloud.Space? {
        profiles.firstIndex { $0.id == task.profileID }.map {
            NiruxCloud.Space(id: profiles[$0].id, name: NiruxCloud.fitted(profiles[$0].name), order: $0)
        }
    }

    static func cloudRole(of task: WorkspaceState) -> NiruxCloud.Role? {
        if task.isLead { return .init(.lead) }
        return task.isResident ? .init(.agent, character: task.character) : nil
    }

    /// The stop of the turn end at `endedAt`.
    static func cloudTurnStop(_ endedAt: TimeInterval) -> String {
        "turn-\(Int((endedAt * 1000).rounded()))"
    }

    /// Hook receivers keep Claude's final messages while a space shows its
    /// tasks on a server set, unless it speaks protocol 1 or turned the
    /// token down (`TurnEndMarker`).
    private func journalFinalMessages(_ journals: Bool) {
        let hooks = AgentHookCenter.shared
        guard hooks.journalsFinalMessages != journals else { return }
        hooks.journalsFinalMessages = journals
        NiruxApp.publishAccountMarker(readsFinalMessages: hooks.readsFinalMessages)
    }

    /// While Nirux is in the background, without its heartbeat, the journals
    /// sync once `soon` (going there, a hook, a read back, a chain of writes
    /// ended, an answer typed or handed to Codex, the token or the protocol
    /// read) while
    /// a task shows there, or when one is due (`awayDue`); the away watch
    /// (`syncCloudJournalsAway`) looks at the rest. App Nap waits for a
    /// sync due within the watch's interval; the process table is read off
    /// the main thread.
    func followCloudJournalsAway(soon: Bool = false) {
        let center = cloudJournalCenter
        let now = Date()
        let dues = workspaces.compactMap { task in
            task.cloudJournal.flatMap { journal in
                let worker = center.workers[journal.line.key]
                let pty = worker.flatMap { worker in task.columns.first { $0.id == worker.column } }?.pty
                let works = switch worker?.agent.interactiveAgent {
                case .codex?: pty?.programStatus(of: worker?.agent)?.state == .working
                default: pty?.cachedAgentState == .working
                }
                return awayDue(journal, works: works, now: now)
            }
        } + center.retiring.compactMap { awayDue($0, works: false, now: now) } + [cloudStartsDue(now: now)].compactMap { $0 }
        let shows = !center.leads.withdrawals.isEmpty || !center.leads.consents.isEmpty || !center.retiring.isEmpty || workspaces.contains { showsInCloud($0) == true } || needsCloudPresence
            || needsCloudStarts
        guard stuckWatchTimer != nil,
              let due = (dues + (soon && shows ? [now.addingTimeInterval(Self.heartbeatInterval)] : [])).min(),
              center.awayTick.map({ due < $0.at || $0.at <= now }) ?? true
        else { return }
        stopCloudJournalsAway()
        let tick = UUID()
        let wait = due.timeIntervalSince(now)
        let activity = wait < Self.stuckWatchInterval
            ? ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Tasks shown in Nirux Cloud") : nil
        center.awayTick = (tick, due, activity)
        let timer = Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, center.awayTick?.id == tick else { return }
                // On its way: a sync planned meanwhile replaces it, and it still syncs.
                center.awayTick?.at = .distantFuture
                let read = self.readsProcesses
                Self.processSnapshotQueue.async { [weak self] in
                    let snapshot = read()
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, self.stuckWatchTimer != nil else { return }
                            if center.awayTick?.id == tick { self.stopCloudJournalsAway() }
                            self.syncCloudJournals(snapshot: self.newest(snapshot))
                            self.followCloudJournalsAway()
                        }
                    }
                }
            }
        }
        timer.tolerance = max(Self.heartbeatTolerance, wait / 10)
    }

    func stopCloudJournalsAway() {
        let center = cloudJournalCenter
        if let activity = center.awayTick?.activity { ProcessInfo.processInfo.endActivity(activity) }
        center.awayTick = nil
    }

    /// The away watch's pass.
    func syncCloudJournalsAway(snapshot: ProcessSnapshot) {
        guard stuckWatchTimer != nil else { return }
        syncCloudJournals(snapshot: snapshot)
        followCloudJournalsAway()
    }

    /// When `journal` moves next, in the background: at the heartbeat's
    /// pace while the agent it follows `works`, at its next read while the
    /// agent waits at a stop, at its retry after a step or a copy failed, never before a retry, a
    /// turned-down token or the server's protocol allows; nil when only the
    /// away watch needs to look: no read went, no token, or a server that
    /// keeps no Mac tasks.
    private func awayDue(_ journal: CloudJournal, works: Bool, now: Date) -> Date? {
        let center = cloudJournalCenter
        let id = journal.line.key.uuidString
        let soon = now.addingTimeInterval(Self.heartbeatInterval)
        if let answer = center.tokens[journal.server]?.answer, (try? answer.get()) == nil { return nil }
        let version = center.protocols[journal.server]
        guard version.map({ $0 >= 2 }) ?? true else { return nil }
        let retry = center.retryAt[id].flatMap { $0 > now ? $0 : nil }
        let pictureRetry: Date? = if case .failed(_, let at) = center.pictures[journal.line.key] { max(soon, at) } else { nil }
        let read = center.reads[id].flatMap { $0.next > now ? max(soon, $0.next) : nil } ?? retry
        let due: Date? = switch journal.line.step {
        case nil, .launch?: nil
        case _ where works: soon
        case .read? where journal.line.runner?.waits.isEmpty == false || journal.line.settled == nil && center.copies.leaves(journal.agent, on: journal.server):
            [read, pictureRetry].compactMap { $0 }.min()
        case .read?: nil
        case .start?, .write?, .resume?: retry
        }
        let checksMail = journal.leadGeneration != nil || center.directServers.contains(journal.server) || journal.retiredAt != nil
        let direct = checksMail ? center.mail[journal.line.key].map { max(soon, $0.next) } : nil
        let copy = center.copies.waits[journal.line.key].flatMap { $0.until > now ? max(soon, $0.until) : nil }
        let removal = copyRemovalDue(of: journal, now: now).map { max(soon, $0) }
        let asked = version == nil ? center.retryAt[journal.server.absoluteString] : nil
        let holds = [center.retryAt[id], asked, center.turnedDown[journal.server]?.until]
        return [due, direct, copy, removal].compactMap { $0 }.min().map { ([$0] + holds).compactMap { $0 }.max() ?? $0 }
    }

    /// What the last run left: the journals still retiring, and whether
    /// every space shows.
    func restoreCloudJournals(from persisted: PersistedState?) {
        cloudJournalCenter.leads.restore(persisted?.settings?.leadShares ?? [:])
        cloudJournalCenter.retiring = persisted?.retiringCloudJournals?.elements.map(\.relaunched) ?? []
        cloudJournalCenter.showsAllSpaces = persisted?.settings?.showsAllSpacesInCloud ?? false
        if let server = persisted?.settings?.cloudServer.flatMap(NiruxCloud.serverURL) {
            cloudJournalCenter.presence[server] = try? CloudPresence(server: server)
            loadCloudStarts(server)
        }
        cloudJournalCenter.startsServer = persisted?.settings?.phonesStartOn.flatMap(NiruxCloud.serverURL)
        cloudJournalCenter.copies.server = persisted?.settings?.copiesLeftOn.flatMap(NiruxCloud.serverURL)
        cloudJournalCenter.copies.answers = persisted?.settings?.copiesAnswers ?? [:]
    }

    /// A state that can't be read keeps the server last read: nil without
    /// one.
    private func cloudJournalServer(now: Date) -> URL?? {
        let center = cloudJournalCenter
        if let held = center.server, now.timeIntervalSince(held.readAt) < 60 { return held.url }
        guard let state = Persistence.load() else { return center.server.map(\.url) }
        let url = state.settings?.cloudServer.flatMap(NiruxCloud.serverURL)
        if let previous = center.server, previous.url != url, let settings = spaceSettings, settings.selectedTab == .defaults {
            settings.defaults.refreshCloudSwitch()
        }
        center.server = (url, now)
        return url
    }

    /// None while Access turns the token down: ten minutes, or until
    /// Settings holds another.
    private func cloudJournalClient(for server: URL, now: Date) -> NiruxCloudClient? {
        let center = cloudJournalCenter
        if center.tokens[server].map({ now.timeIntervalSince($0.readAt) >= 60 }) ?? true {
            guard center.tokenReads[server] == nil else { return nil }
            center.tokens[server] = nil
            center.tokenReads[server] = Task { [weak self, read = sideEffects.cloudToken] in
                let result = await Task.detached { Result { try read(server) } }.value
                guard !Task.isCancelled else { return }
                center.tokens[server] = (result, Date())
                center.tokenReads[server] = nil
                self?.followCloudJournalsAway(soon: true)
            }
            return nil
        }
        guard let token = try? center.tokens[server]?.answer.get() else { return nil }
        if let down = center.turnedDown[server] {
            guard down.token != token || down.until <= now else { return nil }
            center.turnedDown[server] = nil
        }
        return NiruxCloudClient(server: server, token: token, transport: sideEffects.cloudTransport)
    }

    /// Whether `error` says Access turned `token` down, kept as the one
    /// it turned down.
    func noteTurnedDown(_ error: Error, sentWith token: NiruxCloud.ServiceToken, to server: URL) -> Bool {
        switch error as? NiruxCloudClient.Failure {
        case .refused?, .signInAsked?:
            cloudJournalCenter.turnedDown[server] = (token, Date().addingTimeInterval(600))
            return true
        default:
            return false
        }
    }

    /// Why the tasks of a space that shows them can't reach the server, as
    /// last found.
    func cloudJournalProblem() async -> String? {
        guard let server = Self.currentCloudServer() else { return "No server is set in Settings › Nirux Cloud." }
        let saved = await Task.detached { [read = sideEffects.cloudToken] in Result { try read(server) } }.value
        guard Self.currentCloudServer() == server else { return nil }
        return cloudProblem(on: server, token: saved)
    }

    /// `token`: as the Keychain gave it, nil when it wasn't read.
    func cloudProblem(on server: URL, token: Result<NiruxCloud.ServiceToken?, Error>?) -> String? {
        let center = cloudJournalCenter
        switch token {
        case .failure(let error)?:
            return "The Keychain didn’t give Nirux the server’s token: \(error.localizedDescription)"
        case .success(let token)?:
            guard let token else { return "Settings › Nirux Cloud holds no token for this server." }
            if let down = center.turnedDown[server], down.token == token, down.until > Date() {
                return "Nirux Cloud turned the token down: save a new one in Settings › Nirux Cloud."
            }
        case nil: break
        }
        if let version = center.protocols[server], version < 2 { return "This server can’t show tasks a Mac runs: update nirux-cloud." }
        return nil
    }

    /// `isTask`, which reads files: a workspace that is none is asked
    /// again once it moved, or a minute later.
    private func isCloudTask(_ workspace: WorkspaceState, now: Date) -> Bool {
        if let notTask = cloudJournalCenter.notTasks[workspace.id], notTask.cwd == workspace.cwd,
           now.timeIntervalSince(notTask.at) < 60 {
            return false
        }
        let isTask = Self.isTask(workspace)
        cloudJournalCenter.notTasks[workspace.id] = isTask ? nil : (workspace.cwd, now)
        return isTask
    }

    /// Optional features can change without a protocol bump. Keep using the
    /// last answer during refresh, checking sooner for newly shared profiles.
    func speaksMacTasks(_ server: URL, client: NiruxCloudClient, now: Date) -> Bool {
        let center = cloudJournalCenter
        let id = server.absoluteString
        let speaks = center.protocols[server].map { $0 >= 2 } ?? false
        guard center.protocolRequests[server] == nil, center.retryAt[id].map({ $0 <= now }) ?? true else { return speaks }
        let fresh = center.protocols[server] != nil && center.retryAt[id] == nil
            && center.protocolRefresh[server].map { now < $0.next } == true
        if fresh, center.presence[server]?.supported == true { return speaks }
        let residents = workspaces.lazy.filter {
            $0.isResident && !$0.isLead && !$0.isClosing && ($0.cloudTask?.server ?? center.server?.url) == server
        }
        let profileSpaces = Set(residents.map(\.profileID)).filter { space in
            let sharing = cloudSharing(inSpace: space)
            return sharing.profiles && (center.showsAllSpaces || sharing.tasks == true)
        }
        if fresh, let last = center.protocolRefresh[server], profileSpaces.isSubset(of: last.profileSpaces) {
            if profileSpaces != last.profileSpaces { center.protocolRefresh[server]?.profileSpaces = profileSpaces }
            return speaks
        }
        let request = UUID()
        center.protocolRequests[server] = request
        Task {
            let reply: Result<NiruxCloudClient.Capabilities, Error>
            do { reply = .success(try await client.capabilities()) } catch { reply = .failure(error) }
            guard center.protocolRequests[server] == request else { return }
            center.protocolRequests[server] = nil
            switch reply {
            case .success(let capabilities):
                let version = capabilities.version
                if center.presence[server] == nil { center.presence[server] = try? CloudPresence(server: server) }
                center.presence[server]?.supported = capabilities.agentPresence == 1
                if center.starts[server] == nil { loadCloudStarts(server) }
                center.starts[server]?.supported = capabilities.macStartsV1 == true
                center.starts[server]?.takesRepositories = capabilities.machinesV1 == true
                center.noteThreads(capabilities, of: server)
                noteLeadSupport(capabilities, on: server)
                center.protocols[server] = version
                if version < 2 { Self.cloudJournalLogger.notice("server speaks protocol \(version, privacy: .public): no task shown") }
                center.retryAt[id] = nil
                center.protocolRefresh[server] = (now.addingTimeInterval(600), profileSpaces)
            case .failure(let error):
                center.leads.capabilities[server] = nil
                if !noteTurnedDown(error, sentWith: client.token, to: server) { center.retryAt[id] = now.addingTimeInterval(60) }
            }
            followCloudJournalsAway(soon: true)
        }
        return speaks
    }

    static let cloudProtocol = 7

    enum CloudAgent {
        case foreground(ColumnState, PtySession, ForegroundProcess)
        case returned(ColumnState, PtySession, ForegroundProcess)
        case away(ColumnState?)
        case stopped

        var column: ColumnState? {
            switch self {
            case .foreground(let column, _, _), .returned(let column, _, _): column
            case .away(let column): column
            case .stopped: nil
            }
        }

        var front: ForegroundProcess? {
            switch self {
            case .foreground(_, _, let front), .returned(_, _, let front): front
            case .away, .stopped: nil
            }
        }
    }

    func cloudAgent(in task: WorkspaceState, snapshot: ProcessSnapshot) -> CloudAgent? {
        guard !snapshot.isEmpty else { return nil }
        let owner = task.cloudJournal?.questionOwner
        let column: ColumnState?
        if let owner {
            guard snapshot.contains(owner.process) else { return .stopped }
            column = task.columns.first { !$0.isClosing && $0.pty?.shellPID == owner.shellPID }
        } else {
            guard task.missionID == nil || MissionStore.shared.ensureLoaded() else { return nil }
            column = task.isLead ? task.leadTerminal : taskWorker(task, snapshot: snapshot)
        }
        // A task Nirux Cloud shows keeps the agent it started with.
        let known: [CodingAgent] = [.claude, .codex, .agy]
        let agents = task.cloudJournal.map { journal in known.filter { $0.rawValue == journal.agent.rawValue } } ?? known
        if let column, let pty = column.pty, let foreground = pty.foregroundProcess(snapshot: snapshot),
           let agent = foreground.interactiveAgent, agents.contains(agent) {
            switch agent {
            case .claude:
                if let emitter = owner?.process ?? pty.agentTurnEmitter {
                    let position = ClaudeSessionTracker.Emitter.placing(emitter, foreground: foreground, shellPID: pty.shellPID ?? 0, snapshot: snapshot)
                    guard position == .foregroundProcess || (position == .foregroundChild && !column.claudeHooksFired(by: foreground.instance))
                    else { return .away(column) }
                }
                if let owner, owner.process != pty.agentTurnEmitter { return .returned(column, pty, foreground) }
                return .foreground(column, pty, foreground)
            // Codex reports no process of its own: the one in front ends its turns.
            case .codex where owner.map { $0.process == foreground.instance } ?? true:
                return .foreground(column, pty, foreground)
            case .agy:
                return .foreground(column, pty, foreground)
            default:
                break
            }
        }
        if owner != nil || column?.survivingForegroundAgent(in: snapshot).map({ agents.contains($0) }) == true { return .away(column) }
        return .stopped
    }

    /// Where an agent stands. A phone reads Antigravity's `needs-you` as a
    /// dialog in its terminal (`Digest.hasTerminalDialog`): its turn over,
    /// on its answer or an error, is `idle`.
    static func cloudStatus(_ state: AgentStatus, of front: ForegroundProcess, in pty: PtySession) -> NiruxCloud.Status {
        let agent = front.interactiveAgent
        switch state {
        case _ where agent == .agy && pty.agyDialogWaits(of: front.instance): return .needsYou
        case .working: return .working
        case .idle: return .idle
        case .needsAttention:
            guard agent == .agy else { return .needsYou }
            switch pty.agentAttentionReason {
            // Only `blocked` gives a `message`: a kind of wait Nirux doesn't know, or a sign-in.
            case .permission, .question, .message: return .needsYou
            default: return .idle
            }
        }
    }

    private func cloudAgentEvents(
        of column: ColumnState?, pty: PtySession, foreground: ForegroundProcess, at stops: [NiruxCloud.Runner.Stop]
    ) -> [NiruxCloud.Runner.Event] {
        let status = Self.cloudStatus(pty.cachedAgentState, of: foreground, in: pty)
        let session = column?.confirmedClaudeSessionID(foregroundProcess: foreground).map { [NiruxCloud.Runner.Event.session($0)] } ?? []
        return [.waits(at: stops), .status(status)] + session
    }

    /// The turn end the agent waits at, quiet at its prompt, and the
    /// process that ended it; none while it works or a dialog is open.
    /// Codex's: the last of the conversation Nirux knows it runs, the one
    /// its queue takes answers for, once Codex said its turn was over.
    func cloudTurnEnd(
        of column: ColumnState, pty: PtySession, foreground: ForegroundProcess, snapshot: ProcessSnapshot
    ) -> (at: TimeInterval, by: ProcessInstance)? {
        switch foreground.interactiveAgent {
        case .claude?:
            let endedAt = pty.agentLastTurnEndedAt
            guard let emitter = pty.agentTurnEmitter, endedAt > 0, pty.cachedAgentState != .working, pty.isCurrentTurnEnd(endedAt),
                  pty.agentVisibleDialog(foreground: foreground) == nil
            else { return nil }
            return (endedAt, emitter)
        case .codex?:
            guard let thread = column.provenCodexSessionID(of: foreground), let endedAt = pty.codexTurnEnd(of: thread),
                  pty.codexQueueRefusal(runningSince: endedAt, snapshot: snapshot) == nil,
                  !pty.startedTurn(since: endedAt, by: foreground.instance)
            else { return nil }
            return (endedAt, foreground.instance)
        default:
            return nil
        }
    }

    func pasteCloudAnswer(_ link: CloudAnswerLink) {
        let snapshot = readsProcesses()
        guard let task = cloudTask(holding: link.journal), showsInCloud(task) == true,
              task.cloudJournal?.server == Self.currentCloudServer(), let agent = cloudAgent(in: task, snapshot: snapshot) else { return }
        switch agent {
        case .foreground(let column, let pty, let front), .returned(let column, let pty, let front):
            if pty.showsClaudeOffer(of: front), let workspace = workspaces.firstIndex(where: { $0 === task }),
               let index = task.columns.firstIndex(where: { $0 === column }), bringIntoView(workspaceIndex: workspace, columnIndex: index) {
                return showToast("Claude’s offer there would take the paste: answer it first")
            }
            giveCloudAnswer(in: task, pty: pty, foreground: front, heartbeat: snapshot, clicked: link)
        case .away, .stopped: break
        }
    }

    private func fetchPictures(_ images: [UUID], for seq: Int, on key: UUID, task: String, client: NiruxCloudClient, now: Date) {
        let center = cloudJournalCenter
        guard center.pictures[key]?.needsFetch(seq, now: now) != false else { return }
        center.pictures[key] = .fetching(seq)
        Task { [weak self] in
            let result: CloudReplyPictures
            do {
                let paths = try await CloudReplyPictures.fetch(images, task: task, client: client, under: FileManager.default.temporaryDirectory)
                result = .ready(seq, paths)
            } catch {
                result = .failed(seq, retryAt: Date().addingTimeInterval(center.retryDelay))
            }
            guard case .fetching(seq) = center.pictures[key] else {
                if case .ready(_, let paths) = result, let first = paths.first {
                    try? FileManager.default.removeItem(at: first.deletingLastPathComponent())
                }
                return
            }
            center.pictures[key] = result
            self?.followCloudJournalsAway(soon: true)
        }
    }

    private func cloudWords(for answer: NiruxCloud.Runner.Answer, on key: UUID) -> String? {
        CloudReplyPictures.prompt(answer, pictures: cloudJournalCenter.pictures[key]).flatMap(TypedPromptSanitizer.sanitize)
    }

    private func giveCloudAnswer(in workspace: WorkspaceState, pty: PtySession, foreground: ForegroundProcess, heartbeat: ProcessSnapshot, clicked: CloudAnswerLink? = nil) {
        guard foreground.interactiveAgent == .claude, let held = workspace.cloudJournal, let owner = held.questionOwner, let end = owner.turnEndedAt,
              let answer = held.line.runner?.toGive.first(where: { $0.stop == Self.cloudTurnStop(end) }),
              let words = cloudWords(for: answer, on: held.line.key), let paste = TypedPromptSanitizer.bracketedPaste(for: words),
              !cloudJournalCenter.pasting.contains(held.line.key), !pty.isPasting,
              (held.pendingPaste == answer.seq) == (clicked?.again == true),
              clicked == nil || clicked?.sequence == answer.seq else { return }
        func canPaste(_ reading: ProcessSnapshot, clicked: Bool) -> Bool {
            guard workspace.cloudJournal?.line.key == held.line.key, workspace.cloudJournal?.questionOwner == owner,
                  !sideEffects.sharesTerminalInput(reading, owner.process) else { return false }
            switch cloudAgent(in: workspace, snapshot: reading) {
            case .foreground(_, let current, let front)?:
                return current === pty && front == foreground && pty.acceptsCloudAnswer(to: end, foreground: front, clicked: clicked)
            case .returned(_, let current, let front)?:
                return clicked && current === pty && front == foreground && !pty.hasExited && !pty.dialogWaitsForKeys
            default: return false
            }
        }
        guard AgentHookCenter.shared.drain(), canPaste(heartbeat, clicked: clicked != nil) else { return }
        workspace.cloudJournal?.pendingPaste = answer.seq
        guard saveState(snapshot: heartbeat) else {
            workspace.cloudJournal?.pendingPaste = held.pendingPaste
            return
        }
        // A hook, foreground change or new terminal reader can arrive during the save.
        guard AgentHookCenter.shared.drain(), canPaste(readsProcesses(), clicked: clicked != nil),
              cloudWords(for: answer, on: held.line.key) == words else {
            workspace.cloudJournal?.pendingPaste = held.pendingPaste
            saveState()
            return
        }
        let key = held.line.key
        cloudJournalCenter.pasting.insert(key)
        let pastedOnOffer = pty.showsClaudeOffer(of: foreground)
        sideEffects.pasteCloudAnswer(pty, paste, owner.process) { [self] result, typedAt in
            let isWhole = result.outcome == .pasted && result.written == paste.utf8.count
            @MainActor func settle(_ end: PasteEnd) {
                let isSent = if case .taken = end { true } else { false }
                cloudJournalCenter.pasting.remove(key)
                guard var journal = cloudJournal(key), journal.pendingPaste == answer.seq else { return }
                if isWhole && !pastedOnOffer {
                    journal.pendingPaste = nil
                    // Pasted by a click, it is the user's to send.
                    journal.line = journal.line.after(.agent(isSent || clicked != nil ? .gives(seq: answer.seq) : .misses(seq: answer.seq)))
                } else if isWhole || result.written == 0 { journal.pendingPaste = held.pendingPaste }
                if isWhole && pastedOnOffer {
                    showToast("Claude’s offer in “\(workspace.title)” may have taken the answer from Nirux Cloud: answer the offer, then paste it again if the prompt is empty")
                } else if isWhole && end == .left && pty.showsClaudeOffer(of: foreground) {
                    showToast("The answer from Nirux Cloud is in the prompt of “\(workspace.title)”, unsent: answer Claude’s offer there, then press Enter")
                } else if isWhole, clicked == nil, !isSent, !workspace.isClosing, readsProcesses().contains(foreground.instance) {
                    if pty.keepsPaste(words, since: typedAt, of: foreground) {
                        showToast("The answer from Nirux Cloud is in the prompt of “\(workspace.title)”, unsent: send it from there")
                    } else if end == .unconfirmed {
                        showToast("The answer from Nirux Cloud may be unsent: check the prompt of “\(workspace.title)”")
                    }
                }
                updateCloudJournal(journal)
                saveState()
                followCloudJournalsAway(soon: true)
            }
            guard clicked == nil, isWhole, !pastedOnOffer else { return settle(.left) }
            Task {
                settle(await submitPaste(
                    of: words, typedAt: typedAt, to: foreground, in: pty, isMidTurn: false,
                    while: { !workspace.isClosing && canPaste($0, clicked: true) },
                    press: { pty.submitPastedPrompt(keepingInFront: foreground.instance, isAgain: $0) }
                ))
            }
        }
    }

    /// Hands Codex the answer to the turn end it waits at, through its own
    /// queue (`enqueueForCodex`): saved as handed first, given once Codex
    /// took it or didn't say within `CodexQueue.timeout` (it may hold it),
    /// skipped once Codex refused it, or went before Nirux could hand it
    /// over. Nirux never hands one twice: one found handed, its outcome lost
    /// (a relaunch with that Codex still running), was given.
    private func queueCloudAnswer(in workspace: WorkspaceState, column: ColumnState, heartbeat: ProcessSnapshot) {
        guard let held = workspace.cloudJournal, held.line.runner != nil else { return }
        let key = held.line.key
        if let handed = held.pendingPaste { return settleHanded(.gives(seq: handed), on: key) }
        guard let end = held.questionOwner?.turnEndedAt,
              let answer = held.line.runner?.toGive.first(where: { $0.stop == Self.cloudTurnStop(end) }),
              let words = CloudReplyPictures.prompt(answer, pictures: cloudJournalCenter.pictures[key]), !missionWaits.codexQueuing.contains(column.id)
        else { return }
        workspace.cloudJournal?.pendingPaste = answer.seq
        guard saveState(snapshot: heartbeat) else {
            workspace.cloudJournal?.pendingPaste = nil
            return
        }
        guard CloudReplyPictures.prompt(answer, pictures: cloudJournalCenter.pictures[key]) == words else {
            workspace.cloudJournal?.pendingPaste = nil
            saveState()
            return
        }
        let title = MissionPromptText.quoted(workspace.title)
        cloudJournalCenter.pasting.insert(key)
        noteUserWords(toAgent: column.agentUUID, in: workspace)
        let handed = enqueueForCodex(words, in: column, runningSince: end, snapshot: heartbeat, now: Date().timeIntervalSince1970, stalled: { shell in
            shell.showToast("Codex in “\(title)” hasn't started the answer from Nirux Cloud yet: it starts it once that conversation is idle.")
        }) { [weak self] outcome in
            guard let self else { return }
            cloudJournalCenter.pasting.remove(key)
            switch outcome {
            case .queued:
                settleHanded(.gives(seq: answer.seq), on: key)
            case .unconfirmed:
                showToast("Codex in “\(title)” didn't confirm the answer from Nirux Cloud. Nirux won't hand it over again.")
                settleHanded(.gives(seq: answer.seq), on: key)
            case .refused(let why):
                Self.cloudJournalLogger.error("\(key.uuidString, privacy: .public): Codex refused an answer: \(why, privacy: .public)")
                settleHanded(.skips(seq: answer.seq), on: key)
            }
        }
        guard !handed else { return }
        cloudJournalCenter.pasting.remove(key)
        settleHanded(.skips(seq: answer.seq), on: key)
    }

    /// What became of the answer Nirux handed Codex on line `key`.
    private func settleHanded(_ event: NiruxCloud.Runner.Event, on key: UUID) {
        guard var journal = cloudJournal(key), journal.pendingPaste != nil else { return }
        journal.pendingPaste = nil
        journal.line = journal.line.after(.agent(event))
        updateCloudJournal(journal)
        saveState()
        followCloudJournalsAway(soon: true)
    }

    /// One request at a time per line. Writes follow each other at once.
    /// The journal is read only while its agent, or the copy of its session,
    /// waits at a turn's end (`waitsSince`, when it ended), every tenth of that wait, from 2 s
    /// to 5 min. A failure the line can't take waits `retryDelay`.
    func performCloudStep(of key: UUID, client: NiruxCloudClient, waitsSince: TimeInterval?, now: Date) {
        let center = cloudJournalCenter
        let id = key.uuidString
        guard let server = cloudJournal(key)?.server, let step = cloudJournal(key)?.line.step, step != .launch, !center.performing.contains(id),
              center.retryAt[id].map({ $0 <= now }) ?? true
        else { return }
        if case .read = step {
            guard let waitsSince else { return }
            if let read = center.reads[id], read.since == waitsSince, read.next > now { return }
            let waited = now.timeIntervalSince1970 - waitsSince
            let interval = cloudJournal(key)?.leadGeneration == nil ? min(max(waited / 10, 2), 300) : 2
            center.reads[id] = (waitsSince, now.addingTimeInterval(interval))
        }
        center.performing.insert(id)
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "A task's journal on Nirux Cloud")
        Task { [weak self] in
            defer { ProcessInfo.processInfo.endActivity(activity) }
            let event: NiruxCloud.Line.Event?
            do {
                event = try await self?.cloudEvent(of: step, on: key, client: client)
            } catch {
                event = NiruxCloud.Line.Event(failing: step, with: error)
                // A token turned down waits for another instead.
                if event == nil, !(error is CancellationError), self?.noteTurnedDown(error, sentWith: client.token, to: server) == false {
                    center.retryAt[id] = Date().addingTimeInterval(center.retryDelay)
                }
                Self.cloudJournalLogger.error("\(id, privacy: .public): step failed: \(error.localizedDescription, privacy: .public)")
            }
            center.performing.remove(id)
            guard let self else { return }
            guard let event, var journal = cloudJournal(key) else {
                // In the background, a retry waits for no due sync.
                followCloudJournalsAway()
                return
            }
            journal.apply(event)
            if case .resumed(let entries, _) = event, let share = leadShare(on: key) { journal.line = share.takesUp(journal.line, after: entries) }
            updateCloudJournal(journal)
            // Lost in a crash, its task would start a second time.
            if case .started = event { saveState() }
            switch journal.line.step {
            case .write?, .resume?, .start?: performCloudStep(of: key, client: client, waitsSince: waitsSince, now: Date())
            // In the background, its first read and what a read brought wait for no due sync.
            case .read?: followCloudJournalsAway(soon: true)
            case .launch?, nil: break
            }
        }
    }

    private func cloudEvent(of step: NiruxCloud.Line.Step, on key: UUID, client: NiruxCloudClient) async throws -> NiruxCloud.Line.Event? {
        let taskID = cloudJournal(key)?.line.taskID ?? ""
        switch step {
        case .launch:
            return nil
        case .start:
            guard let journal = cloudJournal(key) else { return nil }
            let cwd = journal.cwd
            let workspace = try await Self.detached { cwd.map(CloudSnapshot.workspace(in:)) ?? .folder }
            return .started(taskID: try await client.startOnMac(title: NiruxCloud.taskTitle(journal.title), agent: journal.agent, workspace: workspace, key: key))
        case .write(let kept):
            let seq = try await client.append(kept.data, to: taskID, key: kept.key)
            return .wrote(kept.key, seq: seq)
        case .read(let after):
            let page = try await client.journal(taskID, after: after)
            if cloudJournal(key)?.leadGeneration != nil {
                guard let share = leadShare(on: key) else { return nil }
                try share.scope.validate(page, after: after)
            }
            return .read(page)
        case .resume where cloudJournal(key)?.leadGeneration != nil:
            let share = leadShare(on: key)
            let entries = try await client.wholeJournal(taskID)
            guard let share, leadShare(on: key) === share else { return nil }
            try share.scope.validate(entries)
            // An answer to a question from before the pause reaches nothing.
            return .resumed(entries, at: [])
        case .resume:
            // A journal retiring waits at no stop.
            var stops: [NiruxCloud.Runner.Stop] = []
            var pending: Int?
            if let task = cloudTask(holding: key) {
                let snapshot = readsProcesses()
                guard let agent = cloudAgent(in: task, snapshot: snapshot) else { return nil }
                pending = task.cloudJournal?.pendingPaste
                switch agent {
                case .away, .returned:
                    if case .returned = agent, let end = task.cloudJournal?.questionOwner?.turnEndedAt {
                        stops = [.init(name: Self.cloudTurnStop(end))]
                    } else if pending == nil {
                        guard task.cloudJournal?.line.needsRoleRead == true, showsInCloud(task) == true,
                              (cloudJournalCenter.protocols[client.server] ?? 0) >= NiruxCloud.Role.firstProtocol else { return nil }
                        return .readRole(try await client.wholeJournal(taskID))
                    }
                case .foreground(let column, let pty, let foreground):
                    stops = cloudTurnEnd(of: column, pty: pty, foreground: foreground, snapshot: snapshot).map { [.init(name: Self.cloudTurnStop($0.at))] } ?? []
                case .stopped: pending = nil
                }
            }
            let entries = try await client.wholeJournal(taskID)
            if let pending, case .message(.user, _, let name?, _) = entries.first(where: { $0.seq == pending })?.data {
                stops = [.init(name: name)]
            }
            // Closed waits already received their paste, even if the user hasn't submitted it.
            let open = NiruxCloud.openWaits(entries)
            return .resumed(entries, at: stops.filter { open.contains($0.name) })
        }
    }
}
