import Foundation
import NiruxCore

// MARK: - Sessions started from a paired iPhone (docs/nirux-cloud.md)

extension NiruxShellView {
    var needsCloudStarts: Bool {
        let center = cloudJournalCenter
        guard let set = center.server else { return center.startsServer != nil || center.starts.values.contains(where: \.pending) }
        return set.url.map { $0 == center.startsServer || center.starts[$0]?.pending == true } ?? false
    }

    func loadCloudStarts(_ server: URL) {
        do {
            cloudJournalCenter.starts[server] = try CloudStarts(server: server)
        } catch {
            Self.cloudJournalLogger.error("iPhone starts unreadable: \(error.localizedDescription, privacy: .private)")
        }
    }

    /// The servers no longer set, until each heard how its starts ended and that this Mac stopped, or Nirux quits.
    func syncCloudStartsLeft(now: Date) {
        let center = cloudJournalCenter
        for (server, starts) in center.starts where center.server != nil && server != center.server?.url && starts.pending {
            if let down = center.turnedDown[server], down.until > now { continue }
            if let client = starts.client { exchangeStarts(starts, with: server, client: client, now: now) }
        }
    }

    /// Before the tokens are forgotten: what a server left behind still has to hear needs its own.
    func keepCloudStartsClients() {
        let center = cloudJournalCenter
        for (server, starts) in center.starts where starts.pending {
            if let token = try? center.tokens[server]?.answer.get() {
                starts.client = NiruxCloudClient(server: server, token: token, transport: sideEffects.cloudTransport)
            } else if starts.client == nil {
                Self.cloudJournalLogger.error("iPhone starts not withdrawn: the server's token wasn't read yet")
            }
        }
    }

    /// What went wrong with a session an iPhone started, for whoever is at the Mac: its words may name folders.
    func tellOfPhoneStart(_ problem: String, workspaceID: String? = nil) {
        Self.cloudJournalLogger.error("iPhone start: \(problem, privacy: .private)")
        showToast(problem, tone: .error)
        sideEffects.notifyPhoneStart(workspaceID, problem)
    }

    func syncCloudStarts(server: URL, client: NiruxCloudClient, now: Date) {
        let center = cloudJournalCenter
        guard let starts = center.starts[server], starts.supported else { return }
        exchangeStarts(starts, with: server, client: client, now: now)
    }

    private func exchangeStarts(_ starts: CloudStarts, with server: URL, client: NiruxCloudClient, now: Date) {
        let center = cloudJournalCenter
        guard let secret = try? center.presence[server]?.leadSecret() else { return }
        starts.sync(client, secret: secret, now: now, retry: center.retryDelay, shell: CloudStarts.Shell(
            offer: { [weak self] in
                self?.readStartRepositories(on: server, now: now)
                return self?.cloudStartOffer(on: server) ?? .init(name: "Mac", spaces: nil)
            },
            opened: { [weak self] id in self?.workspaces.contains { $0.id == id.uuidString } == true },
            start: { [weak self] in await self?.startFromPhone($0, on: server) ?? .uncertain },
            synced: { [weak self] error in
                if let error {
                    _ = self?.noteTurnedDown(error, sentWith: client.token, to: server)
                    if case .answered(status: 409, _)? = error as? NiruxCloudClient.Failure {
                        Self.cloudJournalLogger.error("iPhone starts: the server holds a later revision or request, offering again")
                    }
                    Self.cloudJournalLogger.error("iPhone starts failed: \(error.localizedDescription, privacy: .private)")
                }
                self?.followCloudJournalsAway()
            }
        ))
    }

    /// The next exchange while Nirux is in the background.
    func cloudStartsDue(now: Date) -> Date? {
        let center = cloudJournalCenter
        guard needsCloudStarts, let server = center.server?.url, let starts = center.starts[server], starts.supported,
              (try? center.tokens[server]?.answer.get()) != nil else { return nil }
        return [now.addingTimeInterval(Self.heartbeatInterval), starts.next, center.turnedDown[server]?.until].compactMap { $0 }.max()
    }

    /// A session an iPhone started whose agent isn't up yet, its setup
    /// script still running maybe: it shows there once it is, or stopped
    /// when the shell stays alone, or busy for too long.
    func awaitsLaunch(_ workspace: WorkspaceState, snapshot: ProcessSnapshot, now: Date) -> Bool {
        let center = cloudJournalCenter
        guard let line = workspace.cloudJournal?.line, line.taskID == nil, line.kept.isEmpty else { return false }
        let pty = workspace.columns.first?.pty
        let isBusy = pty?.hasExited == false && pty?.foregroundProcess(snapshot: snapshot).map { $0.instance.pid != pty?.shellPID } == true
        var launch = center.launching[line.key] ?? (since: now, busyAt: now)
        if isBusy { launch.busyAt = now }
        let waits = now.timeIntervalSince(launch.busyAt) < center.launchDelay && now.timeIntervalSince(launch.since) < center.launchLimit
        center.launching[line.key] = waits ? launch : nil
        return waits
    }

    func cloudStartOffer(on server: URL) -> NiruxCloud.StartOffer {
        let mac = NiruxCloud.plain(sideEffects.computerName(), to: 100)
        let spaces = startSpaces(on: server)?.compactMap { startSpace($0, on: server) }
        return .init(name: mac.isEmpty ? "Mac" : mac, spaces: spaces.map { Array($0.prefix(200)) })
    }

    /// Nil with the switch off.
    private func startSpaces(on server: URL) -> [WorkspaceProfile]? {
        let center = cloudJournalCenter
        guard center.startsServer == server, center.server?.url == server else { return nil }
        return profiles.filter { center.showsAllSpaces || cloudSharing(inSpace: $0.id).tasks == true }
    }

    private func readStartRepositories(on server: URL, now: Date) {
        let center = cloudJournalCenter
        guard center.starts[server]?.takesRepositories == true, let spaces = startSpaces(on: server) else { return }
        let places = spaces.flatMap { space in
            newTaskRepositories(of: space).map { (StartRepositories.Place(space: space.id, folder: $0.folder), space.anchors) }
        }
        center.startRepositories.refresh(Dictionary(places) { first, _ in first }, now: now) { [weak self] in
            center.starts[server]?.syncSoon()
            self?.followCloudJournalsAway(soon: true)
        }
    }

    /// Nil without Claude or Codex on this Mac.
    private func startSpace(_ space: WorkspaceProfile, on server: URL) -> NiruxCloud.StartOffer.Space? {
        let center = cloudJournalCenter
        let takesRepositories = center.starts[server]?.takesRepositories == true
        let usual = defaultTaskAgent(forSpace: space.id)
        let environment = SpaceDefaultsStore.defaults(forSpace: space.id).effectiveEnvironment
        let found = [CodingAgent.claude, .codex].filter { sideEffects.taskExecutable($0, environment) != nil }
        guard !found.isEmpty else { return nil }
        let name = NiruxCloud.plain(space.name)
        let preferred = space.anchors.defaultAnchor.map(space.anchors.canonical)?.key
        let repositories = newTaskRepositories(of: space)
        let places = (repositories.filter { $0.key == preferred } + repositories.filter { $0.key != preferred }).prefix(100)
        return .init(
            .init(id: space.id, name: name.isEmpty ? "Space" : name, order: profiles.firstIndex { $0.id == space.id } ?? 0),
            places: places.map {
                let (id, name) = (Self.startPlace($0), NiruxCloud.plain($0.name))
                // Why: after a relaunch, or when git fails, the server keeps what it knew.
                let repository = center.startRepositories[.init(space: space.id, folder: $0.folder)]
                    ?? center.starts[server]?.repository(of: id, in: space.id)
                return .init(id: id, name: name.isEmpty ? "Repository" : name, repository: takesRepositories ? repository : nil)
            },
            agents: (found.filter { $0 == usual } + found.filter { $0 != usual }).compactMap { NiruxCloud.Agent(rawValue: $0.rawValue) }
        )
    }

    /// A repository's path stays on the Mac.
    private static func startPlace(_ repository: NewTaskPanel.Repository) -> String { CloudTask.digest(repository.key) }

    /// As ⌘N's Start, behind what the user is doing: the same names, permissions and Lead.
    private func startFromPhone(_ asked: NiruxCloud.StartRequest, on server: URL) async -> NiruxCloud.StartEnd {
        let generate = PersistedSettings.effective(Persistence.load()?.settings).generateTaskNames ? sideEffects.generateTaskNames : nil
        let names = await generate?(asked.text, LeadTools.maxTaskTitleLength)
        func place() -> (space: WorkspaceProfile, repository: NewTaskPanel.Repository?)? {
            guard cloudStartOffer(on: server).takes(asked) else { return nil }
            return profiles.first { $0.id == asked.space }.map { space in
                (space, newTaskRepositories(of: space).first { Self.startPlace($0) == asked.place })
            }
        }
        let withdrawn = NiruxCloud.StartEnd.refused("This Mac no longer starts sessions there.")
        guard let read = place() else { return withdrawn }
        let info = await withCheckedContinuation { continuation in
            Self.readNewTaskInfo(
                spaceID: read.space.id, folder: read.repository?.folder, anchors: read.space.anchors, stateDirectory: Persistence.stateDirectory
            ) { continuation.resume(returning: $0) }
        }
        guard let (space, repository) = place(), let agent = CodingAgent(rawValue: asked.agent.rawValue) else { return withdrawn }
        let folder = newTaskFolder(named: names?.title ?? asked.text, in: repository, info: info)
        if let repository, folder == nil, info.target == nil {
            return .refused("“\(repository.name)” isn’t a git repository this Mac can start a session in.")
        }
        let hasName = !NewTask.suggestedBranch(description: asked.text, title: names?.title, templateName: nil).isEmpty
        let problem = await withCheckedContinuation { (start: CheckedContinuation<String?, Never>) in
            startAgentTask(
                asked.text, options: .init(title: names?.title, branch: hasName ? nil : "feat/session", goal: names?.goal), templateName: nil,
                info: info, selection: .init(agent: agent), spaceID: space.id, parent: leadMissionParent(inSpace: space.id),
                folder: folder, repository: repository, configure: { $0.phoneStart = (asked, server) }
            ) { message, failed in start.resume(returning: failed ? message : nil) }
        }
        guard let problem else { return .started }
        let opened = workspaces.first { $0.id == asked.id.uuidString }
        if opened == nil, place() == nil { return withdrawn }
        tellOfPhoneStart(problem, workspaceID: opened?.id)
        return .refused(opened != nil
            ? "The session opened on the Mac without your request. Close it there before you start again."
            : "Nirux couldn’t start the session on the Mac.")
    }
}
