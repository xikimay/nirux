import AppKit

// MARK: - An agent that waits for its checks (ChecksAsk)

extension NiruxShellView {
    /// ci_status called with `wait` hands the wait over, or, without a head,
    /// takes it back.
    func noteChecksAsk(_ request: LeadChannel.Request, answer: LeadAnswer) {
        let arguments = request.argumentObject
        guard let url = LeadTools.string(arguments, "url"),
              let caller = workspaces.first(where: { $0.id == request.workspaceID && !$0.isClosing }),
              let column = caller.columns.first(where: { $0.agentUUID == request.agentUUID })
        else { return answer("Nirux can't tell which agent asks, or about what.", true) }
        let now = Date().timeIntervalSince1970
        func setAsk(_ ask: ChecksAsk?) {
            prFollowUpCenter.updateEntry(url, space: caller.profileID, now: now, open: openPullRequests) { entry in
                entry.asks = entry.asks.filter { $0.agentUUID != request.agentUUID } + (ask.map { [$0] } ?? [])
            }
        }
        guard let head = GitHub.objectID(arguments["head"]) else {
            setAsk(nil)
            return answer("Taken back.", false)
        }
        let snapshot = ProcessSnapshot()
        let process = column.pty?.foregroundProcess(snapshot: snapshot)
        guard process?.interactiveAgent?.receivesMissionMessages == true, !column.runsUnprovableCodex(snapshot: snapshot)
        else { return answer("Nirux can't write to this agent's prompt.", true) }
        // One just opened isn't read yet: its branch says whose it is.
        let branch = LeadTools.string(arguments, "branch")
        guard isRead(url) || (!caller.isInactive && branch != nil && caller.gitBranch == branch)
        else { return answer("No workspace of Nirux's is on that pull request.", true) }
        setAsk(ChecksAsk(
            workspaceID: caller.id, agentUUID: request.agentUUID, sessionID: column.persistedClaudeRestore(foregroundProcess: process)?.sessionID,
            head: head, shownHead: GitHub.objectID(arguments["shownHead"]), askedAt: now
        ))
        answer("Nirux writes one line at your prompt when these checks end, passed or failed. Go on with other work, or end your "
            + "turn now, on a statement, not a question: don't wait for them awake."
            + (isOverBudget(caller) ? " Your task is past its space's week budget: the line waits until the user lets it go on." : ""), false)
    }

    private func isRead(_ url: String) -> Bool {
        workspaces.contains { !$0.isInactive && !$0.isClosing && $0.prInfo?.url == url }
    }

    /// The workspaces whose pull request an agent waits on, read as while
    /// its checks run.
    var askedWorkspaceIDs: Set<String> {
        let asked = prFollowUpCenter.file.value.pullRequests.filter { !$0.value.asks.isEmpty }
        guard !asked.isEmpty else { return [] }
        let askers = Set(asked.values.flatMap(\.asks).map(\.workspaceID))
        return Set(workspaces.lazy.filter { workspace in
            !workspace.isInactive && (askers.contains(workspace.id) || workspace.prInfo.map { asked[$0.url] != nil } == true)
        }.map(\.id))
    }

    /// Tells the agents that wait for the checks of `pullRequest` how they
    /// ended. A merge queue drops a pull request whose agent works: held
    /// while one has it.
    func tellAskers(of pullRequest: PRInfo, readIn workspace: WorkspaceState, snapshot given: ProcessSnapshot?) {
        guard let asks = prFollowUpCenter.file.value.pullRequests[pullRequest.url]?.asks, !asks.isEmpty,
              let readAt = workspace.pullRequestReadAt, pullRequest.state != .open || !mergeQueueHolds(pullRequest)
        else { return }
        let snapshot = given ?? ProcessSnapshot()
        let signature = PRFollowUp.failureSignature(pullRequest)
        let followed = pullRequestAgent(in: workspace, snapshot: snapshot).flatMap { workspace.columns[safe: $0.columnIndex]?.agentUUID }
        for ask in asks {
            guard let line = ask.line(pullRequest, readAt: readAt), tell(ask, of: pullRequest.url, line, snapshot: snapshot),
                  ask.agentUUID == followed, !signature.isEmpty else { continue }
            // One message for one failure: no round takes it too.
            prFollowUpCenter.file.update { store in
                store.update(pullRequest.url, now: Date().timeIntervalSince1970) { $0.userFailures.append(signature) }
            }
        }
    }

    /// Each heartbeat, and away from Nirux too: an agent whose pull request
    /// no workspace reads any more (its task closed, its checkout on another
    /// branch) isn't left waiting.
    func sweepChecksAsks(now: TimeInterval) {
        for (url, entry) in prFollowUpCenter.file.value.pullRequests where !entry.asks.isEmpty && !isRead(url) {
            for ask in entry.asks where now - ask.askedAt >= ChecksWatch.pendingLimit {
                _ = tell(ask, of: url, "Nirux didn't see the checks you waited for end: no workspace is on \(url) any more.", snapshot: ProcessSnapshot())
            }
        }
    }

    /// Ends `ask` on `line`; false while the asker can't take it: past its
    /// budget, its turn going on, its prompt not free. One that is gone, or
    /// in another conversation, is told nothing.
    private func tell(_ ask: ChecksAsk, of url: String, _ line: String, snapshot: ProcessSnapshot) -> Bool {
        let now = Date().timeIntervalSince1970
        let asker = workspaces.first { $0.id == ask.workspaceID && !$0.isClosing }
        if let asker, let column = asker.columns.first(where: { $0.agentUUID == ask.agentUUID }) {
            guard !isOverBudget(asker), let pty = column.pty, let agent = pty.foregroundProcess(snapshot: snapshot)?.interactiveAgent
            else { return false }
            let refusal = agent == .codex ? column.codexMissionRefusal(runningSince: now, snapshot: snapshot)
                : pty.missionPromptRefusal(runningSince: now, snapshot: snapshot, agent: agent, now: now)
            guard refusal == nil else { return false }
        }
        prFollowUpCenter.file.update { store in
            store.update(url, now: now) { entry in entry.asks.removeAll { $0 == ask } }
        }
        Self.followUpLogger.log("checks ask: \(line, privacy: .public)")
        var notice = LeadNotice(
            workspaceID: ask.workspaceID, agentUUID: ask.agentUUID, text: "\(MissionPromptText.prefix) \(line)", queuedAt: now
        )
        notice.forSessionID = ask.sessionID
        pendingLeadNotices.append(notice)
        typeLeadNotices()
        return true
    }
}
