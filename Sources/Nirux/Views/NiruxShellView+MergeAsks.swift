import AppKit
import NiruxCore

// MARK: - The card of queue_merge, where the space keeps the Start for the user

/// A line of a merge card: a pull request at the head it shows.
struct MergeVersion: Hashable, Sendable {
    let number: Int
    let head: String

    init(_ entry: MergeQueue.ConfirmedEntry) { (number, head) = (entry.number, entry.head) }

    /// Nil for what no card of Nirux's wrote.
    init?(line: String) {
        let parts = line.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, let number = Int(parts[0]), number > 0, let head = GitHub.objectID(String(parts[1])) else { return nil }
        (self.number, self.head) = (number, head)
    }

    var line: String { "\(number)@\(head)" }

    static func names(_ versions: [MergeVersion]) -> String {
        versions.map { "#\($0.number) at \(WorktreeCleanup.short($0.head))" }.joined(separator: ", ")
    }
}

/// The yeses of this run that a queue uses, and those no merge used: they
/// stand for their versions, without another card, until the user's no.
struct MergeYeses {
    private struct Yes {
        var heads: Set<String>
        /// The card, with this line alone.
        let card: AskCard
    }

    private var lent: [MergeQueueKey: [Int: Yes]] = [:]
    private var given: [MergeQueueKey: [Int: Yes]] = [:]

    /// A queue starts with what `card` agreed to.
    mutating func lend(_ card: AskCard, to key: MergeQueueKey) {
        let yeses = Self.yeses(card)
        lent[key, default: [:]].merge(yeses) { $1 }
        yeses.keys.forEach { given[key]?[$0] = nil }
    }

    /// Nothing used it.
    mutating func give(_ card: AskCard, in key: MergeQueueKey) {
        let yeses = Self.yeses(card)
        given[key, default: [:]].merge(yeses) { $1 }
        yeses.keys.forEach { lent[key]?[$0] = nil }
    }

    /// GitHub refused the merge of these, their heads with the queue's own
    /// updates on top.
    mutating func giveBack(_ merges: [(number: Int, heads: [String])], in key: MergeQueueKey) {
        for merge in merges {
            guard var yes = lent[key]?.removeValue(forKey: merge.number), !yes.heads.isDisjoint(with: merge.heads) else { continue }
            yes.heads.formUnion(merge.heads)
            given[key, default: [:]][merge.number] = yes
        }
    }

    /// The user's no to these; nil: to all of the queue.
    mutating func takeBack(_ numbers: [Int]?, in key: MergeQueueKey) {
        guard let numbers else { return (lent[key], given[key]) = (nil, nil) }
        for number in numbers {
            lent[key]?[number] = nil
            given[key]?[number] = nil
        }
    }

    func covers(_ card: AskCard, in key: MergeQueueKey) -> Bool {
        card.lines.allSatisfy { line in
            guard let version = MergeVersion(line: line.id), let yes = given[key]?[version.number], yes.heads.contains(version.head),
                  let agreed = yes.card.lines.first else { return false }
            return yes.card.option == card.option && yes.card.terms == card.terms && Set(card.warnings).isSubset(of: yes.card.warnings)
                && Set(line.warnings).isSubset(of: agreed.warnings)
        }
    }

    private static func yeses(_ card: AskCard) -> [Int: Yes] {
        card.lines.reduce(into: [:]) { yeses, line in
            guard let version = MergeVersion(line: line.id) else { return }
            var alone = card
            alone.lines = [line]
            yeses[version.number] = Yes(heads: [version.head], card: alone)
        }
    }
}

struct MergeAsks {
    var yeses = MergeYeses()
    /// When a waiting ask's pull requests were last read on GitHub, by ask,
    /// and last tried to.
    var readAt: [String: TimeInterval] = [:]
    var triedAt: [String: TimeInterval] = [:]
    /// What waits for the end of a queue's read under way: a click never
    /// fails for it.
    var afterRead: [MergeQueueKey: [() -> Void]] = [:]
}

/// Where a merge card's pull requests are queued.
struct MergeAskPlace {
    let controller: MergeQueueController
    let board: ProjectBoardController
    let section: BoardSections.Section
    let settings: BoardConfig.QueueSettings

    @MainActor var key: MergeQueueKey { controller.key }
}

/// The pull requests of a merge card as GitHub has them now.
enum MergeAskReading {
    case ready(MergeQueue.Confirmation, AskCard)
    /// Merged or closed: these.
    case gone(Set<Int>)
    /// None goes, and why.
    case cannot(String)
}

extension NiruxShellView {
    nonisolated static let mergeAskKind = "merge"
    /// Between two reads of GitHub for a card that waits.
    private static let mergeAskReadInterval: TimeInterval = 60

    var mergeAskSubject: AskSubject {
        AskSubject(
            answered: { [weak self] ask, card in self?.mergeAnswered(ask, card) },
            news: Self.mergeNews,
            follow: { [weak self] ask, card in self?.followMergeAsk(ask, card) },
            review: { [weak self] ask, card in self?.reviewMergeAsk(ask, card) }
        )
    }

    // MARK: queue_merge

    /// Reads `numbers` as the sheet does, then asks the user on a card; a yes
    /// they gave these versions and nothing used yet goes on without one.
    func askToMerge(
        _ numbers: [Int], cadence: MergeQueue.Cadence, at place: MergeAskPlace, for parent: NewTask.MissionParent, again: Bool,
        orSheet openSheet: @escaping () -> Void, answer: @escaping LeadAnswer
    ) {
        let spaceID = place.controller.projectID, repository = place.settings.repository
        let isRead = readMergeAsk(numbers, cadence: cadence, at: place) { [self] reading in
            guard isSpaceLead(parent, spaceID: spaceID) else { return answer("This terminal no longer belongs to the space’s Lead.", true) }
            guard case let .ready(confirmation, card) = reading else {
                let why = switch reading {
                case .cannot(let reason): reason
                case .gone(let gone): Self.goneText(gone)
                case .ready: ""
                }
                return answer("The user wasn’t asked. \(why)", true)
            }
            let named = MergeVersion.names(confirmation.entries.map(MergeVersion.init))
            if mergeAsks.yeses.covers(card, in: place.key) {
                if let refusal = startAgreed(confirmation, card, at: place) {
                    return answer("The user agreed to these versions already, but nothing merged. \(refusal)", true)
                }
                return answer("The user agreed to these versions already: \(Self.queueName(confirmation)) has \(named). \(Self.endComes)", false)
            }
            let waits = "End your turn now, don't wait awake: a \(MissionPromptText.prefix) line brings their answer, whenever it comes."
            switch openAsk(card, by: Ask.Asker(workspaceID: parent.workspaceID, agentUUID: parent.agentUUID), inSpace: spaceID, again: again) {
            case .asked(let replaced):
                let dropped = replaced.compactMap(MergeVersion.init(line:)).filter { !numbers.contains($0.number) }
                answer("The user is asked, on a card in Nirux, to merge \(named) of \(repository). "
                    + (confirmation.isDryRun ? "This build makes no merges: their yes starts a dry run. " : "")
                    + (dropped.isEmpty ? "" : "It took the place of the card about \(MergeVersion.names(dropped)), no longer asked: "
                        + "one call names all you want merged. ") + waits, false)
            case .alreadyAsked:
                answer("The user is asked already about \(repository). " + waits, false)
            case .beingAnswered(let lines):
                answer("The user wasn’t asked: they just answered the card about "
                    + "\(MergeVersion.names(lines.compactMap(MergeVersion.init(line:)))), which Nirux is acting on. "
                    + "End your turn, and call queue_merge again once a line says what came of it.", true)
            case let .refused(lines, at):
                let day = Date(timeIntervalSince1970: at).formatted(date: .abbreviated, time: .shortened)
                answer("The user said no to \(MergeVersion.names(lines.compactMap(MergeVersion.init(line:)))) (\(day)): they weren’t asked again. "
                    + "Leave it out. A new head may be asked; this one only with ask_again: true, once the user brings it up.", true)
            case .noCard(let reason):
                NiruxDebugLog.log("Merge ask: no card, the sheet instead: \(reason)")
                openSheet()
            }
        }
        if !isRead { answer(Self.queuePreflightUnderWay, true) }
    }

    /// The queue's preflight, then its card. All of them go, or none: the
    /// card asks for what it shows. False while another read runs.
    /// `asked`: all its card asked about, when `numbers` are fewer.
    private func readMergeAsk(
        _ numbers: [Int], of asked: [Int]? = nil, cadence: MergeQueue.Cadence, at place: MergeAskPlace,
        then completion: @escaping @MainActor (MergeAskReading) -> Void
    ) -> Bool {
        let controller = place.controller
        return readQueuePreflight(
            controller, board: place.board, section: place.section, settings: place.settings, numbers: numbers, cadence: cadence
        ) { [self] reading, problem in
            let closed = Set(reading.candidates.filter { $0.pullRequest?.isOpen == false }.map(\.number))
            guard closed.isEmpty else {
                controller.pruneSelection(closed: closed)
                return completion(.gone(closed))
            }
            var confirmation = MergeQueue.confirmation(reading)
            if let problem = problem ?? mergeAskProblem(numbers, of: asked, cadence: cadence, in: controller)
                ?? confirmation.excluded.first.map({ "#\($0.number): \($0.reason)" })
                ?? confirmation.refusals.first ?? confirmation.refusal(for: cadence) {
                return completion(.cannot(problem))
            }
            if controller.takesAdditions {
                confirmation.joinRunningTrain()
                if let refusal = controller.refusal(adding: confirmation.entries, settings: place.settings) {
                    return completion(.cannot(refusal.message))
                }
            } else {
                confirmation.select(cadence)
            }
            guard confirmation.canStart, confirmation.entries.map(\.number) == numbers else {
                return completion(.cannot("Nirux couldn’t read them all on GitHub."))
            }
            completion(.ready(confirmation, Self.mergeCard(confirmation, leaving: controller.resumableTrain)))
        }
    }

    /// What of the queue itself is in the way: a list the user prepared, but
    /// for the very one the card asked about.
    private func mergeAskProblem(
        _ numbers: [Int], of asked: [Int]?, cadence: MergeQueue.Cadence, in controller: MergeQueueController
    ) -> String? {
        let repository = controller.queueRepository
        if controller.runsElsewhere { return "Another Nirux runs \(repository.ownerAndName)’s merge queue." }
        if controller.takesAdditions, cadence == .train { return nil }
        if controller.isRunning || controller.isRepositoryBusy(repository) { return "\(repository.ownerAndName)’s merge queue is running." }
        let list = controller.selection(for: repository)
        guard !controller.nextList.isLeads, list != numbers, list != asked else { return nil }
        return "Another list is prepared on the Board (" + list.map { "#\($0)" }.joined(separator: ", ") + "): it stays as it is."
    }

    /// Nirux's words: of the pull requests, their titles alone aren't.
    /// `left`: a train that waits to be resumed, whose place this takes.
    nonisolated static func mergeCard(_ confirmation: MergeQueue.Confirmation, leaving left: MergeQueue.Train? = nil) -> AskCard {
        let settings = confirmation.settings, items = confirmation.items, isOne = items.count == 1
        let title = { (item: MergeQueue.Confirmation.Item) in
            "#\(item.entry.number)" + (item.title.flatMap { AgentText.clean($0, maxLength: 200) }.map { " " + $0 } ?? "")
        }
        let how = switch confirmation.cadence {
        case .train where confirmation.joinsRunningTrain: ", with the train after the one running"
        case _ where isOne: ""
        case .train: ", in one train"
        case .standard, .batchPostMerge: ", one after the other"
        case .expressDisjoint: ", all at once"
        }
        let then = settings.postMergeWorkflow.map { ", then \($0)" + (confirmation.cadence == .standard && !isOne ? " after each" : "") }
        return AskCard(
            subject: Ask.Subject(kind: mergeAskKind, scope: settings.gitHubRepository.ownerAndName), option: confirmation.cadence.toolArgument,
            verb: "wants to merge", question: isOne ? "Merge \(items.map(title).joined())?" : "Merge \(items.count) pull requests?",
            text: "Into \(settings.baseBranch) of \(settings.repository)\(how)\(then ?? "").",
            terms: [settings.baseBranch, settings.mergeMethod.rawValue, settings.postMergeWorkflow ?? "", confirmation.isDryRun ? "dry" : ""]
                + settings.requiredChecks,
            warnings: (confirmation.isDryRun ? ["Dry run: this build makes no merges."] : [])
                + (left.map { ["This takes the place of \($0.name), which waits to be resumed: it stays open on GitHub."] } ?? [])
                + confirmation.warnings,
            lines: items.map { item in
                AskCard.Line(
                    id: MergeVersion(item.entry).line, thing: "#\(item.entry.number)", title: title(item),
                    detail: [WorktreeCleanup.short(item.entry.head), item.checks].filter { !$0.isEmpty }.joined(separator: " · "),
                    warnings: item.warnings(in: confirmation.cadence), notes: item.notes
                )
            },
            yes: confirmation.isDryRun ? "Dry Run" : "Merge", review: "Review…"
        )
    }

    // MARK: The click

    private func mergeAnswered(_ ask: Ask, _ card: AskCard) {
        let yes = Self.versions(ask.yes), no = Self.versions(ask.no)
        guard let (key, controller) = mergeAskQueue(ask) else { return }
        if !controller.isDryRun, !yes.isEmpty {
            Self.noteQueueClick(.yes, yes.map { ($0.number, $0.head) }, in: key.repository, spaceID: key.projectID, onCard: true)
        }
        noteLeftOut(no, in: key, isDryRun: controller.isDryRun)
        if ask.isUnused { mergeAgreed(ask, card, in: key) }
    }

    /// Reads GitHub again, then merges what the card showed, or nothing.
    private func mergeAgreed(_ ask: Ask, _ card: AskCard, in key: MergeQueueKey) {
        let isClicked = { [self] in asks.books[key.projectID]?.clicked.contains(ask.id) == true }
        // The user's Stop took it back meanwhile.
        guard isClicked() else { return }
        if pendingQueuePreflights.contains(key) {
            mergeAsks.afterRead[key, default: []].append { [weak self] in self?.mergeAgreed(ask, card, in: key) }
            return
        }
        let yes = Self.versions(ask.yes), scope = key.repository.ownerAndName
        let agreed = "The user agreed to merge \(MergeVersion.names(yes)) of \(scope)"
        let cannot = { [self] (reason: String) in
            mergeAsks.yeses.give(card, in: key)
            settleAsk(ask, saying: "\(agreed), but nothing merged: \(reason) Their yes stands for these versions until Nirux quits: "
                + "call queue_merge again once that is settled, no other card shows.")
            showToast("Not merged yet: \(reason)")
        }
        guard let place = mergeAskPlace(of: ask, onProblem: cannot) else { return }
        let asked = Self.versions(ask.lines).map(\.number)
        _ = readMergeAsk(yes.map(\.number), of: asked, cadence: Self.cadence(of: ask), at: place) { [self] reading in
            guard isClicked() else { return }
            switch reading {
            case .cannot(let reason): cannot(reason)
            case .gone(let gone):
                var others = card
                others.lines.removeAll { MergeVersion(line: $0.id).map { gone.contains($0.number) } != false }
                mergeAsks.yeses.give(others, in: key)
                settleAsk(ask, saying: "\(agreed), but nothing merged: \(Self.goneText(gone))"
                    + (others.lines.isEmpty ? "" : " Their yes to the others stands until Nirux quits: queue those again."))
                showToast("Not merged: \(Self.goneText(gone))")
            case let .ready(confirmation, now) where card.covers(now):
                let left = place.controller.resumableTrain?.leftBehind ?? ""
                if let refusal = startAgreed(confirmation, card, at: place) { return cannot(refusal) }
                settleAsk(ask, saying: "The user agreed: \(Self.queueName(confirmation)) has \(MergeVersion.names(yes)). "
                    + Self.leftOutText(ask.no) + Self.endComes + left)
            case .ready(_, let now):
                guard case .asked = openAsk(now, by: ask.asker, inSpace: key.projectID, again: true, following: ask.id) else {
                    return settleAsk(ask, saying: "\(agreed), which changed since the card: nothing merged. Call queue_merge again.")
                }
                asks.news[ask.id] = "\(agreed), which changed since the card: nothing merged, and they are asked again as it is now. "
                    + "End your turn: a line brings their answer."
                showToast("Not merged: it changed since the card. Here it is as it is now.")
            }
        }
    }

    /// As the user's Start in the sheet. Returns why not, if it can't.
    private func startAgreed(_ confirmation: MergeQueue.Confirmation, _ card: AskCard, at place: MergeAskPlace) -> String? {
        mergeAsks.yeses.lend(card, to: place.key)
        guard let refusal = startConfirmed(confirmation, askedByLead: true, in: place.controller) else { return nil }
        mergeAsks.yeses.give(card, in: place.key)
        return refusal.message
    }

    /// The user's Stop on this queue: a yes to its pull requests holds no
    /// more, nor does a click whose preflight still reads GitHub.
    func takeBackMergeYeses(of key: MergeQueueKey) {
        mergeAsks.yeses.takeBack(nil, in: key)
        guard let book = asks.books[key.projectID] else { return }
        for ask in book.asks where book.clicked.contains(ask.id) && mergeAskQueue(ask)?.key == key {
            if mergeAskQueue(ask)?.controller.isDryRun == false {
                Self.noteQueueClick(.no, Self.versions(ask.yes).map { ($0.number, $0.head) }, in: key.repository, spaceID: key.projectID)
            }
            settleAsk(ask, saying: "The user stopped \(ask.subject.scope)’s merge queue: nothing they had "
                + "just agreed to merges. Don't queue it again unless they bring it up.")
        }
    }

    /// The user's Start in the sheet: a yes as a card's, and the answer to
    /// an open card about any of its pull requests. Of the card's others,
    /// those unticked are a no, and the rest isn't asked any more.
    func settleMergeAsk(startedInSheet confirmation: MergeQueue.Confirmation, in key: MergeQueueKey) {
        let started = confirmation.entries.map(MergeVersion.init), numbers = Set(started.map(\.number)), card = Self.mergeCard(confirmation)
        mergeAsks.yeses.lend(card, to: key)
        forgetRefusals(of: started.map(\.line), in: card.subject, inSpace: key.projectID)
        guard let open = openMergeAsk(about: numbers, in: key) else { return }
        let others = open.lines.filter { line in MergeVersion(line: line).map { !numbers.contains($0.number) } == true }
        let no = others.filter((asks.books[key.projectID]?.cards[open.id]?.leftOut ?? []).map(\.id).contains)
        let unanswered = Self.versions(others.filter { !no.contains($0) })
        noteLeftOut(Self.versions(no), in: key, isDryRun: confirmation.isDryRun)
        settleAsk(open, yes: open.lines.filter(started.map(\.line).contains), no: no, saying: "The user started "
            + "\(Self.queueName(confirmation)) from its sheet with \(MergeVersion.names(started)). " + Self.leftOutText(no)
            + (unanswered.isEmpty ? "" : "\(MergeVersion.names(unanswered)) had no answer, and the user isn't asked any more: "
                + "queue_merge may ask again. ") + Self.endComes)
    }

    /// The card, if any, that asks about one of these.
    func openMergeAsk(about numbers: Set<Int>, in key: MergeQueueKey) -> Ask? {
        asks.books[key.projectID]?.open.first { ask in
            mergeAskQueue(ask)?.key == key && !numbers.isDisjoint(with: Self.versions(ask.lines).map(\.number))
        }
    }

    private func noteLeftOut(_ no: [MergeVersion], in key: MergeQueueKey, isDryRun: Bool) {
        if !isDryRun, !no.isEmpty {
            Self.noteQueueClick(.no, no.map { ($0.number, $0.head) }, in: key.repository, spaceID: key.projectID, onCard: true)
        }
        mergeAsks.yeses.takeBack(no.map(\.number), in: key)
    }

    // MARK: While it waits

    /// A push replaces the card by one for the new head; merged or closed
    /// pull requests leave it. After a relaunch, reads GitHub first: the
    /// second time it can't be asked again, its agent hears why.
    private func followMergeAsk(_ ask: Ask, _ card: AskCard?) {
        let versions = Self.versions(ask.isUnused ? ask.yes : ask.lines)
        guard let (key, controller) = mergeAskQueue(ask), !versions.isEmpty else { return settleAsk(ask) }
        let now = Date().timeIntervalSince1970, triedAt = mergeAsks.triedAt[ask.id]
        // The space lets the Lead or a task start queues since: one has them.
        if controller.isRunning, versions.contains(where: { controller.engine?.keeps($0.number, at: $0.head) == true }) {
            return settleAsk(ask, saying: "\(MergeVersion.names(versions)) of \(key.repository.ownerAndName): a queue that runs has "
                + (versions.count == 1 ? "it" : "some of them") + ", the user isn't asked any more.")
        }
        guard now - (triedAt ?? 0) >= (card == nil ? TaskQueueHold.retry : Self.mergeAskReadInterval) else { return }
        if card == nil { mergeAsks.triedAt[ask.id] = now }
        let cannot = { [self] (reason: String) in
            guard card == nil, triedAt != nil else { return }
            tellAskWaits(ask, saying: "Nirux restarted, and can't ask the user about \(MergeVersion.names(versions)) of "
                + "\(key.repository.ownerAndName) again yet: \(reason) It keeps trying: end your turn, a line brings their answer.")
        }
        guard let place = mergeAskPlace(of: ask, onProblem: cannot) else { return }
        guard card == nil || versions.contains(where: { hasMoved($0, at: place, since: mergeAsks.readAt[ask.id] ?? ask.openedAt) })
        else { return }
        mergeAsks.triedAt[ask.id] = now
        readMergeAskAgain(ask, versions.map(\.number), at: place, onProblem: cannot)
    }

    private func readMergeAskAgain(_ ask: Ask, _ numbers: [Int], at place: MergeAskPlace, onProblem refuse: @escaping (String) -> Void) {
        let spaceID = place.key.projectID, startedAt = Date().timeIntervalSince1970
        let asked = Self.versions(ask.lines).map(\.number)
        let isRead = readMergeAsk(numbers, of: asked, cadence: Self.cadence(of: ask), at: place) { [self] reading in
            guard let book = asks.books[spaceID], let now = book[ask.id], now == ask, !book.clicked.contains(ask.id) else { return }
            switch reading {
            case .ready(_, let card):
                mergeAsks.readAt[ask.id] = startedAt
                if case .noCard(let reason) = openAsk(card, by: ask.asker, inSpace: spaceID, again: true, following: ask.id) { refuse(reason + ".") }
            case .gone(let gone):
                let left = numbers.filter { !gone.contains($0) }
                guard !left.isEmpty else {
                    return settleAsk(ask, saying: "\(MergeVersion.names(Self.versions(ask.lines))) of \(place.key.repository.ownerAndName) merged "
                        + "or closed without the user’s answer: they aren’t asked any more.")
                }
                mergeAsks.afterRead[place.key, default: []].append { [weak self] in
                    self?.readMergeAskAgain(ask, left, at: place, onProblem: refuse)
                }
            case .cannot(let reason): refuse(reason)
            }
        }
        if !isRead { mergeAsks.triedAt[ask.id] = nil }
    }

    /// Read since `time`, on the Board or in its task: at another head, or no
    /// more open.
    private func hasMoved(_ version: MergeVersion, at place: MergeAskPlace, since time: TimeInterval) -> Bool {
        let pullRequest = Agreement.PullRequest(repository: place.key.repository.ownerAndName, number: version.number)
        let isMovedInTask = workspaces.contains { task in
            guard !task.isClosing, let info = task.prInfo, task.taskPullRequest == pullRequest, task.pullRequestReadAt ?? 0 > time
            else { return false }
            return info.state != .open || info.headRefOid.map { $0 != version.head } == true
        }
        guard !isMovedInTask, let reads = place.board.reads[place.section.id],
              reads.pullRequestsReadAt?.timeIntervalSince1970 ?? 0 > time else { return isMovedInTask }
        if let row = reads.openPullRequests?.first(where: { $0.number == version.number }) { return row.headOid != version.head }
        return reads.completeOpenNumbers?.contains(version.number) == false
    }

    private func reviewMergeAsk(_ ask: Ask, _ card: AskCard) {
        let numbers = Self.versions(card.lines.map(\.id)).map(\.number), cadence = Self.cadence(of: ask)
        let refuse = { [self] (reason: String) in showToast("Nothing to review: \(reason)") }
        guard !numbers.isEmpty else { return refuse("tick a pull request first.") }
        guard let place = mergeAskPlace(of: ask, onProblem: refuse) else { return }
        let asked = Self.versions(ask.lines).map(\.number)
        if let problem = mergeAskProblem(numbers, of: asked, cadence: cadence, in: place.controller) { return refuse(problem) }
        closeInbox(.toTask)
        closeCallout(.toTask)
        requestMergeQueueStart(board: place.board, section: place.section.id, cadence: cadence, by: .lead, leadAsks: numbers)
    }

    // MARK: What an ask names

    /// Its queue; nil for a repository or a space no card of Nirux's named.
    private func mergeAskQueue(_ ask: Ask) -> (key: MergeQueueKey, controller: MergeQueueController)? {
        guard ask.subject.kind == Self.mergeAskKind, let repository = GitHubRepository(ownerAndName: ask.subject.scope),
              let spaceID = asks.space(of: ask.id) else { return nil }
        return (MergeQueueKey(projectID: spaceID, repository: repository), mergeQueue(projectID: spaceID, repository: repository))
    }

    /// Where it would queue now, on the space's Board as it is set up.
    private func mergeAskPlace(of ask: Ask, onProblem refuse: (String) -> Void) -> MergeAskPlace? {
        guard let (key, controller) = mergeAskQueue(ask) else { return nil }
        guard mergeQueueQuit == nil else { refuse("Nirux is quitting."); return nil }
        guard mergeQueueConfirmation == nil else { refuse("A merge queue’s sheet is open."); return nil }
        guard hasTeam(inSpace: key.projectID) else { refuse("This space’s Lead and team are off."); return nil }
        guard let board = projectBoardLocation(projectID: key.projectID)?.board else { refuse("The space’s Board isn’t open (⌃⌘B)."); return nil }
        guard let section = board.sections.first(where: { board.repository(of: $0)?.gitHub == key.repository }),
              let settings = board.loaded(for: section)?.queueSettings else {
            refuse("\(ask.subject.scope) isn’t set up in Board Settings now.")
            return nil
        }
        return MergeAskPlace(controller: controller, board: board, section: section, settings: settings)
    }

    private static func versions(_ lines: [String]?) -> [MergeVersion] { (lines ?? []).compactMap(MergeVersion.init(line:)) }

    private static func cadence(of ask: Ask) -> MergeQueue.Cadence {
        MergeQueue.Cadence.allCases.first { $0.toolArgument == ask.option } ?? .standard
    }

    private static func goneText(_ numbers: Set<Int>) -> String {
        numbers.sorted().map { "#\($0)" }.joined(separator: ", ") + (numbers.count == 1 ? " is" : " are") + " merged or closed already."
    }

    private static func leftOutText(_ no: [String]?) -> String {
        let names = MergeVersion.names(versions(no))
        return names.isEmpty ? "" : "They left out \(names): don't queue that again unless they bring it up. "
    }

    private static let endComes = "A line comes to you when it ends, or stops by itself: don't wait for it awake."

    private static func queueName(_ confirmation: MergeQueue.Confirmation) -> String {
        "\(confirmation.settings.repository)’s " + (confirmation.isDryRun ? "dry run" : "merge queue")
    }

    static func queueProposalKey(_ key: MergeQueueKey) -> String { key.projectID + " " + key.repository.ownerAndName }

    /// From the ask alone, once a quit lost what there was to say. It may come
    /// from the file: its names are read, never repeated.
    private static func mergeNews(_ ask: Ask) -> String? {
        guard let repository = GitHubRepository(ownerAndName: ask.subject.scope)?.ownerAndName else { return nil }
        let lines = MergeVersion.names(versions(ask.end == .agreed ? ask.yes : ask.lines))
        guard !lines.isEmpty else { return nil }
        return switch ask.end {
        case .refused:
            "The user said no to merging \(lines) of \(repository). Don't queue that version again unless they bring it up; a new head may be asked."
        case .agreed:
            "The user agreed to merge \(lines) of \(repository), and Nirux quit before you heard what came of it (they may have "
                + "stopped it since): read merge_queue_status before you queue anything again."
        case .dropped, .replaced, nil:
            "The user isn't asked about \(lines) of \(repository) any more, and Nirux quit before you heard why: read "
                + "merge_queue_status before you queue anything again."
        }
    }
}
