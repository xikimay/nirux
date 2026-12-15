import Foundation
import NiruxCore

struct ThreadState: Equatable {
    enum Input: Equatable {
        case reply(NiruxCloud.Wait)
        case message
        case readOnly
    }

    let activity: TaskList.Activity
    let input: Input

    init(owner: NiruxCloud.Side, status: NiruxCloud.Status?, waits: [NiruxCloud.Wait], answered: (NiruxCloud.Wait) -> Bool) {
        let open = waits.filter { !answered($0) }
        if owner == .mac, status == .stopped {
            activity = .stopped
            input = .readOnly
            return
        }
        if !open.isEmpty {
            activity = .asking
        } else if !waits.isEmpty {
            activity = .received
        } else {
            activity = TaskList.Activity(status: status)
        }
        if let reply = open.first(where: { if case .reply = $0.ask { true } else { false } }) {
            input = .reply(reply)
        } else {
            input = owner == .cloud ? .message : .readOnly
        }
    }

    var reply: NiruxCloud.Wait? {
        if case .reply(let wait) = input { wait } else { nil }
    }
}

/// A reply in the journal is only delivered if the agent closes that
/// particular wait with that reply's sequence number.
struct ThreadHistory {
    enum Receipt { case sent, delivered, missed }

    private(set) var receipts: [Int: Receipt] = [:]
    private(set) var questions: [String: Int] = [:]

    init(_ journal: [NiruxCloud.Entry]) {
        var lastMessage: Int?
        var replies: [String: [Int]] = [:]
        for entry in journal {
            switch entry.data {
            case .message(.agent, _, _, _):
                lastMessage = entry.seq
            case .message(.user, _, let wait, _):
                lastMessage = nil
                if let wait {
                    replies[wait, default: []].append(entry.seq)
                    receipts[entry.seq] = .sent
                }
            case .waitOpened(let wait):
                questions[wait] = lastMessage
                lastMessage = nil
            case .waitClosed(let wait, let by):
                for seq in replies.removeValue(forKey: wait) ?? [] {
                    receipts[seq] = by == seq ? .delivered : .missed
                }
                questions[wait] = nil
            default: break
            }
        }
    }
}

struct ThreadSubmission {
    let after: Int
    let wait: String?
    let text: String
    let images: [UUID]

    var message: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    func matches(draft: String, images: [UUID]) -> Bool {
        text == draft && self.images == images
    }

    func recorded(in journal: [NiruxCloud.Entry]) -> Bool {
        // A free message has no identity in the journal. An earlier identical one can arrive late.
        guard let wait else { return false }
        let reply = NiruxCloud.EntryData.message(from: .user, text: message, answers: wait, images: images)
        return journal.reversed().prefix { $0.seq > after }.contains {
            $0.data == reply
        }
    }
}
