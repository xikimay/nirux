import Foundation

extension PhoneNotes {
    public struct Letter: Codable, Equatable, Sendable, Identifiable {
        public enum Phase: Codable, Equatable, Sendable {
            case local, cancelling, failed(String), unconfirmed
            case recorded(NiruxCloud.DirectReceipt.State)

            /// The response to a send or cancellation can arrive ahead of the journal.
            public func recording(_ state: NiruxCloud.DirectReceipt.State) -> Self {
                switch self {
                case .local, .failed, .unconfirmed, .recorded(.queued): .recorded(state)
                case .cancelling: state == .queued ? self : .recorded(state)
                case .recorded(.claimed): state == .queued || state == .cancelled ? self : .recorded(state)
                case .recorded(.delivered): state == .active ? .recorded(.active) : self
                case .recorded: self
                }
            }
        }

        public let id: UUID
        public fileprivate(set) var message: NiruxCloud.DirectMessage?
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
                  content != nil || phase == .recorded(.cancelled) || phase == .recorded(.refused) else {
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

    public struct RecoveredDraft: Codable, Equatable, Identifiable, Sendable {
        public let id: UUID
        public let task: String
        public let address: NiruxCloud.DirectTarget
        public var text: String
        public var images: [UUID]
    }

    public var recoveredDrafts: [RecoveredDraft] { recovered ?? [] }

    public enum RefusalAction { case recover, delete }

    /// Only a receipt or a journal entry can resolve a Lead send after this write.
    public mutating func beginLeadSend(_ letter: Letter) -> Bool {
        guard leadScopes?[letter.task] != nil, letter.phase == .local,
              let index = letters.firstIndex(of: letter) else { return false }
        pending?[index].phase = .unconfirmed
        return true
    }

    public func sentReply(to wait: String, in task: String) -> String? { sentReplies?[task]?[wait] }

    /// Only for a Lead: its thread can close before the journal tells whether the reply arrived.
    public mutating func setSentReply(_ text: String?, to wait: String, in task: String) {
        guard leadScopes?[task] != nil else { return }
        var replies = sentReplies ?? [:]
        replies[task, default: [:]][wait] = text
        replies = replies.filter { !$0.value.isEmpty }
        sentReplies = replies.isEmpty ? nil : replies
    }

    func submitted(_ task: String, wait: String) -> String {
        text(task, wait: wait).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The agent closes a question with the answer it read.
    private mutating func settleReplies(_ task: String, journal: [NiruxCloud.Entry]) {
        for (wait, reply) in sentReplies?[task] ?? [:] {
            let answers = journal.compactMap { entry -> (seq: Int, text: String, images: [UUID])? in
                guard case .message(.user, let text, wait, let images) = entry.data else { return nil }
                return (entry.seq, text, images)
            }
            let mine = answers.filter { $0.text == reply }
            if let read = mine.first(where: { answer in journal.contains { $0.data == .waitClosed(wait, by: answer.seq) } }) {
                if submitted(task, wait: wait) == reply {
                    edit("", in: task, wait: wait)
                    attach(pictures(task, wait: wait).filter { !read.images.contains($0) }, in: task, wait: wait)
                }
                setSentReply(nil, to: wait, in: task)
            } else if mine.isEmpty, !answers.isEmpty {
                setSentReply(nil, to: wait, in: task)
            }
        }
    }

    /// The server keeps the first answer this iPhone gave a question, and hands it back to a later one.
    public mutating func replyRecorded(_ text: String, to wait: String, in task: String) {
        if sentReply(to: wait, in: task) != text { setSentReply(nil, to: wait, in: task) }
    }

    public mutating func holdLeadDrafts(in task: String) {
        guard leadScopes?[task] != nil, retiredLeads?.contains(task) != true, let pending else { return }
        var keep: [Letter] = []
        for letter in pending {
            guard letter.task == task, let message = letter.message else {
                keep.append(letter)
                continue
            }
            switch letter.phase {
            case .local, .failed, .recorded(.refused): recover(message, in: task)
            default: keep.append(letter)
            }
        }
        self.pending = keep
    }

    /// Keeps what may not have arrived, unless the user withdrew it. A closed thread can't be read again, so what this iPhone last knew is final.
    mutating func closeLetters(of tasks: Set<String>) {
        pending = pending?.compactMap { letter in
            guard tasks.contains(letter.task) else { return letter }
            guard letter.message != nil else { return nil }
            var closed = letter
            switch letter.phase {
            case .unconfirmed, .recorded(.queued), .recorded(.refused): break
            case .recorded(.claimed), .recorded(.uncertain): closed.phase = .unconfirmed
            case .local, .failed, .cancelling, .recorded: return nil
            }
            return closed
        }
    }

    private mutating func recover(_ message: NiruxCloud.DirectMessage, in task: String) {
        let address = NiruxCloud.DirectTarget(target: message.target, mode: message.mode)
        let draft = RecoveredDraft(id: message.id, task: task, address: address, text: message.text, images: message.images)
        recovered = recoveredDrafts + [draft]
    }

    public mutating func resolve(_ letter: Letter, action: RefusalAction) -> Bool {
        guard letter.phase == .recorded(.refused), let message = letter.message,
              let index = letters.firstIndex(of: letter) else { return false }
        if action == .recover { recover(message, in: letter.task) }
        pending?[index].message = nil
        return true
    }

    public mutating func editRecovered(_ draft: RecoveredDraft, text: String, images: [UUID]) {
        guard let index = recoveredDrafts.firstIndex(of: draft) else { return }
        recovered?[index].text = text
        recovered?[index].images = images
    }

    public mutating func discard(_ draft: RecoveredDraft) -> Bool {
        guard let index = recoveredDrafts.firstIndex(of: draft) else { return false }
        recovered?.remove(at: index)
        return true
    }

    public func pictures(_ task: String, wait: String? = nil) -> [UUID] {
        attachments?[task]?[wait ?? ""] ?? []
    }

    public func owns(_ image: UUID, in task: String) -> Bool {
        attachments?[task]?.values.contains { $0.contains(image) } == true
            || letters.contains { $0.task == task && $0.message?.images.contains(image) == true }
            || recoveredDrafts.contains { $0.task == task && $0.images.contains(image) }
    }

    public var imageIDs: Set<UUID> {
        let drafts = attachments?.values.flatMap { $0.values.flatMap { $0 } } ?? []
        return Set(drafts + (letters + (journaled ?? [])).flatMap { $0.message?.images ?? [] } + recoveredDrafts.flatMap(\.images))
    }

    public mutating func attach(_ ids: [UUID], in task: String, wait: String? = nil) {
        guard ids != pictures(task, wait: wait) else { return }
        if attachments == nil { attachments = [:] }
        attachments?[task, default: [:]][wait ?? ""] = ids.isEmpty ? nil : ids
        if attachments?[task]?.isEmpty == true { attachments?[task] = nil }
    }

    @discardableResult
    public mutating func stage(_ message: NiruxCloud.DirectMessage, in task: String, from draft: RecoveredDraft? = nil) -> Bool {
        guard message.valid, !letters.contains(where: { $0.id == message.id }),
              (draft?.text ?? text(task)).trimmingCharacters(in: .whitespacesAndNewlines) == message.text,
              (draft?.images ?? pictures(task)) == message.images else { return false }
        if let draft {
            guard draft.task == task, draft.id != message.id, message.matches(draft.address), discard(draft) else { return false }
        } else {
            edit("", in: task)
            attach([], in: task)
        }
        pending = letters + [Letter(message, task: task)]
        journaled?.removeAll {
            $0.task == task && $0.phase == .recorded(.refused) && $0.message?.text == message.text && $0.message?.images == message.images
        }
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
        settleReplies(task, journal: journal)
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
        var undelivered: [Letter] = []
        pending = letters.compactMap { letter in
            if letter.phase == .recorded(.refused), letter.message == nil { return letter }
            guard letter.task == task, let message = seen[letter.id],
                  letter.message == nil || letter.message == message else { return letter }
            let state = receipts[letter.id] ?? .queued
            var updated = letter
            updated.record(state)
            guard state != .queued, state != .claimed, updated.phase == .recorded(state) else { return updated }
            if leadScopes?[task] != nil, state == .uncertain || state == .refused && letter.phase != .cancelling {
                undelivered.append(updated)
            }
            return nil
        }
        if !undelivered.isEmpty { journaled = (journaled ?? []) + undelivered }
    }
}
