import Foundation

extension PhoneNotes {
    public struct Letter: Codable, Equatable, Sendable, Identifiable {
        public enum Phase: Codable, Equatable, Sendable {
            case local, cancelling, failed(String)
            case recorded(NiruxCloud.DirectReceipt.State)
        }

        public var id: UUID { message.id }
        public let message: NiruxCloud.DirectMessage
        public let task: String
        public fileprivate(set) var phase: Phase
    }

    public var letters: [Letter] { pending ?? [] }

    public func pictures(_ task: String, wait: String? = nil) -> [UUID] {
        attachments?[task]?[wait ?? ""] ?? []
    }

    public var imageIDs: Set<UUID> {
        let drafts = attachments?.values.flatMap { $0.values.flatMap { $0 } } ?? []
        return Set(drafts + letters.flatMap { $0.message.images })
    }

    public mutating func attach(_ ids: [UUID], in task: String, wait: String? = nil) {
        guard ids != pictures(task, wait: wait) else { return }
        if attachments == nil { attachments = [:] }
        attachments?[task, default: [:]][wait ?? ""] = ids.isEmpty ? nil : ids
        if attachments?[task]?.isEmpty == true { attachments?[task] = nil }
    }

    @discardableResult
    public mutating func stage(_ message: NiruxCloud.DirectMessage, in task: String) -> Bool {
        guard message.valid, !letters.contains(where: { $0.id == message.id }),
              text(task).trimmingCharacters(in: .whitespacesAndNewlines) == message.text,
              pictures(task) == message.images else { return false }
        pending = letters + [Letter(message: message, task: task, phase: .local)]
        edit("", in: task)
        attach([], in: task)
        return true
    }

    public func nextLetter(_ task: String) -> Letter? {
        letters.first { $0.task == task && $0.phase == .cancelling } ??
            letters.first { $0.task == task && $0.phase == .local }
    }

    public mutating func cancel(_ id: UUID) {
        guard let index = letters.firstIndex(where: { $0.id == id }) else { return }
        switch letters[index].phase {
        case .local, .recorded(.queued), .failed: pending?[index].phase = .cancelling
        default: break
        }
    }

    public mutating func failed(_ letter: Letter, reason: String) {
        guard let index = letters.firstIndex(of: letter) else { return }
        pending?[index].phase = .failed(reason)
    }

    public mutating func retry(_ id: UUID) {
        guard let index = letters.firstIndex(where: { $0.id == id }), case .failed = letters[index].phase else { return }
        pending?[index].phase = .local
    }

    public mutating func received(_ receipt: NiruxCloud.DirectReceipt, in task: String) {
        guard let index = letters.firstIndex(where: { $0.id == receipt.id && $0.task == task }) else { return }
        let current = letters[index].phase
        if receipt.state == .queued, current != .local { return }
        if case .recorded(let state) = current, state != .queued && state != .claimed && !(state == .delivered && receipt.state == .active) { return }
        pending?[index].phase = .recorded(receipt.state)
    }

    public mutating func reconcile(_ task: String, journal: [NiruxCloud.Entry]) {
        guard letters.contains(where: { $0.task == task }) else { return }
        var seen: [UUID: NiruxCloud.DirectMessage] = [:]
        var receipts: [UUID: NiruxCloud.DirectReceipt.State] = [:]
        for entry in journal {
            switch entry.data {
            case .direct(let message): seen[message.id] = message
            case .receipt(let receipt): receipts[receipt.id] = receipt.state
            default: break
            }
        }
        pending = letters.filter { letter in
            guard letter.task == task, seen[letter.id] == letter.message else { return true }
            guard let state = receipts[letter.id] else { return true }
            return state == .queued || state == .claimed
        }
        for letter in letters where letter.task == task && seen[letter.id] == letter.message {
            received(.init(letter.id, receipts[letter.id] ?? .queued), in: task)
        }
    }
}
