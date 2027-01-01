import AppKit

// What Nirux reads around the tasks shown. What became of a pull request is noted in its task's journal; the rest is
// only drawn.
extension ProductRegisterView {
    /// When GitHub is asked about the pull requests no open session follows.
    struct LookUps {
        static let interval: TimeInterval = 60

        /// Those the ledger keeps of each session.
        var past: [String: [AgentSessionRecord.PullRequest]] = [:]
        var openedAt: Date?
        /// Far away while GitHub is asked.
        var next: Date = .distantPast
    }

    func reading(_ item: Item) -> Item.Reading {
        item.reading(.init(
            sessions: item.sessions.compactMap { sessions[$0.id]?.standing }, pullRequests: pullRequests(item),
            isPlanned: day?.line(item.dayID)?.isChecked == false, awaited: register.outstanding(for: item).first?.reference
        ))
    }

    var observations: ProductEvidence {
        ProductEvidence(live: sessions.compactMapValues(\.pullRequest), past: lookUps.past)
    }

    func pullRequests(_ item: Item, news: ProductEvidence.News = .init()) -> [Item.Evidence.PullRequest] {
        observations.pulls(item, changelog: shell?.changelogStore, news: news)
    }

    /// Each of its pull requests with its state: those the journal doesn't have yet, as the ledger kept them.
    func shownPullRequests(_ item: Item) -> [(number: Int, url: String, state: String)] {
        let news = Dictionary(pullRequests(item).map { ($0.url, $0.state.word) }) { $1 }
        let noted = item.pullRequests.map {
            ($0.number, $0.url, $0.standing == .carried ? "In a nightly" : news[$0.url] ?? $0.standing.rawValue.capitalized)
        }
        let others = Dictionary(observations.history(item).map { ($0.url, $0) }) { $1 }.values
            .filter { past in !noted.contains { $0.1 == past.url } }
        return noted + others.sorted { $0.url < $1.url }.map { ($0.number, $0.url, $0.state.capitalized) }
    }

    /// Whether the nightlies come from the repository of one of its pull requests.
    func canWaitForANightly(_ item: Item) -> Bool {
        item.pullRequests.contains { shell?.changelogStore?.carries(pullRequestAt: $0.url) != nil }
    }

    /// Notes in each journal what became of its pull requests. What can't be saved isn't shown either.
    func notePullRequests(news: ProductEvidence.News = .init()) {
        let at = Date()
        func settle(_ register: inout ProductRegister) throws {
            for item in register.items where !item.isDropped { try register.settle(item.id, pullRequests(item, news: news), at: at) }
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
        lookUps.past = shell.productHistory(in: space.id)
        let tasks = register.items.filter { !$0.isClosed }
        var snapshot = observations
        if lookUps.openedAt == nil { lookUps.openedAt = date }
        snapshot.openedAt = lookUps.openedAt
        lookUps.next = .distantFuture
        shell.readProductEvidence(tasks, snapshot: snapshot, at: date) { [weak self] news in
            guard let self, self.shell?.productRegister === self else { return }
            lookUps.next = Date().addingTimeInterval(LookUps.interval)
            notePullRequests(news: news)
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

extension ProductRegisterView {
    func drawEvidence(_ item: Item, at top: CGFloat, width: CGFloat) -> CGFloat {
        var y = top
        let page = inspector.page
        func link(_ title: String, _ url: URL, primary: Bool = false) {
            let frame = NSRect(x: 20, y: y, width: width, height: 24)
            let button = page.button(title, frame, kind: primary ? .secondary : .quiet, small: !primary) { [weak self] in
                self?.shell?.sideEffects.openURL(url)
            }
            button.lineBreakMode = .byTruncatingTail
            button.toolTip = "\(title)\n\(url.absoluteString)"
            y += 26
        }
        for pull in shownPullRequests(item) {
            guard let url = URL(string: pull.url), url.scheme == "https" else { continue }
            let repository = url.deletingLastPathComponent().deletingLastPathComponent()
            link("↗  \(repository.lastPathComponent) #\(pull.number)  ·  \(pull.state)", url, primary: true)
            guard let noted = item.pullRequests.first(where: { $0.url == pull.url }) else { continue }
            if let sha = GitHub.objectID(noted.head) {
                let commit = repository.appendingPathComponent("commit/\(sha)")
                let short = String(sha.prefix(8))
                let empty = item.isClosed || item.checkDates[pull.url] != nil ? "No CI reported" : "CI not read yet"
                link(noted.tests.isEmpty ? "\(short)  ·  \(empty)" : short, commit)
                for test in noted.tests {
                    let target = test.run.map { repository.appendingPathComponent("actions/runs/\($0)") } ?? commit
                    link("\(test.result.rawValue.capitalized)  ·  \(test.name)", target)
                }
            }
            if let build = noted.build {
                page.button("Build \(build)  ›", NSRect(x: 20, y: y, width: width, height: 22), small: true) { [weak self] in
                    self?.shell?.showWhatsNewWindow()
                }
                y += 26
            }
            y += 7
        }
        return y
    }
}
