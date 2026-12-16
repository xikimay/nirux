import NiruxCore

enum ReplyAvailability {
    case open, checking, answering, answered, closed

    var notice: String? {
        switch self {
        case .open: nil
        case .checking: "Can’t verify this question right now. Your draft is saved."
        case .answering: "Sending this reply…"
        case .answered: "This question already has an answer."
        case .closed: "This question is no longer open. Your draft is saved."
        }
    }

    func canSend(_ text: String, photos: ReplyPhotos) -> Bool {
        self == .open && photos.canSend(text)
    }
}

extension TaskRequest {
    @MainActor func availability(in list: TaskList) -> ReplyAvailability {
        let waits = list.waits(task)
        if list.isAnswering(wait, in: task) { return .answering }
        if list.isAnswered(wait, in: task) || waits.contains(where: { Asked(task, $0) == id && $0.answered }) {
            return .answered
        }
        guard list.notes.activation != nil, !list.unread.contains(task.id) else { return .checking }
        return list.asks(wait, in: task, among: waits) ? .open : .closed
    }
}
