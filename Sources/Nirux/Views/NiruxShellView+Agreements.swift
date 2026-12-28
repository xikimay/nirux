import AppKit
import NiruxCore

// MARK: - The user's go for each merge (docs/design/agreements.md)

extension NiruxShellView {
    static let agreementsTitle = "What You Agreed To…"
    /// The palette builds a view for each row.
    static let agreementsShown = 100

    /// Before the message reaches its agent, which may merge at once.
    func noteUserMessage(_ message: PtySession.UserMessage, toAgent agentUUID: String?, in workspace: WorkspaceState) {
        let place = Agreement.Note.Place(
            workspaceID: workspace.id, agentUUID: agentUUID, isLead: workspace.isLead, pullRequest: workspace.taskPullRequest
        )
        let asked = mergesAsked(in: message.question, of: workspace)
        // An answer to another question is none to a merge.
        let words = message.question != nil && asked.isEmpty ? nil : message.text
        AgreementLog.shared.write(.note(.init(at: message.at, message: words, place: place, asked: asked)), spaceID: workspace.profileID)
    }

    /// The user's words on their way to an agent without its keyboard.
    func noteUserWords(toAgent agentUUID: String?, in workspace: WorkspaceState) {
        let message = PtySession.UserMessage(at: Date().timeIntervalSince1970, text: nil, question: nil)
        noteUserMessage(message, toAgent: agentUUID, in: workspace)
    }

    /// The versions a yes to `question` would merge.
    private func mergesAsked(in question: AgentStatusMachine.AskedQuestion?, of workspace: WorkspaceState) -> [Agreement.Version] {
        guard let question, question.isYesNo, let text = question.text else { return [] }
        return Agreement.mergesAsked(in: text).compactMap { asked in
            guard let repository = asked.repository ?? workspace.gitHubRepository?.ownerAndName else { return nil }
            let pullRequest = Agreement.PullRequest(repository: repository, number: asked.number)
            let task = workspaces.first { !$0.isClosing && $0.taskPullRequest == pullRequest }
            return Agreement.Version(pullRequest, head: task?.headOnScreen(at: question.since))
        }
    }

    /// Start, on the queue's sheet: a yes to each pull request it listed.
    static func noteMergesConfirmed(_ entries: [MergeQueue.ConfirmedEntry], in repository: GitHubRepository, spaceID: String) {
        let versions = entries.map { entry in
            Agreement.Version(Agreement.PullRequest(repository: repository.ownerAndName, number: entry.number), head: entry.head)
        }
        AgreementLog.shared.write(.note(.init(confirmedAt: Date().timeIntervalSince1970, versions)), spaceID: spaceID)
    }

    /// See `MergeQueueController.onMerge`.
    static func noteMerges(_ merges: [(number: Int, heads: [String])], in repository: GitHubRepository, spaceID: String) {
        for merge in merges {
            let pullRequest = Agreement.PullRequest(repository: repository.ownerAndName, number: merge.number)
            let intent = Agreement.Intent(at: Date().timeIntervalSince1970, pullRequest: pullRequest, heads: merge.heads)
            AgreementLog.shared.write(.intent(intent), spaceID: spaceID)
        }
    }

    // MARK: The list

    /// What the space's log holds at once, then with the merges GitHub
    /// lists since the last time.
    func showAgreements() {
        let spaceID = activeProfileID
        let others = profiles.map(\.id).filter { $0 != spaceID }
        let folders = mergeQueueFolders(of: spaceID)
        let readMerges = sideEffects.readMerges
        AgreementLog.shared.begin(spaceIDs: [spaceID])
        MergeQueueDriver.runOffMain({ AgreementLog.shared.read(spaceID: spaceID, others: others) }, then: { [weak self] noted in
            guard let self, let window else { return }
            makeCommandPaletteIfNeeded()
            guard let palette = commandPalette else { return }
            palette.actions = agreementRows(noted, status: "Reading GitHub…")
            palette.show(relativeTo: window, placement: commandPalettePlacement)
            let showing = palette.showings
            MergeQueueDriver.runOffMain({
                Self.readAgreements(noted, folders: folders, readMerges: readMerges) { merges, repositories in
                    AgreementLog.shared.judge(
                        merges, read: repositories, spaceID: spaceID, others: others, at: Date().timeIntervalSince1970
                    )
                }
            }, then: { [weak self, weak palette] log, status in
                guard let self else { return }
                palette?.refresh(agreementRows(log, status: status), showing: showing)
            })
        })
    }

    /// The log once GitHub's merges are in it, and what the user should know of that read.
    nonisolated private static func readAgreements(
        _ noted: Agreement.Log, folders: [String],
        readMerges: (String, TimeInterval) -> Result<[Agreement.Merge], GitHub.CLI.Failure>,
        judge: ([Agreement.Merge], _ repositories: [String]) -> Agreement.Log
    ) -> (Agreement.Log, String?) {
        let repositories = DailyPass.repositories(from: folders.map { ($0, GitHubBaseRemote.read(at: $0)) })
        let answers = repositories.gitHub.compactMap { name, _ in
            noted.readsMerges(of: name).map { (name: name, merges: readMerges(name, $0)) }
        }
        let read = answers.filter { (try? $0.merges.get()) != nil }.map(\.name)
        let failures = repositories.unread.flatMap(\.problems) + answers.compactMap {
            if case .failure(let failure) = $0.merges { failure.message } else { nil }
        }
        let log = judge(answers.flatMap { (try? $0.merges.get()) ?? [] }, read)
        if let failure = failures.first { return (log, "Couldn’t read every merge: \(failure)") }
        if repositories.gitHub.isEmpty { return (log, "No GitHub repository in this space") }
        return (log, log.judged.isEmpty ? "No merge since Nirux began noting your answers" : nil)
    }

    private func agreementRows(_ log: Agreement.Log, status: String?) -> [PaletteAction] {
        log.judged.sorted { $0.merge.mergedAt > $1.merge.mergedAt }.prefix(Self.agreementsShown).map { judged in
            let place = judged.note?.place
            let agent = place?.isLead == true ? "the Lead" : workspaces.first { $0.id == place?.workspaceID }.map { "“\($0.title)”" }
            return PaletteAction(
                icon: .symbol(judged.verdict.symbol), title: "#\(judged.merge.pullRequest.number) \(judged.merge.title)",
                subtitle: judged.text(agent: agent ?? "an agent"), shortcut: nil
            ) { [weak self] in
                self?.openAgreement(judged)
            }
        } + (status.map {
            [PaletteAction(icon: .symbol("info.circle"), title: $0, subtitle: "", shortcut: nil, keepsPaletteOpen: true) {}]
        } ?? [])
    }

    /// The agent it was said to, while it is still open, else the pull request.
    private func openAgreement(_ judged: Agreement.Judged) {
        if let agentUUID = judged.note?.place?.agentUUID, let place = liveColumn(where: { $0.agentUUID == agentUUID }) {
            focusWorkspace(id: place.workspace.id, column: place.columnIndex)
        } else if let url = URL(string: judged.merge.url) {
            sideEffects.openURL(url)
        }
    }
}

extension Agreement.Verdict {
    var symbol: String {
        switch self {
        case .agreed: "checkmark.circle"
        case .changed: "arrow.triangle.2.circlepath"
        case .unclear: "text.bubble"
        case .refused: "hand.raised"
        case .reused, .none: "circle.dashed"
        }
    }
}

extension Agreement.Judged {
    /// "You agreed 14:02 · merged 14:10 by the merge queue".
    func text(agent: String, now: Date = Date()) -> String {
        func time(_ time: TimeInterval) -> String {
            let date = Date(timeIntervalSince1970: time)
            let isToday = Calendar.current.isDate(date, inSameDayAs: now)
            return date.formatted(date: isToday ? .omitted : .abbreviated, time: .shortened)
        }
        let said = note.map { time($0.at) } ?? ""
        let words = switch verdict {
        case .agreed: "You agreed \(said)" + (note?.place == nil ? " in the merge queue’s sheet" : "")
        case .changed: "Changed since your yes at \(said)"
        case .unclear: note == nil ? "Nirux didn’t note every message while it was open" : "You wrote to \(agent) at \(said)"
        case .refused: "You said no at \(said)"
        case .reused: "Your yes at \(said) was for another merge"
        case .none: "No agreement found"
        }
        return "\(words) · merged \(time(merge.mergedAt)) \(isByQueue ? "by" : "outside") the merge queue"
    }
}

private extension WorkspaceState {
    /// Its pull request's, else its folder's.
    var gitHubRepository: GitHubRepository? {
        prInfo.flatMap { GitHubRepository(pullRequestURL: $0.url) } ?? gitContext?.upstreamRepository
    }

    /// The pull request of a task; a Lead's is nobody's.
    var taskPullRequest: Agreement.PullRequest? {
        guard !isLead, let prInfo, let gitHubRepository else { return nil }
        return Agreement.PullRequest(repository: gitHubRepository.ownerAndName, number: prInfo.number)
    }

    func headOnScreen(at time: TimeInterval) -> String? {
        let pushed = gitContext.flatMap { context in
            context.branchName.flatMap { GitRepositoryLayout.resolve(worktreeRoot: context.identity.repositoryRoot).remoteTrackingRef(of: $0) }
        }.map { Agreement.KnownHead($0.tip, at: $0.movedAt.timeIntervalSince1970) }
        let read = prInfo?.headRefOid.flatMap { head in pullRequestReadAt.map { Agreement.KnownHead(head, at: $0) } }
        return Agreement.headOnScreen(askedAt: time, pushed: pushed, read: read)
    }
}
