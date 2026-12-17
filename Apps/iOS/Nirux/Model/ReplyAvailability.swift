import NiruxCore

enum ReplyAvailability {
    case open, checking, readOnly, answering, answered, closed

    var notice: String? {
        switch self {
        case .open: nil
        case .checking: "Can’t verify this question right now."
        case .readOnly: "Read-only for now. Check the Lead on your Mac to send again."
        case .answering: "Sending this reply…"
        case .answered: "This question already has an answer."
        case .closed: "This question is no longer open."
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
        guard let current = list.tasks.first(where: { $0.id == task.id }),
              TaskList.status(current) != .stopped else { return .closed }
        if current.requiresLeadAccess, list.digests[current.id]?.question == wait, list.destination(current.id) == nil {
            return .readOnly
        }
        return list.asks(wait, in: current, among: waits) ? .open : .closed
    }
}
