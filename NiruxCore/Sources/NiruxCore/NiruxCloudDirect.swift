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

        public init(_ id: UUID, _ state: State) {
            self.id = id
            self.state = state
        }
    }
}

extension NiruxCloudClient {
    private struct MailResponse: Decodable {
        let head: NiruxCloud.DirectMessage?
        let granted: Bool?
        let receipt: NiruxCloud.DirectReceipt?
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

    public func directHead(_ task: String, line: UUID, offering capability: NiruxCloud.DirectTarget?) async throws -> NiruxCloud.DirectMessage? {
        struct Poll: Encodable {
            let type = "poll"
            let line: UUID
            let capability: NiruxCloud.DirectTarget?

            enum CodingKeys: CodingKey { case type, line, capability }

            func encode(to encoder: Encoder) throws {
                var out = encoder.container(keyedBy: CodingKeys.self)
                try out.encode(type, forKey: .type)
                try out.encode(line, forKey: .line)
                try out.encode(capability, forKey: .capability)
            }
        }
        let reply: MailResponse = try await send("POST", "tasks/\(task)/direct/mac", body: Poll(line: line, capability: capability), timeout: 12)
        guard let message = reply.head else { return nil }
        guard message.matches(capability), message.valid else { throw Failure.unreadable("invalid message for this conversation") }
        return message
    }

    public func takeDirect(_ message: NiruxCloud.DirectMessage, in task: String, line: UUID) async throws -> Bool {
        let request = ["type": "take", "id": message.id.uuidString, "target": message.target.uuidString, "line": line.uuidString]
        let reply: MailResponse = try await send("POST", "tasks/\(task)/direct/mac", body: request, timeout: 12)
        return reply.granted == true && reply.receipt == .init(message.id, .claimed)
    }

    public func finishDirect(_ receipt: NiruxCloud.DirectReceipt, in task: String, line: UUID) async throws {
        let request = ["type": "finish", "id": receipt.id.uuidString, "state": receipt.state.rawValue, "line": line.uuidString]
        let reply: MailResponse = try await send("POST", "tasks/\(task)/direct/mac", body: request, timeout: 12)
        guard reply.receipt == receipt else { throw Failure.unreadable("unexpected delivery receipt") }
    }
}
