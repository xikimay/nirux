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
        guard reader(of: url) != nil || (!caller.isInactive && branch != nil && caller.gitBranch == branch)
        else { return answer("No workspace of Nirux's is on that pull request.", true) }
        setAsk(ChecksAsk(
            workspaceID: caller.id, agentUUID: request.agentUUID, sessionID: column.persistedClaudeRestore(foregroundProcess: process)?.sessionID,
            head: head, shownHead: GitHub.objectID(arguments["shownHead"]), askedAt: now
        ))
        answer("Nirux writes one line at your prompt when these checks end, passed or failed. Go on with other work, or end your "
            + "turn now, on a statement, not a question: don't wait for them awake."
            + (isOverBudget(caller) ? " Your task is past its space's week budget: the line waits until the user lets it go on." : ""), false)
    }

    /// The workspace whose read of the pull request is the latest.
    private func reader(of url: String) -> WorkspaceState? {
        workspaces.lazy.filter { !$0.isInactive && !$0.isClosing && $0.prInfo?.url == url }
            .max { ($0.pullRequestReadAt ?? 0) < ($1.pullRequestReadAt ?? 0) }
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
            let pullRequest = reader?.prInfo
            if let pullRequest, pullRequest.state == .open, mergeQueueHolds(pullRequest) { continue }
            for ask in entry.asks {
                let late = "Nirux hasn't seen the checks you waited for end: \(url). ci_status says where they stand."
                guard let line = pullRequest.flatMap({ ask.line($0, readAt: reader?.pullRequestReadAt ?? 0) }) ?? (ask.isLate(at: now) ? late : nil),
                      tell(ask, of: url, line, snapshot: snapshot, now: now), let reader, let pullRequest else { continue }
                let followed = pullRequestAgent(in: reader, snapshot: snapshot).flatMap { reader.columns[safe: $0.columnIndex]?.agentUUID }
                let signature = PRFollowUp.failureSignature(pullRequest)
                guard ask.agentUUID == followed, !signature.isEmpty else { continue }
                // One message for one failure: no round takes it too.
                prFollowUpCenter.file.update { store in
                    store.update(url, now: now) { $0.userFailures.append(signature) }
                }
            }
        }
    }

    /// Types `line`, which ends `ask`, and returns whether it did: not while
    /// the asker is past its budget or its prompt isn't free. One that is
    /// gone, or in another conversation, is told nothing.
    private func tell(_ ask: ChecksAsk, of url: String, _ line: String, snapshot: ProcessSnapshot, now: TimeInterval) -> Bool {
        func endAsk() {
            prFollowUpCenter.file.update { store in
                store.update(url, now: now) { entry in entry.asks.removeAll { $0 == ask } }
            }
        }
        guard let asker = workspaces.first(where: { $0.id == ask.workspaceID && !$0.isClosing }),
              let column = asker.columns.first(where: { $0.agentUUID == ask.agentUUID }) else {
            endAsk()
            return false
        }
        guard let pty = column.pty, let process = pty.foregroundProcess(snapshot: snapshot), let agent = process.interactiveAgent else {
            // It may be on its way back: a relaunch, the user's own quit.
            if ask.isLate(at: now) { endAsk() }
            return false
        }
        if let session = ask.sessionID, !column.runs(process, inClaudeSession: session) {
            endAsk()
            return false
        }
        let refusal = agent == .codex ? column.codexMissionRefusal(runningSince: now, snapshot: snapshot)
            : pty.missionPromptRefusal(runningSince: now, snapshot: snapshot, agent: agent, now: now)
        guard refusal == nil, !isOverBudget(asker) else { return false }
        endAsk()
        Self.followUpLogger.log("checks ask: \(line, privacy: .public)")
        tellProposer(NewTask.MissionParent(workspaceID: ask.workspaceID, agentUUID: ask.agentUUID), line)
        return true
    }
}
