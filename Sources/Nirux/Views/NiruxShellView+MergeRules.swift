import AppKit

// MARK: - Rights to merge given for a time, by "Always…" or "full autonomy" (docs/design/agreements.md, "The rule";
// Specs/Agreements/Rule.tla)

extension NiruxShellView {
    var ruleSubject: AskSubject {
        AskSubject(
            answered: { [weak self] ask, card in self?.ruleAnswered(ask, card) },
            news: Self.ruleNews,
            follow: { [weak self] ask, card in self?.followRule(ask, card) },
            isUsersOwn: true
        )
    }

    // MARK: The offer

    /// The right that would spare the user the merge cards of this space: with a Lead, what tasks propose is its to queue.
    func sparingRight(inSpace spaceID: String) -> MergeRight { leadWorkspace(inSpace: spaceID) == nil ? .tasksQueue : .leadStartsQueue }

    /// A queue starts with these yeses. One it has a part of isn't marked: the rest may be the user's to judge.
    func noteSpared(_ offer: MergeAskOffer, in key: MergeQueueKey) {
        guard let right = offer.spared else { return }
        do {
            try changeAsks(inSpace: key.projectID) { book in
                for (answer, yeses) in Dictionary(grouping: mergeAsks.yeses[key], by: \.value.answer) {
                    let agreed = book[answer].map { Self.versions($0.yes).map(\.number) } ?? yeses.map(\.key)
                    guard offer.numbers.isSuperset(of: agreed) else { continue }
                    if book[answer] == nil, let yes = yeses.first?.value, let asker = yes.asker {
                        let lines = yeses.compactMap { number, yes in yes.heads.first.map { MergeVersion(number: number, head: $0).line } }.sorted()
                        _ = book.note(isYes: true, to: lines, of: Self.mergeSubject(key.repository), by: asker, id: answer, at: yes.at)
                        book.settle(answer, yes: lines, no: [], at: yes.at)
                        book.noteTold(answer, at: yes.at)
                    }
                    book.noteSpared(answer, by: right)
                }
            }
        } catch {
            NiruxDebugLog.log("Asks: couldn't save what a right would have spared: \(error)")
        }
    }

    /// For a day after the last yes, by the workspace whose row has it: it gives nothing, and the next yes offers it again.
    func ruleOffers(inSpaces spaces: Set<String>) -> [String: SidebarRuleOffer] {
        Dictionary(uniqueKeysWithValues: spaces.compactMap(ruleOffer))
    }

    private func ruleOffer(inSpace spaceID: String) -> (workspaceID: String, offer: SidebarRuleOffer)? {
        let lead = leadWorkspace(inSpace: spaceID), right = sparingRight(inSpace: spaceID), now = sideEffects.wallNow()
        guard let book = asks.books[spaceID] else { return nil }
        let row = book.yesesInARow(sparedBy: right, at: now), subject = MergeRule.subject(ofSpace: spaceID)
        guard let last = row.first, let lastAt = last.endedAt, now.timeIntervalSince1970 - lastAt < AskBook.newsLifetime else { return nil }
        let ended = endedRights(inSpace: spaceID)[right].flatMap { end in
            lastAt >= end.timeIntervalSince1970 && !book.hadNo(since: end) && !book.wasMorning(right, until: end) ? end : nil
        }
        guard row.count >= MergeRule.yeses || ended != nil, !book.open.contains(where: { $0.subject == subject }),
              book.refusal(of: MergeRule([right], until: now).line(right), in: subject, at: now.timeIntervalSince1970) == nil,
              givenRights?.unread.contains(spaceID) == false else { return nil }
        let defaults = spaceDefaults(spaceID)
        guard defaults.hasTeam, !defaults.mergeRights.contains(right) else { return nil }
        return (lead?.id ?? last.asker.workspaceID, SidebarRuleOffer(right: right, yeses: row.count, ended: ended))
    }

    /// "Always…": opens the card, which alone gives something.
    func openOfferedRule(on workspaceID: String) {
        guard let workspace = workspaces.first(where: { $0.id == workspaceID }), let offer = ruleOffers(inSpaces: [workspace.profileID])[workspaceID],
              let end = Calendar.current.date(byAdding: .day, value: MergeRule.days, to: sideEffects.wallNow()),
              let row = asks.books[workspace.profileID]?.yesesInARow(sparedBy: offer.right, at: sideEffects.wallNow()), let last = row.first
        else { return }
        let spared = Dictionary(grouping: row.prefix(MergeRule.yeses), by: \.subject.scope).sorted { $0.key < $1.key }.flatMap { scope, asks in
            Set(asks.flatMap { Self.versions($0.yes) }.map(\.number)).sorted().map { (scope, $0) }
        }
        let isOneRepository = Set(spared.map(\.0)).count == 1
        openRule(
            MergeRule([offer.right], until: end), sparing: spared.map { (isOneRepository ? "" : $0) + "#\($1)" },
            by: Ask.Asker(workspaceID: workspaceID, agentUUID: workspace.leadTerminal?.agentUUID ?? last.asker.agentUUID),
            inSpace: workspace.profileID
        )
        let subject = MergeRule.subject(ofSpace: workspace.profileID), ask = asks.books[workspace.profileID]?.open.first { $0.subject == subject }
        openInbox(choosing: askRequests.first { if case .ask(ask?.id, _) = $0.kind { true } else { false } })
    }

    // MARK: "Full autonomy"

    /// The user typed it to this agent. Its card shows on its row and in "Waiting for you", without the keyboard: they may type on.
    func openMorningRule(toldTo agentUUID: String?, in workspace: WorkspaceState) {
        let spaceID = workspace.profileID, now = sideEffects.wallNow()
        guard hasMergeQueue(inSpace: spaceID), let end = MergeRule.morning(after: now) else { return }
        guard let rule = morningRule(until: end, inSpace: spaceID) else { return sayMergingIsAllowed(inSpace: spaceID, at: now) }
        let agent = agentUUID ?? workspace.columns.compactMap(\.agentUUID).first ?? ""
        let isShown = openRule(rule, by: Ask.Asker(workspaceID: workspace.id, agentUUID: agent), inSpace: spaceID)
        if isShown, !isSidebarExpanded { showToast("“Full autonomy” waits for your click, in “Waiting for you”") }
    }

    /// What isn't on for as long. Nil: the queue starts without the user until then already.
    private func morningRule(until end: Date, inSpace spaceID: String) -> MergeRule? {
        let on = mergeRights(inSpace: spaceID), ends = rightEnds(inSpace: spaceID), right = sparingRight(inSpace: spaceID)
        let left = [right, .leadSkipsLocalReview].filter { !on.contains($0) || ends[$0, default: .distantFuture] < end }
        guard left.first == right else { return nil }
        return MergeRule(right == .leadStartsQueue ? left : [right], until: end, by: .morning)
    }

    private func hasMergeQueue(inSpace spaceID: String) -> Bool {
        guard Self.spaceCanHaveLead(spaceID), hasTeam(inSpace: spaceID), let board = BoardConfigStore(spaceID: spaceID)?.load() else { return false }
        return board.entries.contains { board.view(for: $0.slot).queueSettings != nil }
    }

    private func sayMergingIsAllowed(inSpace spaceID: String, at now: Date) {
        guard asks.toldAllowed[spaceID].map({ !Calendar.current.isDate($0, inSameDayAs: now) }) ?? true else { return }
        asks.toldAllowed[spaceID] = now
        let right = sparingRight(inSpace: spaceID), until = rightEnds(inSpace: spaceID)[right].map { ", until \(MergeRule.time($0))" } ?? ""
        let isWhole = right == .tasksQueue || mergeRights(inSpace: spaceID).contains(.leadSkipsLocalReview)
        showToast("Merging without asking is on already\(until)" + (isWhole ? "" : ". What no local code review has read still waits for you"))
    }

    // MARK: The card

    /// Shows the card that gives `rule`, at the row of `asker`: the user asked for it, so nothing alerts. Whether it shows.
    @discardableResult
    func openRule(
        _ rule: MergeRule, sparing merges: [String] = [], by asker: Ask.Asker, inSpace spaceID: String, following: String? = nil
    ) -> Bool {
        guard let space = profiles.first(where: { $0.id == spaceID }) else { return false }
        let card = rule.card(setupValues(ofSpace: spaceID), sparing: merges, inSpace: spaceID, named: space.name, at: sideEffects.wallNow())
        guard case .noCard(let reason) = openAsk(card, by: asker, inSpace: spaceID, again: true, following: following, alerts: false) else { return true }
        // One Nirux replaces by itself is tried again at each heartbeat, without a word.
        if following == nil { showToast("Nothing to allow here now: \(reason)", tone: .error) }
        return false
    }

    /// "Always…" from before the last quit isn't asked again: its offer is. The words had no offer: their card is, with what
    /// isn't on since.
    private func followRule(_ ask: Ask, _ card: AskCard?) {
        guard let spaceID = asks.space(of: ask.id) else { return }
        if let rule = MergeRule(ask, ask.lines), isStillOffered(rule, inSpace: spaceID) {
            switch rule.way {
            case .always: if card != nil, !Set(rule.rights).isSubset(of: mergeRights(inSpace: spaceID)) { return }
            case .morning:
                if let now = morningRule(until: rule.end, inSpace: spaceID) {
                    if card == nil || now != rule { openRule(now, by: ask.asker, inSpace: spaceID, following: ask.id) }
                    return
                }
            }
        }
        noteAskTold(ask.id)
        settleAsk(ask)
    }

    /// Its end may come from a file: no later than the words would give now.
    private func isStillOffered(_ rule: MergeRule, inSpace spaceID: String) -> Bool {
        let now = sideEffects.wallNow()
        return rule.end > now && hasTeam(inSpace: spaceID) && (rule.way == .always || MergeRule.morning(after: now).map { rule.end <= $0 } == true)
    }

    private func ruleAnswered(_ ask: Ask, _ card: AskCard) {
        if MergeRule(ask, ask.lines)?.way != .morning { noteAskTold(ask.id) }
        guard ask.end == .agreed, let spaceID = asks.space(of: ask.id), let rule = MergeRule(ask, ask.yes ?? []) else { return }
        let known = SetupSetting.named(inSpace: spaceID), before = setupValues(ofSpace: spaceID)
        let starts = rule.rights.contains(.leadStartsQueue) || before.space.leadStartsMergeQueue == true
        // One that lasts as long already stays as it is.
        let rights = rule.rights.filter { right in
            (before.space[keyPath: right.key] != true || before.rightEnds[right].map { $0 < rule.end } == true)
                && (right != .leadSkipsLocalReview || starts)
        }
        var after = before
        for right in rights {
            known[right.rawValue]?.set(.flag(true), &after)
            after.rightEnds[right] = rule.end
        }
        let canGive = isStillOffered(rule, inSpace: spaceID)
        if !canGive { showToast("Nothing was allowed: this card ended", tone: .error) }
        let saved = canGive ? save(rights.compactMap { known[$0.rawValue] }, from: after, inSpace: spaceID).saved : []
        if !saved.isEmpty {
            if let row = askPlace(of: ask.asker, inSpace: spaceID)?.workspace {
                note(saved, before: before, after: after, inSpace: spaceID, by: row)
            } else {
                showToast("It is on until \(MergeRule.time(rule.end)). Turn it off in Space Settings › Lead.")
            }
        }
        let missed = rights.filter { right in !saved.contains { $0.right == right } }
        if !missed.isEmpty { try? changeAsks(inSpace: spaceID) { $0.dropYes(ask.id, to: missed.map(rule.line)) } }
        // The toast says why it wasn't written: the card stays, to try again.
        guard canGive, missed.isEmpty else {
            noteAskTold(ask.id)
            if canGive, case .asked = openAsk(card, by: ask.asker, inSpace: spaceID, again: true, following: ask.id) { return }
            return settleAsk(ask)
        }
        settleAsk(ask, saying: rule.way == .morning ? tellLeadOfMorning(rule, askedOf: ask.asker, inSpace: spaceID) : nil)
    }

    // MARK: What agents hear

    /// The Lead, who queues, hears what the agent the user wrote to does.
    private func tellLeadOfMorning(_ rule: MergeRule, askedOf asker: Ask.Asker, inSpace spaceID: String) -> String {
        let how = if sparingRight(inSpace: spaceID) == .tasksQueue {
            "queue_pull_request puts a task’s own pull request in the next train, and no card asks them first."
        } else {
            "the Lead queues what is ready with queue_merge, and no card asks them first. "
                + (mergeRights(inSpace: spaceID).contains(.leadSkipsLocalReview) ? "That goes for what no local code review has read too."
                    : "What no local code review has read still asks them.")
        }
        let news = "The user gave full autonomy to merge in this space until \(MergeRule.time(rule.end)): \(how) Nirux queues what waited for "
            + "their click and can go. What the queue would warn of, and what they said no to, still waits for them."
        if let lead = leadMissionParent(inSpace: spaceID), lead.agentUUID != asker.agentUUID, liveColumn(where: { $0.agentUUID == asker.agentUUID }) != nil {
            tellProposer(lead, news)
        }
        return news
    }

    /// Of "Always…", its agent asked for nothing.
    private static func ruleNews(_ ask: Ask) -> String? {
        guard MergeRule(ask, ask.lines)?.way == .morning else { return nil }
        return switch ask.end {
        case .refused: "The user chose Not Now on the card of “full autonomy”: it allowed nothing, and merges ask them as before."
        case .agreed: "The user answered the card of “full autonomy”, and Nirux quit before you heard what came of it: read_setup says what may "
            + "merge without asking, and until when."
        case .dropped, .replaced, nil: nil
        }
    }
}
