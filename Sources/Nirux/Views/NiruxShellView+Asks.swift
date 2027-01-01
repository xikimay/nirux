import AppKit

// MARK: - Nirux asks the user, on a card (docs/design/agreements.md, "The card")

/// What an ask's subject decides: `openAsk` and what follows it know none.
@MainActor
struct AskSubject {
    /// The user's click: `ask.yes` and `ask.no` name the lines, `card` holds
    /// those agreed to. An agreed ask is the subject's until it settles it
    /// (`settleAsk`) or asks again in its place (`openAsk(following:)`).
    let answered: (_ ask: Ask, _ card: AskCard) -> Void
    /// The line the agent gets at its end; nil: nothing to say.
    let news: (Ask) -> String?
    /// At each heartbeat while it waits: whether it still stands. No card:
    /// it was asked or agreed before the last quit, to be read and asked
    /// again, or settled.
    let follow: (_ ask: Ask, _ card: AskCard?) -> Void
    /// The card's button beside its answers (`AskCard.review`); `card` holds
    /// the lines ticked then.
    var review: ((_ ask: Ask, _ card: AskCard) -> Void)?
    /// The button of a line only the user can do (`AskCard.Line.button`): it answers nothing.
    var open: ((_ ask: Ask, _ line: String) -> Void)?
    /// The user called for it, not an agent: it comes before the others.
    var isUsersOwn = false
}

@MainActor
final class AsksState {
    /// By `Ask.Subject.kind`.
    var subjects: [String: AskSubject] = [:]
    /// By space, each read from its file at its first use.
    var books: [String: AskBook] = [:]
    /// What this run has to say of an end, by ask; else `AskSubject.news`.
    var news: [String: String] = [:]
    /// Those whose agent heard in this run that they can't show again yet.
    var toldWaiting: Set<String> = []
    /// When "full autonomy" last found it on already, by space.
    var toldAllowed: [String: Date] = [:]

    func space(of askID: String) -> String? { books.first { $0.value[askID] != nil }?.key }
}

extension NiruxShellView {
    // MARK: Opening

    /// Asks the user `card` in "Waiting for you", whatever it is about: its
    /// subject is in `asks.subjects`. Written before it shows; one ask is
    /// open for a subject, and another card for it takes its place. The
    /// agent ends its turn: the answer comes as a [Nirux Mission] line.
    /// `again`: the user wants to be asked what they refused.
    @discardableResult
    func openAsk(
        _ card: AskCard, by asker: Ask.Asker, inSpace spaceID: String, again: Bool = false, following: String? = nil, alerts: Bool = true
    ) -> AskOutcome {
        guard window != nil, asks.subjects[card.subject.kind] != nil else { return .noCard("Nirux has no window to show it in") }
        do {
            let outcome = try changeAsks(inSpace: spaceID) {
                $0.ask(card, by: asker, id: UUID().uuidString, again: again, following: following, at: Date().timeIntervalSince1970)
            }
            if case .asked = outcome {
                if following == nil, alerts { alert(of: card, by: asker, inSpace: spaceID) }
                updateSidebar()
            }
            return outcome
        } catch let problem as AskStore.Problem {
            return .noCard(problem.text)
        } catch {
            return .noCard("Nirux couldn’t save it: \(error.localizedDescription)")
        }
    }

    func askBook(ofSpace spaceID: String) throws -> AskBook {
        if let book = asks.books[spaceID] { return book }
        guard let store = AskStore(spaceID: spaceID) else { throw AskStore.Problem.unreadable }
        let book = AskBook(try store.load())
        asks.books[spaceID] = book
        return book
    }

    /// Written whole, then held: what can't be written didn't happen.
    @discardableResult
    func changeAsks<Result>(inSpace spaceID: String, _ change: (inout AskBook) -> Result) throws -> Result {
        let before = try askBook(ofSpace: spaceID)
        var book = before
        let result = change(&book)
        if book.asks != before.asks {
            book.prune(at: Date().timeIntervalSince1970)
            try AskStore(spaceID: spaceID)?.save(book.asks)
        }
        asks.books[spaceID] = book
        return result
    }

    /// As a question handed to the user alerts.
    private func alert(of card: AskCard, by asker: Ask.Asker, inSpace spaceID: String) {
        if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
        guard let place = askPlace(of: asker, inSpace: spaceID) else { return }
        place.workspace.raiseNotification(.waiting)
        place.workspace.onMetadataChanged?()
        sideEffects.notifyMissionQuestion(place.workspace.id, place.workspace.title, place.columnIndex, card.question)
    }

    /// Where it shows: at the agent that asked, else at its space's Lead.
    func askPlace(of asker: Ask.Asker, inSpace spaceID: String) -> (workspace: WorkspaceState, columnIndex: Int, column: ColumnState)? {
        liveColumn { $0.agentUUID == asker.agentUUID } ?? leadWorkspace(inSpace: spaceID).flatMap { lead in
            let terminal = lead.leadTerminal ?? lead.columns.first { $0.agentUUID != nil }
            return liveColumn { $0 === terminal }
        }
    }

    // MARK: Answers and ends

    /// A click on the card of `id`.
    func answerAsk(_ id: String, _ answer: AskAnswer) {
        guard let spaceID = asks.space(of: id), let book = asks.books[spaceID], let ask = book[id], let card = book.cards[id],
              let subject = asks.subjects[ask.subject.kind] else { return }
        defer { updateSidebar() }
        switch answer {
        case .tick(let line):
            // Kept in this run at least.
            if (try? changeAsks(inSpace: spaceID) { $0.tick(line, of: id) }) == nil { asks.books[spaceID]?.tick(line, of: id) }
        case .review: subject.review?(ask, card.ticked)
        case .open(let line): if card.lines.contains(where: { $0.id == line && $0.button != nil }) { subject.open?(ask, line) }
        case .yes, .no:
            do {
                let answered = try changeAsks(inSpace: spaceID) { $0.answer(id, isYes: answer == .yes, at: Date().timeIntervalSince1970) }
                guard let answered else { return }
                putOutAlert(of: ask, inSpace: spaceID)
                subject.answered(answered.ask, answered.card)
                tellAskEnds()
            } catch {
                showToast("Nirux couldn’t save your answer, so nothing was done: \(error.localizedDescription)", tone: .error)
            }
        }
    }

    /// Nothing more comes of it (`AskBook.settle`): its agent hears `news`,
    /// else what its subject says of it.
    func settleAsk(_ ask: Ask, yes: [String] = [], no: [String] = [], saying news: String? = nil) {
        guard let spaceID = asks.space(of: ask.id) else { return }
        asks.news[ask.id] = news
        let now = Date().timeIntervalSince1970
        do {
            try changeAsks(inSpace: spaceID) { $0.settle(ask.id, yes: yes, no: no, at: now) }
        } catch {
            // The file still holds it: read again after a relaunch.
            asks.books[spaceID]?.settle(ask.id, yes: yes, no: no, at: now)
            NiruxDebugLog.log("Asks: couldn't save an end: \(error)")
        }
        putOutAlert(of: ask, inSpace: spaceID)
        tellAskEnds()
    }

    /// The user agreed to `lines` elsewhere than on a card.
    func forgetRefusals(of lines: [String], in subject: Ask.Subject, inSpace spaceID: String) {
        do {
            try changeAsks(inSpace: spaceID) { $0.forgetNo(to: lines, in: subject) }
        } catch {
            NiruxDebugLog.log("Asks: couldn't save a later yes: \(error)")
        }
    }

    /// Once nothing else of its agent's workspace waits for the user.
    func putOutAlert(of ask: Ask, inSpace spaceID: String) {
        if let workspace = askPlace(of: ask.asker, inSpace: spaceID)?.workspace { putOutAlert(in: workspace) }
    }

    /// Once nothing else of `workspace` waits for the user.
    func putOutAlert(in workspace: WorkspaceState) {
        guard workspace.notification == .waiting, askQuestions[workspace.id] == nil, !missionQuestionsHandedToUser.values.contains(workspace.id),
              !requestsState.requests.contains(where: { !$0.isAsk && $0.taskID == workspace.id }) else { return }
        workspace.notification = nil
        workspace.onMetadataChanged?()
    }

    /// Each end, once, to the agent that asked, else to its space's Lead:
    /// told in the file only once it went in, so that a quit loses none.
    func tellAskEnds() {
        let now = Date().timeIntervalSince1970
        let queued = pendingLeadNotices.count
        for (spaceID, book) in asks.books {
            for ask in book.untold(at: now) {
                let id = Self.askNoticePrefix + ask.id
                guard !missionWaits.typing.contains(id), !pendingLeadNotices.contains(where: { $0.id == id }),
                      let news = asks.news[ask.id] ?? asks.subjects[ask.subject.kind]?.news(ask),
                      let notice = askNotice(news, id: id, of: ask, inSpace: spaceID, at: now) else { continue }
                pendingLeadNotices.append(notice)
            }
        }
        if pendingLeadNotices.count != queued { typeLeadNotices() }
    }

    /// What its agent hears while it still waits, once for an ask: another
    /// run's can't show again yet, or a line of it is done.
    func tellAskWaits(_ ask: Ask, saying news: String) {
        guard !asks.toldWaiting.contains(ask.id), let spaceID = asks.space(of: ask.id),
              let notice = askNotice(news, id: UUID().uuidString, of: ask, inSpace: spaceID, at: Date().timeIntervalSince1970) else { return }
        asks.toldWaiting.insert(ask.id)
        pendingLeadNotices.append(notice)
        typeLeadNotices()
    }

    /// The space is deleted: those that asked wait for an answer that can't come.
    func dropAsks(ofSpace spaceID: String) {
        for ask in asks.books[spaceID]?.open ?? [] {
            asks.toldWaiting.remove(ask.id)
            tellAskWaits(ask, saying: "The user deleted the space, and with it the card that waited for them: they agreed to nothing on it.")
        }
        asks.books[spaceID] = nil
    }

    /// Nil while nobody is there to read it.
    private func askNotice(_ news: String, id: String, of ask: Ask, inSpace spaceID: String, at now: TimeInterval) -> LeadNotice? {
        let asker = liveColumn { $0.agentUUID == ask.asker.agentUUID }.map {
            NewTask.MissionParent(workspaceID: $0.workspace.id, agentUUID: ask.asker.agentUUID)
        }
        return (asker ?? leadMissionParent(inSpace: spaceID)).map { reader in
            LeadNotice(
                id: id, workspaceID: reader.workspaceID, agentUUID: reader.agentUUID, text: "\(MissionPromptText.prefix) \(news)",
                queuedAt: now, lifetime: AskBook.newsLifetime
            )
        }
    }

    private static let askNoticePrefix = "ask-"

    func noteAskTold(_ notice: LeadNotice) {
        guard notice.id.hasPrefix(Self.askNoticePrefix) else { return }
        noteAskTold(String(notice.id.dropFirst(Self.askNoticePrefix.count)))
    }

    /// Its agent heard of its end, or hears of it another way.
    func noteAskTold(_ id: String) {
        guard let spaceID = asks.space(of: id) else { return }
        asks.news[id] = nil
        let now = Date().timeIntervalSince1970
        do {
            try changeAsks(inSpace: spaceID) { $0.noteTold(id, at: now) }
        } catch {
            // Not twice in this run.
            asks.books[spaceID]?.noteTold(id, at: now)
        }
    }

    /// At each heartbeat: every ask that waits, as its subject finds it now.
    func followAsks() {
        for spaceID in profiles.map(\.id) {
            guard let book = try? askBook(ofSpace: spaceID) else { continue }
            book.leftOver.forEach { asks.subjects[$0.subject.kind]?.follow($0, nil) }
            book.shown.forEach { asks.subjects[$0.ask.subject.kind]?.follow($0.ask, $0.card) }
        }
        tellAskEnds()
    }

    // MARK: What shows them

    /// Every open card, the user's own first, then the oldest: shown even with
    /// its agent on screen, since no terminal answers it.
    var askRequests: [WaitingRequest] {
        asks.books.flatMap { spaceID, book in book.shown.map { (spaceID: spaceID, ask: $0.ask, card: $0.card) } }
            .sorted { (isUsersOwn($0.ask) ? 0 : 1, $0.ask.openedAt) < (isUsersOwn($1.ask) ? 0 : 1, $1.ask.openedAt) }
            .map { shown in
                let place = askPlace(of: shown.ask.asker, inSpace: shown.spaceID)
                let title = place.map { requestTitle(of: $0.workspace) } ?? profiles.first { $0.id == shown.spaceID }?.name
                return WaitingRequest(
                    taskID: place?.workspace.id ?? shown.spaceID, columnID: place?.column.id, taskTitle: title ?? "Nirux",
                    icon: StateIcon(.needsYou(.question)), waited: SidebarView.cardAge(since: shown.ask.openedAt),
                    kind: .ask(id: shown.ask.id, shown.card)
                )
            }
    }

    private func isUsersOwn(_ ask: Ask) -> Bool { asks.subjects[ask.subject.kind]?.isUsersOwn == true }

    /// What each task's agent has open, for its row: the first.
    var askQuestions: [String: String] {
        Dictionary(askRequests.map { ($0.taskID, $0.prompt) }) { first, _ in first }
    }
}
