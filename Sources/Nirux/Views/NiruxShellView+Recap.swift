import AppKit
import NiruxCore

// MARK: - What merged without asking while the user was away (docs/design/agreements.md, "While you were away"; Specs/Agreements/Recap.tla)

extension NiruxShellView {
    /// Since when the user is away, when they are to be told of what merges now.
    func absenceToTell() -> TimeInterval? {
        checkAway()
        return catchUpEnabled ? catchUpState.tracker.awaySince : nil
    }

    /// The card comes with the user.
    func followLog() {
        guard catchUpEnabled else { return }
        catchUpState.followsLog = true
        (catchUpState.spacesAskedAbout, catchUpState.quietSpaces) = ([], [])
        readRecaps()
    }

    /// The card as the spaces' logs have it, read off the main thread.
    func readRecaps() {
        let read = UUID(), spaces = profiles.map(\.id)
        catchUpState.logRead = read
        MergeQueueDriver.runOffMain({
            spaces.map { (space: $0, recap: AgreementLog.shared.recap(spaceID: $0)) }
        }, then: { [weak self] recaps in
            guard let self, catchUpState.logRead == read else { return }
            catchUpState.logRead = nil
            let recaps = recaps.filter { recap in self.profiles.contains { $0.id == recap.space } }
            let merged = Dictionary(uniqueKeysWithValues: recaps.filter { !$0.recap.merged.isEmpty }.map { ($0.space, $0.recap.merged) })
            if merged != catchUpState.merged {
                catchUpState.merged = merged
                showCatchUpCard()
            }
            guard catchUpState.followsLog else { return }
            for (space, recap) in recaps where !recap.unanswered.isEmpty && catchUpState.spacesAskedAbout.insert(space).inserted {
                readAnswers(inSpace: space)
            }
        })
    }

    /// Nirux quit before it heard what came of some merges: GitHub says.
    private func readAnswers(inSpace spaceID: String) {
        let reading = startReading(spaceID)
        MergeQueueDriver.runOffMain({ _ = reading.withMerges(reading.noted()) }, then: { [weak self] in self?.readRecaps() })
    }

    /// The user saw these merges, and no other.
    func tell(_ merged: [Agreement.Intent], inSpace space: String) {
        guard !merged.isEmpty, profiles.contains(where: { $0.id == space }) else { return }
        let left = (catchUpState.merged[space] ?? []).filter { !merged.contains($0) }
        catchUpState.merged[space] = left.isEmpty ? nil : left
        AgreementLog.shared.write([.told(at: Date().timeIntervalSince1970, merged.map(\.pullRequest))], spaceID: space)
        // It may have started before this line.
        if catchUpState.logRead != nil { readRecaps() }
    }

    /// The setting is off: nothing piles up for when it is on again.
    func forgetRecaps() {
        (catchUpState.merged, catchUpState.followsLog, catchUpState.logRead) = ([:], false, nil)
        AgreementLog.shared.dropRecaps(spaceIDs: profiles.map(\.id))
    }

    // MARK: The line on the card

    func sidebarRecap(inSpace spaceID: String) -> SidebarCatchUp.Recap? {
        guard let merged = catchUpState.merged[spaceID] else { return nil }
        let waiting = asks.books[spaceID]?.shown.filter { $0.ask.subject.kind == MergeVersion.kind } ?? []
        return SidebarCatchUp.Recap(
            merged: merged.map(\.pullRequest), waiting: waiting.reduce(0) { $0 + $1.card.lines.count },
            end: merged.compactMap(\.awaySince).min().flatMap { endOfRights(inSpace: spaceID, since: $0) }
        )
    }

    /// Nil while something still merges without asking, unless "full autonomy" is what ended.
    private func endOfRights(inSpace spaceID: String, since: TimeInterval) -> String? {
        guard let (right, end) = endedRights(inSpace: spaceID).filter({ $0.value.timeIntervalSince1970 > since }).max(by: { $0.value < $1.value })
        else { return nil }
        let isMorning = asks.books[spaceID]?.wasMorning(right, until: end) == true, now = sideEffects.wallNow()
        guard isMorning || mergeRights(inSpace: spaceID).isEmpty else { return nil }
        return (isMorning ? "Full autonomy" : "Merging without asking") + " ended "
            + (Calendar.current.isDate(end, inSameDayAs: now) ? "at " : "on ") + MergeRule.time(end, from: now)
    }
}
