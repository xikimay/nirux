import AppKit

// What Nirux reads around the tasks shown. What became of a pull request is noted in its task's journal; the rest is
// only drawn.
extension ProductRegisterView {
    /// When GitHub is asked about the pull requests no open session follows.
    struct LookUps {
        static let interval: TimeInterval = 60

        /// Those the ledger keeps of each session.
        var past: [String: [AgentSessionRecord.PullRequest]] = [:]
        /// Far away while GitHub is asked.
        var next: Date = .distantPast
    }

    func reading(_ item: Item) -> Item.Reading {
        item.reading(.init(
            sessions: item.sessions.compactMap { sessions[$0.id]?.standing }, pullRequests: pullRequests(item),
            isPlanned: day?.line(item.dayID)?.isChecked == false, awaited: register.outstanding(for: item).first?.reference
        ))
    }

    /// The news of its pull requests: from its open sessions, from the nightlies, and what GitHub just `found`. That
    /// answer is noted at once and not kept: a session may say more since.
    func pullRequests(_ item: Item, found: [String: MergeWait.LookedUp] = [:]) -> [Item.Evidence.PullRequest] {
        func isCarried(_ url: String, _ mergedAt: Date?) -> Bool {
            shell?.changelogStore?.carries(pullRequestAt: url, mergedAt: mergedAt) == true
        }
        let live = item.sessions.compactMap { sessions[$0.id]?.pullRequest }
        let asked = asksAbout(item).subtracting(live.map(\.url)).sorted().compactMap { url in
            found[url].flatMap { Item.Evidence.PullRequest($0, at: url, isCarried: isCarried(url, $0.mergedAt)) }
        }
        let shipped = item.pullRequests.filter { $0.standing == .merged && isCarried($0.url, $0.mergedAt) }
            .map { Item.Evidence.PullRequest(number: $0.number, url: $0.url, state: .carried, mergedAt: $0.mergedAt) }
        return live.map { .init($0, isCarried: isCarried($0.url, $0.mergedAt.map(Date.init(timeIntervalSince1970:)))) } + asked + shipped
    }

    /// Its pull requests that may still move: a merge is final.
    private func asksAbout(_ item: Item) -> Set<String> {
        Set(item.pullRequests.map(\.url) + pastPullRequests(item).map(\.url)).subtracting(item.pullRequests.filter(\.isMerged).map(\.url))
    }

    /// Each of its pull requests with its state: those the journal doesn't have yet, as the ledger kept them.
    func shownPullRequests(_ item: Item) -> [(number: Int, url: String, state: String)] {
        let news = Dictionary(pullRequests(item).map { ($0.url, $0.state.word) }) { $1 }
        let noted = item.pullRequests.map { ($0.number, $0.url, news[$0.url] ?? $0.standing.rawValue.capitalized) }
        let others = Dictionary(pastPullRequests(item).map { ($0.url, $0) }) { $1 }.values
            .filter { past in !noted.contains { $0.1 == past.url } }
        return noted + others.sorted { $0.url < $1.url }.map { ($0.number, $0.url, $0.state.capitalized) }
    }

    func pastPullRequests(_ item: Item) -> [AgentSessionRecord.PullRequest] {
        item.sessions.flatMap { lookUps.past[$0.id] ?? [] }
    }

    /// Whether the nightlies come from the repository of one of its pull requests.
    func canWaitForANightly(_ item: Item) -> Bool {
        item.pullRequests.contains { shell?.changelogStore?.carries(pullRequestAt: $0.url) != nil }
    }

    /// Notes in each journal what became of its pull requests. What can't be saved isn't shown either.
    func notePullRequests(found: [String: MergeWait.LookedUp] = [:]) {
        let at = Date()
        func settle(_ register: inout ProductRegister) throws {
            for item in register.items where !item.isDropped { try register.settle(item.id, pullRequests(item, found: found), at: at) }
        }
        do {
            var settled = register
            try settle(&settled)
            guard settled != register else { return }
            accept(try store.update(settle))
            unsaved = nil
        } catch {
            let reason = error.localizedDescription
            if unsaved != reason { shell?.showToast(reason, tone: .error) }
            unsaved = reason
        }
    }

    /// Asks GitHub about the pull requests that may have moved with no session open to follow them.
    func lookUpPullRequests(at date: Date = Date()) {
        guard let shell, date >= lookUps.next, lookUps.next == .distantPast || shell.sideEffects.appIsActive() else { return }
        let records = shell.sessionLedger.sessions(inSpace: space.id, matching: .init(pullRequest: .with, includesUnprompted: true))
        lookUps.past = Dictionary(grouping: records.filter { $0.workspaceID != nil }) { $0.workspaceID ?? "" }
            .mapValues { $0.compactMap(\.pullRequest) }
        let tasks = register.items.filter { !$0.isClosed }
        let asked = Set(tasks.flatMap(asksAbout)).subtracting(sessions.values.compactMap(\.pullRequest?.url))
        let waitsForANightly = tasks.contains { task in task.isMerged && task.brief.criteria.contains { $0.means == .nightly && !task.holds($0) } }
        if waitsForANightly { shell.changelogStore?.refresh() }
        lookUps.next = .distantFuture
        NiruxShellView.offMain({ [lookUp = shell.mergeWaitLookUp] in
            asked.reduce(into: [String: MergeWait.LookedUp]()) { found, url in
                if case .success(let pullRequest?) = lookUp(url) { found[url] = pullRequest }
            }
        }) { [weak self] found in
            guard let self, self.shell?.productRegister === self else { return }
            lookUps.next = Date().addingTimeInterval(LookUps.interval)
            notePullRequests(found: found)
            rebuild(reveal: false)
        }
    }

    /// How long, up to a day; then the day itself.
    static func clock(since date: Date) -> String {
        let elapsed = Date().timeIntervalSince(date)
        return elapsed < 86_400 ? elapsed.shortDuration : date.formatted(date: .abbreviated, time: .omitted)
    }

    static func tone(of state: Item.Reading.State) -> NSColor {
        switch state {
        case .delivered: Theme.Color.success
        case .needsUser: Theme.Color.waiting
        case .failed: Theme.Color.error
        case .working, .yours: Theme.Color.accent
        case .dropped, .waiting, .ready, .unattended: Theme.Color.textSecondary
        }
    }
}

extension ProductTask.Evidence.PullRequest.State {
    var word: String {
        switch self {
        case .open: "Open"
        case .checksRunning: "Checks running"
        case .readyToMerge: "Ready to merge"
        case .conflicts: "Conflicts"
        case .checksFailed(let check): "\(check) failed"
        case .merged: "Merged"
        case .carried: "In a nightly"
        case .closed: "Closed"
        }
    }
}

extension ProductTask.Evidence.PullRequest {
    init(_ info: PRInfo, isCarried: Bool) {
        let state: State = switch info.state {
        case .merged: isCarried ? .carried : .merged
        case .closed: .closed
        case .open:
            if info.mergeable == "CONFLICTING" {
                .conflicts
            } else if info.ciStatus == "FAILURE" {
                .checksFailed(info.checks.first { $0.result == .failure }?.name ?? "A check")
            } else if info.ciStatus == "PENDING" {
                .checksRunning
            } else {
                info.mergeStateStatus == "CLEAN" && !info.isDraft ? .readyToMerge : .open
            }
        }
        self.init(number: info.number, url: info.url, state: state, mergedAt: info.mergedAt.map(Date.init(timeIntervalSince1970:)))
    }

    /// `url` is the one asked about: a renamed repository answers with another. Nil for a state Nirux doesn't know.
    init?(_ found: MergeWait.LookedUp, at url: String, isCarried: Bool) {
        guard let standing = found.state else { return nil }
        let state: State = switch standing {
        case .open: .open
        case .closed: .closed
        case .merged: isCarried ? .carried : .merged
        }
        self.init(number: found.number, url: url, state: state, mergedAt: found.mergedAt)
    }
}

extension ProductTask.Evidence.Session {
    /// A session as its agents read: one that asks comes before one that failed, as in the reading.
    init(title: String, agents: [NiruxShellView.AgentReading]) {
        let (state, since): (State, TimeInterval?) = if let asking = agents.first(where: \.needsUser) {
            (.needsUser(question: asking.dialog.map { "\(title) · \($0)" } ?? ""), asking.since)
        } else if let failed = agents.first(where: { $0.failure != nil }), let failure = failed.failure {
            (.failed("\(failed.name) \(failure)"), failed.since)
        } else {
            agents.contains { $0.status == .working }
                ? (.working, agents.filter { $0.status == .working }.compactMap(\.since).min()) : (.idle, nil)
        }
        self.init(title: title, state: state, since: since.map(Date.init(timeIntervalSince1970:)))
    }
}
