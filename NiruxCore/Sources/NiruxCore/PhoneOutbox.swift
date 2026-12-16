import Foundation

extension PhoneNotes {
    public struct Letter: Codable, Equatable, Sendable, Identifiable {
        public enum Phase: Codable, Equatable, Sendable {
            case local, cancelling, failed(String)
            case recorded(NiruxCloud.DirectReceipt.State)

            /// The response to a send or cancellation can arrive ahead of the journal.
            public func recording(_ state: NiruxCloud.DirectReceipt.State) -> Self {
                switch self {
                case .local, .failed, .recorded(.queued): .recorded(state)
                case .cancelling: state == .queued ? self : .recorded(state)
                case .recorded(.claimed): state == .queued || state == .cancelled ? self : .recorded(state)
                case .recorded(.delivered): state == .active ? .recorded(.active) : self
                case .recorded: self
                }
            }
        }

        public let id: UUID
        public private(set) var message: NiruxCloud.DirectMessage?
        public let task: String
        public fileprivate(set) var phase: Phase

        fileprivate init(_ message: NiruxCloud.DirectMessage, task: String) {
            id = message.id
            self.message = message
            self.task = task
            phase = .local
        }

        public init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            task = try fields.decode(String.self, forKey: .task)
            phase = try fields.decode(Phase.self, forKey: .phase)
            let content = try fields.decodeIfPresent(NiruxCloud.DirectMessage.self, forKey: .message)
            let key = try fields.decodeIfPresent(UUID.self, forKey: .id)
            guard let uuid = key ?? content?.id, content == nil || content?.id == uuid,
                  content != nil || phase == .recorded(.cancelled) else {
                throw DecodingError.dataCorruptedError(forKey: .message, in: fields, debugDescription: "Invalid outbox identity")
            }
            id = uuid
            message = phase == .recorded(.cancelled) ? nil : content
        }

        fileprivate mutating func record(_ state: NiruxCloud.DirectReceipt.State) {
            phase = phase.recording(state)
            // A cancellation can reach Cloud before the send, leaving no journal entry.
            if phase == .recorded(.cancelled) { message = nil }
        }
    }

    public var letters: [Letter] { pending ?? [] }

    public func pictures(_ task: String, wait: String? = nil) -> [UUID] {
        attachments?[task]?[wait ?? ""] ?? []
    }

    public var imageIDs: Set<UUID> {
        let drafts = attachments?.values.flatMap { $0.values.flatMap { $0 } } ?? []
        return Set(drafts + letters.flatMap { $0.message?.images ?? [] })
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
        pending = letters + [Letter(message, task: task)]
        edit("", in: task)
        attach([], in: task)
        return true
    }

    public func nextLetter(_ task: String, accepting: (Letter) -> Bool = { _ in true }) -> Letter? {
        letters.first { $0.task == task && $0.phase == .cancelling } ??
            letters.first { $0.task == task && $0.phase == .local && accepting($0) }
    }

    public mutating func cancel(_ id: UUID) {
        guard let index = letters.firstIndex(where: { $0.id == id }) else { return }
        switch letters[index].phase {
        case .local, .recorded(.queued), .failed: pending?[index].phase = .cancelling
        default: break
        }
    }

    public mutating func failed(_ letter: Letter, reason: String) {
        guard letter.phase == .local, let index = letters.firstIndex(of: letter) else { return }
        pending?[index].phase = .failed(reason)
    }

    public mutating func retry(_ id: UUID) {
        guard let index = letters.firstIndex(where: { $0.id == id }), case .failed = letters[index].phase else { return }
        pending?[index].phase = .local
    }

    public mutating func received(_ receipt: NiruxCloud.DirectReceipt, in task: String) {
        guard let index = letters.firstIndex(where: { $0.id == receipt.id && $0.task == task }) else { return }
        pending?[index].record(receipt.state)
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
        pending = letters.compactMap { letter in
            guard letter.task == task, let message = seen[letter.id],
                  letter.message == nil || letter.message == message else { return letter }
            let state = receipts[letter.id] ?? .queued
            var updated = letter
            updated.record(state)
            if state != .queued, state != .claimed, updated.phase == .recorded(state) { return nil }
            return updated
        }
    }
}
