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
            workspaceID: caller.id, agentUUID: request.agentUUID, sessionID: conversation(of: column, foreground: process),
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
            entry.asks.contains { !$0.isLate(at: now) && line(for: $0, readIn: reader(of: url)) == nil }
        }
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
                guard let asker = workspaces.first(where: { $0.id == ask.workspaceID && !$0.isClosing }),
                      let column = asker.columns.first(where: { $0.agentUUID == ask.agentUUID }) else {
                    end(ask, of: url, now: now)
                    continue
                }
                let read = line(for: ask, readIn: reader)
                let late = "Nirux hasn't seen the checks you waited for end: \(url). ci_status says where they stand."
                guard let line = read ?? (ask.isLate(at: now) ? late : nil), !isQueued, !isOverBudget(asker),
                      let process = column.pty?.foregroundProcess(snapshot: snapshot) else { continue }
                let current = conversation(of: column, foreground: process)
                if let sessionID = ask.sessionID, !(current.map { $0 == sessionID } ?? process.arguments.contains(sessionID)) {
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
                tellProposer(NewTask.MissionParent(workspaceID: ask.workspaceID, agentUUID: ask.agentUUID), line)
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
