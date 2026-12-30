import Foundation
import NiruxCore

/// Mission messages a hook of the agent takes instead of typing
/// (docs/design/mission-delivery.md): posted to the mailbox while a waiter
/// waits on the recipient's conversation, recorded once its transcript shows
/// the model took one in.
extension NiruxShellView {
    /// Leaves `delivery` to the waiter hook of `column`'s `claude`
    /// (`foreground`); false when typing carries it. `places`: the mailbox's
    /// at the start of the pass; `text`: the letter's, read only to post it;
    /// `enabled`: the pilot is on in Settings, else nothing new is posted.
    func leaveToHook(
        _ delivery: MissionStore.AcceptedEvent, in column: ColumnState, foreground: ForegroundProcess?,
        places: [String: MissionLetterPlace], now: TimeInterval, enabled: Bool, text: () -> String?
    ) -> Bool {
        leaveToHook(
            delivery.event.id, sentTo: delivery.event.kind == .instruction ? delivery.event.childSessionID : nil, in: column,
            foreground: foreground, places: places, now: now, enabled: enabled, text: text
        )
    }

    /// The same for the message `id` (a Lead notice's `waitID` too), which
    /// only the conversation `sentTo` takes, if set.
    func leaveToHook(
        _ id: String, sentTo: String?, in column: ColumnState, foreground: ForegroundProcess?,
        places: [String: MissionLetterPlace], now: TimeInterval, enabled: Bool, text: () -> String?
    ) -> Bool {
        let mailbox = MissionWaitHook.mailbox
        let recipient = foreground?.agent == .claude ? conversation(of: column, foreground: foreground) : nil
        var place = places[id]
        while true {
            let ended = place.map { place in
                guard case .claimed(let conversation, let claimedAt) = place else { return false }
                return !Self.claudeRuns(conversation, since: claimedAt, in: mailbox)
            } ?? false
            let step = MissionDeliveryPolicy.hookStep(
                place: place, recipient: recipient, ended: ended, sentTo: sentTo, isArmed: { enabled && mailbox.isArmed($0) }
            )
            switch step {
            case .leave:
                missionWaits.handedToHooks[id] = missionWaits.handedToHooks[id] ?? now
                return true
            case .release:
                guard let claim = mailbox.claims().first(where: { $0.letter.id == id }) else {
                    place = nil
                    continue
                }
                // Recorded if the model read it, else it goes again: the transcript says.
                checkClaim(claim, sessionEnded: true)
                missionWaits.handedToHooks[id] = missionWaits.handedToHooks[id] ?? now
                return true
            case .retract(let conversation):
                switch try? mailbox.retract(id, from: conversation) {
                case .retracted?: place = .owed(conversation: conversation)
                case .unknown?: place = nil
                // A waiter claimed it meanwhile; a disk error tries again next pass.
                case .claimed?, nil:
                    missionWaits.handedToHooks[id] = missionWaits.handedToHooks[id] ?? now
                    return true
                }
            case .post(let conversation):
                let offset = mailbox.transcript(of: conversation).flatMap { try? FileManager.default.attributesOfItem(atPath: $0)[.size] as? UInt64 }
                let posted = text().flatMap { try? mailbox.post(.init(id: id, text: $0, postedAt: now, transcriptOffset: offset), to: conversation) }
                if posted == true {
                    missionWaits.handedToHooks[id] = missionWaits.handedToHooks[id] ?? now
                    return true
                }
                // A letter of that id is there already: where it is decides.
                if posted == false, let found = mailbox.places()[id] {
                    place = found
                    continue
                }
                missionWaits.handedToHooks[id] = nil
                return false
            case .type:
                missionWaits.handedToHooks[id] = nil
                return false
            }
        }
    }

    /// Checks the claims of each session a hook event of `events` ends a
    /// turn of, or ends (`checkClaim`).
    func settleHookClaims(after events: [AgentHookEvent]) {
        let ends = events.filter {
            $0.kind == .claude && $0.agentID == nil && $0.sessionID != nil && [.stop, .stopFailure, .sessionEnd].contains($0.name)
        }
        guard !ends.isEmpty else { return }
        for claim in MissionWaitHook.mailbox.claims() {
            let later = ends.filter { $0.sessionID == claim.conversation && $0.timestamp >= claim.claimedAt }
            guard !later.isEmpty else { continue }
            checkClaim(claim, sessionEnded: later.contains { $0.name == .sessionEnd })
        }
    }

    /// At launch: each claim the model took in counts as delivered; the
    /// rest, whose claude went with the last run, go again (`checkClaim`).
    /// Only Mission claims wait for the ledger to be readable.
    func settleMissionMailbox() {
        let mailbox = MissionWaitHook.mailbox
        let ledgerLoaded = MissionStore.shared.ensureLoaded()
        for claim in mailbox.claims() where ledgerLoaded || LeadNotice.isNotice(claim.letter.id) {
            checkClaim(claim, sessionEnded: !Self.claudeRuns(claim.conversation, since: claim.claimedAt, in: mailbox))
        }
        mailbox.sweep(now: Date().timeIntervalSince1970)
    }

    /// Records `claim` as delivered once its session's transcript shows the
    /// model read it; else frees it to go again when `sessionEnded`. The
    /// transcript is read off the main thread; a session's end that comes
    /// meanwhile counts for that read.
    func checkClaim(_ claim: MissionMailbox.Claim, sessionEnded: Bool) {
        let id = claim.letter.id
        // Read already: `recordLater` tries its record again.
        guard missionWaits.unrecordedClaims[id] == nil else { return }
        let checking = missionWaits.checkingClaims[id]
        missionWaits.checkingClaims[id] = sessionEnded || checking == true
        guard checking == nil else { return }
        let transcript = MissionWaitHook.mailbox.transcript(of: claim.conversation)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let readAt = MissionWaitHook.modelRead(claim.letter, claimedAt: claim.claimedAt, transcript: transcript)
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.settle(claim, readAt: readAt) }
            }
        }
    }

    /// `readAt`: when the model read it, nil if it didn't.
    private func settle(_ claim: MissionMailbox.Claim, readAt: TimeInterval?) {
        let mailbox = MissionWaitHook.mailbox
        let id = claim.letter.id
        let sessionEnded = missionWaits.checkingClaims.removeValue(forKey: id) ?? false
        let lastWait = missionWaits.unrecordedClaims.removeValue(forKey: id)
        // Another settled it meanwhile.
        guard readAt != nil || sessionEnded, mailbox.claims().contains(claim) else { return }
        if let readAt, !LeadNotice.isNotice(id), !recordHookDelivery(of: claim, readAt: readAt) {
            return recordLater(claim, readAt: readAt, lastWait: lastWait)
        }
        // Before its claim goes: a crash in between would send it again.
        if readAt != nil, let notice = pendingLeadNotices.first(where: { $0.waitID == id }) {
            pendingLeadNotices.removeAll { $0 == notice }
            noteTaken(notice)
        }
        try? mailbox.forget(claim)
        missionWaits.handedToHooks[id] = nil
        if readAt == nil { typeMissionMessages() }
    }

    /// Tries again to record a claim the model read, once its record
    /// failed: the claim keeps its message from going again meanwhile. The
    /// wait doubles (`MissionWaitState.recordWaits`), the transcript isn't
    /// read again, and the user hears of it once.
    private func recordLater(_ claim: MissionMailbox.Claim, readAt: TimeInterval, lastWait: TimeInterval?) {
        let waits = missionWaits.recordWaits
        if lastWait == nil, missionWaits.unrecordedClaims.isEmpty {
            let ledger = (MissionStore.shared.fileURL.path as NSString).abbreviatingWithTildeInPath
            showToast("Nirux can't write \(ledger), so it can't record a Mission message an agent read. It won't send it again, and records it once it can.", tone: .error)
        }
        let wait = lastWait.map { min($0 * 2, waits.upperBound) } ?? waits.lowerBound
        missionWaits.unrecordedClaims[claim.letter.id] = wait
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            MainActor.assumeIsolated { self?.settle(claim, readAt: readAt) }
        }
    }

    /// Whether a `claude` started before `claimedAt` still runs
    /// `conversation`, stopped (Ctrl-Z) too: the one whose waiter claimed.
    nonisolated static func claudeRuns(_ conversation: String, since claimedAt: TimeInterval, in mailbox: MissionMailbox) -> Bool {
        mailbox.processes(running: conversation).contains { ProcessInstance.running(pid: $0).map { $0.startedAt <= claimedAt } ?? false }
    }

    /// Done with the letter of `id` Nirux took back, once typed.
    func letterTyped(_ id: String) {
        let mailbox = MissionWaitHook.mailbox
        guard case .owed(let conversation)? = mailbox.places()[id] else { return }
        try? mailbox.markTyped(id, in: conversation)
    }

    /// Drops the letters of messages Nirux no longer delivers (`pending`:
    /// the ones it does): expired, given up, or their Mission closed.
    func withdrawStaleLetters(pending: Set<String>) {
        let stale = Set(missionWaits.handedToHooks.keys).subtracting(pending)
        guard !stale.isEmpty else { return }
        let places = MissionWaitHook.mailbox.places()
        for id in stale { withdrawLetter(id, at: places[id]) }
    }

    /// Drops the letter of the message `id`, at `place`, which Nirux no
    /// longer delivers. A claim waits for its turn's end, which settles it.
    func withdrawLetter(_ id: String, at place: MissionLetterPlace?) {
        let mailbox = MissionWaitHook.mailbox
        switch place {
        case .waiting(let conversation)?:
            // A waiter that claimed it meanwhile keeps it; a disk error tries again.
            guard (try? mailbox.retract(id, from: conversation)) == .retracted else { return }
            try? mailbox.markTyped(id, in: conversation)
        case .owed(let conversation)?:
            try? mailbox.markTyped(id, in: conversation)
        case .claimed?:
            return
        case nil:
            break
        }
        missionWaits.handedToHooks[id] = nil
    }

    /// Records `claim`'s message as delivered at `readAt`, if Nirux still
    /// delivered it when the hook took it: a question older than an hour
    /// then is no longer typed, but one claimed sooner counts. False when
    /// the ledger can't be read or written.
    private func recordHookDelivery(of claim: MissionMailbox.Claim, readAt: TimeInterval) -> Bool {
        guard MissionStore.shared.ensureLoaded() else { return false }
        guard let mission = MissionStore.shared.missions.first(where: { $0.allEvents.contains { $0.id == claim.letter.id } }),
              let event = mission.allEvents.first(where: { $0.id == claim.letter.id }),
              MissionStore.isPendingDelivery(event, in: mission, now: claim.claimedAt)
        else { return true }
        guard finishTyping(.init(mission: mission, event: event), .sent, at: claim.claimedAt, takenAt: readAt) else { return false }
        updateSidebar()
        return true
    }
}
