import Foundation
import NiruxCore

extension TaskList {
    func destination(_ id: String) -> NiruxCloud.DirectTarget? {
        guard let task = tasks.first(where: { $0.id == id }), task.role?.kind != .lead, task.owner == .mac, task.wanted == .mac,
              task.agent == "claude" || task.agent == "codex" else { return nil }
        return task.directMessagesV1
    }

    func enqueue(_ message: NiruxCloud.DirectMessage, in task: String) -> String? {
        guard message.matches(destination(task)) else { return "The conversation changed. Check the Mac before sending." }
        guard !NiruxCloud.DirectMessage.readsAsCommand(message.text) else { return "Send a message here. Commands must be run on your Mac." }
        guard message.valid else { return "Shorten this message or remove an attachment. Your draft is still here." }
        guard notes.value.stage(message, in: task) else { return "The draft changed. Check it before sending." }
        flushOutbox()
        return nil
    }

    enum DirectProblem: Equatable {
        case held(String)
        case retry(String)
    }

    private func hold(_ letter: PhoneNotes.Letter) -> String? {
        guard let message = letter.message, message.valid, message.matches(destination(letter.task)) else {
            return "Waiting for the original conversation and send mode. Nothing new will be sent."
        }
        guard notes.missing(message.images).isEmpty else {
            return "An attachment is missing on this iPhone. Copy your text, cancel this message and attach the photo again."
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
        notes.value.cancel(id)
        localFailures[id] = nil
        flushOutbox()
    }

    func retryDirect(_ id: UUID) {
        notes.value.retry(id)
        flushOutbox()
    }

    private func nextDirect(_ task: String) -> PhoneNotes.Letter? {
        notes.value.nextLetter(task) { hold($0) == nil }
    }

    func flushOutbox() {
        for task in Set(notes.value.letters.map(\.task)) {
            guard !sendingDirect.contains(task), nextDirect(task) != nil else { continue }
            sendingDirect.insert(task)
            Task { [weak self] in await self?.flush(task) }
        }
    }

    // PhoneLink can renew the token and invoke the operation again.
    private func callDirect<Result: Sendable>(
        _ letter: PhoneNotes.Letter, _ operation: @Sendable (NiruxCloudClient) async throws -> Result
    ) async throws -> Result {
        try await link.call { client in
            try Task.checkCancellation()
            guard await self.nextDirect(letter.task) == letter else { throw CancellationError() }
            return try await operation(client)
        }
    }

    private func flush(_ task: String) async {
        defer { sendingDirect.remove(task) }
        while !Task.isCancelled, let letter = nextDirect(task) {
            let saved = await notes.checkpoint()
            guard nextDirect(task) == letter else { continue }
            guard saved else {
                localFailures[letter.id] = "Couldn’t save on this iPhone. Retry before closing."
                return
            }
            do {
                let receipt: NiruxCloud.DirectReceipt
                if letter.phase == .cancelling {
                    receipt = try await callDirect(letter) { try await $0.cancelDirect(letter.id, in: task) }
                } else {
                    guard let message = letter.message else { return }
                    for picture in notes.pictures(message.images) {
                        try await callDirect(letter) { try await $0.upload(picture, to: task) }
                    }
                    receipt = try await callDirect(letter) { try await $0.direct(message, to: task) }
                }
                notes.value.received(receipt, in: task)
                localFailures[letter.id] = nil
            } catch {
                let why = reading(error)
                guard nextDirect(task) == letter else { continue }
                if letter.phase == .local, case NiruxCloudClient.Failure.answered(let status, _) = error,
                   [400, 409, 413, 415, 422].contains(status) {
                    notes.value.failed(letter, reason: why)
                    localFailures[letter.id] = nil
                    continue
                }
                let pending = letter.phase == .cancelling
                    ? "Cancellation unconfirmed. The Mac may still receive this message."
                    : "On this iPhone. Cloud hasn’t confirmed this message."
                localFailures[letter.id] = pending + " " + why
                return
            }
        }
    }
}
