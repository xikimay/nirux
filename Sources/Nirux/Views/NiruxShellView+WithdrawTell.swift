import Foundation
import NiruxCore

// MARK: - withdraw_tell, and a second reply (docs/design/mission-tell.md, "Taking one back")

/// A Lead takes back a `tell` of its own, or replaces its answer, while Nirux
/// hasn't typed it. Typing, giving up and this all run on the main thread, so
/// only what is already on its way needs a look: a paste, a Codex hand-over, a
/// hook's letter.
extension NiruxShellView {
    /// Whether `instruction` still waits: not typed, over, nor on its way. A
    /// letter no hook claimed waits too.
    func waitsForPrompt(_ instruction: MissionEvent) -> Bool {
        guard instruction.isUntypedInstruction, !missionWaits.typing.contains(instruction.id) else { return false }
        guard missionWaits.handedToHooks[instruction.id] != nil,
              case .claimed? = MissionWaitHook.mailbox.places()[instruction.id] else { return true }
        return false
    }

    /// `leadID`'s tells `task` hasn't got yet, oldest first: held for a
    /// merge, or waiting for its prompt.
    func waitingTells(to task: WorkspaceState, from leadID: String) -> [WaitingTell] {
        let store = MissionStore.shared
        let held = task.mergeWaits.compactMap { wait -> WaitingTell? in
            // Being released, it is in the ledger already.
            guard case .tell(let message) = wait.action, !store.holds(wait.id) else { return nil }
            return WaitingTell(id: wait.id, message: message, sentAt: wait.createdAt, held: wait)
        }
        let untyped = store.untypedInstructions().filter {
            $0.mission.childWorkspaceID == task.id && $0.mission.lead(sending: $0.event)?.workspaceID == leadID && waitsForPrompt($0.event)
        }.map { WaitingTell(id: $0.event.id, message: $0.event.message, sentAt: $0.event.timestamp) }
        return (held + untyped).sorted { $0.sentAt < $1.sentAt }
    }

    /// `delivery` as Nirux types it, or as a hook brings it in (`byHook`),
    /// naming the Lead's tells its task hadn't got when it wrote it.
    func missionText(for delivery: MissionStore.AcceptedEvent, byHook: Bool) -> String? {
        let mission = delivery.mission
        let child = workspaces.first { $0.id == mission.childWorkspaceID }
        let parent = workspaces.first { $0.id == mission.parentWorkspaceID }
        let crosses = mission.reportsToLead == true && [.question, .completed].contains(delivery.event.kind)
        let crossed = crosses ? child.map { waitingTells(to: $0, from: mission.parentWorkspaceID) } ?? [] : []
        let line = WaitingTell.crossingLine(crossed, now: Date().timeIntervalSince1970)
        return byHook
            ? MissionPromptText.hookText(for: delivery, childTitle: child?.title, parentTitle: parent?.title, crossing: line)
            : MissionPromptText.text(for: delivery, childTitle: child?.title, parentTitle: parent?.title, crossing: line)
    }

    func leadWithdrawTell(_ arguments: [String: Any], in space: WorkspaceProfile, leadID: String, answer: @escaping LeadAnswer) {
        let id = LeadTools.string(arguments, "message") ?? ""
        if let holder = workspaces.first(where: { $0.profileID == space.id && $0.mergeWaits.contains { $0.id == id && $0.pendingStart == nil } }) {
            return withdrawHeldTell(id, of: holder, answer: answer)
        }
        let store = MissionStore.shared
        guard store.ensureLoaded(),
              let mission = store.missions.first(where: { $0.events.contains { $0.id == id && $0.kind == .instruction } }),
              let event = mission.events.first(where: { $0.id == id }), mission.lead(sending: event)?.workspaceID == leadID
        else {
            return answer("No tell of yours has the id “\(id)”: copy it from tell's answer or list_tasks. An answer to a question "
                + "isn't withdrawn: another reply replaces it while Nirux hasn't typed it.", true)
        }
        let task = workspaces.first { $0.id == mission.childWorkspaceID }
        let title = MissionPromptText.quoted(task?.title ?? mission.branch)
        if let reason = takeBack(event, of: mission, title: title) { return answer("Nothing changed: \(reason).", true) }
        guard store.withdrawInstruction(id, at: Date().timeIntervalSince1970) else {
            return answer("Nothing changed: Nirux couldn't record it, so the message still goes. Try again.", true)
        }
        withdrawLetter(id, at: MissionWaitHook.mailbox.places()[id])
        showWaitingMessagesAgain(of: missionRecipient(of: .init(mission: mission, event: event)))
        answer(Self.withdrawn(event.message, title: title), false)
    }

    private func withdrawHeldTell(_ id: String, of holder: WorkspaceState, answer: LeadAnswer) {
        let waits = holder.mergeWaits
        guard case .tell(let message)? = waits.first(where: { $0.id == id })?.action else { return }
        guard removeMergeWait(id, of: holder) else {
            holder.mergeWaits = waits
            updateSidebar()
            return answer("Nothing changed: Nirux couldn't save it, so the message is still held. Try again.", true)
        }
        answer(Self.withdrawn(message, title: MissionPromptText.quoted(holder.title)), false)
    }

    private static func withdrawn(_ message: String, title: String) -> String {
        "Withdrawn: Nirux never typed it into “\(title)”, and won't. It said: “\(heldQuote(message))”"
    }

    /// Why the Lead's reply to `question` can't replace `earlier`, its
    /// answer so far; nil: it can.
    func whyAnswerStays(_ earlier: MissionEvent, to question: MissionEvent, of mission: Mission, title: String) -> String? {
        guard earlier.answeredByUser != true else { return "the user answered that question. Don't send yours again" }
        if let reason = takeBack(earlier, of: mission, title: title) { return reason }
        // A blocking `ask` reads the ledger itself, at any moment.
        guard question.expectsTypedAnswer == true else {
            return "“\(title)”’s ask reads your first answer by itself. Send a tell to correct it"
        }
        return MissionStore.isPendingDelivery(earlier, in: mission, now: 0) ? nil : "“\(title)” completed since it asked"
    }

    /// Takes `message` out of its hook's reach, if a letter of it waits
    /// there; or why it is too late for Nirux not to deliver it.
    private func takeBack(_ message: MissionEvent, of mission: Mission, title: String) -> String? {
        let codex = mission.deliveryAgent == .codex
        let clock = { ProjectBoard.clockTime(Date(timeIntervalSince1970: $0), now: Date()) }
        if let at = message.childConsumedAt {
            return (codex ? "Nirux handed it to “\(title)”’s Codex at \(clock(at))" : "it reached “\(title)” at \(clock(at))")
                + ". Send a tell to correct it"
        }
        if let at = message.expiredAt {
            return message.withdrawn == true ? "you withdrew it at \(clock(at))" : "Nirux gave it up at \(clock(at))"
        }
        if missionWaits.typing.contains(message.id) {
            return codex ? "Nirux is handing it to “\(title)”’s Codex now" : "Nirux is typing it into “\(title)”’s prompt now"
        }
        let mailbox = MissionWaitHook.mailbox
        let taken = "“\(title)”’s Claude Code has it already, brought in by Nirux's hook"
        switch mailbox.places()[message.id] {
        case .claimed?: return taken
        case .owed?, nil: return nil
        case .waiting(let conversation)?:
            do {
                guard try mailbox.retract(message.id, from: conversation) != .claimed else { return taken }
                // Typing carries it from here, should its record then fail.
                missionWaits.handedToHooks[message.id] = nil
                return nil
            } catch {
                return "Nirux couldn't take it back from its hook (\(error.localizedDescription)). Try again"
            }
        }
    }

    /// `column`'s row says at once what still waits for it.
    private func showWaitingMessagesAgain(of column: ColumnState?) {
        if let column { missionWaits.shown[column.id] = nil }
        missionWaits.checkedAt = nil
        let snapshot = ProcessSnapshot()
        checkMissionWaits(snapshot: snapshot, now: Date().timeIntervalSince1970)
        updateSidebar(snapshot: snapshot)
    }
}
