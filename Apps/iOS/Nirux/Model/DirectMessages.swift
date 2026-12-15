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

    func cancelDirect(_ id: UUID) {
        notes.value.cancel(id)
        flushOutbox()
    }

    func retryDirect(_ id: UUID) {
        notes.value.retry(id)
        flushOutbox()
    }

    func flushOutbox() {
        for task in Set(notes.value.letters.map(\.task)) where notes.value.nextLetter(task) != nil && !sendingDirect.contains(task) {
            sendingDirect.insert(task)
            Task { [weak self] in await self?.flush(task) }
        }
    }

    private func flush(_ task: String) async {
        defer { sendingDirect.remove(task) }
        localFailures[task] = nil
        while let letter = notes.value.nextLetter(task) {
            guard await notes.checkpoint() else {
                localFailures[task] = "Couldn’t save on this iPhone. Retry before closing."
                return
            }
            guard notes.value.nextLetter(task) == letter else { continue }
            do {
                let receipt: NiruxCloud.DirectReceipt
                if letter.phase == .cancelling {
                    receipt = try await link.call { try await $0.cancelDirect(letter.id, in: task) }
                } else {
                    let pictures = notes.pictures(letter.message.images)
                    guard pictures.count == letter.message.images.count else {
                        notes.value.failed(letter, reason: "An attachment is missing.")
                        continue
                    }
                    for picture in pictures {
                        try await link.call { try await $0.upload(picture, to: task) }
                    }
                    guard notes.value.nextLetter(task) == letter else { continue }
                    receipt = try await link.call { try await $0.direct(letter.message, to: task) }
                }
                notes.value.received(receipt, in: task)
            } catch {
                let why = reading(error)
                guard notes.value.nextLetter(task) == letter else { continue }
                if letter.phase == .local, case NiruxCloudClient.Failure.answered(let status, _) = error,
                   [400, 409, 413, 415, 422].contains(status) {
                    notes.value.failed(letter, reason: why)
                    continue
                }
                localFailures[task] = why
                return
            }
        }
    }
}
