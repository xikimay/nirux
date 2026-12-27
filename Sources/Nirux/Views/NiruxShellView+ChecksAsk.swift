import AppKit

// MARK: - An agent that waits for its checks (ChecksAsk)

extension NiruxShellView {
    /// ci_status called with `wait` hands the wait over.
    func noteChecksAsk(_ request: LeadChannel.Request, answer: LeadAnswer) {
        let arguments = request.argumentObject
        guard let url = LeadTools.string(arguments, "url"), CIFailure.pullRequest(url: url) != nil,
              let head = GitHub.objectID(arguments["head"]), let caller = asker(request.workspaceID), !caller.startedOutsideNirux,
              let column = caller.columns.first(where: { $0.agentUUID == request.agentUUID })
        else { return answer("Nirux can't tell which agent asks, or about what.", true) }
        let snapshot = ProcessSnapshot()
        let process = column.pty?.foregroundProcess(snapshot: snapshot)
        guard process?.interactiveAgent?.receivesMissionMessages == true, !column.runsUnprovableCodex(snapshot: snapshot)
        else { return answer("Nirux can't write to this agent's prompt.", true) }
        // One just opened isn't read yet: its branch says whose it is.
        let branch = LeadTools.string(arguments, "branch")
        guard reader(of: url) != nil || (branch != nil && caller.gitBranch == branch)
        else { return answer("No workspace of Nirux's is on that pull request.", true) }
        let ask = ChecksAsk(
            workspaceID: caller.id, agentUUID: request.agentUUID, sessionID: conversation(of: column, foreground: process),
            head: head, shownHead: GitHub.objectID(arguments["shownHead"]), askedAt: Date().timeIntervalSince1970
        )
        prFollowUpCenter.updateEntry(url, space: caller.profileID, now: ask.askedAt, open: openPullRequests) { entry in
            entry.asks = entry.asks.filter { $0.agentUUID != ask.agentUUID } + [ask]
        }
        answer("Nirux writes one line at your prompt when these checks end, passed or failed. Go on with other work, or end your "
            + "turn now, on a statement, not a question: don't wait for them awake."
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

    private func line(for ask: ChecksAsk, readIn reader: WorkspaceState?) -> String? {
        guard let reader, let pullRequest = reader.prInfo, let readAt = reader.pullRequestReadAt else { return nil }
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

    /// Checks an agent asked about haven't ended yet, as far as a read says:
    /// ended, they are read once more before it is told.
    func awaitsAskedChecks(at now: TimeInterval) -> Bool {
        prFollowUpCenter.file.value.pullRequests.contains { url, entry in
            entry.asks.contains { awaitsChecks($0, of: url, at: now) }
        }
    }

    private func awaitsChecks(_ ask: ChecksAsk, of url: String, at now: TimeInterval) -> Bool {
        !ask.isLate(at: now) && line(for: ask, readIn: reader(of: url)) == nil
    }

    /// By agent in front in `workspace`, the number of the pull request
    /// whose checks it waits for, until `awaitsAskedChecks` says they ended.
    func awaitedChecks(in workspace: WorkspaceState, snapshot: ProcessSnapshot, now: TimeInterval) -> [String: Int] {
        prFollowUpCenter.file.value.pullRequests.reduce(into: [:]) { awaited, asked in
            for ask in asked.value.asks where ask.workspaceID == workspace.id && awaitsChecks(ask, of: asked.key, at: now) {
                guard let column = workspace.columns.first(where: { $0.agentUUID == ask.agentUUID }),
                      let process = column.pty?.foregroundProcess(snapshot: snapshot), process.interactiveAgent != nil,
                      isAsker(ask, process, in: column) else { continue }
                awaited[ask.agentUUID] = CIFailure.pullRequest(url: asked.key)?.number
            }
        }
    }

    /// Another conversation than the one that asked never did.
    private func isAsker(_ ask: ChecksAsk, _ process: ForegroundProcess, in column: ColumnState) -> Bool {
        guard let sessionID = ask.sessionID else { return true }
        return conversation(of: column, foreground: process).map { $0 == sessionID } ?? process.arguments.contains(sessionID)
    }

    /// Tells the agents that wait for checks how they ended: after each read,
    /// at each turn end and heartbeat, away from Nirux too. A merge queue
    /// drops a pull request whose agent works: held while one has it.
    func tellAskers(snapshot given: ProcessSnapshot? = nil) {
        let asked = prFollowUpCenter.file.value.pullRequests.filter { !$0.value.asks.isEmpty }
        guard !asked.isEmpty else { return }
        let snapshot = given ?? ProcessSnapshot()
        let now = Date().timeIntervalSince1970
        for (url, entry) in asked {
            let reader = reader(of: url)
            let isQueued = reader?.prInfo.map { $0.state == .open && mergeQueueHolds($0) } ?? false
            for ask in entry.asks {
                guard let asker = asker(ask.workspaceID), let column = asker.columns.first(where: { $0.agentUUID == ask.agentUUID }) else {
                    end(ask, of: url, now: now)
                    continue
                }
                let read = line(for: ask, readIn: reader)
                let late = "Nirux hasn't seen the checks you waited for end: \(url). ci_status says where they stand."
                guard let line = read ?? (ask.isLate(at: now) ? late : nil), !isQueued, !isOverBudget(asker),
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
            store.update(url, now: now) { entry in
                entry.asks.removeAll { $0 == ask }
                if let failure, !failure.isEmpty, !entry.userFailures.contains(failure) { entry.userFailures.append(failure) }
            }
        }
    }

    private func isPromptFree(of process: ForegroundProcess, in column: ColumnState, snapshot: ProcessSnapshot, now: TimeInterval) -> Bool {
        guard let pty = column.pty, let agent = process.interactiveAgent else { return false }
        return agent == .codex ? column.codexMissionRefusal(runningSince: now, snapshot: snapshot) == nil
            : pty.missionPromptRefusal(runningSince: now, snapshot: snapshot, agent: agent, now: now) == nil
    }
}
