import Foundation

extension NiruxCloud {
    public struct DirectTarget: Codable, Equatable, Sendable {
        public enum Mode: String, Codable, Sendable { case send, resume }
        public let target: UUID
        public let mode: Mode
        public let seenAt: String?

        public init(target: UUID, mode: Mode) {
            self.target = target
            self.mode = mode
            seenAt = nil
        }
    }

    public struct DirectMessage: Identifiable, Codable, Equatable, Sendable {
        public let id: UUID
        public let target: UUID
        public let mode: DirectTarget.Mode
        public let text: String
        public let images: [UUID]

        public init(id: UUID, to destination: DirectTarget, text: String, images: [UUID]) {
            self.id = id
            target = destination.target
            mode = destination.mode
            self.text = text
            self.images = images
        }

        public func matches(_ address: DirectTarget?) -> Bool {
            address?.target == target && address?.mode == mode
        }

        public var valid: Bool {
            let count = text.unicodeScalars.count
            return images.count <= Picture.perMessage && Set(images).count == images.count
                && (images.isEmpty ? count <= 8_000 && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty : Picture.captionFits(text))
                && !Self.readsAsCommand(text)
        }

        public static func readsAsCommand(_ text: String) -> Bool {
            let visible = text.precomposedStringWithCompatibilityMapping.unicodeScalars.drop {
                $0.properties.isWhitespace || $0.properties.isDefaultIgnorableCodePoint || $0.properties.generalCategory == .format
            }
            return visible.first.map { "/!&#".unicodeScalars.contains($0) } ?? false
        }
    }

    public struct DirectReceipt: Equatable, Codable, Sendable {
        public enum State: String, Codable, Sendable {
            case queued, claimed, delivered, active, cancelled, refused, uncertain
        }
        public let id: UUID
        public let state: State
        public let reason: DirectReason?

        public init(_ id: UUID, _ state: State, _ reason: DirectReason? = nil) {
            self.id = id
            self.state = state
            self.reason = reason
        }
    }

    /// Why a message waits or was refused, or how a Stop ended.
    public enum DirectReason: String, Codable, Sendable {
        case question, draft, resumed, returned
        case unreadMessage = "unread-message", turnRunning = "turn-running", turnOver = "turn-over", alreadyAsked = "already-asked"
        case agentGone = "agent-gone"
    }

    /// The turn an agent runs: what a Stop names, `seenAt` sent back as the server wrote it.
    public struct DirectTurn: Codable, Equatable, Sendable {
        public let turn: UUID
        public let seenAt: String

        public init(turn: UUID, seenAt: String) {
            self.turn = turn
            self.seenAt = seenAt
        }
    }

    /// What waits for a task's Mac: its first message, and a Stop of the turn the Mac offers.
    public struct DirectMail: Equatable, Sendable {
        public struct Stop: Decodable, Equatable, Sendable {
            public let id: UUID
            public let turn: UUID
        }
        public let head: DirectMessage?
        public let stop: Stop?
        public let holdEnded: Bool
        /// Read before anything else: the session may have left this Mac.
        public var copy: CopyState?
    }

    /// What became of a Stop asked from a phone.
    public struct DirectInterrupt: Equatable, Decodable, Sendable {
        public enum State: String, Sendable {
            case queued, claimed, expired, interrupted, refused, uncertain
        }
        public let id: UUID
        public let state: State
        public let reason: DirectReason?

        public init(_ id: UUID, _ state: State, _ reason: DirectReason? = nil) {
            self.id = id
            self.state = state
            self.reason = reason
        }
    }
}

extension NiruxCloud.DirectReceipt {
    /// A reason a newer server has leaves the receipt readable.
    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(fields.decode(UUID.self, forKey: .id), fields.decode(State.self, forKey: .state),
                      try? fields.decode(NiruxCloud.DirectReason.self, forKey: .reason))
    }
}

extension NiruxCloud.DirectInterrupt {
    private enum Keys: CodingKey { case id, state, reason }

    /// A state a newer server has proves no stop: it reads as `uncertain`.
    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Keys.self)
        try self.init(fields.decode(UUID.self, forKey: .id), State(rawValue: fields.decode(String.self, forKey: .state)) ?? .uncertain,
                      try? fields.decode(NiruxCloud.DirectReason.self, forKey: .reason))
    }
}

extension NiruxCloudClient {
    private struct PollResponse: Decodable {
        struct Receipt: Decodable { let id: UUID }
        let head: NiruxCloud.DirectMessage?
        let interrupt: NiruxCloud.DirectMail.Stop?
        let retired: Bool?
        let receipt: Receipt?
        let copy: NiruxCloud.CopyState?
    }

    private struct MailResponse: Decodable {
        let granted: Bool?
        let receipt: NiruxCloud.DirectReceipt?
    }

    private struct StopResponse: Decodable {
        let granted: Bool?
        let receipt: NiruxCloud.DirectInterrupt?
    }

    public func direct(_ message: NiruxCloud.DirectMessage, to task: String) async throws -> NiruxCloud.DirectReceipt {
        struct Submit: Encodable {
            let type = "send"
            let message: NiruxCloud.DirectMessage
        }
        let receipt: NiruxCloud.DirectReceipt = try await send("POST", "tasks/\(task)/direct", body: Submit(message: message), timeout: 15)
        guard receipt.id == message.id else { throw Failure.unreadable("another message") }
        return receipt
    }

    public func cancelDirect(_ id: UUID, in task: String) async throws -> NiruxCloud.DirectReceipt {
        let receipt: NiruxCloud.DirectReceipt = try await send("POST", "tasks/\(task)/direct", body: ["type": "cancel", "id": id.uuidString], timeout: 15)
        guard receipt.id == id else { throw Failure.unreadable("another message") }
        return receipt
    }

    /// Asks the Mac to stop `turn`, and no other. Sent again with the same `id`, it answers where that Stop stands.
    public func interrupt(_ turn: NiruxCloud.DirectTurn, id: UUID, in task: String) async throws -> NiruxCloud.DirectInterrupt {
        let request = ["type": "interrupt", "id": id.uuidString, "turn": turn.turn.uuidString, "seenAt": turn.seenAt]
        let stop: NiruxCloud.DirectInterrupt = try await send("POST", "tasks/\(task)/direct", body: request, timeout: 15)
        guard stop.id == id else { throw Failure.unreadable("another Stop") }
        return stop
    }

    /// `turn`: the one a phone may stop, for a server that knows of them.
    public func directMail(
        _ task: String, line: UUID, offering capability: NiruxCloud.DirectTarget?, turn: UUID? = nil, holding: UUID? = nil
    ) async throws -> NiruxCloud.DirectMail {
        struct Poll: Encodable {
            let type = "poll"
            let line: UUID
            let capability: NiruxCloud.DirectTarget?
            let turn: UUID?
            let holding: UUID?

            enum CodingKeys: CodingKey { case type, line, capability, turn, holding }

            func encode(to encoder: Encoder) throws {
                var out = encoder.container(keyedBy: CodingKeys.self)
                try out.encode(type, forKey: .type)
                try out.encode(line, forKey: .line)
                try out.encode(capability, forKey: .capability)
                try out.encodeIfPresent(turn, forKey: .turn)
                try out.encodeIfPresent(holding, forKey: .holding)
            }
        }
        let poll = Poll(line: line, capability: capability, turn: turn, holding: holding)
        let reply: PollResponse = try await send("POST", "tasks/\(task)/direct/mac", body: poll, timeout: 12)
        guard reply.head.map({ $0.matches(capability) && $0.valid }) ?? true else { throw Failure.unreadable("invalid message for this conversation") }
        guard reply.interrupt.map({ $0.turn == turn }) ?? true else { throw Failure.unreadable("a Stop of another turn") }
        let holdEnded = holding != nil && (reply.retired == true || reply.receipt?.id == holding)
        return .init(head: reply.head, stop: reply.interrupt, holdEnded: holdEnded, copy: reply.copy)
    }

    public func takeDirect(_ message: NiruxCloud.DirectMessage, in task: String, line: UUID) async throws -> Bool {
        let request = ["type": "take", "id": message.id.uuidString, "target": message.target.uuidString, "line": line.uuidString]
        let reply: MailResponse = try await send("POST", "tasks/\(task)/direct/mac", body: request, timeout: 12)
        return reply.granted == true && reply.receipt?.id == message.id && reply.receipt?.state == .claimed
    }

    public func finishDirect(_ receipt: NiruxCloud.DirectReceipt, in task: String, line: UUID) async throws {
        var request = ["type": "finish", "id": receipt.id.uuidString, "state": receipt.state.rawValue, "line": line.uuidString]
        request["reason"] = receipt.reason?.rawValue
        let reply: MailResponse = try await send("POST", "tasks/\(task)/direct/mac", body: request, timeout: 12)
        guard reply.receipt?.id == receipt.id, reply.receipt?.state == receipt.state else { throw Failure.unreadable("unexpected delivery receipt") }
    }

    /// Whether `stop` may be carried out: granted once.
    public func takeInterrupt(_ stop: NiruxCloud.DirectMail.Stop, in task: String, line: UUID) async throws -> Bool {
        let request = ["type": "take-interrupt", "id": stop.id.uuidString, "turn": stop.turn.uuidString, "line": line.uuidString]
        let reply: StopResponse = try await send("POST", "tasks/\(task)/direct/mac", body: request, timeout: 12)
        return reply.granted == true && reply.receipt?.id == stop.id && reply.receipt?.state == .claimed
    }

    public func finishInterrupt(_ outcome: NiruxCloud.DirectInterrupt, in task: String, line: UUID) async throws {
        var request = ["type": "finish-interrupt", "id": outcome.id.uuidString, "state": outcome.state.rawValue, "line": line.uuidString]
        request["reason"] = outcome.reason?.rawValue
        let reply: StopResponse = try await send("POST", "tasks/\(task)/direct/mac", body: request, timeout: 12)
        guard reply.receipt?.id == outcome.id, reply.receipt?.state == outcome.state else { throw Failure.unreadable("unexpected Stop receipt") }
    }
}
