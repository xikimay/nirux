import AppKit
import NiruxCore

// MARK: - What Nirux understood of a yes to a merge, and its Undo (docs/design/agreements.md, "The receipt")

/// On the row of the agent that got the yes, for as long as it can be taken
/// back.
struct SidebarMergeReceipt: Hashable {
    /// `MergeYeses.Yes.answer`.
    let id: String
    let repository: String
    let numbers: [Int]
    /// Of those Nirux knows, numbers first.
    let titles: [String]

    static let shown = 3

    var line: String {
        let names = numbers.map { "#\($0)" }
        let rest = names.count > Self.shown ? ["\(names.count - Self.shown) more"] : []
        return "You agreed to merge " + (names.prefix(Self.shown) + rest).formatted(.list(type: .and).locale(Locale(identifier: "en_US")))
    }

    var explanation: String { ([repository] + titles).joined(separator: "\n") }

    var undoToolTip: String {
        "Take back your yes to \(numbers.count == 1 ? "it" : "them"): Nirux’s merge queue leaves \(numbers.count == 1 ? "it" : "them") out, "
            + "and the agent hears it. Until GitHub is asked for the merge."
    }
}

extension NiruxShellView {
    // MARK: The receipt

    /// By workspace, the last answer first.
    var mergeReceipts: [String: [SidebarMergeReceipt]] {
        var receipts: [String: [(at: TimeInterval, receipt: SidebarMergeReceipt)]] = [:]
        for (key, yeses) in mergeAsks.yeses.unused {
            let kept = yeses.filter { canTakeBack($0.key, $0.value, in: key) }
            for (answer, given) in Dictionary(grouping: kept, by: \.value.answer) {
                guard let yes = given.first?.value, let asker = yes.asker, let place = askPlace(of: asker, inSpace: key.projectID) else { continue }
                let given = given.sorted { $0.key < $1.key }
                let receipt = SidebarMergeReceipt(
                    id: answer, repository: key.repository.ownerAndName, numbers: given.map(\.key),
                    titles: given.compactMap { $0.value.card?.lines.first?.title }
                )
                receipts[place.workspace.id, default: []].append((yes.at, receipt))
            }
        }
        return receipts.mapValues { $0.sorted { $0.at > $1.at }.map(\.receipt) }
    }

    /// Nothing asked GitHub for this merge yet.
    private func canTakeBack(_ number: Int, _ yes: MergeYeses.Yes, in key: MergeQueueKey) -> Bool {
        guard yes.stage != .used, let queue = mergeQueues[key] else { return yes.stage == .standing }
        guard !queue.isDryRun else { return false }
        return yes.stage == .lent || queue.engine?.holds(number) == true ? queue.canLeave(number) : true
    }

    /// The Undo of a receipt: the user's no to all of that yes that is left.
    func takeBackMerges(_ answer: String) {
        guard let (key, yeses) = mergeAsks.yeses.unused.first(where: { $0.value.contains { $0.value.answer == answer } }) else { return }
        let left = yeses.filter { $0.value.answer == answer && canTakeBack($0.key, $0.value, in: key) }
        guard !left.isEmpty else { return showToast("Too late to undo: GitHub was already asked for the merge") }
        let versions = left.sorted { $0.key < $1.key }.compactMap { number, yes in
            (mergeQueues[key]?.engine?.entries.first { $0.number == number && $0.heads.contains(yes.heads[0]) }?.heads ?? yes.heads).last
                .map { MergeVersion(number: number, head: $0) }
        }
        let names = MergeVersion.names(versions), isOne = versions.count == 1
        Self.noteQueueClick(.no, versions.map { ($0.number, $0.head) }, in: key.repository, spaceID: key.projectID, onCard: true)
        noteMergeNo(to: versions, in: key, saying: "The user took back their yes to merge \(names) of \(key.repository.ownerAndName): Nirux’s "
            + "merge queue leaves \(isOne ? "it" : "them") out. Don’t merge or queue \(isOne ? "it" : "them") unless they bring it up; a new head "
            + "may be asked about.")
        mergeQueues[key]?.takeBack(Set(versions.map(\.number)))
        updateSidebar()
        showToast("You took back your yes to \(versions.map { "#\($0.number)" }.formatted(.list(type: .and).locale(Locale(identifier: "en_US"))))")
    }

    /// At each heartbeat: a yes to one merged or closed is over.
    func followMergeYeses() {
        for (key, yeses) in mergeAsks.yeses.unused {
            let gone = yeses.filter { number, yes in
                yes.stage != .answering && pullRequestReads(of: number, in: key, since: yes.at).contains { !$0.isOpen }
            }
            if !gone.isEmpty { mergeAsks.yeses.takeBack(Set(gone.keys), in: key) }
        }
    }

    // MARK: The user's words to an agent

    /// Before they reach it: a yes to a question that names pull requests
    /// agrees as the click on their card does, a no refuses them. Words Nirux
    /// doesn't recognise change nothing.
    func followMergeWords(_ note: Agreement.Note, in workspace: WorkspaceState) {
        guard note.word != .other, let agentUUID = note.place?.agentUUID else { return }
        let reader = Ask.Asker(workspaceID: workspace.id, agentUUID: agentUUID), spaceID = workspace.profileID
        if note.isBareNo { return dropMergeYeses(near: note, saidTo: reader, inSpace: spaceID) }
        for (name, asked) in Dictionary(grouping: note.asked, by: \.pullRequest.repository) {
            guard let repository = GitHubRepository(ownerAndName: name) else { continue }
            let key = MergeQueueKey(projectID: spaceID, repository: repository)
            note.word == .yes ? agreeToMerge(asked, saidTo: reader, at: note.at, in: key) : refuseToMerge(asked, saidTo: reader, in: key)
        }
    }

    /// Nothing changes while the question may have said less than Nirux knows:
    /// a head it can't tell, another one since, a card that shows another or
    /// warns of something. What is on the card is followed as its click; the
    /// rest stands for the agent's call.
    private func agreeToMerge(_ asked: [Agreement.Version], saidTo reader: Ask.Asker, at time: TimeInterval, in key: MergeQueueKey) {
        let versions = asked.compactMap { asked in asked.head.map { MergeVersion(number: asked.pullRequest.number, head: $0) } }
        let queue = mergeQueues[key], numbers = Set(versions.map(\.number))
        guard versions.count == asked.count, asked.allSatisfy({ isOnScreen($0, at: time) }), queue?.isDryRun != true else { return }
        let open = openMergeAsk(about: numbers, in: key)
        var card = open.flatMap { asks.books[key.projectID]?.cards[$0.id] }
        card?.lines.removeAll { line in MergeVersion(line: line.id).map { !numbers.contains($0.number) } != false }
        let isSame = card.map { card in
            card.warnings.isEmpty && card.lines.allSatisfy { line in line.warnings.isEmpty && versions.contains { $0.line == line.id } }
        }
        guard open == nil || isSame == true else { return }
        let id = UUID().uuidString, yeses = mergeAsks.yeses[key]
        let isHeld = { (version: MergeVersion) in queue?.isRunning == true && queue?.engine?.keeps(version.number, at: version.head) == true }
        let new = versions.filter { version in
            yeses[version.number].map { $0.stage == .answering || (isHeld(version) && $0.stage != .standing) } != true
        }
        let answered = new.filter { version in card?.lines.contains { $0.id == version.line } == true }
        var ask: Ask?
        if let open, !answered.isEmpty {
            let lines = answered.map(\.line), rest = restOfCard(open, without: lines, in: key)
            do {
                ask = try changeAsks(inSpace: key.projectID) { book in
                    book.take(lines, off: open.id, leaving: rest?.card)
                    return book.note(isYes: true, to: lines, of: open.subject, option: open.option, by: open.asker, id: id, at: time)
                }
            } catch {
                return NiruxDebugLog.log("Asks: couldn't save a typed yes, its card stays: \(error)")
            }
            mergeAsks.shown[key] = rest?.offer
            if openMergeAsk(in: key) == nil { putOutAlert(of: open, inSpace: key.projectID) }
        }
        forgetRefusals(of: new.map(\.line), in: Self.mergeSubject(key.repository), inSpace: key.projectID)
        for version in new {
            let stage: MergeYeses.Yes.Stage = answered.contains(version) ? .answering : isHeld(version) ? .lent : .standing
            mergeAsks.yeses.note([version], on: nil, by: reader, answer: id, at: time, as: stage, in: key)
        }
        mergeAsks.proposalsRead[key] = nil
        if let ask, let card { mergeAgreed(ask, card, in: key) }
        updateSidebar()
    }

    /// Not Now for the card's lines it named, an Undo for the yes they had.
    private func refuseToMerge(_ asked: [Agreement.Version], saidTo reader: Ask.Asker, in key: MergeQueueKey) {
        let queue = mergeQueues[key], yeses = mergeAsks.yeses[key]
        let versions = asked.compactMap { asked -> MergeVersion? in
            let number = asked.pullRequest.number, canLeave = queue?.canLeave(number) == true
            guard canLeave || (yeses[number]?.stage != .used && queue?.engine?.holds(number) != true) else { return nil }
            let held = canLeave ? queue?.engine?.entries.first { $0.number == number }?.heads.last : nil
            return (asked.head ?? yeses[number]?.heads.last ?? held).map { MergeVersion(number: number, head: $0) }
        }
        guard !versions.isEmpty else { return }
        noteMergeNo(to: versions, in: key, saidTo: reader)
        queue?.takeBack(Set(versions.map(\.number)))
        updateSidebar()
    }

    /// "Stop", or "don't merge" to no question that names any: the yeses of
    /// that agent's pull requests that nothing used yet. A queue that runs has
    /// its own Stop, and its receipt an Undo.
    private func dropMergeYeses(near note: Agreement.Note, saidTo reader: Ask.Asker, inSpace spaceID: String) {
        for (key, yeses) in mergeAsks.yeses.unused where key.projectID == spaceID {
            let near = yeses.filter { number, yes in
                yes.stage != .lent && note.isNear(Agreement.PullRequest(repository: key.repository.ownerAndName, number: number))
            }
            guard !near.isEmpty else { continue }
            mergeAsks.yeses.takeBack(Set(near.keys), in: key)
            endAnswered(in: key, saying: "The user said no before anything merged. Don't queue \(key.repository.ownerAndName)’s merges again unless "
                + "they bring it up.", heardBy: reader)
        }
    }

    // MARK: The user's no, elsewhere than on the card

    /// The user takes these out of the queue's list on the Board: they leave
    /// the card and no yes to them stands, but their agents may ask again.
    func noteTakenOffList(_ numbers: Set<Int>, in queue: MergeQueueController) {
        guard !numbers.isEmpty else { return }
        let key = queue.key, open = openMergeAsk(about: numbers, in: key)
        let gone = Self.versions(open?.lines).filter { numbers.contains($0.number) }
        mergeAsks.yeses.takeBack(numbers, in: key)
        endAnswered(in: key, saying: nil)
        guard let open else { return }
        let news = "The user took \(MergeVersion.names(gone)) of \(key.repository.ownerAndName) out of the merge queue’s list: they aren’t asked "
            + "about \(gone.count == 1 ? "it" : "them") any more. Queue \(gone.count == 1 ? "it" : "them") again only if they ask."
        takeOffCard(numbers, in: key, saying: news)
        if gone.count < open.lines.count { tellMergeAsker(open.asker, news) }
    }

    /// A task hears of its own pull request alone (`TaskAsk.Outcome`).
    func tellMergeAsker(_ asker: Ask.Asker, _ news: String) {
        guard !isTaskQueueing(asker.workspaceID) else { return }
        tellProposer(NewTask.MissionParent(workspaceID: asker.workspaceID, agentUUID: asker.agentUUID), news)
    }

    /// No card asks about these versions again, and no yes to them stands. Who
    /// got that yes, else whose card it was, hears `news`, else what Not Now
    /// says; `reader` heard it from the user.
    private func noteMergeNo(to versions: [MergeVersion], in key: MergeQueueKey, saidTo reader: Ask.Asker? = nil, saying news: String? = nil) {
        let numbers = Set(versions.map(\.number)), yeses = mergeAsks.yeses[key], proposals = mergeQueues[key]?.proposals ?? []
        let open = openMergeAsk(about: numbers, in: key), onCard = versions.filter { open?.lines.contains($0.line) == true }
        let hearers = Dictionary(grouping: versions) { version in
            yeses[version.number]?.asker ?? (onCard.contains(version) ? open?.asker : nil)
        }
        takeOffCard(Set(onCard.map(\.number)), in: key)
        mergeAsks.yeses.takeBack(numbers, in: key)
        endAnswered(in: key, saying: nil)
        for (hearer, versions) in hearers {
            let proposer = proposals.first { ask in versions.contains { $0.number == ask.number } }
            guard let asker = hearer ?? reader ?? proposer.map({ Ask.Asker(workspaceID: $0.workspaceID, agentUUID: $0.agentUUID) }) else { continue }
            keepMergeNo(to: versions, by: asker, isTold: hearer == nil || hearer == reader, saying: news, in: key)
        }
        // They hear it above, or from the user.
        let told = Set((hearers.keys + [reader]).compactMap { $0?.agentUUID })
        mergeQueues[key]?.dropTaskAsks { numbers.contains($0.number) && told.contains($0.agentUUID) }
        tellAskEnds()
    }

    /// In this run even when it can't be saved.
    private func keepMergeNo(to versions: [MergeVersion], by asker: Ask.Asker, isTold: Bool, saying news: String?, in key: MergeQueueKey) {
        let id = UUID().uuidString, now = Date().timeIntervalSince1970
        let keep = { (book: inout AskBook) in
            _ = book.note(isYes: false, to: versions.map(\.line), of: Self.mergeSubject(key.repository), by: asker, id: id, at: now)
            if isTold { book.noteTold(id, at: now) }
        }
        asks.news[id] = isTold ? nil : news
        do {
            try changeAsks(inSpace: key.projectID, keep)
        } catch {
            NiruxDebugLog.log("Asks: couldn't save a no: \(error)")
            var book = asks.books[key.projectID] ?? AskBook([])
            keep(&book)
            asks.books[key.projectID] = book
        }
    }
}
