import AppKit

// MARK: - "Always…": a right to merge given for a time (docs/design/agreements.md, "The rule"; Specs/Agreements/Rule.tla)

extension NiruxShellView {
    var ruleSubject: AskSubject {
        AskSubject(
            answered: { [weak self] ask, card in self?.ruleAnswered(ask, card) },
            // Its agent asked for nothing.
            news: { _ in nil },
            follow: { [weak self] ask, card in self?.followRule(ask, card) }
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

    /// For a day after the last yes: it gives nothing, and the next yes offers it again.
    func ruleOffer(on workspace: WorkspaceState) -> SidebarRuleOffer? {
        let spaceID = workspace.profileID, right = sparingRight(inSpace: spaceID), now = sideEffects.wallNow()
        guard let book = asks.books[spaceID] else { return nil }
        let row = book.yesesInARow(sparedBy: right, at: now), subject = MergeRule.subject(ofSpace: spaceID)
        guard let last = row.first, let lastAt = last.endedAt, now.timeIntervalSince1970 - lastAt < AskBook.newsLifetime,
              workspace.isLead || (right == .tasksQueue && workspace.id == last.asker.workspaceID) else { return nil }
        let ended = endedRights(inSpace: spaceID)[right].flatMap { lastAt >= $0.timeIntervalSince1970 && !book.hadNo(since: $0) ? $0 : nil }
        guard row.count >= MergeRule.yeses || ended != nil, !book.open.contains(where: { $0.subject == subject }),
              book.refusal(of: right.rawValue, in: subject, at: now.timeIntervalSince1970) == nil,
              givenRights?.unread.contains(spaceID) == false, hasTeam(inSpace: spaceID), !mergeRights(inSpace: spaceID).contains(right)
        else { return nil }
        return SidebarRuleOffer(right: right, yeses: row.count, ended: ended)
    }

    /// "Always…": opens the card, which alone gives something.
    func openOfferedRule(on workspaceID: String) {
        guard let workspace = workspaces.first(where: { $0.id == workspaceID }), let offer = ruleOffer(on: workspace),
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
    }

    // MARK: The card

    /// Shows the card that gives `rule`, at the row of `asker`: the user asked for it, so nothing alerts.
    func openRule(_ rule: MergeRule, sparing merges: [String], by asker: Ask.Asker, inSpace spaceID: String) {
        guard let space = profiles.first(where: { $0.id == spaceID }) else { return }
        let card = rule.card(setupValues(ofSpace: spaceID), sparing: merges, inSpace: spaceID, named: space.name)
        if case .noCard(let reason) = openAsk(card, by: asker, inSpace: spaceID, again: true, alerts: false) {
            return showToast("Nothing to allow here now: \(reason)", tone: .error)
        }
        let ask = asks.books[spaceID]?.open.first { $0.subject == card.subject }
        openInbox(choosing: askRequests.first { if case .ask(ask?.id, _) = $0.kind { true } else { false } })
    }

    /// One from before the last quit isn't asked again: its offer is.
    private func followRule(_ ask: Ask, _ card: AskCard?) {
        guard let spaceID = asks.space(of: ask.id) else { return }
        let canGive = MergeRule(ask, ask.lines).map { isStillOffered($0, inSpace: spaceID) } ?? false
        let left = Set(ask.lines).subtracting(mergeRights(inSpace: spaceID).map(\.rawValue))
        guard card == nil || !canGive || left.isEmpty else { return }
        noteAskTold(ask.id)
        settleAsk(ask)
    }

    private func isStillOffered(_ rule: MergeRule, inSpace spaceID: String) -> Bool { rule.end > sideEffects.wallNow() && hasTeam(inSpace: spaceID) }

    private func ruleAnswered(_ ask: Ask, _ card: AskCard) {
        noteAskTold(ask.id)
        guard ask.end == .agreed, let spaceID = asks.space(of: ask.id), let rule = MergeRule(ask, ask.yes ?? []) else { return }
        let known = SetupSetting.named(inSpace: spaceID), before = setupValues(ofSpace: spaceID)
        // One that lasts as long already stays as it is.
        let rights = rule.rights.filter { right in
            before.space[keyPath: right.key] != true || before.rightEnds[right].map { $0 < rule.end } == true
        }
        var after = before
        for right in rights {
            known[right.rawValue]?.set(.flag(true), &after)
            after.rightEnds[right] = rule.end
        }
        let canGive = isStillOffered(rule, inSpace: spaceID)
        let saved = canGive ? save(rights.compactMap { known[$0.rawValue] }, from: after, inSpace: spaceID).saved : []
        if !saved.isEmpty {
            if let row = askPlace(of: ask.asker, inSpace: spaceID)?.workspace {
                note(saved, before: before, after: after, inSpace: spaceID, by: row)
            } else {
                showToast("It is on until \(MergeRule.time(rule.end)). Turn it off in Space Settings › Lead.")
            }
        }
        let missed = rights.filter { right in !saved.contains { $0.right == right } }
        if !missed.isEmpty { try? changeAsks(inSpace: spaceID) { $0.dropYes(ask.id, to: missed.map(\.rawValue)) } }
        // The toast says why it wasn't written: the card stays, to try again.
        if !missed.isEmpty, canGive, case .asked = openAsk(card, by: ask.asker, inSpace: spaceID, again: true, following: ask.id) { return }
        settleAsk(ask)
    }
}
