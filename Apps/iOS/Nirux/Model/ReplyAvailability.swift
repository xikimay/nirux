import Foundation
import NiruxCore

enum ReplyAvailability {
    case open, checking, readOnly, answering, answered, closed

    var notice: String? {
        switch self {
        case .open: nil
        case .checking: String(localized: "Can’t verify this question yet.")
        case .readOnly: String(localized: "Read-only for now. Check the Lead on your Mac.")
        case .answering: String(localized: "Sending reply…")
        case .answered: String(localized: "Question already answered.")
        case .closed: String(localized: "Question closed.")
        }
    }

    func canSend(_ text: String, photos: ReplyPhotos) -> Bool {
        self == .open && photos.canSend(text)
    }
}

extension TaskRequest {
    @MainActor func availability(in list: TaskList) -> ReplyAvailability {
        guard let current = current(in: list) else { return .closed }
        let waits = list.waits(current)
        if list.isAnswering(wait, in: task) { return .answering }
        if list.isAnswered(wait, in: task) || waits.contains(where: { Asked(task, $0) == id && $0.answered }) {
            return .answered
        }
        guard list.notes.activation != nil, !list.unread.contains(task.id) else { return .checking }
        guard TaskList.status(current) != .stopped else { return .closed }
        if current.requiresLeadAccess, list.digests[current.id]?.question == wait, list.destination(current.id) == nil {
            return .readOnly
        }
        return list.asks(wait, in: current, among: waits) ? .open : .closed
    }
}
