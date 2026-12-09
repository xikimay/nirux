import Foundation

/// One kept agent asks another of its space one question (ask_agent): Nirux
/// wakes the other, which answers once (answer_agent), and types the answer
/// into the first's prompt. Each takes part in one question at a time, and
/// the one answering asks no one: no chain. Kept by the agent that asks
/// (`WorkspaceState.asking`) until it ends.
public struct AgentQuestion: Codable, Hashable, Sendable {
    /// A blank of the question, or of its answer, filled.
    public struct Field: Codable, Hashable, Sendable {
        public var name: String
        public var value: String

        public init(name: String, value: String) {
            self.name = name
            self.value = value
        }
    }

    /// How it ended, as the agent that asked is told.
    public enum Outcome: Codable, Hashable, Sendable {
        case answered([Field])
        /// The user's Not Now on its first question to that agent.
        case notAllowed
        case withdrawn
        /// The turn it opened ended with no answer.
        case noAnswer
        /// That turn ended on an error (StopFailure).
        case turnFailed
        /// Past `deadline`.
        case expired
        /// The agent asked is no agent of the space anymore.
        case gone
    }

    public var id: String
    /// The agent asked, by its workspace.
    public var to: String
    /// Its name when asked: said once it is gone.
    public var toName: String
    /// The column that asked, by its agent's UUID: the answer goes there.
    public var agentUUID: String?
    public var subject: String
    public var fields: [Field]
    public var askedAt: TimeInterval
    /// Waits for the user's first Allow between the two.
    public var waitsForUser: Bool
    /// When the user allowed it, if it waited for that.
    public var allowedAt: TimeInterval?
    /// When Nirux typed it into the other's prompt, and into which of its
    /// columns, by its agent's UUID: a turn that ends there afterwards
    /// without an answer ends it.
    public var wentAt: TimeInterval?
    public var wentTo: String?

    public init(
        id: String = UUID().uuidString, to: String, toName: String, agentUUID: String?, subject: String, fields: [Field],
        askedAt: TimeInterval, waitsForUser: Bool
    ) {
        self.id = id
        self.to = to
        self.toName = toName
        self.agentUUID = agentUUID
        self.subject = subject
        self.fields = fields
        self.askedAt = askedAt
        self.waitsForUser = waitsForUser
    }

    public static let maxSubjectLength = 80
    public static let maxNameLength = 40
    public static let maxValueLength = AgentWake.maxReasonLength
    public static let maxFields = 6
    /// Open this long, from its asking or the user's Allow, it ends: its
    /// agent goes back to the user.
    public static let deadline: TimeInterval = 24 * 3_600

    public func isPast(now: TimeInterval) -> Bool { now - (allowedAt ?? askedAt) >= Self.deadline }
}

// MARK: - Reading it

extension AgentQuestion {
    public enum Refusal: Error, Hashable, Sendable {
        case noSubject
        case longSubject
        case fieldsShape
        case noFields
        case tooManyFields
        case noName
        case longName(String)
        case sameName(String)
        case noValue(String)
        case longValue(String)

        /// Why, without what was not done.
        public var message: String {
            switch self {
            case .noSubject: "subject is empty: say in a few words what you ask about."
            case .longSubject: "subject is over \(AgentQuestion.maxSubjectLength) characters: a few words."
            case .fieldsShape: "fields must be a list of {name, value}, both text."
            case .noFields: "fields is empty: give at least one."
            case .tooManyFields: "There are more than \(AgentQuestion.maxFields) fields."
            case .noName: "A field has no name."
            case .longName(let name): "The field name “\(name)” is over \(AgentQuestion.maxNameLength) characters."
            case .sameName(let name): "Two fields are named “\(name)”."
            case .noValue(let name): "The field “\(name)” is empty."
            case .longValue(let name): "The field “\(name)” is over \(AgentQuestion.maxValueLength) characters: a few words."
            }
        }
    }

    /// `text` as one line of visible characters (`AgentText.clean`), with
    /// no quote mark or bracket of its own: quoted in a prompt, it can't
    /// close its quotes or pass for Nirux's `[Nirux]`.
    static func plain(_ text: String, maxLength: Int) -> String? {
        let marks: [Character: Character] = ["\"": "'", "“": "'", "”": "'", "„": "'", "‟": "'", "«": "'", "»": "'", "‹": "'", "›": "'",
                                             "＂": "'", "[": "(", "]": ")", "【": "(", "】": ")", "［": "(", "］": ")"]
        return AgentText.clean(String(text.map { marks[$0] ?? $0 }), maxLength: maxLength)
    }

    /// ask_agent's subject, plain.
    public static func subject(_ text: String?) -> Result<String, Refusal> {
        guard let words = plain(text ?? "", maxLength: 4 * maxSubjectLength) else { return .failure(.noSubject) }
        return words.unicodeScalars.count > maxSubjectLength ? .failure(.longSubject) : .success(words)
    }

    /// ask_agent's or answer_agent's fields, a list of {name, value}: each
    /// plain, at most `maxFields`; one at least where
    /// `required` (an answer).
    public static func fields(_ value: Any?, required: Bool) -> Result<[Field], Refusal> {
        guard let value, !(value is NSNull) else { return required ? .failure(.noFields) : .success([]) }
        guard let list = value as? [Any] else { return .failure(.fieldsShape) }
        if list.isEmpty, required { return .failure(.noFields) }
        guard list.count <= maxFields else { return .failure(.tooManyFields) }
        var fields: [Field] = []
        for item in list {
            guard let object = item as? [String: Any], let rawName = object["name"] as? String, let rawValue = object["value"] as? String
            else { return .failure(.fieldsShape) }
            guard let name = plain(rawName, maxLength: 4 * maxNameLength) else { return .failure(.noName) }
            guard name.unicodeScalars.count <= maxNameLength else { return .failure(.longName(String(name.prefix(maxNameLength)) + "…")) }
            guard !fields.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else { return .failure(.sameName(name)) }
            guard let text = plain(rawValue, maxLength: 4 * maxValueLength) else { return .failure(.noValue(name)) }
            guard text.unicodeScalars.count <= maxValueLength else { return .failure(.longValue(name)) }
            fields.append(Field(name: name, value: text))
        }
        return .success(fields)
    }

    /// Fields as the prompts and the card say them, each part quoted:
    /// `“category”: “moving costs”, “year”: “2026”`.
    public static func words(_ fields: [Field]) -> String {
        fields.map { "“\($0.name)”: “\($0.value)”" }.joined(separator: ", ")
    }
}

// MARK: - No chain

/// A turn Nirux started with another agent's question, or with what came
/// of an agent's own: it asks no one, so questions never chain.
public struct AgentTalkTurn: Codable, Hashable, Sendable {
    public var startedAt: TimeInterval
    /// Its column, by its agent's UUID; any of its task's when nil.
    public var agentUUID: String?

    public init(startedAt: TimeInterval, agentUUID: String?) {
        self.startedAt = startedAt
        self.agentUUID = agentUUID
    }

    public func isIn(_ agentUUID: String?) -> Bool { self.agentUUID == nil || self.agentUUID == agentUUID }
}

// MARK: - Its row

extension AgentQuestion {
    /// The asking agent's line while it is open. `delivery`: where its
    /// copy stands on its way to `answerer`; nil before Nirux gives it
    /// one (`answerer` busy) and once it went in.
    public func line(answerer: String, delivery: AgentWake.State?) -> String {
        if waitsForUser { return "Needs you · wants to ask \(answerer)" }
        guard let delivery else { return "Asking \(answerer) · " + (wentAt == nil ? "\(answerer) is busy" : subject) }
        let why = switch delivery {
        case .next, .waking: "waits for its prompt"
        case .waitsForClaude: "its Claude is closed"
        case .held: "\(answerer) needs you"
        case .failed: "its wake failed"
        case .blocked(let why): why
        }
        return "Asking \(answerer) · \(why)"
    }
}
