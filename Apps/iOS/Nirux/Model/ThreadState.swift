import Foundation
import NiruxCore

struct ThreadState: Equatable {
    enum Input: Equatable {
        case reply(NiruxCloud.Wait)
        case message
        case direct(NiruxCloud.DirectTarget)
        case readOnly

        /// The field that keeps what is written once `owner` runs the session; nil when nothing is.
        func kept(by owner: NiruxCloud.Side, isWritten: (_ wait: String?) -> Bool) -> Self? {
            if case .reply(let wait) = self, isWritten(wait.id) { return self }
            return owner == .cloud && isWritten(nil) ? .message : nil
        }
    }

    /// Why nothing reads what is sent to a session on a machine.
    enum Closing {
        case over, goingBack

        var reason: String {
            switch self {
            case .over: String(localized: "This session takes no more messages. If it began on your Mac, Resume Here brings it back there.")
            case .goingBack: String(localized: "This session takes no messages while it goes back to your Mac.")
            }
        }
    }

    let activity: TaskList.Activity
    let input: Input

    let question: NiruxCloud.Wait?
    let free: Input?
    let available: Bool
    /// The agent waits at a dialog in its terminal: nothing written here would answer it.
    let dialogOnMac: Bool
    let closing: Closing?

    init(
        owner: NiruxCloud.Side, status: NiruxCloud.Status?, waits: [NiruxCloud.Wait],
        target: NiruxCloud.DirectTarget? = nil, selection: Input? = nil, dialogOnMac: Bool, isAway: Bool = false, closing: Closing? = nil,
        suggests: (NiruxCloud.Wait) -> Bool = { _ in true }, answered: (NiruxCloud.Wait) -> Bool
    ) {
        self.dialogOnMac = dialogOnMac
        let open = waits.filter { !answered($0) }
        let stopped = status == .stopped
        self.closing = closing
        let continuation = stopped || closing != nil ? nil : open.first { if case .reply = $0.ask { true } else { false } }
        question = continuation.flatMap { suggests($0) ? $0 : nil }
        if stopped { activity = .stopped }
        else if dialogOnMac || question != nil || open.contains(where: { if case .permission = $0.ask { true } else { false } }) { activity = .asking }
        else if waits.count > open.count { activity = .received }
        else if isAway, status != .stopped { activity = .away }
        else if status == .needsYou, continuation != nil || closing != nil { activity = .idle }
        else { activity = TaskList.Activity(status: status) }
        if owner == .cloud {
            free = closing == nil ? .message : nil
        } else if let target, !stopped || target.mode == .resume {
            free = .direct(.init(target: target.target, mode: target.mode))
        } else {
            free = nil
        }
        let reply = continuation.map(Input.reply)
        if let selection {
            if case .direct(let old) = selection, case .direct(let current) = free, old.target == current.target {
                input = .direct(current)
            } else {
                input = selection
            }
        } else {
            input = (owner == .mac ? free ?? reply : question.map(Input.reply) ?? free) ?? .readOnly
        }
        available = !dialogOnMac && input != .readOnly && (input == free || input == reply)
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
    private(set) var direct: [Int: UUID] = [:]
    private(set) var deliveries: [UUID: NiruxCloud.DirectReceipt.State] = [:]
    /// Why a message waits or was declined, as last said.
    private(set) var reasons: [UUID: NiruxCloud.DirectReason] = [:]
    private(set) var interrupts: [UUID: NiruxCloud.DirectInterrupt] = [:]
    /// The last Stop, until the agent moves on from it.
    private(set) var stop: NiruxCloud.DirectInterrupt?
    private(set) var latestReply: Int?
    private(set) var questions: [String: Int] = [:]
    /// The questions whose wait a reply closed, by their message.
    private(set) var answered: Set<Int> = []

    private var openings: [Int: (id: String, sequence: Int)] = [:]

    func sequence(for wait: NiruxCloud.Wait) -> Int? {
        guard let opening = openings[wait.opened], opening.id == wait.id else { return nil }
        return opening.sequence
    }

    init(_ journal: [NiruxCloud.Entry]) {
        var lastMessage: Int?
        var replies: [String: [Int]] = [:]
        for entry in journal {
            if stop?.isOver(at: entry.data) == true { stop = nil }
            switch entry.data {
            case .interrupt(let interrupt):
                stop = interrupt
                interrupts[interrupt.id] = interrupt
            case .direct(let message):
                direct[entry.seq] = message.id
                deliveries[message.id] = .queued
            case .receipt(let receipt):
                deliveries[receipt.id] = receipt.state
                reasons[receipt.id] = receipt.reason
            case .message(.agent, _, _, _):
                latestReply = entry.seq
                lastMessage = entry.seq
            case .message(.user, _, let wait, _):
                lastMessage = nil
                if let wait {
                    replies[wait, default: []].append(entry.seq)
                    receipts[entry.seq] = .sent
                }
            case .waitOpened(let wait):
                questions[wait] = lastMessage
                if let lastMessage { openings[entry.seq] = (wait, lastMessage) }
                lastMessage = nil
            case .waitClosed(let wait, let by):
                for seq in replies.removeValue(forKey: wait) ?? [] {
                    receipts[seq] = by == seq ? .delivered : .missed
                    if by == seq, let question = questions[wait] { answered.insert(question) }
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

extension ThreadHistory {
    struct Line: Identifiable {
        enum ID: Hashable { case journal(Int), direct(UUID) }

        let moment: NiruxCloud.Moment
        let message: UUID?
        let phase: PhoneNotes.Letter.Phase?
        let mine: Bool

        var id: ID { message.map(ID.direct) ?? .journal(moment.id) }
    }

    func lines(_ moments: [NiruxCloud.Moment], including letters: [PhoneNotes.Letter]) -> [Line] {
        let local = Dictionary(uniqueKeysWithValues: letters.map { ($0.id, $0.phase) })
        let recorded = moments.map { moment in
            let id = direct[moment.id]
            let own = id.flatMap { local[$0] }
            let state = id.flatMap { deliveries[$0] }
            let phase = state.map { own?.recording($0) ?? .recorded($0) }
            return Line(moment: moment, message: id, phase: phase, mine: own != nil)
        }
        let pending = letters.compactMap { letter -> Line? in
            guard deliveries[letter.id] == nil else { return nil }
            if letter.phase == .recorded(.refused), letter.message == nil { return nil }
            let moment = NiruxCloud.Moment.said(seq: 0, by: .user, text: letter.message?.text ?? "", images: letter.message?.images ?? [])
            return Line(moment: moment, message: letter.id, phase: letter.phase, mine: true)
        }
        return recorded + pending
    }
}
