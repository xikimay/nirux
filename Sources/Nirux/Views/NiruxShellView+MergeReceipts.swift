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
            + "and the agent hears not to queue \(numbers.count == 1 ? "it" : "them") again. Until GitHub is asked for the merge."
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
        return yes.stage == .lent || queue.holds(number) ? queue.canLeave(number) : true
    }

    /// The Undo of a receipt: the user's no to all of that yes that is left.
    func takeBackMerges(_ answer: String) {
        let given = mergeAsks.yeses.unused.first { $0.value.contains { $0.value.answer == answer } }, queue = given.flatMap { mergeQueues[$0.key] }
        // Another Nirux may have resumed its train since.
        queue?.refreshSavedForLead()
        let left = given.map { key, yeses in yeses.filter { $0.value.answer == answer && canTakeBack($0.key, $0.value, in: key) } } ?? [:]
        guard let key = given?.key, !left.isEmpty else {
            updateSidebar()
            return showToast("Too late to undo this yes" + (queue?.runsElsewhere == true ? ": another Nirux runs its queue" : ""))
        }
        let versions = left.sorted { $0.key < $1.key }.compactMap { number, yes in
            (queue?.engine?.entries.first { $0.number == number && $0.heads.contains(yes.heads[0]) }?.heads ?? yes.heads).last
                .map { MergeVersion(number: number, head: $0) }
        }
        Self.noteQueueClick(.no, versions.map { ($0.number, $0.head) }, in: key.repository, spaceID: key.projectID, onCard: true)
        noteMergeNo(to: versions, in: key) { versions in
            let isOne = versions.count == 1
            return "The user took back their yes to merge \(MergeVersion.names(versions)) of \(key.repository.ownerAndName): Nirux’s "
                + "merge queue leaves \(isOne ? "it" : "them") out. Don’t merge or queue \(isOne ? "it" : "them") unless they bring it up; a new head "
                + "may be asked about."
        }
        if !warnsOfMergeElsewhere(versions, in: queue) { showToast("You took back your yes to \(Self.listed(versions))") }
    }

    /// Only a Stop there reaches a queue another Nirux runs.
    private func warnsOfMergeElsewhere(_ versions: [MergeVersion], in queue: MergeQueueController?) -> Bool {
        let elsewhere = versions.filter { queue?.mergesElsewhere($0.number) == true }
        if !elsewhere.isEmpty { showToast("Another Nirux merges \(Self.listed(elsewhere)): press Stop there") }
        return !elsewhere.isEmpty
    }

    private static func listed(_ versions: [MergeVersion]) -> String {
        versions.map { "#\($0.number)" }.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))
    }

    /// At each heartbeat: a yes to one merged or closed is over, and one
    /// nothing used once another head is read.
    func followMergeYeses() {
        let now = Date().timeIntervalSince1970
        for (key, yeses) in mergeAsks.yeses.unused {
            let gone = yeses.filter { number, yes in
                // The queue that has it follows it itself: a list read too early would take away what lets it merge.
                yes.stage != .answering && !(yes.stage == .lent && mergeQueues[key]?.isRunning == true && mergeQueues[key]?.canLeave(number) == true)
                    && pullRequestReads(of: number, in: key, since: yes.at).contains { read in
                    !read.isOpen || (yes.stage == .standing && read.head.map(yes.heads.contains) == false)
                }
            }
            if !gone.isEmpty { mergeAsks.yeses.takeBack(Set(gone.keys), in: key) }
            // Merged by an agent whose task is closed: only the list says it, and a Board out of sight reads none.
            guard let since = yeses.values.filter({ $0.stage == .standing }).map(\.at).min(),
                  now - max(since, mergeAsks.openReadAt[key] ?? 0) >= TaskQueueHold.retry, let (board, section) = mergeBoard(of: key) else { continue }
            mergeAsks.openReadAt[key] = now
            board.readOpenPullRequests(section: section.id) {}
        }
    }

    // MARK: The user's words to an agent

    /// Before they reach it: a yes to a question that names pull requests
    /// agrees as the click on their card does, a no refuses them. Words Nirux
    /// doesn't recognise change nothing.
    func followMergeWords(_ note: Agreement.Note, in workspace: WorkspaceState) {
        guard note.word != .other, let agentUUID = note.place?.agentUUID else { return }
        let reader = Ask.Asker(workspaceID: workspace.id, agentUUID: agentUUID), spaceID = workspace.profileID
        if note.isBareNo {
            try? changeAsks(inSpace: spaceID) { $0.endRow(at: note.at) }
            return note.refusesEveryMerge ? refuseOpenMerges(near: note, saidTo: reader, inSpace: spaceID)
                : dropMergeYeses(near: note, saidTo: reader, inSpace: spaceID)
        }
        for (name, asked) in Dictionary(grouping: note.asked, by: \.pullRequest.repository) {
            guard let repository = GitHubRepository(ownerAndName: name) else { continue }
            let key = MergeQueueKey(projectID: spaceID, repository: repository)
            guard note.word == .yes else { refuseToMerge(asked, saidTo: reader, in: key); continue }
            agreeToMerge(asked, saidTo: reader, at: note.at, in: key)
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
        forgetMergeRefusals(of: numbers, in: key.repository)
        for version in new {
            let stage: MergeYeses.Yes.Stage = answered.contains(version) ? .answering : isHeld(version) ? .lent : .standing
            mergeAsks.yeses.note([version], on: nil, by: reader, answering: answered.contains(version) ? open?.asker : nil, answer: id, at: time,
                                 as: stage, in: key)
        }
        mergeAsks.proposalsRead[key] = nil
        if let ask, let card { mergeAgreed(ask, card, in: key) }
        updateSidebar()
    }

    /// Not Now for the card's lines it named, an Undo for the yes they had. A
    /// merge GitHub was asked for already goes on. Whether nothing is left to
    /// say of it.
    @discardableResult
    private func refuseToMerge(_ asked: [Agreement.Version], saidTo reader: Ask.Asker, in key: MergeQueueKey) -> Bool {
        // After a relaunch, a train left to resume may hold it, or another Nirux goes on with it.
        let queue = mergeBoard(of: key) == nil ? mergeQueues[key] : mergeQueue(projectID: key.projectID, repository: key.repository)
        queue?.refreshSavedForLead()
        let yeses = mergeAsks.yeses[key], onCard = Self.versions(openMergeAsk(in: key)?.lines)
        let versions = asked.compactMap { asked -> MergeVersion? in
            let number = asked.pullRequest.number, canLeave = queue?.canLeave(number) == true
            guard canLeave || queue?.isRunning != true || (yeses[number]?.stage != .used && queue?.holds(number) != true) else { return nil }
            let held = canLeave ? queue?.saved?.entries.first { $0.number == number }?.heads.last : nil
            // No open task has it: the question was about what the card shows.
            let shown = onCard.first { $0.number == number }?.head
            return (asked.head ?? shown ?? yeses[number]?.heads.last ?? held).map { MergeVersion(number: number, head: $0) }
        }
        guard !versions.isEmpty else { return true }
        noteMergeNo(to: versions, in: key, saidTo: reader)
        return warnsOfMergeElsewhere(versions, in: queue)
    }

    /// "Don't merge", to no question that names any: a no to what that agent
    /// could have had merged then, which a setting doesn't get past either.
    private func refuseOpenMerges(near note: Agreement.Note, saidTo reader: Ask.Asker, inSpace spaceID: String) {
        let board = projectBoardLocation(projectID: spaceID)?.board
        let repositories = Set(mergeQueues.keys.filter { $0.projectID == spaceID }.map(\.repository)
            + (board?.sections.compactMap { board?.repository(of: $0)?.gitHub } ?? []))
        let keys = repositories.map { MergeQueueKey(projectID: spaceID, repository: $0) }
        let refused = keys.compactMap { refuseOpenMerges(in: $0, near: note, saidTo: reader).names }
        // A task's agent has its own pull request alone; without a right, what is missed is still asked about.
        let misses = note.place?.isLead == true && !mergeRights(inSpace: spaceID).isEmpty
        tellOpenMergesRefused(refused, missing: misses && board == nil
            ? "Nirux can’t read the open pull requests while the Board is closed: name any other it shouldn’t merge" : nil)
        // The lists may be old, or not read yet.
        for key in keys where note.place?.isLead == true {
            guard let (board, section) = mergeBoard(of: key) else { continue }
            board.readOpenPullRequests(section: section.id) { [weak self] in
                guard let self else { return }
                let (names, isNew) = refuseOpenMerges(in: key, near: note, saidTo: reader), reads = board.reads[section.id]
                let isWhole = reads?.errors[.openPullRequests] == nil && reads?.completeOpenNumbers != nil
                let missing = isWhole || !misses ? nil
                    : "Nirux couldn’t read every open pull request of \(key.repository.ownerAndName): name any other it shouldn’t merge"
                if isNew || missing != nil { tellOpenMergesRefused([names].compactMap { $0 }, missing: missing) }
            }
        }
    }

    private func tellOpenMergesRefused(_ names: [String], missing: String?) {
        let refused = names.isEmpty ? nil : "Nirux won’t merge \(names.joined(separator: ", ")) unless you agree again"
        let said = [refused, missing].compactMap { $0 }
        if !said.isEmpty { showToast(said.joined(separator: ". ")) }
    }

    /// All those refused there, whose names a toast says, and whether these words refused one more.
    private func refuseOpenMerges(in key: MergeQueueKey, near note: Agreement.Note, saidTo reader: Ask.Asker) -> (names: String?, isNew: Bool) {
        let near = openVersions(in: key).filter { note.isNear($0.pullRequest) && mergeAsks.yeses[key][$0.pullRequest.number]?.at ?? 0 <= note.at }
        let new = near.filter { ((try? mergeRefusedAt($0.pullRequest.number, in: key)) ?? nil) ?? 0 < note.at }
        // Another Nirux that merges them has its own toast.
        if !new.isEmpty, refuseToMerge(new, saidTo: reader, in: key) { return (nil, false) }
        let refused = Set(near.map(\.pullRequest.number)).filter { isMergeRefused($0, in: key) }.sorted()
        let names = refused.count > 3 ? "\(refused.count) pull requests" : refused.map { "#\($0)" }.joined(separator: ", ")
        return (refused.isEmpty ? nil : names, !new.isEmpty)
    }

    /// The open pull requests Nirux knows of there, at each head it read, asks about or was asked for.
    private func openVersions(in key: MergeQueueKey) -> [Agreement.Version] {
        let name = key.repository.ownerAndName.lowercased(), queue = mergeQueues[key]
        let inTasks = workspaces.compactMap { task -> (Int, String?)? in
            guard !task.isClosing, let info = task.prInfo, info.state == .open, let pullRequest = task.taskPullRequest,
                  pullRequest.repository == name else { return nil }
            return (pullRequest.number, info.headRefOid)
        }
        let read = (mergeBoard(of: key).flatMap { $0.board.reads[$0.section.id]?.openPullRequests } ?? [])
            .filter { !$0.headRefName.hasPrefix(MergeTrain.branchPrefix) }
        let asked = Self.versions(openMergeAsk(in: key)?.lines).map { ($0.number, $0.head) } + (queue?.taskAsks.map { ($0.number, $0.head) } ?? [])
        let queued = mergeAsks.yeses.unused[key, default: [:]].map(\.key) + (queue?.saved?.entries.map(\.number).filter { queue?.canLeave($0) == true } ?? [])
        let heads = (queued.map { ($0, nil) } + asked + inTasks + read.map { ($0.number, $0.headOid) })
            .reduce(into: [Int: Set<String>]()) { $0[$1.0, default: []].formUnion([$1.1].compactMap { $0 }) }
        return heads.sorted { $0.key < $1.key }.flatMap { number, heads in
            let read: [String?] = heads.isEmpty ? [nil] : heads.sorted()
            return read.map { Agreement.Version(.init(repository: name, number: number), head: $0) }
        }
    }

    /// "Stop", to no question that names any: the yeses of that agent's pull
    /// requests that nothing used yet. A queue that runs has its own Stop, and
    /// its receipt an Undo.
    private func dropMergeYeses(near note: Agreement.Note, saidTo reader: Ask.Asker, inSpace spaceID: String) {
        for (key, yeses) in mergeAsks.yeses.unused where key.projectID == spaceID {
            let near = yeses.filter { number, yes in
                yes.stage != .lent && note.isNear(Agreement.PullRequest(repository: key.repository.ownerAndName, number: number))
            }
            guard !near.isEmpty else { continue }
            dropMergeYeses(Set(near.keys), in: key, saying: "The user said no before anything merged. Don't queue "
                + "\(key.repository.ownerAndName)’s merges again unless they bring it up.", heardBy: reader)
        }
    }

    // MARK: The user's no, elsewhere than on the card

    /// The user takes these out of the queue's list on the Board: they leave
    /// the card and no yes to them stands, but their agents may ask again.
    func noteTakenOffList(_ numbers: Set<Int>, in queue: MergeQueueController) {
        guard !numbers.isEmpty else { return }
        let key = queue.key, open = openMergeAsk(about: numbers, in: key)
        let news = { (gone: [MergeVersion]) in
            "The user took \(MergeVersion.names(gone)) of \(key.repository.ownerAndName) out of the merge queue’s list: they aren’t asked "
                + "about \(gone.count == 1 ? "it" : "them") any more. Queue \(gone.count == 1 ? "it" : "them") again only if they ask."
        }
        let followed = mergeAsks.yeses[key].filter { numbers.contains($0.key) && $0.value.stage == .answering }.sorted { $0.key < $1.key }
        dropMergeYeses(numbers, in: key, saying: news(followed.compactMap { number, yes in yes.heads.last.map { MergeVersion(number: number, head: $0) } }))
        guard let open else { return }
        takeOffCard(numbers, in: key)
        tellMergeAsker(open.asker, news(Self.versions(open.lines).filter { numbers.contains($0.number) }))
    }

    /// A task hears of its own pull request alone (`TaskAsk.Outcome`).
    func tellMergeAsker(_ asker: Ask.Asker, _ news: String) {
        guard !isTaskQueueing(asker.workspaceID) else { return }
        tellProposer(NewTask.MissionParent(workspaceID: asker.workspaceID, agentUUID: asker.agentUUID), news)
    }

    /// No card asks about these versions again, no yes to them stands and no
    /// queue of Nirux's keeps them. The Leads who got that yes or whose card it
    /// was hear `news`, else what Not Now says, as does a task the yes was
    /// typed to; `reader` heard it from the user.
    private func noteMergeNo(
        to versions: [MergeVersion], in key: MergeQueueKey, saidTo reader: Ask.Asker? = nil, saying news: (([MergeVersion]) -> String)? = nil
    ) {
        let numbers = Set(versions.map(\.number)), yeses = mergeAsks.yeses[key], queue = mergeQueues[key]
        let open = openMergeAsk(about: numbers, in: key), onCard = versions.filter { open?.lines.contains($0.line) == true }
        let heads = Set(versions.map(\.head) + numbers.flatMap { yeses[$0]?.heads ?? [] })
        var hearers: [Ask.Asker: [MergeVersion]] = [:]
        for version in versions {
            let yes = yeses[version.number], card = onCard.contains(version) ? open?.asker : nil
            for asker in Set([yes?.asker, yes?.cardAsker, card].compactMap { $0 }) where asker != reader {
                // Else a task hears of its own pull request alone (`TaskAsk.Outcome`).
                if !isTaskQueueing(asker.workspaceID) || (yes?.asker == asker && yes?.isTyped == true) { hearers[asker, default: []].append(version) }
            }
        }
        let unheard = versions.filter { version in !hearers.values.contains { $0.contains(version) } }
        let asker = reader ?? versions.lazy.compactMap { yeses[$0.number]?.asker }.first ?? open?.asker
        takeOffCard(Set(onCard.map(\.number)), in: key)
        dropMergeYeses(numbers, in: key, saying: nil)
        for (asker, versions) in hearers { keepMergeNo(to: versions, by: asker, isTold: false, saying: news?(versions), in: key) }
        if let asker, !unheard.isEmpty { keepMergeNo(to: unheard, by: asker, isTold: true, saying: nil, in: key) }
        queue?.takeBack(numbers, agreed: Set(yeses.keys), at: heads, heardBy: Set((hearers.keys + [reader].compactMap { $0 }).compactMap(\.agentUUID)))
        tellAskEnds()
        updateSidebar()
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
            if var book = asks.books[key.projectID] {
                keep(&book)
                asks.books[key.projectID] = book
            } else if !isTold {
                // A file that can't be read is never written over; no card asks from it either.
                tellProposer(NewTask.MissionParent(workspaceID: asker.workspaceID, agentUUID: asker.agentUUID), news
                    ?? "The user said no to merging \(MergeVersion.names(versions)) of \(key.repository.ownerAndName).")
            }
        }
    }
}
