import AppKit

// MARK: - An agent that waits for its checks (ChecksAsk)

extension NiruxShellView {
    /// ci_status called with `wait` hands the wait over, or, `seen`, takes it
    /// back: the agent read itself how the checks ended.
    func noteChecksAsk(_ request: LeadChannel.Request, answer: LeadAnswer) {
        let arguments = request.argumentObject
        guard let caller = workspaces.first(where: { $0.id == request.workspaceID && !$0.isClosing }),
              let column = caller.columns.first(where: { $0.agentUUID == request.agentUUID }),
              let url = LeadTools.string(arguments, "url"), let head = GitHub.objectID(arguments["head"])
        else { return answer("Nirux can't tell which agent asks, or about what.", true) }
        let now = Date().timeIntervalSince1970
        let ask = ChecksAsk(workspaceID: caller.id, agentUUID: request.agentUUID, head: head, askedAt: now)
        func replaceAsk(with new: [ChecksAsk]) {
            prFollowUpCenter.updateEntry(url, space: caller.profileID, now: now, open: openPullRequests) { entry in
                entry.asks = entry.asks.filter { $0.agentUUID != ask.agentUUID } + new
            }
        }
        if arguments["seen"] as? Bool == true {
            replaceAsk(with: [])
            return answer("Taken back.", false)
        }
        let snapshot = ProcessSnapshot()
        guard column.pty?.foregroundProcess(snapshot: snapshot)?.interactiveAgent?.receivesMissionMessages == true,
              !column.runsUnprovableCodex(snapshot: snapshot)
        else { return answer("Nirux can't write to this agent's prompt.", true) }
        // One just opened isn't read yet: its branch says whose it is.
        let branch = LeadTools.string(arguments, "branch")
        guard workspaces.contains(where: { workspace in
            !workspace.isInactive && !workspace.isClosing
                && (workspace.prInfo?.url == url || (workspace === caller && branch != nil && workspace.gitBranch == branch))
        }) else { return answer("No workspace of Nirux's is on that pull request.", true) }
        replaceAsk(with: [ask])
        answer("Nirux writes one line at your prompt when these checks end, passed or failed. Go on with other work, or end your "
            + "turn now, on a statement, not a question: don't wait for them awake."
            + (isOverBudget(caller) ? " Your task is past its space's week budget: the line waits until the user lets it go on." : ""), false)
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
    /// ended, each once. Held while its turn goes on, past its budget, and
    /// while a merge queue holds the pull request: the queue drops one whose
    /// agent works.
    func tellAskers(of pullRequest: PRInfo, readIn workspace: WorkspaceState, snapshot given: ProcessSnapshot?) {
        guard let asks = prFollowUpCenter.file.value.pullRequests[pullRequest.url]?.asks, !asks.isEmpty,
              let readAt = workspace.pullRequestReadAt
        else { return }
        let now = Date().timeIntervalSince1970
        let snapshot = given ?? ProcessSnapshot()
        for ask in asks {
            let asker = workspaces.first { $0.id == ask.workspaceID && !$0.isClosing }
            let column = asker?.columns.first { $0.agentUUID == ask.agentUUID }
            var words: String?
            if let asker, let column {
                switch ask.step(pullRequest, readAt: readAt) {
                case .wait: continue
                case .drop: break
                case .tell(let text):
                    guard !mergeQueueHolds(pullRequest), !isOverBudget(asker), isTurnOver(in: column, snapshot: snapshot, now: now)
                    else { continue }
                    words = text
                }
            }
            let signature = PRFollowUp.failureSignature(pullRequest)
            prFollowUpCenter.updateEntry(pullRequest.url, space: workspace.profileID, now: now, open: openPullRequests) { entry in
                entry.asks.removeAll { $0 == ask }
                // One message for one failure: no round takes it too.
                if words != nil, asker === workspace, !signature.isEmpty, !entry.userFailures.contains(signature) {
                    entry.userFailures.append(signature)
                }
            }
            Self.followUpLogger.log("#\(pullRequest.number, privacy: .public) checks ask: \(words ?? "dropped", privacy: .public)")
            if let words { tellProposer(NewTask.MissionParent(workspaceID: ask.workspaceID, agentUUID: ask.agentUUID), words) }
        }
    }

    /// Its agent runs, its turn over. What else holds its prompt (a draft, a
    /// dialog) holds the line as any notice.
    private func isTurnOver(in column: ColumnState, snapshot: ProcessSnapshot, now: TimeInterval) -> Bool {
        guard let pty = column.pty, let agent = pty.foregroundProcess(snapshot: snapshot)?.interactiveAgent else { return false }
        let refusal = agent == .codex ? column.codexMissionRefusal(runningSince: now, snapshot: snapshot)
            : pty.missionPromptRefusal(runningSince: now, snapshot: snapshot, agent: agent, now: now)
        return refusal != .working && refusal != .verdict
    }
}
