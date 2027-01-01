import AppKit
import NiruxCore

// MARK: - The card of queue_merge, where the space keeps the Start for the user

struct MergeAsks {
    var yeses = MergeYeses()
    /// What each queue's open card shows.
    var shown: [MergeQueueKey: MergeAskOffer] = [:]
    /// What the Lead asked for on it: its other lines are tasks'.
    var named: [MergeQueueKey: Set<Int>] = [:]
    /// Tasks' proposals the Lead heard are the user's to answer.
    var usersToAnswer: [MergeQueueKey: Set<Int>] = [:]
    /// What tasks proposed when it was last read for the card, and when.
    var proposalsRead: [MergeQueueKey: (asks: [MergeQueue.TaskAsk], at: TimeInterval)] = [:]
    /// When the open pull requests were last read for a yes that stands.
    var openReadAt: [MergeQueueKey: TimeInterval] = [:]
    /// When a waiting ask's pull requests were last read on GitHub, by ask,
    /// and last tried to.
    var readAt: [String: TimeInterval] = [:]
    var triedAt: [String: TimeInterval] = [:]
    /// What of a card the space's rights last tried to queue, by ask, and when.
    var triedByRights: [String: (numbers: Set<Int>, rights: Set<MergeRight>, at: TimeInterval)] = [:]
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

/// What a merge card asks, as GitHub has it now.
struct MergeAskOffer {
    var confirmation: MergeQueue.Confirmation
    /// A train that waits to be resumed, whose place this takes.
    let left: MergeQueue.Train?
    /// Whose task proposed a line, when it isn't who asks.
    let proposers: [Int: String]
    /// The right that would merge these as they are with no yes; nil: something in them is the user's to judge.
    let spared: MergeRight?
    /// What GitHub said of them.
    var reading: MergeQueue.ConfirmationReading
    /// Those with nothing for the user to judge but, maybe, that no local code review read them.
    let routine: Set<Int>

    var numbers: Set<Int> { Set(confirmation.entries.map(\.number)) }
    var card: AskCard { NiruxShellView.mergeCard(confirmation, leaving: left, from: proposers) }

    func keeping(_ numbers: Set<Int>) -> Self {
        var offer = self
        offer.confirmation.keep(only: numbers)
        offer.reading.candidates.removeAll { !numbers.contains($0.number) }
        return offer
    }
}

enum MergeAskReading {
    case ready(MergeAskOffer)
    /// Merged or closed: these.
    case gone(Set<Int>)
    /// None goes, and why.
    case cannot(String)
}

extension NiruxShellView {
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

    /// Reads `numbers` as the sheet does, then asks the user on a card, beside
    /// what tasks proposed; a yes they gave these versions and nothing used
    /// yet goes on without one.
    func askToMerge(
        _ numbers: [Int], cadence: MergeQueue.Cadence, at place: MergeAskPlace, for parent: NewTask.MissionParent, again: Bool,
        orSheet openSheet: @escaping () -> Void, answer: @escaping LeadAnswer
    ) {
        let key = place.key, repository = place.settings.repository
        let asker = Ask.Asker(workspaceID: parent.workspaceID, agentUUID: parent.agentUUID)
        let proposed = proposals(in: place.controller, settings: place.settings).map(\.number).filter { asksUser(about: $0, in: key) }
        let isRead = readMergeAsk(numbers, with: proposed, cadence: cadence, by: asker, at: place) { [self] reading in
            guard isSpaceLead(parent, spaceID: key.projectID) else { return answer("This terminal no longer belongs to the space’s Lead.", true) }
            guard case .ready(let offer) = reading else {
                let why = switch reading {
                case .cannot(let reason): reason
                case .gone(let gone): Self.goneText(gone)
                case .ready: ""
                }
                return answer("The user wasn’t asked. \(why)", true)
            }
            if let agreed = agreed(Set(numbers), of: offer, in: key) {
                if let refusal = startAgreed(agreed, askedByLead: true, at: place) {
                    return answer("The user agreed to these versions already, but nothing merged. \(refusal)", true)
                }
                return answer("The user agreed to these versions already: \(Self.queueName(agreed.confirmation)) has "
                    + "\(Self.names(agreed)). \(Self.endComes)", false)
            }
            let waits = "End your turn now, don't wait awake: a \(MissionPromptText.prefix) line brings their answer, whenever it comes."
            let outcome = showMergeAsk(offer, by: asker, in: key, again: again)
            switch outcome {
            case .asked, .alreadyAsked: mergeAsks.named[key] = Set(numbers)
            case .beingAnswered, .refused, .noCard: break
            }
            switch outcome {
            case .asked(let replaced):
                let dropped = Self.versions(replaced).filter { !offer.numbers.contains($0.number) }
                let others = offer.numbers.subtracting(numbers).sorted().map { "#\($0)" }.joined(separator: ", ")
                answer("The user is asked, on a card in Nirux, to merge \(Self.names(offer)) of \(repository). "
                    + (others.isEmpty ? "" : "Tasks proposed \(others): one yes, one train. ")
                    + (offer.confirmation.isDryRun ? "This build makes no merges: their yes starts a dry run. " : "")
                    + (dropped.isEmpty ? "" : "It took the place of the card about \(MergeVersion.names(dropped)), no longer asked: "
                        + "one call names all you want merged. ") + waits, false)
            case .alreadyAsked:
                answer("The user is asked already about \(repository). " + waits, false)
            case .beingAnswered(let lines):
                answer("The user wasn’t asked: they just answered the card about "
                    + "\(MergeVersion.names(Self.versions(lines))), which Nirux is acting on. "
                    + "End your turn, and call queue_merge again once a line says what came of it.", true)
            case let .refused(lines, at):
                answer("The user said no to \(MergeVersion.names(Self.versions(lines))) (\(Self.day(at))): they weren’t asked again. "
                    + "Leave it out. A new head may be asked; this one only with ask_again: true, once the user brings it up.", true)
            case .noCard(let reason):
                NiruxDebugLog.log("Merge ask: no card, the sheet instead: \(reason)")
                openSheet()
            }
        }
        if !isRead { answer(Self.queuePreflightUnderWay, true) }
    }

    /// The agent that hears a yes typed often calls at once, before Nirux is
    /// done with it. Nil: something of these is new. `heads`: as they are now.
    func mergesUnderWay(_ heads: [(number: Int, head: String?)], in controller: MergeQueueController) -> String? {
        let yeses = mergeAsks.yeses[controller.key]
        let isUnderWay = heads.allSatisfy { number, head in
            switch yeses[number]?.stage {
            case .answering: true
            case .lent, .used: controller.isRunning && controller.engine?.keeps(number, at: head) == true
            case .standing, nil: false
            }
        }
        guard isUnderWay else { return nil }
        return "The user agreed to merge \(heads.map { "#\($0.number)" }.joined(separator: ", ")) of \(controller.queueRepository.ownerAndName), "
            + "and it is under way: nothing to queue again. End your turn now."
    }

    /// The part of `offer` that a yes nothing used covers: these, with what
    /// else the same answer agreed to. Nil: not all of these.
    private func agreed(_ numbers: Set<Int>, of offer: MergeAskOffer, in key: MergeQueueKey) -> MergeAskOffer? {
        let yeses = mergeAsks.yeses[key], answers = Set(numbers.compactMap { yeses[$0]?.answer })
        let named = numbers.union(yeses.filter { answers.contains($0.value.answer) }.keys)
        return [named, numbers].map(offer.keeping).first { mergeAsks.yeses.covers($0.card, in: key) }
    }

    /// Alerts only of a line the open card doesn't have. Another agent hears
    /// what of its own the new card leaves out.
    private func showMergeAsk(
        _ offer: MergeAskOffer, by asker: Ask.Asker, in key: MergeQueueKey, again: Bool, following: String? = nil
    ) -> AskOutcome {
        let card = offer.card, open = openMergeAsk(in: key)
        let isKnown = open.map { Set(card.lines.map(\.id)).isSubset(of: $0.lines) } == true
        let outcome = openAsk(card, by: asker, inSpace: key.projectID, again: again, following: following ?? (isKnown ? open?.id : nil))
        guard case .asked(let replaced) = outcome else { return outcome }
        mergeAsks.shown[key] = offer
        let dropped = Self.versions(replaced).filter { !offer.numbers.contains($0.number) }
        if let open, open.asker != asker, !dropped.isEmpty {
            tellMergeAsker(open.asker, "The user isn't asked about \(MergeVersion.names(dropped)) of \(key.repository.ownerAndName) any more: a card "
                + "about others took that one's place. Call queue_merge again once it can merge.")
        }
        return outcome
    }

    /// The queue's preflight, then its card: all of `numbers` go, or none, as
    /// the card asks for what it shows; of `others`, those that can go now,
    /// that something still asks for and that the user didn't refuse. False
    /// while another read runs.
    /// `asked`: all its card asked about, when `numbers` are fewer.
    private func readMergeAsk(
        _ numbers: [Int], with others: [Int] = [], of asked: [Int]? = nil, cadence: MergeQueue.Cadence, by asker: Ask.Asker,
        at place: MergeAskPlace, then completion: @escaping @MainActor (MergeAskReading) -> Void
    ) -> Bool {
        let controller = place.controller
        return readQueuePreflight(
            controller, board: place.board, section: place.section, settings: place.settings,
            numbers: numbers + others.filter { !numbers.contains($0) }, cadence: cadence
        ) { [self] given, problem in
            let closed = Set(given.candidates.filter { $0.pullRequest?.isOpen == false }.map(\.number))
            if !closed.isEmpty { controller.pruneSelection(closed: closed) }
            guard closed.isDisjoint(with: numbers) else { return completion(.gone(closed.intersection(numbers))) }
            var reading = given
            // The user may have taken some out of the list meanwhile.
            let wanted = Set(proposals(in: controller, settings: place.settings).map(\.number) + mergeAsks.yeses[place.key].keys
                + Self.versions(openMergeAsk(in: place.key)?.lines).map(\.number))
            reading.candidates.removeAll { candidate in
                !numbers.contains(candidate.number) && (closed.contains(candidate.number) || !wanted.contains(candidate.number)
                    || candidate.isUnsettled(settings: given.settings)
                    || candidate.pullRequest.map { refusedAt(MergeVersion(number: $0.number, head: $0.headOid), in: place.key) != nil } == true)
            }
            while true {
                var confirmation = MergeQueue.confirmation(reading)
                let refusal = problem.map { .init(reason: $0) }
                    ?? mergeAskRefusal(of: &confirmation, reading, numbers, of: asked, cadence: cadence, at: place)
                guard let refusal else {
                    return completion(.ready(MergeAskOffer(
                        confirmation: confirmation, left: controller.resumableTrain, proposers: mergeProposers(in: controller, besides: asker),
                        spared: rightSparing(confirmation, reading, in: controller), reading: reading,
                        routine: Self.routine(reading, cadence: confirmation.cadence, in: controller)
                    )))
                }
                // One of the others is in the way, or all may be.
                let count = reading.candidates.count
                reading.candidates.removeAll { !numbers.contains($0.number) && (refusal.number ?? $0.number) == $0.number }
                if reading.candidates.count == count { return completion(.cannot(refusal.reason)) }
            }
        }
    }

    /// The same checks as a start without a click, on what the card shows.
    private func rightSparing(
        _ confirmation: MergeQueue.Confirmation, _ reading: MergeQueue.ConfirmationReading, in controller: MergeQueueController
    ) -> MergeRight? {
        let key = controller.key, right = sparingRight(inSpace: key.projectID), numbers = confirmation.entries.map(\.number)
        let given = mergeRights(inSpace: key.projectID), subject = Self.mergeSubject(key.repository)
        // The right merges nothing they said no to: the yes read here may have lifted that no.
        let isMeant = { (line: String) in MergeVersion(line: line).map { numbers.contains($0.number) } == true }
        let hadNo = profiles.contains { (try? askBook(ofSpace: $0.id))?.hadNo(in: subject, on: isMeant) != false }
        let isRoutine = controller.client.allowsLeadStart && controller.resumableTrain == nil && !given.contains(right) && !hadNo
            && (right != .tasksQueue || confirmation.cadence == .train)
            && reading.unattendedRefusal(
                confirmation: confirmation, numbers: numbers, cadence: confirmation.cadence,
                allowWithoutLocalReview: right == .leadStartsQueue && given.contains(.leadSkipsLocalReview)
            ) == nil
        let isReviewed = right != .tasksQueue || reading.candidates.allSatisfy { reviewGap(of: $0, in: controller) == nil }
        return isRoutine && isReviewed ? right : nil
    }

    private static func routine(
        _ reading: MergeQueue.ConfirmationReading, cadence: MergeQueue.Cadence, in controller: MergeQueueController
    ) -> Set<Int> {
        guard controller.client.allowsLeadStart else { return [] }
        let cadence = Self.cadence(cadence, for: 1)
        return Set(reading.candidates.filter { candidate in
            var alone = reading
            alone.candidates = [candidate]
            return alone.unattendedRefusal(
                confirmation: MergeQueue.confirmation(alone), numbers: [candidate.number], cadence: cadence, allowWithoutLocalReview: true
            ) == nil
        }.map(\.number))
    }

    /// Why these don't go as they were read, and which one; else
    /// `confirmation` is what a Start would confirm.
    private func mergeAskRefusal(
        of confirmation: inout MergeQueue.Confirmation, _ reading: MergeQueue.ConfirmationReading, _ numbers: [Int], of asked: [Int]?,
        cadence: MergeQueue.Cadence, at place: MergeAskPlace
    ) -> MergeQueue.ConfirmationReading.Refusal? {
        let controller = place.controller
        if let problem = mergeAskProblem(numbers, of: asked, cadence: cadence, in: controller) { return .init(reason: problem) }
        if let left = confirmation.excluded.first { return .init(number: left.number, reason: "#\(left.number): \(left.reason)") }
        if let reason = confirmation.refusals.first { return .init(reason: reason) }
        if let reason = confirmation.refusal(for: cadence) {
            let red = reading.candidates.first { MergeQueue.trainCandidateRefusal(for: [$0], settings: reading.settings) != nil }
            return .init(number: cadence == .train ? red?.number : nil, reason: reason)
        }
        if controller.takesAdditions {
            confirmation.joinRunningTrain()
            for entry in confirmation.entries {
                if let refusal = controller.refusal(adding: [entry], settings: place.settings) {
                    return .init(number: entry.number, reason: refusal.message)
                }
            }
            if let refusal = controller.refusal(adding: confirmation.entries, settings: place.settings) { return .init(reason: refusal.message) }
        } else {
            confirmation.select(cadence)
        }
        let entries = confirmation.entries.map(\.number)
        guard confirmation.canStart, entries == reading.candidates.map(\.number), Set(numbers).isSubset(of: entries) else {
            return .init(reason: "Nirux couldn’t read them all on GitHub.")
        }
        return nil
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
    /// `left` and `proposers`: see `MergeAskOffer`.
    nonisolated static func mergeCard(
        _ confirmation: MergeQueue.Confirmation, leaving left: MergeQueue.Train? = nil, from proposers: [Int: String] = [:]
    ) -> AskCard {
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
            subject: mergeSubject(settings.gitHubRepository), option: confirmation.cadence.toolArgument,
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
                    detail: [WorktreeCleanup.short(item.entry.head), item.checks, proposers[item.entry.number].map { "from “\($0)”" } ?? ""]
                        .filter { !$0.isEmpty }.joined(separator: " · "),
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
        guard ask.isUnused else {
            if isTaskQueueing(ask.asker.workspaceID) { noteAskTold(ask.id) }
            return
        }
        mergeAsks.yeses.note(yes, on: card, by: ask.asker, answer: ask.id, at: ask.endedAt ?? ask.openedAt, as: .answering, in: key)
        forgetMergeRefusals(of: Set(yes.map(\.number)), in: key.repository)
        mergeAgreed(ask, card, in: key)
    }

    /// Reads GitHub again, then merges what the card showed, or nothing.
    /// `ask`: a yes, clicked or typed; `card`: what it was to.
    func mergeAgreed(_ ask: Ask, _ card: AskCard, in key: MergeQueueKey) {
        // Without what the user took back meanwhile.
        let agreedTo = { [self] in
            Self.versions(ask.yes).filter { version in
                mergeAsks.yeses[key][version.number].map { $0.answer == ask.id && $0.stage == .answering } == true
            }
        }
        let yes = agreedTo()
        guard let first = yes.first else {
            guard asks.books[key.projectID]?.clicked.contains(ask.id) == true else { return }
            return endMergeAsk(ask, saying: "The user started \(key.repository.ownerAndName)’s merge queue themselves with "
                + "\(MergeVersion.names(Self.versions(ask.yes))): nothing to queue again.")
        }
        if pendingQueuePreflights.contains(key) {
            mergeAsks.afterRead[key, default: []].append { [weak self] in self?.mergeAgreed(ask, card, in: key) }
            return
        }
        let agreed = "The user agreed to merge \(MergeVersion.names(yes)) of \(key.repository.ownerAndName)"
        let reader = mergeAsks.yeses[key][first.number]?.asker
        let end = { [self] (news: String) in
            endMergeAsk(ask, saying: news)
            if let reader, reader != ask.asker { tellMergeAsker(reader, news) }
        }
        let cannot = { [self] (reason: String) in
            mergeAsks.yeses.stand(ask.id, in: key)
            end("\(agreed), but nothing merged: \(reason) Their yes stands for these versions until Nirux quits: "
                + "call queue_merge again once that is settled, no other card shows.")
            showToast("Not merged yet: \(reason)")
        }
        guard let place = mergeAskPlace(of: ask, onProblem: cannot) else { return }
        let asked = Self.versions(ask.lines).map(\.number), onCard = Self.versions(openMergeAsk(in: key)?.lines).map(\.number)
        _ = readMergeAsk(yes.map(\.number), with: onCard, of: asked, cadence: Self.cadence(of: ask), by: ask.asker, at: place) { [self] reading in
            guard agreedTo() == yes else { return mergeAgreed(ask, card, in: key) }
            switch reading {
            case .cannot(let reason): cannot(reason)
            case .gone(let gone):
                mergeAsks.yeses.takeBack(gone, in: key)
                mergeAsks.yeses.stand(ask.id, in: key)
                end("\(agreed), but nothing merged: \(Self.goneText(gone))"
                    + (gone.isSuperset(of: yes.map(\.number)) ? "" : " Their yes to the others stands until Nirux quits: queue those again."))
                showToast("Not merged: \(Self.goneText(gone))")
            case .ready(let offer):
                let now = offer.keeping(Set(yes.map(\.number)))
                guard card.covers(now.card) else { return askAgain(ask, offer, about: yes, saying: agreed, orElse: end, in: key) }
                let left = place.controller.resumableTrain?.leftBehind ?? ""
                if let refusal = startAgreed(now, askedByLead: isLeads(ask.asker) || isLeads(reader), at: place) { return cannot(refusal) }
                end("The user agreed: \(Self.queueName(now.confirmation)) has \(MergeVersion.names(yes)). "
                    + Self.leftOutText(ask.no) + Self.endComes + left)
            }
        }
    }

    /// It changed since the yes: asked about as it is now, beside what the
    /// card has, but for a version the user refused.
    private func askAgain(
        _ ask: Ask, _ given: MergeAskOffer, about yes: [MergeVersion], saying agreed: String, orElse end: (String) -> Void, in key: MergeQueueKey
    ) {
        let readers = Set(yes.compactMap { mergeAsks.yeses[key][$0.number]?.asker }).subtracting([ask.asker])
        mergeAsks.yeses.takeBack(Set(yes.map(\.number)), in: key)
        let open = openMergeAsk(in: key), agreedTo = Set(ask.yes ?? [])
        let offer = given.keeping(Set(given.confirmation.entries.map(MergeVersion.init).filter {
            agreedTo.contains($0.line) || refusedAt($0, in: key) == nil
        }.map(\.number)))
        let isWhole = Set(Self.versions(open?.lines).map(\.number)).isSubset(of: offer.numbers)
        guard isWhole, !offer.numbers.isDisjoint(with: yes.map(\.number)),
              case .asked = showMergeAsk(offer, by: open?.asker ?? ask.asker, in: key, again: true, following: ask.id) else {
            return end("\(agreed), which changed since: nothing merged. Call queue_merge again.")
        }
        let news = "\(agreed), which changed since: nothing merged, and they are asked again as it is now. End your turn: a line brings their answer."
        if isTaskQueueing(ask.asker.workspaceID) { noteAskTold(ask.id) }
        asks.news[ask.id] = news
        readers.forEach { tellMergeAsker($0, news) }
        showToast("Not merged: it changed since your yes. Here it is as it is now.")
    }

    private func isLeads(_ asker: Ask.Asker?) -> Bool { asker.map { !isTaskQueueing($0.workspaceID) } == true }

    /// The user started these, or a yes to them is being followed, for the Lead.
    func isAskedByLead(_ numbers: Set<Int>, in key: MergeQueueKey) -> Bool {
        openMergeAsk(about: numbers, in: key) != nil || numbers.contains { isLeads(mergeAsks.yeses[key][$0]?.asker) }
    }

    /// As the user's Start in the sheet, but for what tasks proposed: the rest
    /// of it waits on. Returns why not, if it can't.
    private func startAgreed(_ offer: MergeAskOffer, askedByLead: Bool, at place: MergeAskPlace) -> String? {
        let confirmation = offer.confirmation, controller = place.controller, numbers = confirmation.entries.map(\.number)
        if !askedByLead, !confirmation.joinsRunningTrain, controller.nextList.isLeads {
            controller.proposeSelection(numbers, repository: controller.queueRepository)
        }
        let waiting = Set(controller.taskAsks.map(\.number)).subtracting(numbers)
        if let refusal = startConfirmed(confirmation, askedByLead: askedByLead, leaving: waiting, in: controller) { return refusal.message }
        takeOffCard(Set(numbers), in: place.key)
        noteSpared(offer, in: place.key)
        return nil
    }

    /// The user's Stop on this queue: a yes to its pull requests holds no
    /// more, nor does one whose preflight still reads GitHub.
    func takeBackMergeYeses(of key: MergeQueueKey) {
        let left = mergeAsks.yeses[key].filter { $0.value.stage == .answering || $0.value.stage == .standing }
        if !left.isEmpty, mergeQueues[key]?.isDryRun != true {
            Self.noteQueueClick(.no, left.sorted { $0.key < $1.key }.map { ($0.key, $0.value.heads.last) }, in: key.repository, spaceID: key.projectID)
        }
        dropMergeYeses(nil, in: key, saying: "The user stopped \(key.repository.ownerAndName)’s merge queue: nothing they had "
            + "just agreed to merges. Don't queue it again unless they bring it up.")
    }

    /// No yes to these holds any more; nil: to none of the queue. Those that
    /// wait for what comes of one hear `news`, but `reader`, who heard it
    /// from the user.
    func dropMergeYeses(_ numbers: Set<Int>?, in key: MergeQueueKey, saying news: String?, heardBy reader: Ask.Asker? = nil) {
        let followed = mergeAsks.yeses[key].filter { numbers?.contains($0.key) != false && $0.value.stage == .answering }.values
        mergeAsks.yeses.takeBack(numbers, in: key)
        try? changeAsks(inSpace: key.projectID) { $0.endRow(at: Date().timeIntervalSince1970) }
        let book = asks.books[key.projectID]
        for ask in book?.asks ?? [] where book?.clicked.contains(ask.id) == true && mergeAskQueue(ask)?.key == key {
            guard !mergeAsks.yeses[key].contains(where: { $0.value.answer == ask.id && $0.value.stage == .answering }) else { continue }
            endMergeAsk(ask, saying: nil)
        }
        guard let news else { return }
        Set(followed.flatMap { [$0.asker, $0.cardAsker] }.compactMap { $0 }).filter { $0 != reader }.forEach { tellMergeAsker($0, news) }
    }

    /// The user's Start in the sheet: a yes as a card's, and the answer to
    /// an open card about any of its pull requests. Of the card's others,
    /// those unticked are a no, and the rest isn't asked any more.
    func settleMergeAsk(startedInSheet confirmation: MergeQueue.Confirmation, in key: MergeQueueKey) {
        let started = confirmation.entries.map(MergeVersion.init), numbers = Set(started.map(\.number)), card = Self.mergeCard(confirmation)
        let open = openMergeAsk(about: numbers, in: key)
        let asker = open?.asker ?? numbers.lazy.compactMap { self.mergeAsks.yeses[key][$0]?.asker }.first
        mergeAsks.yeses.note(
            started, on: card, by: asker, answer: open?.id ?? UUID().uuidString, at: Date().timeIntervalSince1970, as: .lent, in: key
        )
        forgetMergeRefusals(of: numbers, in: key.repository)
        guard let open else { return }
        let others = open.lines.filter { line in MergeVersion(line: line).map { !numbers.contains($0.number) } == true }
        let no = others.filter((asks.books[key.projectID]?.cards[open.id]?.leftOut ?? []).map(\.id).contains)
        let unanswered = Self.versions(others.filter { !no.contains($0) })
        noteLeftOut(Self.versions(no), in: key, isDryRun: confirmation.isDryRun)
        endMergeAsk(open, yes: open.lines.filter(started.map(\.line).contains), no: no, saying: "The user started "
            + "\(Self.queueName(confirmation)) from its sheet with \(MergeVersion.names(started)). " + Self.leftOutText(no)
            + (unanswered.isEmpty ? "" : "\(MergeVersion.names(unanswered)) had no answer, and the user isn't asked any more: "
                + "queue_merge may ask again. ") + Self.endComes)
    }

    /// What tasks hear from the card, not from a Start in the sheet: about
    /// its lines unticked, or all of them when `started` has none.
    func leftToCard(by started: Set<Int>, in key: MergeQueueKey) -> Set<Int> {
        guard let open = openMergeAsk(in: key) else { return [] }
        let isAnswered = openMergeAsk(about: started, in: key) != nil
        let lines = isAnswered ? asks.books[key.projectID]?.cards[open.id]?.leftOut.map(\.id) : open.lines
        return Set(Self.versions(lines).map(\.number))
    }

    /// The card, if any, that asks about one of these; nil: about anything.
    func openMergeAsk(about numbers: Set<Int>? = nil, in key: MergeQueueKey) -> Ask? {
        asks.books[key.projectID]?.open.first { ask in
            mergeAskQueue(ask)?.key == key && numbers?.isDisjoint(with: Self.versions(ask.lines).map(\.number)) != true
        }
    }

    private func noteLeftOut(_ no: [MergeVersion], in key: MergeQueueKey, isDryRun: Bool) {
        guard !no.isEmpty else { return }
        if !isDryRun {
            Self.noteQueueClick(.no, no.map { ($0.number, $0.head) }, in: key.repository, spaceID: key.projectID, onCard: true)
        }
        let numbers = Set(no.map(\.number))
        mergeAsks.yeses.takeBack(numbers, in: key)
        mergeQueues[key]?.decline(numbers, at: Set(no.map(\.head)))
    }

    /// These leave the open card, which goes on about the others. The Lead
    /// hears `news`, also of a task's card.
    func takeOffCard(_ numbers: Set<Int>, in key: MergeQueueKey, saying news: String? = nil) {
        guard let open = openMergeAsk(about: numbers, in: key) else { return }
        let gone = open.lines.filter { line in MergeVersion(line: line).map { numbers.contains($0.number) } != false }
        let isWhole = gone.count == open.lines.count, hearsEnd = isWhole && isLeads(open.asker)
        if let news, !hearsEnd {
            let isTasks = workspaces.first { $0.id == open.asker.workspaceID }.map(Self.isTask) ?? true
            let lead = isTasks ? leadMissionParent(inSpace: key.projectID)
                : NewTask.MissionParent(workspaceID: open.asker.workspaceID, agentUUID: open.asker.agentUUID)
            if let lead { tellProposer(lead, news) }
        }
        guard !isWhole else { return endMergeAsk(open, saying: hearsEnd ? news : nil) }
        let rest = restOfCard(open, without: gone, in: key)
        do {
            try changeAsks(inSpace: key.projectID) { $0.take(gone, off: open.id, leaving: rest?.card) }
            mergeAsks.shown[key] = rest?.offer
        } catch {
            NiruxDebugLog.log("Asks: couldn't take lines off a card: \(error)")
        }
        updateSidebar()
    }

    /// The open card without these lines, its ticks as they are. Nil: none
    /// shows, or none is left.
    func restOfCard(_ ask: Ask, without gone: [String], in key: MergeQueueKey) -> (card: AskCard, offer: MergeAskOffer)? {
        guard let left = asks.books[key.projectID]?.cards[ask.id]?.lines.filter({ !gone.contains($0.id) }), !left.isEmpty,
              let offer = mergeAsks.shown[key]?.keeping(Set(Self.versions(left.map(\.id)).map(\.number))) else { return nil }
        var card = offer.card
        card.lines = left
        return (card, offer)
    }

    /// Nothing more comes of it. A task hears of its own pull request alone
    /// (`TaskAsk.Outcome`), and nobody hears nil.
    func endMergeAsk(_ ask: Ask, yes: [String] = [], no: [String] = [], saying news: String?) {
        if news == nil || isTaskQueueing(ask.asker.workspaceID) { noteAskTold(ask.id) }
        settleAsk(ask, yes: yes, no: no, saying: news)
    }

    /// When the user refused this version, if that is their last word on it.
    func refusedAt(_ version: MergeVersion, in key: MergeQueueKey) -> TimeInterval? {
        (try? askBook(ofSpace: key.projectID))?.refusal(of: version.line, in: Self.mergeSubject(key.repository), at: Date().timeIntervalSince1970)
    }

    nonisolated static func mergeSubject(_ repository: GitHubRepository) -> Ask.Subject {
        Ask.Subject(kind: MergeVersion.kind, scope: repository.ownerAndName)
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
        let held = controller.isRunning ? versions.filter { controller.engine?.keeps($0.number, at: $0.head) == true } : []
        if !held.isEmpty {
            let news = Self.heldNews(held, in: key)
            guard ask.isUnused else { return takeOffCard(Set(held.map(\.number)), in: key, saying: news) }
            let rest = versions.filter { !held.contains($0) }
            return endMergeAsk(ask, saying: news + (rest.isEmpty ? "" : " Their yes to \(MergeVersion.names(rest)) didn't outlast Nirux's restart: "
                + "queue_merge asks again."))
        }
        if card != nil, goesByRights(ask, in: controller, now: now) { return }
        guard now - (triedAt ?? 0) >= (card == nil ? TaskQueueHold.retry : Self.mergeAskReadInterval) else { return }
        if card == nil { mergeAsks.triedAt[ask.id] = now }
        let cannot = { [self] (reason: String) in
            guard card == nil, triedAt != nil else { return }
            tellAskWaits(ask, saying: "Nirux restarted, and can't ask the user about \(MergeVersion.names(versions)) of "
                + "\(key.repository.ownerAndName) again yet: \(reason) It keeps trying: end your turn, a line brings their answer.")
        }
        guard let place = mergeAskPlace(of: ask, onProblem: cannot) else { return }
        guard card == nil || versions.contains(where: { hasMoved($0, in: key, since: mergeAsks.readAt[ask.id] ?? ask.openedAt) })
        else { return }
        mergeAsks.triedAt[ask.id] = now
        readMergeAskAgain(ask, versions.map(\.number), at: place, onProblem: cannot)
    }

    private static func heldNews(_ held: [MergeVersion], in key: MergeQueueKey) -> String {
        "\(MergeVersion.names(held)) of \(key.repository.ownerAndName): a queue that runs has \(held.count == 1 ? "it" : "them"), "
            + "the user isn't asked any more."
    }

    // MARK: What a right covers since

    /// What the space's rights let through now leaves the card for the queue, here rather than by its agent, who may be gone. The
    /// card has it until the queue does. Whether something is on its way.
    private func goesByRights(_ ask: Ask, in controller: MergeQueueController, now: TimeInterval) -> Bool {
        let key = controller.key, rights = mergeRights(inSpace: key.projectID)
        guard !rights.isEmpty, !pendingQueuePreflights.contains(key), let place = mergeAskPlace(of: ask, onProblem: { _ in }),
              let shown = mergeAsks.shown[key], shown.confirmation.settings == place.settings else { return false }
        dueByTasksRight(shown, in: controller)
        // What the card's reading refused may be ready since.
        let wanted = leadsToGo(shown, in: controller).union(tasksToGo(shown, in: controller)), asked = Self.versions(ask.lines).map(\.number)
        if let last = mergeAsks.triedByRights[ask.id], last.numbers == wanted, last.rights == rights, now - last.at < TaskQueueHold.retry { return false }
        // A list the user made waits for their own click.
        let mayStart = { [self] in
            (controller.takesAdditions || controller.nextList.isLeads) && startsByItself(controller, by: sparingRight(inSpace: key.projectID))
        }
        guard !wanted.isEmpty, mayStart() else { return false }
        // Another Nirux may have run this queue since.
        controller.refreshSavedForLead()
        let cadence = Self.cadence(Self.cadence(of: ask), for: wanted.count)
        guard mayStart(), mergeAskProblem([], of: asked, cadence: cadence, in: controller) == nil else { return false }
        let isRead = readMergeAsk([], with: asked.filter(wanted.contains), of: asked, cadence: cadence, by: ask.asker, at: place) { [self] reading in
            controller.refreshSavedForLead()
            guard case .ready(let offer) = reading, mayStart(), openMergeAsk(in: key)?.id == ask.id else { return }
            dueByTasksRight(offer, in: controller)
            let goes = offer.keeping(offer.routine.intersection(leadsToGo(offer, in: controller))), numbers = goes.confirmation.entries.map(\.number)
            guard !numbers.isEmpty else { return }
            if let refusal = startByLeadsRight(
                goes.reading, numbers: numbers, cadence: Self.cadence(cadence, for: numbers.count), joining: controller.takesAdditions, in: controller
            ) { return NiruxDebugLog.log("Merge ask: what a right covers waits: \(refusal.message)") }
            takeOffCard(goes.numbers, in: key, saying: Self.heldNews(goes.confirmation.entries.map(MergeVersion.init), in: key))
        }
        if isRead { mergeAsks.triedByRights[ask.id] = (wanted, rights, now) }
        return isRead
    }

    /// Without a person's Start, a queue takes no train's place, nor goes on after a stop one should look at, unless they gave
    /// `right` since.
    func startsByItself(_ controller: MergeQueueController, by right: MergeRight) -> Bool {
        guard !controller.takesAdditions, let saved = controller.saved else { return true }
        // Its file keeps whole seconds.
        let isGivenSince = asks.books[controller.projectID]?.givenAt(right).map { $0 >= saved.savedAt.timeIntervalSince1970 + 1 } == true
        return saved.resumableTrain == nil && (!saved.needsAPerson || isGivenSince)
    }

    /// Its box is unticked on the open card.
    func isUnticked(_ number: Int, in key: MergeQueueKey) -> Bool {
        guard let ask = openMergeAsk(in: key), Self.versions(ask.lines).contains(where: { $0.number == number }) else { return false }
        return ask.unticked?.contains("#\(number)") == true
    }

    /// The user's to judge, whatever the rights.
    func isKeptBack(_ number: Int, in key: MergeQueueKey) -> Bool { isMergeRefused(number, in: key) || isUnticked(number, in: key) }

    /// What the Lead's right covers, once GitHub lets it.
    private func leadsToGo(_ offer: MergeAskOffer, in controller: MergeQueueController) -> Set<Int> {
        let rights = mergeRights(inSpace: controller.projectID)
        guard rights.contains(.leadStartsQueue) else { return [] }
        let tasks = rights.contains(.leadSkipsLocalReview) ? [] : controller.local.reviewTasks(), required = BoardStages.Rules().requiredReviews
        return Set(offer.confirmation.entries.filter { entry in
            MergeQueue.missingReviews(branch: entry.branch, tasks: tasks, required: required).isEmpty && !isKeptBack(entry.number, in: controller.key)
        }.map(\.number))
    }

    /// What tasks proposed that their right covers, once GitHub lets it.
    private func tasksToGo(_ offer: MergeAskOffer, in controller: MergeQueueController) -> Set<Int> {
        guard whyOnlyProposed(controller, settings: offer.confirmation.settings) == nil, offer.confirmation.cadence == .train else { return [] }
        return Set(offer.reading.candidates.filter { candidate in
            !isKeptBack(candidate.number, in: controller.key) && reviewGap(of: candidate, in: controller) == nil
                && controller.taskAsks.contains { $0.number == candidate.number && $0.stage == .proposed }
        }.map(\.number))
    }

    /// They leave in the next train (`runTaskQueues`). Whether some do.
    @discardableResult
    private func dueByTasksRight(_ offer: MergeAskOffer, in controller: MergeQueueController) -> Bool {
        let due = offer.routine.intersection(tasksToGo(offer, in: controller))
        controller.queueProposals(due)
        return !due.isEmpty
    }

    private func readMergeAskAgain(_ ask: Ask, _ numbers: [Int], at place: MergeAskPlace, onProblem refuse: @escaping (String) -> Void) {
        let key = place.key, startedAt = Date().timeIntervalSince1970
        let asked = Self.versions(ask.lines)
        // Agreed to before the last quit, beside a card that still waited.
        let others = openMergeAsk(in: key).flatMap { $0.id == ask.id ? nil : Self.versions($0.lines).map(\.number) } ?? []
        let isRead = readMergeAsk(
            numbers, with: others, of: asked.map(\.number), cadence: Self.cadence(of: ask), by: ask.asker, at: place
        ) { [self] reading in
            guard let book = asks.books[key.projectID], let now = book[ask.id], now.lines == ask.lines, now.end == ask.end,
                  !book.clicked.contains(ask.id) else { return }
            switch reading {
            case .ready(let given):
                mergeAsks.readAt[ask.id] = startedAt
                // Back at a version the user refused, it isn't asked about.
                let refused = given.confirmation.entries.map(MergeVersion.init).filter { !asked.contains($0) && refusedAt($0, in: key) != nil }
                let offer = given.keeping(given.numbers.subtracting(refused.map(\.number)))
                let news = "The user isn't asked about \(MergeVersion.names(refused)) of \(key.repository.ownerAndName): they said no to that version."
                guard !offer.numbers.isEmpty else { return endMergeAsk(ask, saying: news) }
                if !refused.isEmpty { tellMergeAsker(ask.asker, news) }
                if case .noCard(let reason) = showMergeAsk(offer, by: ask.asker, in: key, again: true, following: ask.id) { refuse(reason + ".") }
            case .gone(let gone):
                let left = numbers.filter { !gone.contains($0) }
                guard !left.isEmpty else {
                    return endMergeAsk(ask, saying: "\(MergeVersion.names(asked)) of \(key.repository.ownerAndName) merged "
                        + "or closed without the user’s answer: they aren’t asked any more.")
                }
                mergeAsks.afterRead[key, default: []].append { [weak self] in
                    self?.readMergeAskAgain(ask, left, at: place, onProblem: refuse)
                }
            case .cannot(let reason): refuse(reason)
            }
        }
        if !isRead { mergeAsks.triedAt[ask.id] = nil }
    }

    /// Read since `time`: at another head, or no more open.
    private func hasMoved(_ version: MergeVersion, in key: MergeQueueKey, since time: TimeInterval) -> Bool {
        pullRequestReads(of: version.number, in: key, since: time).contains { !$0.isOpen || $0.head.map { $0 != version.head } == true }
    }

    /// A pull request as its task and the Board read it since `time`.
    func pullRequestReads(of number: Int, in key: MergeQueueKey, since time: TimeInterval) -> [(isOpen: Bool, head: String?)] {
        let pullRequest = Agreement.PullRequest(repository: key.repository.ownerAndName, number: number)
        let inTasks: [(isOpen: Bool, head: String?)] = workspaces.compactMap { task in
            guard !task.isClosing, let info = task.prInfo, task.taskPullRequest == pullRequest, task.pullRequestReadAt ?? 0 > time
            else { return nil }
            return (info.state == .open, info.headRefOid)
        }
        guard let (board, section) = mergeBoard(of: key), let reads = board.reads[section.id],
              reads.pullRequestsReadAt?.timeIntervalSince1970 ?? 0 > time else { return inTasks }
        if let row = reads.openPullRequests?.first(where: { $0.number == number }) { return inTasks + [(true, row.headOid)] }
        return inTasks + (reads.completeOpenNumbers?.contains(number) == false ? [(false, nil)] : [])
    }

    func mergeBoard(of key: MergeQueueKey) -> (board: ProjectBoardController, section: BoardSections.Section)? {
        guard let board = projectBoardLocation(projectID: key.projectID)?.board,
              let section = board.sections.first(where: { board.repository(of: $0)?.gitHub == key.repository }) else { return nil }
        return (board, section)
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

    // MARK: What tasks propose (queue_pull_request)

    /// What tasks asked for that waits for the user or the Lead, what a stop
    /// left included where nothing leaves by itself, unless the user made it.
    /// What their yes still stands for needs no card, nor another try by
    /// itself; a train left to resume goes on with its own.
    private func proposals(in controller: MergeQueueController, settings: BoardConfig.QueueSettings) -> [MergeQueue.TaskAsk] {
        let asksWhatWasLeft = whyOnlyProposed(controller, settings: settings) != nil && controller.saved?.stopReason?.kind != .user
        return controller.taskAsks.filter { ask in
            (ask.stage == .proposed || (ask.stage == .due && asksWhatWasLeft && mergeAsks.yeses[controller.key][ask.number]?.stage != .standing))
                && controller.saved?.resumes(ask.number) != true
        }
    }

    /// At each status refresh: what tasks proposed joins the repository's
    /// card, once it can go; a yes the user gave it already goes on without.
    /// Where the Lead may start the queue, that is for the Lead, but what the
    /// user refused.
    func askAboutProposals(_ controller: MergeQueueController, now: TimeInterval) {
        let key = controller.key
        guard let place = mergeAskPlace(in: key, onProblem: { _ in }) else { return }
        let open = openMergeAsk(in: key), onCard = Self.versions(open?.lines).map(\.number)
        let proposed = proposals(in: controller, settings: place.settings).filter { !onCard.contains($0.number) }
        let waiting = proposed.filter { asksUser(about: $0.number, in: key) }
        leaveProposalsToLead(proposed.filter { !waiting.contains($0) }, in: key)
        guard let oldest = waiting.first, let book = asks.books[key.projectID] else { return mergeAsks.proposalsRead[key] = nil }
        // First a click being followed, and what was asked before the last quit, once.
        let first = book.leftOver.filter { mergeAsks.triedAt[$0.id] == nil } + book.asks.filter { book.clicked.contains($0.id) }
        guard !first.contains(where: { mergeAskQueue($0)?.key == key }) else { return }
        if let last = mergeAsks.proposalsRead[key], last.asks == waiting, now - last.at < TaskQueueHold.retry { return }
        let yeses = mergeAsks.yeses[key].filter { $0.value.stage == .standing }, numbers = waiting.map(\.number)
        let answers = Set(numbers.compactMap { yeses[$0]?.answer })
        let agreed = yeses.filter { answers.contains($0.value.answer) && !numbers.contains($0.key) }.keys
        let agreedCadence = numbers.lazy.compactMap { yeses[$0]?.card?.option }.first
        let cadence = open.map(Self.cadence) ?? MergeQueue.Cadence.allCases.first { $0.toolArgument == agreedCadence }
            ?? (MergeQueue.Confirmation.unavailability(of: .train, settings: place.settings) == nil ? .train : .standard)
        let proposer = Ask.Asker(workspaceID: oldest.workspaceID, agentUUID: oldest.agentUUID)
        let isRead = readMergeAsk([], with: onCard + numbers + agreed, cadence: cadence, by: open?.asker ?? proposer, at: place) { [self] reading in
            guard case .ready(let offer) = reading, numbers.allSatisfy({ asksUser(about: $0, in: key) }), openMergeAsk(in: key)?.id == open?.id,
                  openMergeAsk(in: key)?.lines == open?.lines else { return }
            let covered = offer.keeping(offer.numbers.filter { mergeAsks.yeses.covers(offer.keeping([$0]).card, in: key) })
            guard covered.numbers.isEmpty else {
                // The others, next.
                mergeAsks.proposalsRead[key] = nil
                let byLead = covered.numbers.contains { isLeads(mergeAsks.yeses[key][$0]?.asker) }
                if let refusal = startAgreed(covered, askedByLead: byLead, at: place) {
                    NiruxDebugLog.log("Merge ask: an agreed proposal waits: \(refusal)")
                    mergeAsks.proposalsRead[key] = (waiting, now)
                }
                return
            }
            guard !dueByTasksRight(offer, in: controller) else { return mergeAsks.proposalsRead[key] = nil }
            // A card on screen stays as the user reads it, until it can go whole.
            let isWhole = Set(onCard).isSubset(of: offer.numbers), isShown = open.flatMap { asks.books[key.projectID]?.cards[$0.id] } != nil
            guard isWhole || !isShown, !offer.numbers.isDisjoint(with: numbers) else { return }
            let asker = isWhole ? open?.asker ?? proposer : proposer
            guard case .noCard(let reason) = showMergeAsk(offer, by: asker, in: key, again: true), window != nil else { return }
            NiruxDebugLog.log("Merge ask: no card for a proposal: \(reason)")
            leaveProposalsToLead(waiting, in: key)
            mergeAsks.proposalsRead[key] = (waiting, .greatestFiniteMagnitude)
        }
        guard isRead else { return }
        mergeAsks.proposalsRead[key] = (waiting, now)
        mergeAsks.usersToAnswer[key, default: []].formUnion(numbers)
    }

    /// Where the space keeps the Start for the user, and a card can show.
    func asksAboutProposals(inSpace spaceID: String) -> Bool {
        !mergeRights(inSpace: spaceID).contains(.leadStartsQueue) && (try? askBook(ofSpace: spaceID)) != nil
    }

    /// The Lead hears of those it was told the user is asked about, who isn't any more.
    private func leaveProposalsToLead(_ proposals: [MergeQueue.TaskAsk], in key: MergeQueueKey) {
        let waiting = proposals.filter { mergeAsks.usersToAnswer[key]?.remove($0.number) != nil }
        guard !waiting.isEmpty, let lead = leadMissionParent(inSpace: key.projectID) else { return }
        tellProposer(lead, "No card asks the user about \(waiting.map { "#\($0.number)" }.joined(separator: ", ")) of "
            + "\(key.repository.ownerAndName), proposed by \(waiting.count == 1 ? "its task" : "their tasks"): queue \(waiting.count == 1 ? "it" : "them") "
            + "with queue_merge, cadence train, together with what else is ready, or leave \(waiting.count == 1 ? "it" : "them") to the user.")
    }

    /// Their tasks were closed: the user isn't asked about them any more,
    /// unless the Lead asked too.
    func dropProposals(_ numbers: Set<Int>, in key: MergeQueueKey) {
        guard let open = openMergeAsk(about: numbers, in: key) else { return }
        let isLeads = workspaces.first { $0.id == open.asker.workspaceID }?.isLead == true
        let leads = isLeads ? mergeAsks.named[key] ?? Set(Self.versions(open.lines).map(\.number)) : []
        let gone = Self.versions(open.lines).filter { numbers.contains($0.number) && !leads.contains($0.number) }
        takeOffCard(Set(gone.map(\.number)), in: key, saying: "The task that asked to merge \(MergeVersion.names(gone)) of "
            + "\(key.repository.ownerAndName) was closed: the user isn’t asked any more. If it is still meant to merge, queue it with queue_merge.")
    }

    private func mergeProposers(in controller: MergeQueueController, besides asker: Ask.Asker) -> [Int: String] {
        controller.taskAsks.reduce(into: [:]) { names, ask in
            guard ask.workspaceID != asker.workspaceID, let task = workspaces.first(where: { $0.id == ask.workspaceID }) else { return }
            names[ask.number] = AgentText.clean(task.title, maxLength: 60)
        }
    }

    // MARK: What an ask names

    /// Its queue; nil for a repository or a space no card of Nirux's named.
    func mergeAskQueue(_ ask: Ask) -> (key: MergeQueueKey, controller: MergeQueueController)? {
        guard ask.subject.kind == MergeVersion.kind, let repository = GitHubRepository(ownerAndName: ask.subject.scope),
              let spaceID = asks.space(of: ask.id) else { return nil }
        return (MergeQueueKey(projectID: spaceID, repository: repository), mergeQueue(projectID: spaceID, repository: repository))
    }

    /// Where it would queue now, on the space's Board as it is set up.
    private func mergeAskPlace(of ask: Ask, onProblem refuse: (String) -> Void) -> MergeAskPlace? {
        mergeAskQueue(ask).flatMap { mergeAskPlace(in: $0.key, onProblem: refuse) }
    }

    private func mergeAskPlace(in key: MergeQueueKey, onProblem refuse: (String) -> Void) -> MergeAskPlace? {
        guard mergeQueueQuit == nil else { refuse("Nirux is quitting."); return nil }
        guard mergeQueueConfirmation == nil else { refuse("A merge queue’s sheet is open."); return nil }
        guard hasTeam(inSpace: key.projectID) else { refuse("This space’s Lead and team are off."); return nil }
        guard let board = projectBoardLocation(projectID: key.projectID)?.board else { refuse("The space’s Board isn’t open (⌃⌘B)."); return nil }
        guard let section = board.sections.first(where: { board.repository(of: $0)?.gitHub == key.repository }),
              let settings = board.loaded(for: section)?.queueSettings else {
            refuse("\(key.repository.ownerAndName) isn’t set up in Board Settings now.")
            return nil
        }
        return MergeAskPlace(controller: mergeQueue(projectID: key.projectID, repository: key.repository), board: board, section: section, settings: settings)
    }

    static func versions(_ lines: [String]?) -> [MergeVersion] { (lines ?? []).compactMap(MergeVersion.init(line:)) }

    /// Express takes two at least.
    private static func cadence(_ asked: MergeQueue.Cadence, for count: Int) -> MergeQueue.Cadence {
        asked == .expressDisjoint && count < 2 ? .standard : asked
    }

    private static func cadence(of ask: Ask) -> MergeQueue.Cadence {
        MergeQueue.Cadence.allCases.first { $0.toolArgument == ask.option } ?? .standard
    }

    private static func names(_ offer: MergeAskOffer) -> String { MergeVersion.names(offer.confirmation.entries.map(MergeVersion.init)) }

    static func day(_ time: TimeInterval) -> String {
        Date(timeIntervalSince1970: time).formatted(date: .abbreviated, time: .shortened)
    }

    private static func goneText(_ numbers: Set<Int>) -> String {
        numbers.sorted().map { "#\($0)" }.joined(separator: ", ") + (numbers.count == 1 ? " is" : " are") + " merged or closed already."
    }

    private static func leftOutText(_ no: [String]?) -> String {
        let names = MergeVersion.names(versions(no))
        return names.isEmpty ? "" : "They left out \(names): don't queue that again unless they bring it up. "
    }

    private static let endComes = "A line comes to you when it ends, or stops by itself: don't wait for it awake."

    static func queueName(_ confirmation: MergeQueue.Confirmation) -> String {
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
