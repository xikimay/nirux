import Foundation
import NiruxCore

extension TaskList {
    func destination(_ id: String) -> NiruxCloud.DirectTarget? {
        guard let task = tasks.first(where: { $0.id == id }), !task.requiresLeadAccess || currentLead(task), task.owner == .mac, task.wanted == .mac,
              task.agent.flatMap(NiruxCloud.Agent.init(rawValue:)) != nil,
              Self.status(task) != .stopped || task.directMessagesV1?.mode == .resume else { return nil }
        guard let address = task.directMessagesV1, !task.requiresLeadAccess || link.leadOfferTimeLeft(address) > 0 else { return nil }
        return address
    }

    func enqueue(_ message: NiruxCloud.DirectMessage, in task: String) -> String? {
        let failure = enqueue(message, in: task, from: nil)
        notes.recordSend(of: message.text, images: message.images, in: task, to: nil, failure: failure)
        return failure
    }

    private func enqueue(_ message: NiruxCloud.DirectMessage, in task: String, from draft: PhoneNotes.RecoveredDraft?) -> String? {
        guard notes.activation != nil, message.matches(destination(task)) else { return String(localized: "The conversation changed. Check the Mac before sending.") }
        guard !isMoving(task) else { return String(localized: "The session is on its way. Send again in a moment.") }
        guard !NiruxCloud.DirectMessage.readsAsCommand(message.text) else { return String(localized: "Run commands on your Mac. Send only messages here.") }
        guard message.valid else { return String(localized: "Shorten the message or remove an attachment. Draft kept.") }
        guard notes.value.stage(message, in: task, from: draft) else { return String(localized: "The draft changed. Check it before sending.") }
        flushOutbox()
        return nil
    }

    struct LocalMessage: Identifiable {
        let link: PhoneLink
        let activation: UUID?
        let visit: LeadVisit?
        let task: String
        let id: UUID
    }

    func localMessage(_ id: UUID, in task: String) -> LocalMessage {
        LocalMessage(link: link, activation: notes.activation, visit: visits[task], task: task, id: id)
    }

    private func localTask(_ message: LocalMessage) -> NiruxCloud.TaskSummary? {
        guard message.link === link, message.visit == visits[message.task], notes.isActive(message.activation), notes.belongs(to: link.phone) else { return nil }
        return tasks.first { $0.id == message.task && (!$0.requiresLeadAccess || currentLead($0)) }
    }

    func resolve(_ message: LocalMessage, action: PhoneNotes.RefusalAction) -> Bool {
        guard let task = localTask(message),
              let letter = notes.value.letters.first(where: { $0.id == message.id && $0.task == task.id }),
              !journal(of: task).contains(where: {
                  if case .direct(let recorded) = $0.data { return recorded.id == message.id }
                  return false
              }) else { return false }
        return notes.commit { $0.resolve(letter, action: action) }
    }

    func recovered(_ message: LocalMessage) -> PhoneNotes.RecoveredDraft? {
        guard localTask(message) != nil else { return nil }
        return notes.value.recoveredDrafts.first { $0.task == message.task && $0.id == message.id }
    }

    func discardDraft(_ message: LocalMessage) -> Bool {
        guard let draft = recovered(message) else { return false }
        return notes.commit { $0.discard(draft) }
    }

    func recoveredTarget(_ message: LocalMessage) -> NiruxCloud.DirectTarget? {
        guard let draft = recovered(message), let address = destination(message.task),
              address.target == draft.address.target, address.mode == draft.address.mode else { return nil }
        return address
    }

    func sendDraft(_ message: LocalMessage, draft: PhoneNotes.RecoveredDraft) -> String? {
        guard recovered(message) == draft, let address = recoveredTarget(message),
              notes.missing(draft.images).isEmpty else { return String(localized: "Check the conversation and photos before sending.") }
        let submission = NiruxCloud.DirectMessage(
            id: UUID(), to: address, text: draft.text.trimmingCharacters(in: .whitespacesAndNewlines), images: draft.images
        )
        return enqueue(submission, in: message.task, from: draft)
    }

    enum DirectProblem: Equatable {
        case held(String)
        case retry(String)
    }

    private func hold(_ letter: PhoneNotes.Letter) -> String? {
        guard let message = letter.message, message.valid, message.matches(destination(letter.task)) else {
            return String(localized: "Waiting for the original thread and send mode. Nothing new will be sent.")
        }
        guard notes.missing(message.images).isEmpty else {
            return String(localized: "Missing attachment. Copy your text, cancel this message and reattach the photo.")
        }
        return nil
    }

    func directProblem(_ id: UUID) -> DirectProblem? {
        guard let letter = notes.value.letters.first(where: { $0.id == id }) else { return nil }
        switch letter.phase {
        case .local:
            if let reason = hold(letter) { return .held(reason) }
        case .cancelling: break
        default: return nil
        }
        return localFailures[id].map(DirectProblem.retry)
    }

    func reconcileDirect(_ task: String, journal: [NiruxCloud.Entry]) {
        notes.value.reconcile(task, journal: journal)
        if !localFailures.isEmpty {
            let waiting = notes.value.letters.filter { $0.phase == .local || $0.phase == .cancelling }
            let ids = Set(waiting.map(\.id))
            localFailures = localFailures.filter { ids.contains($0.key) }
        }
    }

    func cancelDirect(_ id: UUID) {
        guard notes.activation != nil else { return }
        notes.value.cancel(id)
        localFailures[id] = nil
        flushOutbox()
    }

    func retryDirect(_ id: UUID) {
        guard notes.activation != nil, let letter = notes.value.letters.first(where: { $0.id == id }), !isMoving(letter.task) else { return }
        notes.value.retry(id)
        flushOutbox()
    }

    private func nextDirect(_ task: String) -> PhoneNotes.Letter? {
        guard notes.value.leadScopes?[task] == visits[task]?.scope, visits[task] == nil || digests[task] != nil else { return nil }
        return notes.value.nextLetter(task) { hold($0) == nil }
    }

    func flushOutbox() {
        guard let activation = notes.activation, notes.belongs(to: link.phone) else { return }
        for task in Set(notes.value.letters.map(\.task)) {
            guard sendingDirect[task] == nil, nextDirect(task) != nil else { continue }
            sendingDirect[task] = Task { [weak self] in await self?.flush(task, activation: activation) }
        }
    }

    /// Whether every message that waits here for `task` left. One refused earlier waits no more.
    func emptyOutbox(_ task: String) async -> Bool {
        let waiting = Set(notes.value.letters.filter { $0.task == task && [.local, .cancelling].contains($0.phase) }.map(\.id))
        flushOutbox()
        await sendingDirect[task]?.value
        return notes.value.letters.allSatisfy { letter in
            switch letter.phase {
            case .local, .cancelling, .failed: !waiting.contains(letter.id)
            case .unconfirmed, .recorded: true
            }
        }
    }

    // PhoneLink can renew the token and invoke the operation again.
    private func callDirect<Result: Sendable>(
        _ letter: PhoneNotes.Letter, activation: UUID, visit: LeadVisit?, _ operation: @escaping @Sendable (NiruxCloudClient) async throws -> Result
    ) async throws -> Result {
        guard notes.isActive(activation) else { throw CancellationError() }
        return try await withJournal(letter.task, activation: activation, visit: visit, checking: {
            visit == nil || self.canTransfer(letter, activation: activation)
        }) { client in
            try Task.checkCancellation()
            guard await self.canTransfer(letter, activation: activation) else { throw CancellationError() }
            do {
                return try await operation(client)
            } catch let failure as NiruxCloudClient.Failure where !failure.saysThePhoneIsGone {
                guard await self.notes.isActive(activation) else { throw CancellationError() }
                throw failure
            }
        }
    }

    private func canTransfer(_ letter: PhoneNotes.Letter, activation: UUID) -> Bool {
        notes.isActive(activation) && notes.belongs(to: link.phone) && nextDirect(letter.task) == letter
    }

    private func flush(_ task: String, activation: UUID) async {
        let visit = visits[task]
        defer {
            sendingDirect[task] = nil
            if let visit, visits[task] == visit, destination(task) == nil { notes.value.holdLeadDrafts(in: task) }
        }
        while !Task.isCancelled, notes.isActive(activation), visits[task] == visit, let letter = nextDirect(task) {
            let saved = await notes.checkpoint()
            guard notes.isActive(activation) else { return }
            guard nextDirect(task) == letter else { continue }
            guard saved else {
                if visit != nil { notes.value.holdLeadDrafts(in: task) }
                localFailures[letter.id] = String(localized: "Couldn’t save on this iPhone. Retry before closing.")
                return
            }
            do {
                let receipt: NiruxCloud.DirectReceipt
                if letter.phase == .cancelling {
                    receipt = try await callDirect(letter, activation: activation, visit: visit) { try await $0.cancelDirect(letter.id, in: task) }
                } else {
                    guard let message = letter.message else { return }
                    for picture in notes.pictures(message.images) {
                        try await callDirect(letter, activation: activation, visit: visit) { try await $0.upload(picture, to: task) }
                    }
                    if let visit {
                        guard canTransfer(letter, activation: activation), visits[task] == visit else { return }
                        guard notes.commit({ $0.beginLeadSend(letter) }) else {
                            notes.value.failed(letter, reason: String(localized: "Couldn’t save the message before sending."))
                            return
                        }
                        receipt = try await withJournal(task, activation: activation, visit: visit, checking: {
                            message.matches(self.destination(task))
                        }) { try await $0.direct(message, to: task) }
                    } else {
                        receipt = try await callDirect(letter, activation: activation, visit: nil) { try await $0.direct(message, to: task) }
                    }
                }
                // A completed POST belongs to its original storage even if the user switched away.
                guard notes.belongs(to: link.phone), visits[task] == visit, receipt.id == letter.id else { return }
                notes.value.received(receipt, in: task)
                localFailures[letter.id] = nil
            } catch let failure as NiruxCloudClient.Failure where failure.saysThePhoneIsGone {
                if notes.belongs(to: link.phone) { _ = reading(failure) }
                return
            } catch {
                guard notes.isActive(activation) else { return }
                let why = reading(error)
                if let visit, letter.phase == .local {
                    guard visits[task] == visit else { return }
                    if nextDirect(task) == letter {
                        notes.value.failed(letter, reason: why)
                    } else if case NiruxCloudClient.Failure.answered(let status, _) = error,
                              [400, 409, 413, 415, 422].contains(status) {
                        notes.value.received(.init(letter.id, .refused), in: task)
                    }
                    continue
                }
                guard nextDirect(task) == letter else { continue }
                if letter.phase == .local, case NiruxCloudClient.Failure.answered(let status, _) = error,
                   [400, 409, 413, 415, 422].contains(status) {
                    notes.value.failed(letter, reason: why)
                    localFailures[letter.id] = nil
                    continue
                }
                localFailures[letter.id] = letter.phase == .cancelling
                    ? String(localized: "Cancellation unconfirmed. The Mac may still receive this message. \(why)")
                    : why
                return
            }
        }
    }
}
