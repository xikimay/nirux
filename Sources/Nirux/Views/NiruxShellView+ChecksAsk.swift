import AppKit

// MARK: - An agent that waits for its checks, or for a run (ChecksAsk)

extension NiruxShellView {
    /// ci_status called with `wait` hands the wait over: it read the pull
    /// request, or the run of a repository of the space.
    func noteChecksAsk(_ request: LeadChannel.Request, answer: @escaping LeadAnswer) {
        let arguments = request.argumentObject
        let run = LeadTools.string(arguments, "run").flatMap(CIFailure.run(checkURL:))
        guard let url = run?.url ?? LeadTools.string(arguments, "url"),
              let repository = run?.repository ?? CIFailure.pullRequest(url: url)?.repository,
              let head = GitHub.objectID(arguments["head"]), let caller = asker(request.workspaceID), !caller.startedOutsideNirux,
              let column = caller.columns.first(where: { $0.agentUUID == request.agentUUID })
        else { return answer("Nirux can't tell which agent asks, or about what.", true) }
        let snapshot = ProcessSnapshot()
        let process = column.pty?.foregroundProcess(snapshot: snapshot)
        guard process?.interactiveAgent?.receivesMissionMessages == true, !column.runsUnprovableCodex(snapshot: snapshot)
        else { return answer("Nirux can't write to this agent's prompt.", true) }
        let ask = ChecksAsk(
            workspaceID: caller.id, agentUUID: request.agentUUID, sessionID: conversation(of: column, foreground: process),
            head: head, shownHead: GitHub.objectID(arguments["shownHead"]), askedAt: Date().timeIntervalSince1970
        )
        guard reader(of: url) == nil else { return note(ask, of: url, for: caller, answer: answer) }
        // A request proves nothing, and Nirux will read this with the user's account.
        let folder = process.flatMap { PtySession.cwd(ofExecedProcess: $0.instance.pid) } ?? caller.cwd
        let (space, remotes) = (caller.profileID, fetchSpaceRemotes)
        Self.offMain({ CIStatusTool.elsewhere(repository, remotes: remotes(folder, space), gh: GitHub.CLI.installed) }) { [weak self] refusal in
            if let refusal { return answer(refusal, true) }
            guard let self else { return answer(LeadChannel.Passing.closing.rawValue, true) }
            note(ask, of: url, for: caller, answer: answer)
        }
    }

    private func note(_ ask: ChecksAsk, of url: String, for caller: WorkspaceState, answer: LeadAnswer) {
        func adding(_ asks: [ChecksAsk]) -> [ChecksAsk] { asks.filter { $0.agentUUID != ask.agentUUID } + [ask] }
        let isRun = CIFailure.run(checkURL: url) != nil
        if isRun {
            prFollowUpCenter.file.update { store in
                store.prune(now: ask.askedAt, keeping: openPullRequests)
                store.runs[url] = adding(store.runs[url] ?? [])
            }
        } else {
            prFollowUpCenter.updateEntry(url, space: caller.profileID, now: ask.askedAt, open: openPullRequests) { $0.asks = adding($0.asks) }
        }
        answer("Nirux writes one line at your prompt when \(isRun ? "this run ends" : "these checks end"), passed or failed. "
            + "Go on with other work, or end your turn now, on a statement, not a question: don't wait awake."
            + (isOverBudget(caller) ? " Your task is past its space's week budget: the line waits until the user lets it go on." : ""), false)
    }

    /// Archived, a task's agent rests.
    private func asker(_ workspaceID: String) -> WorkspaceState? {
        workspaces.first { $0.id == workspaceID && !$0.isInactive && !$0.isClosing }
    }

    /// The workspace whose read of the pull request is the latest.
    private func reader(of url: String) -> WorkspaceState? {
        workspaces.lazy.filter { !$0.isInactive && !$0.isClosing && $0.prInfo?.url == url }
            .max { ($0.pullRequestReadAt ?? 0) < ($1.pullRequestReadAt ?? 0) }
    }

    /// What an agent that waits for `url` can be told by now.
    private func line(for ask: ChecksAsk, of url: String) -> String? {
        guard let reader = reader(of: url) else { return prFollowUpCenter.reads[url]?.last.flatMap { ask.line($0.read, readAt: $0.at) } }
        guard let pullRequest = reader.prInfo, let readAt = reader.pullRequestReadAt else { return nil }
        return ask.line(pullRequest, readAt: readAt)
    }

    /// The workspaces whose pull request an agent waits on, read as while
    /// its checks run.
    var askedWorkspaceIDs: Set<String> {
        let now = Date().timeIntervalSince1970
        let asked = prFollowUpCenter.file.value.pullRequests.filter { $0.value.asks.contains { !$0.isLate(at: now) } }
        guard !asked.isEmpty else { return [] }
        let askers = Set(asked.values.flatMap(\.asks).map(\.workspaceID))
        return Set(workspaces.lazy.filter { workspace in
            !workspace.isInactive && (askers.contains(workspace.id) || workspace.prInfo.map { asked[$0.url] != nil } == true)
        }.map(\.id))
    }

    /// Past the 3 hours, what Nirux reads itself is read once more first: it
    /// may have ended while the Mac slept or Nirux was closed.
    private func isGivenUp(_ ask: ChecksAsk, of url: String, at now: TimeInterval) -> Bool {
        guard ask.isLate(at: now), reader(of: url) == nil else { return ask.isLate(at: now) }
        guard let read = prFollowUpCenter.reads[url], !read.isReading, ask.isLate(at: read.triedAt) else { return false }
        return read.last.map { ask.isLate(at: $0.at) } == true || read.unansweredSince.map { now - $0 >= ChecksAsk.unreadLimit } == true
    }

    /// Reads the runs agents wait for, and the pull requests no workspace is
    /// on (a merge train's own), each at the pace of a pull request a wait
    /// follows, however many agents wait for it; given up, at the pace of any
    /// other: a line held may be told much later.
    func refreshAsked(now: TimeInterval = Date().timeIntervalSince1970) {
        let center = prFollowUpCenter
        let asked = center.file.value.asked.filter { reader(of: $0.key) == nil }
        center.reads = center.reads.filter { asked[$0.key] != nil }
        for (url, asks) in asked {
            let known = center.reads[url]
            let isOnScreen = asks.contains { $0.workspaceID == activeWorkspace?.id }
            guard known?.isReading != true, PullRequestRefreshPolicy.isDue(
                tier: isOnScreen ? .focused : .background, pullRequest: nil,
                awaited: asks.contains { !isGivenUp($0, of: url, at: now) }, lastRefresh: known?.triedAt, now: now
            ) else { continue }
            center.reads[url] = PRFollowUpCenter.AskedRead(triedAt: now, isReading: true, last: known?.last, unansweredSince: known?.unansweredSince)
            let fetch = fetchAsked
            Self.offMain({ fetch(url) }) { [weak self] read in
                guard let self, center.reads[url] != nil else { return }
                center.reads[url]?.isReading = false
                // A longer gap between two reads is the Mac's sleep, not GitHub's silence.
                let unanswered = known.flatMap { now - $0.triedAt < ChecksAsk.unreadLimit ? $0.unansweredSince : nil }
                center.reads[url]?.unansweredSince = read == nil ? unanswered ?? now : nil
                guard let read else { return }
                center.reads[url]?.last = (read, now)
                tellAskers()
                if known?.last?.read != read { scheduleMetadataRefresh() }
            }
        }
    }

    /// Checks or a run an agent asked about haven't ended yet, as far as a
    /// read says: ended, they are read once more before it is told.
    func awaitsAskedChecks(at now: TimeInterval) -> Bool {
        prFollowUpCenter.file.value.asked.contains { url, asks in asks.contains { awaitsChecks($0, of: url, at: now) } }
    }

    private func awaitsChecks(_ ask: ChecksAsk, of url: String, at now: TimeInterval) -> Bool {
        !isGivenUp(ask, of: url, at: now) && line(for: ask, of: url) == nil
    }

    private func awaited(at url: String) -> ChecksAsk.Awaited? {
        if let run = CIFailure.run(checkURL: url) {
            let workflow = if case .run(let read)? = prFollowUpCenter.reads[url]?.last?.read { read.facts.workflowName ?? "" } else { "" }
            return .run(id: run.id, workflow: BranchReview.visible(String(workflow.prefix(60))))
        }
        return CIFailure.pullRequest(url: url).map { .checks(pullRequest: $0.number) }
    }

    /// By agent in front in `workspace`, what it waits for, its pull
    /// request's checks first, until `awaitsAskedChecks` says it ended.
    func awaitedChecks(in workspace: WorkspaceState, snapshot: ProcessSnapshot, now: TimeInterval) -> [String: ChecksAsk.Awaited] {
        prFollowUpCenter.file.value.asked.reduce(into: [:]) { awaited, asked in
            for ask in asked.value where ask.workspaceID == workspace.id && awaitsChecks(ask, of: asked.key, at: now) {
                guard let column = workspace.columns.first(where: { $0.agentUUID == ask.agentUUID }),
                      let process = column.pty?.foregroundProcess(snapshot: snapshot), process.interactiveAgent != nil,
                      isAsker(ask, process, in: column) else { continue }
                awaited[ask.agentUUID] = [awaited[ask.agentUUID], self.awaited(at: asked.key)].compactMap { $0 }.min()
            }
        }
    }

    /// Another conversation than the one that asked never did.
    private func isAsker(_ ask: ChecksAsk, _ process: ForegroundProcess, in column: ColumnState) -> Bool {
        guard let sessionID = ask.sessionID else { return true }
        return conversation(of: column, foreground: process).map { $0 == sessionID } ?? process.arguments.contains(sessionID)
    }

    /// Tells the agents that wait for checks or a run how they ended: after
    /// each read, at each turn end and heartbeat, away from Nirux too. A
    /// merge queue drops a pull request whose agent works: held while one has
    /// the asker's, or the one it asked about.
    func tellAskers(snapshot given: ProcessSnapshot? = nil) {
        let asked = prFollowUpCenter.file.value.asked
        guard !asked.isEmpty else { return }
        let snapshot = given ?? ProcessSnapshot()
        let now = Date().timeIntervalSince1970
        for (url, asks) in asked {
            let reader = reader(of: url)
            let readByURL: PRInfo? = if case .pullRequest(let read)? = prFollowUpCenter.reads[url]?.last?.read { read } else { nil }
            for ask in asks {
                guard let asker = asker(ask.workspaceID), let column = asker.columns.first(where: { $0.agentUUID == ask.agentUUID }) else {
                    end(ask, of: url, now: now)
                    continue
                }
                let isQueued = [reader?.prInfo, asker.prInfo, readByURL].contains { $0.map { $0.state == .open && mergeQueueHolds($0) } == true }
                let read = line(for: ask, of: url)
                let late = CIFailure.run(checkURL: url) == nil
                    ? "Nirux hasn't seen the checks you waited for end. ci_status with pull_request \(url) says where they stand."
                    : "Nirux hasn't seen the run you waited for end. ci_status with run \(url) says where it stands."
                guard let line = read ?? (isGivenUp(ask, of: url, at: now) ? late : nil), !isQueued, !isOverBudget(asker),
                      let process = column.pty?.foregroundProcess(snapshot: snapshot) else { continue }
                guard isAsker(ask, process, in: column) else {
                    if process.interactiveAgent != nil { end(ask, of: url, now: now) }
                    continue
                }
                guard isPromptFree(of: process, in: column, snapshot: snapshot, now: now) else { continue }
                // One message for one failure: no round of its agent takes it too.
                let failure = read == nil ? nil : reader.flatMap { reader in
                    pullRequestAgent(in: reader, snapshot: snapshot)?.id == ask.agentUUID ? reader.prInfo.map(PRFollowUp.failureSignature) : nil
                }
                end(ask, of: url, failure: failure, now: now)
                Self.followUpLogger.log("checks ask: \(line, privacy: .public)")
                tellProposer(NewTask.MissionParent(workspaceID: ask.workspaceID, agentUUID: ask.agentUUID), line,
                             forSessionID: process.interactiveAgent == .claude ? ask.sessionID : nil)
            }
        }
    }

    private func end(_ ask: ChecksAsk, of url: String, failure: String? = nil, now: TimeInterval) {
        prFollowUpCenter.file.update { store in
            store.end(ask, of: url, now: now)
            guard let failure, !failure.isEmpty else { return }
            store.update(url, now: now) { entry in
                if !entry.userFailures.contains(failure) { entry.userFailures.append(failure) }
            }
        }
    }

    private func isPromptFree(of process: ForegroundProcess, in column: ColumnState, snapshot: ProcessSnapshot, now: TimeInterval) -> Bool {
        guard let pty = column.pty, let agent = process.interactiveAgent else { return false }
        return agent == .codex ? column.codexMissionRefusal(runningSince: now, snapshot: snapshot) == nil
            : pty.missionPromptRefusal(runningSince: now, snapshot: snapshot, agent: agent, now: now) == nil
    }
}
