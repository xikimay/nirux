import AppKit
import NiruxCore

// MARK: - The user's go for each merge, start and cleanup (docs/design/agreements.md)

extension NiruxShellView {
    static let agreementsTitle = "What You Agreed To…"
    /// The palette builds a view for each row.
    static let agreementsShown = 100

    /// Before the message reaches its agent, which may merge at once.
    func noteUserMessage(_ message: PtySession.UserMessage, toAgent agentUUID: String?, in workspace: WorkspaceState) {
        let place = Agreement.Note.Place(
            workspaceID: workspace.id, agentUUID: agentUUID, isLead: workspace.isLead, pullRequest: workspace.taskPullRequest
        )
        let question = message.question.map { asked(in: $0, of: workspace) }
        let note = Agreement.Note(at: message.at, message: message.text, place: place, question: question ?? .unknown)
        AgreementLog.shared.write([.note(note)], spaceID: workspace.profileID)
        followMergeWords(note, in: workspace)
        if !message.isClicked, message.text.map(Agreement.saysFullAutonomy) == true { openMorningRule(toldTo: agentUUID, in: workspace) }
    }

    /// The user's words on their way to an agent without its keyboard.
    func noteUserWords(toAgent agentUUID: String?, in workspace: WorkspaceState) {
        let message = PtySession.UserMessage(at: Date().timeIntervalSince1970, text: nil, question: nil)
        noteUserMessage(message, toAgent: agentUUID, in: workspace)
    }

    /// What a yes to `question` would merge, start or clean up.
    private func asked(in question: AgentStatusMachine.AskedQuestion, of workspace: WorkspaceState) -> Agreement.Question {
        guard let text = question.text else { return .somethingElse }
        let repository = workspace.gitHubRepository?.ownerAndName
        // Before `isYesNo`: a task's title may hold an open question's word.
        if let acts = Agreement.actsAsked(in: text, repository: repository) { return .toAct(acts) }
        let merges = question.isYesNo ? mergesAsked(in: text, repository: repository, since: question.since) : []
        return merges.isEmpty ? .somethingElse : .toMerge(merges)
    }

    private func mergesAsked(in question: String, repository: String?, since: TimeInterval) -> [Agreement.Version] {
        Agreement.mergesAsked(in: question).compactMap { asked in
            guard let repository = asked.repository ?? repository else { return nil }
            let pullRequest = Agreement.PullRequest(repository: repository, number: asked.number)
            let task = workspaces.first { !$0.isClosing && $0.taskPullRequest == pullRequest }
            return Agreement.Version(pullRequest, head: task?.headOnScreen(at: since))
        }
    }

    /// Nirux knows of no other head since.
    func isOnScreen(_ version: Agreement.Version, at time: TimeInterval) -> Bool {
        let task = workspaces.first { !$0.isClosing && $0.taskPullRequest == version.pullRequest }
        return version.head != nil && task?.headOnScreen(at: time) == version.head
    }

    /// The user's click on the queue, Start (yes) or Stop (no), or on its
    /// card, about these pull requests and their heads.
    static func noteQueueClick(
        _ word: Agreement.Word, _ pullRequests: [(number: Int, head: String?)], in repository: GitHubRepository, spaceID: String,
        onCard: Bool = false
    ) {
        let versions = pullRequests.map {
            Agreement.Version(Agreement.PullRequest(repository: repository.ownerAndName, number: $0.number), head: $0.head)
        }
        AgreementLog.shared.write([.note(.init(queueAt: Date().timeIntervalSince1970, word, versions, onCard: onCard))], spaceID: spaceID)
    }

    /// GitHub is about to be asked for these, or refused them. `awaySince`: see `Agreement.Intent`.
    static func noteMerges(
        _ merges: [MergeQueue.MergePart], bySetting: Set<Int>, isRefused: Bool, awaySince: TimeInterval? = nil, in repository: GitHubRepository,
        spaceID: String
    ) {
        let now = Date().timeIntervalSince1970
        AgreementLog.shared.write(merges.map { merge in
            let pullRequest = Agreement.PullRequest(repository: repository.ownerAndName, number: merge.number)
            return .intent(.init(
                at: now, pullRequest: pullRequest, heads: merge.heads, isRefused: isRefused, isAskedByTask: merge.isAskedByTask,
                isBySetting: bySetting.contains(merge.number), awaySince: awaySince
            ))
        }, spaceID: spaceID)
    }

    /// The queue saw these merged.
    func noteMerged(_ numbers: [Int], in key: MergeQueueKey) {
        let merged = numbers.map { Agreement.PullRequest(repository: key.repository.ownerAndName, number: $0) }
        AgreementLog.shared.write([.merged(at: Date().timeIntervalSince1970, merged)], spaceID: key.projectID)
        if catchUpState.followsLog { readRecaps() }
    }

    /// What the user writes a task online doesn't pass through here.
    static func noteOnlineTask(in spaceID: String) {
        AgreementLog.shared.write([.gap(at: Date().timeIntervalSince1970)], spaceID: spaceID)
    }

    // MARK: The list

    /// What the space's log holds at once, then with the merges GitHub
    /// lists since the last time. `recap`: what the card said merged, told once the list has it.
    func showAgreements(telling recap: [Agreement.Intent] = []) {
        let spaceID = activeProfileID, reading = startReading(spaceID)
        MergeQueueDriver.runOffMain({ reading.noted() }, then: { [weak self] noted in
            guard let self, let window else { return }
            makeCommandPaletteIfNeeded()
            guard let palette = commandPalette else { return }
            palette.actions = allowedRows(noted, isWhole: false, inSpace: spaceID) + agreementRows(noted, status: "Reading GitHub…")
            palette.show(relativeTo: window, placement: commandPalettePlacement)
            let showing = palette.showings
            MergeQueueDriver.runOffMain({ reading.withMerges(noted) }, then: { [weak self, weak palette] log, isWhole, status in
                guard let self else { return }
                palette?.refresh(allowedRows(log, isWhole: isWhole, inSpace: spaceID) + agreementRows(log, status: status), showing: showing)
                tell(recap.filter(log.lists), inSpace: spaceID)
                updateSidebar()
            })
        })
    }

    /// How to read a space's log, off the main thread.
    struct AgreementReading: Sendable {
        let spaceID: String
        let others: [String]
        let folders: [String]
        let readMerges: @Sendable (String, TimeInterval) -> (merges: [Agreement.Merge], failure: GitHub.CLI.Failure?)

        func noted() -> Agreement.Log { judge([], read: [], isWhole: false) }

        /// The log once GitHub's merges are in it, whether it has them all, and what the user should know of that read.
        func withMerges(_ noted: Agreement.Log) -> (log: Agreement.Log, isWhole: Bool, status: String?) {
            let repositories = DailyPass.repositories(from: folders.map { ($0, GitHubBaseRemote.read(at: $0)) })
            let answers = repositories.gitHub.compactMap { name, _ in
                noted.readsMerges(of: name).map { (name: name, read: readMerges(name, $0)) }
            }
            let failures = repositories.unread.flatMap(\.problems) + answers.compactMap(\.read.failure?.message)
            let log = judge(
                answers.flatMap(\.read.merges), read: answers.filter { $0.read.failure == nil }.map(\.name), isWhole: failures.isEmpty
            )
            if let failure = failures.first { return (log, false, "Couldn’t read every merge: \(failure)") }
            if repositories.gitHub.isEmpty { return (log, true, "No GitHub repository in this space: no merge to list") }
            return (log, true, log.judged.isEmpty ? "Nothing merged, started or cleaned up since Nirux began noting your answers" : nil)
        }

        private func judge(_ merges: [Agreement.Merge], read repositories: [String], isWhole: Bool) -> Agreement.Log {
            AgreementLog.shared.judge(
                merges, read: repositories, isWhole: isWhole, spaceID: spaceID, others: others, at: Date().timeIntervalSince1970
            )
        }
    }

    /// Before any verdict: what the user may have said to a task online is missing.
    func startReading(_ spaceID: String) -> AgreementReading {
        AgreementLog.shared.begin(spaceIDs: [spaceID])
        Set(workspaces.filter { $0.cloudTask != nil }.map(\.profileID)).forEach(Self.noteOnlineTask)
        return AgreementReading(
            spaceID: spaceID, others: profiles.map(\.id).filter { $0 != spaceID }, folders: mergeQueueFolders(of: spaceID),
            readMerges: sideEffects.readMerges
        )
    }

    /// What merges without asking now, and what each right let through. The row opens its switch.
    private func allowedRows(_ log: Agreement.Log, isWhole: Bool, inSpace spaceID: String) -> [PaletteAction] {
        let rights = hasTeam(inSpace: spaceID) ? mergeRights(inSpace: spaceID) : [], ends = rightEnds(inSpace: spaceID)
        let since = log.began.map { " since \(MergeRule.day(Date(timeIntervalSince1970: $0)))" } ?? ""
        return [MergeRight.leadStartsQueue, .tasksQueue].filter(rights.contains).map { right in
            let count = log.judged.count { $0.isBySetting && $0.isAskedByTask == (right == .tasksQueue) }
            let what = right == .tasksQueue ? "tasks queue their own pull request"
                : "the Lead starts the merge queue" + (rights.contains(.leadSkipsLocalReview) ? " without a local code review" : "")
            let merges = count == 0 ? "no merge" : count == 1 ? "1 merge" : "\(count) merges"
            return PaletteAction(
                icon: .symbol("gearshape"), title: "Allowed now: \(what)",
                subtitle: (ends[right].map { "Until \(MergeRule.time($0))" } ?? "Until you turn it off")
                    + (isWhole ? " · it let \(merges) through\(since)" : ""),
                shortcut: nil
            ) { [weak self] in
                self?.showSpaceSettings(profileID: spaceID, tab: .lead)
            }
        }
    }

    private func agreementRows(_ log: Agreement.Log, status: String?) -> [PaletteAction] {
        log.judged.sorted { $0.subject.at > $1.subject.at }.prefix(Self.agreementsShown).map { judged in
            PaletteAction(
                icon: .symbol(judged.symbol), title: judged.title,
                subtitle: judged.text(agent: agentName), shortcut: nil
            ) { [weak self] in
                self?.openAgreement(judged)
            }
        } + (status.map {
            [PaletteAction(icon: .symbol("info.circle"), title: $0, subtitle: "", shortcut: nil, keepsPaletteOpen: true) {}]
        } ?? [])
    }

    private func agentName(at place: Agreement.Note.Place?) -> String {
        if place?.isLead == true { return "the Lead" }
        return workspaces.first { $0.id == place?.workspaceID }.map { "“\($0.title)”" } ?? "an agent"
    }

    /// The agent it was said to, while it is still open, else the task, else the pull request.
    private func openAgreement(_ judged: Agreement.Judged) {
        let (workspaceID, url): (String?, String?) = switch judged.subject {
        case .merge(let merge, _, _, _): (nil, merge.url)
        case .act(let act): (act.workspaceID, act.url)
        }
        if let agentUUID = judged.note?.place?.agentUUID, let place = liveColumn(where: { $0.agentUUID == agentUUID }) {
            focusWorkspace(id: place.workspace.id, column: place.columnIndex)
        } else if let task = workspaces.first(where: { $0.id == workspaceID && !$0.isClosing }) {
            focusWorkspace(id: task.id)
        } else if let url = url.flatMap(URL.init(string:)) {
            sideEffects.openURL(url)
        } else {
            showToast("Nothing left to open: that task is closed.")
        }
    }
}

extension Agreement.Judged {
    fileprivate var isAskedByTask: Bool {
        if case .merge(_, _, isAskedByTask: true?, _) = subject { true } else { false }
    }

    /// A setting let it through, and no word of the user's answers for it.
    fileprivate var isBySetting: Bool {
        guard case .merge(_, _, _, isBySetting: true?) = subject else { return false }
        return verdict != .agreed && verdict != .refused
    }

    var symbol: String {
        switch (subject, verdict) {
        case _ where isBySetting: "gearshape"
        case (_, .agreed): "checkmark.circle"
        case (_, .changed): "arrow.triangle.2.circlepath"
        case (_, .unclear): "text.bubble"
        case (_, .refused): "hand.raised"
        case (.merge(_, isByQueue: false, _, _), .reused), (.merge(_, isByQueue: false, _, _), .none): "arrow.up.forward.circle"
        case (_, .reused), (_, .none): "circle.dashed"
        }
    }

    var title: String {
        switch subject {
        case .merge(let merge, _, _, _): "Merged #\(merge.pullRequest.number) \(merge.title)"
        case .act(let act) where act.state == .underway: "Cleanup of “\(act.title)”"
        case .act(let act): (act.kind == .start ? "Started" : "Cleaned up") + " “\(act.title)”"
        }
    }

    /// "You agreed 14:02 · merged 14:10 by the merge queue".
    func text(agent: (Agreement.Note.Place?) -> String, now: Date = Date()) -> String {
        func time(_ time: TimeInterval) -> String {
            let date = Date(timeIntervalSince1970: time)
            let isToday = Calendar.current.isDate(date, inSameDayAs: now)
            return date.formatted(date: isToday ? .omitted : .abbreviated, time: .shortened)
        }
        let said = note.map { time($0.at) } ?? ""
        let isClick = note?.place == nil
        let words = switch (subject, verdict) {
        case _ where isBySetting: "Allowed by your setting"
        case (.merge, .agreed) where isClick: "You agreed \(said) " + (note?.isOnCard == true ? "on Nirux’s card" : "in the merge queue’s sheet")
        case (.act(let act), .agreed) where isClick: act.kind == .start ? "You started it yourself" : "You cleaned it up yourself"
        case (_, .agreed): "You agreed \(said)"
        case (_, .changed): "Changed since your yes at \(said)"
        case (.merge, .unclear) where note == nil: "Nirux didn’t note every message while it was open"
        case (.act, .unclear) where note == nil: "Nirux can’t tell whether you asked for it"
        case (_, .unclear): isClick ? "You used the merge queue at \(said)" : "You wrote to \(agent(note?.place)) at \(said)"
        case (_, .refused): isClick && note?.isOnCard != true ? "You stopped the merge queue at \(said)" : "You said no at \(said)"
        case (_, .reused): "Your yes at \(said) was for something else"
        case (.merge(_, isByQueue: false, _, _), .none): "Nirux wasn’t asked"
        case (.merge, .none): "No agreement found"
        case (.act(let act), .none): "No word from you " + (act.kind == .start ? "in the day before" : "since the task began")
        }
        let then = verdict == .unclear || isBySetting ? nil : later.map { ", then wrote to \(agent($0.place)) at \(time($0.at))" }
        let end = switch subject {
        case .merge(let merge, let isByQueue, let isAskedByTask, _):
            (isAskedByTask == true ? "queued by its task · " : "") + "merged \(time(merge.mergedAt)) \(isByQueue ? "by" : "outside") the merge queue"
        case .act(let act) where act.state == .underway: "Nirux quit during it, at \(time(act.at))"
        case .act(let act): (act.kind == .start ? "started" : "cleaned up") + " \(time(act.at))"
        }
        return "\(words)\(then ?? "") · \(end)"
    }
}

extension WorkspaceState {
    /// The branch's pull request, the last one seen after a commit, which
    /// clears `prInfo` until GitHub is read again.
    private var branchPull: SessionPullRequests.Key? {
        if let prInfo { return SessionPullRequests.Key(prInfo.url, number: prInfo.number) }
        let seen = sessionPulls.filter { $0.space == profileID && $0.branch == gitContext?.branchName && !$0.status.isFinal }
        return seen.max { $0.date < $1.date }.flatMap { SessionPullRequests.Key($0.url) }
    }

    /// Its pull request's, else its folder's.
    fileprivate var gitHubRepository: GitHubRepository? { branchPull?.repository ?? gitContext?.upstreamRepository }

    /// The pull request of a task; a Lead's is nobody's.
    var taskPullRequest: Agreement.PullRequest? {
        guard !isLead else { return nil }
        return branchPull.map { Agreement.PullRequest(repository: $0.repository.ownerAndName, number: $0.number) }
    }

    fileprivate func headOnScreen(at time: TimeInterval) -> String? {
        let pushed = gitContext.flatMap { context in
            context.branchName.flatMap { GitRepositoryLayout.resolve(worktreeRoot: context.identity.repositoryRoot).remoteTrackingRef(of: $0) }
        }.map { Agreement.KnownHead($0.tip, at: $0.movedAt.timeIntervalSince1970) }
        let read = prInfo?.headRefOid.flatMap { head in pullRequestHeadReadAt.map { Agreement.KnownHead(head, at: $0) } }
        return Agreement.headOnScreen(askedAt: time, pushed: pushed, read: read)
    }
}
