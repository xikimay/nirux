import Foundation

/// Agents with a role each, around one thing they share, who talk to each
/// other: what they say is its thread (docs/design/squads.md).
public struct Squad: Codable, Equatable, Sendable {
    public struct Member: Codable, Equatable, Sendable {
        public let name: String
        public let role: String
        /// Its column's (`ColumnState.agentUUID`).
        public let agentUUID: String
        public let character: AgentCharacter
        public fileprivate(set) var read = 0
        public fileprivate(set) var mail: Mail?
        public fileprivate(set) var hasLeft = false
    }

    /// What is on its way to a member's prompt: the messages up to `upTo`.
    public struct Mail: Codable, Equatable, Sendable {
        public let id: String
        public let upTo: Int
        public let sentAt: TimeInterval
    }

    public enum Party: Codable, Equatable, Hashable, Sendable {
        case member(String), everyone, user
    }

    public struct Message: Codable, Equatable, Sendable {
        /// From 1, never reused.
        public let number: Int
        public let at: TimeInterval
        public let from: Party
        public let to: Party
        public let text: String
        public let isYesNo: Bool
    }

    public struct Refusal: Error, Equatable {
        public let message: String
    }

    /// Said without the user, then they wait for them.
    public static let longestTalk = 20
    public static let maxTextLength = 280
    public static let sizes = 2...8
    static let keptMessages = 500

    public let shares: String
    public private(set) var members: [Member]
    public private(set) var messages: [Message] = []
    /// The last message when the user last let them talk.
    private var talkingSince = 0
    public private(set) var isPaused = false
    /// The question the user answered in its agent's own terminal.
    private var answeredElsewhere = 0

    /// `seats`: each member's name, role and column, in their order.
    public init(shares: String, seats: [(name: String, role: String, agentUUID: String)]) {
        self.shares = shares
        members = []
        for seat in seats { join(name: seat.name, role: seat.role, agentUUID: seat.agentUUID) }
    }

    // MARK: Members

    public mutating func join(name: String, role: String, agentUUID: String) {
        var member = Member(
            name: name, role: role, agentUUID: agentUUID, character: .drawn(from: name, apartFrom: members.map(\.character))
        )
        member.read = lastNumber
        members.append(member)
    }

    /// Its column closed.
    public mutating func leave(agentUUID: String) {
        guard let index = members.firstIndex(where: { $0.agentUUID == agentUUID }) else { return }
        members[index].hasLeft = true
        members[index].mail = nil
    }

    public var present: [Member] { members.filter { !$0.hasLeft } }

    public func member(_ agentUUID: String) -> Member? { present.first { $0.agentUUID == agentUUID } }

    public func member(named name: String) -> Member? {
        members.last { $0.name.compare(name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
    }

    // MARK: Talk

    private var lastNumber: Int { messages.last?.number ?? 0 }

    /// They talked long without the user.
    public var hasTalkedLong: Bool { lastNumber - talkingSince >= Self.longestTalk }

    /// Nothing goes until the user says something, or Go On.
    public var isHeld: Bool { isPaused || hasTalkedLong }

    /// The question to the user that waits for its answer: one at a time.
    public var openQuestion: Message? {
        guard let asked = messages.last(where: { $0.to == .user }), asked.number > answeredElsewhere,
              case .member(let name) = asked.from, member(named: name)?.hasLeft == false,
              !messages.contains(where: { $0.number > asked.number && $0.from == .user && ($0.to == asked.from || $0.to == .everyone) })
        else { return nil }
        return asked
    }

    /// The member `agentUUID` says `text` to a member by its name, "everyone" or "user".
    public mutating func say(_ text: String, from agentUUID: String, to name: String, isYesNo: Bool = false, at: TimeInterval) throws(Refusal) {
        guard let speaker = member(agentUUID) else { throw Refusal(message: "You are in no squad.") }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= Self.maxTextLength else {
            throw Refusal(message: "text has 1 to \(Self.maxTextLength) characters: yours has \(text.count). Say one thing, shorter.")
        }
        let name = name.trimmingCharacters(in: CharacterSet(charactersIn: "@“”\"' "))
        let to: Party
        switch name.lowercased() {
        case "everyone": to = .everyone
        case "user": to = .user
        default:
            guard let member = member(named: name), member.name != speaker.name else {
                let others = present.map(\.name).filter { $0 != speaker.name }
                throw Refusal(message: "to is one of: \((others + ["everyone", "user"]).joined(separator: ", ")).")
            }
            guard !member.hasLeft else { throw Refusal(message: "\(member.name) left the squad.") }
            to = .member(member.name)
        }
        if to == .user, let open = openQuestion {
            let asker = self.name(open.from)
            throw Refusal(message: open.from == .member(speaker.name)
                ? "Your question to the user is still open: “\(open.text)” Wait for its answer."
                : "\(asker) already asks the user: “\(open.text)” Wait for the answer, or tell \(asker) what to add.")
        }
        add(text, from: .member(speaker.name), to: to, isYesNo: isYesNo, at: at)
    }

    /// The user's words: to the member they name first ("@Critic …"), else to the one whose question is open, else to everyone.
    public mutating func sayAsUser(_ text: String, at: TimeInterval) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // The longest name first: "@Critic 2" isn't "@Critic".
        let named = present.sorted { $0.name.count > $1.name.count }.first { member in
            text.range(of: "@" + member.name, options: [.caseInsensitive, .diacriticInsensitive, .anchored]).map {
                $0.upperBound == text.endIndex || !(text[$0.upperBound].isLetter || text[$0.upperBound].isNumber)
            } == true
        }
        let words = named.map { String(text.dropFirst($0.name.count + 1)).trimmingCharacters(in: CharacterSet(charactersIn: ",: ")) } ?? text
        guard !words.isEmpty else { return }
        add(words, from: .user, to: named.map { .member($0.name) } ?? openQuestion?.from ?? .everyone, isYesNo: false, at: at)
        goOn()
    }

    public mutating func goOn() { (talkingSince, isPaused) = (lastNumber, false) }

    public mutating func pause() { isPaused = true }

    /// The user typed a prompt in `agentUUID`'s own terminal at `time`: what it asked before waits no more.
    public mutating func noteUserPrompt(to agentUUID: String, at time: TimeInterval) {
        guard let open = openQuestion, open.at < time, let member = member(agentUUID), open.from == .member(member.name) else { return }
        answeredElsewhere = open.number
    }

    private mutating func add(_ text: String, from: Party, to: Party, isYesNo: Bool, at: TimeInterval) {
        messages.append(Message(number: lastNumber + 1, at: at, from: from, to: to, text: text, isYesNo: isYesNo))
        messages.removeFirst(max(0, messages.count - Self.keptMessages))
    }

    public func name(_ party: Party) -> String {
        switch party {
        case .member(let name): name
        case .everyone: "everyone"
        case .user: "the user"
        }
    }

    // MARK: Mail

    /// What each member needs now goes to it, one mail at a time: a message
    /// to it by name, or the user's to everyone, takes along what it hasn't
    /// read. The new mails, each with its text.
    public mutating func send(at: TimeInterval, id: () -> String) -> [(agentUUID: String, mail: Mail, text: String)] {
        guard !isHeld else { return [] }
        return members.indices.compactMap { index in
            let member = members[index]
            guard !member.hasLeft, member.mail == nil else { return nil }
            let unread = messages.filter { $0.number > member.read && $0.from != .member(member.name) }
            guard unread.contains(where: { $0.to == .member(member.name) || ($0.to == .everyone && $0.from == .user) }) else { return nil }
            let mail = Mail(id: id(), upTo: lastNumber, sentAt: at)
            members[index].mail = mail
            return (member.agentUUID, mail, text(of: mail, for: member))
        }
    }

    /// `mail`'s text for `member`, as when it was sent.
    public func text(of mail: Mail, for member: Member) -> String {
        let lines = messages.filter { $0.number > member.read && $0.number <= mail.upTo && $0.from != .member(member.name) }.map {
            "\(name($0.from)) → \($0.to == .member(member.name) ? "you" : name($0.to)): \($0.text)"
        }
        return (["[Nirux Squad] “\(shares)”"] + lines).joined(separator: "\n")
    }

    /// The mails that no longer wait (`waiting`: the ids that do) are read.
    public mutating func noteTaken(waiting: Set<String>) {
        for index in members.indices {
            guard let mail = members[index].mail, !waiting.contains(mail.id) else { continue }
            members[index].read = max(members[index].read, mail.upTo)
            members[index].mail = nil
        }
    }

    // MARK: Brief

    /// A member's first prompt: its role, who is with it, how they talk. `handover`: the file that says what they share.
    public func brief(for member: Member, handover: String?) -> String {
        let others = present.filter { $0.name != member.name }.map { "\($0.name) (\($0.role))" }.joined(separator: ", ")
        return """
            You are \(member.name), in the squad “\(shares)”. Your role: \(member.role). With you, in the same folder: \(others). \
            \(handover.map { "Read \($0) first: it says what you share. " } ?? "")\(Self.manners)
            """
    }

    static let manners = """
        You talk with the say tool only: what you write elsewhere, nobody reads. Talk as in a chat: one or two short sentences, one thing \
        at a time, never your own name first. Say what you find to the one whose work it changes, so that they act on it or answer; what one \
        of you has said, don't say again. When you disagree, say why, with what you saw. No thanks, no recap, no "OK": when nothing changes \
        for one of them, say nothing. What they say to you comes into your prompt: end your turn, never wait. The user has one question open \
        at a time for the whole squad. Before you ask them to approve something, one of the others has checked it and told you so. Before \
        anything that leaves this folder (publish, pay, send, push), ask the user. One of you edits a file at a time: say which one you take. \
        Speak the user's language. Start with your own part of the work.
        """
}
