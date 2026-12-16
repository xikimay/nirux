import CryptoKit
import Foundation

/// One Keychain value shared by the app and its read-only notification extension.
public struct PhonePairings: Codable, Sendable {
    /// One local preference per task, shared with the notification extension.
    public struct HiddenReply: Codable, Equatable, Sendable {
        private let id: String
        private let opened: Int

        public init?(_ wait: NiruxCloud.Wait) {
            guard case .reply = wait.ask, !wait.answered, wait.opened > 0 else { return nil }
            id = wait.id
            opened = wait.opened
        }
    }

    public struct Saved: Codable, Identifiable, Sendable {
        public let phone: NiruxCloud.PairedPhone
        public let keyData: Data
        public let id: String
        fileprivate var nickname: String?
        public fileprivate(set) var hidden: [String: HiddenReply]?

        public func hides(_ wait: NiruxCloud.Wait, in task: String) -> Bool {
            guard let reply = HiddenReply(wait) else { return false }
            return hidden?[task] == reply
        }

        public var address: String { NiruxCloud.name(phone.server) }
        public var name: String { nickname ?? address }

        public init(phone: NiruxCloud.PairedPhone, keyData: Data, key: any DeviceKey) {
            self.phone = phone
            self.keyData = keyData
            id = NiruxCloud.Pairing.identifier(key)
        }

        public func restore(using restore: (Data) throws -> any DeviceKey) throws -> any DeviceKey {
            let key = try restore(keyData)
            guard NiruxCloud.Pairing.identifier(key) == id else { throw CocoaError(.fileReadCorruptFile) }
            return key
        }
    }

    public private(set) var saved: [Saved] = []
    public private(set) var selected: String?
    private var acceptsLegacy = true

    public init() {}

    /// Upgrade in memory. The first edit commits both the old pairing and the edit together.
    public init(reading data: Data, restore: (Data) throws -> any DeviceKey) throws {
        struct Legacy: Decodable {
            let phone: NiruxCloud.PairedPhone
            let keyData: Data
        }
        let decoder = JSONDecoder()
        if let old = try? decoder.decode(Legacy.self, from: data) {
            self.init()
            let key = try restore(old.keyData)
            try add(Saved(phone: old.phone, keyData: old.keyData, key: key))
        } else {
            self = try decoder.decode(Self.self, from: data)
            guard Set(saved.map(\.id)).count == saved.count,
                  Set(saved.map { Self.service($0.phone.server) }).count == saved.count,
                  saved.isEmpty ? selected == nil : saved.contains(where: { $0.id == selected })
            else { throw CocoaError(.fileReadCorruptFile) }
        }
    }

    public func label(for item: Saved) -> String {
        saved.contains { $0.id != item.id && $0.name.localizedCaseInsensitiveCompare(item.name) == .orderedSame }
            ? item.address : item.name
    }

    public func existing(_ server: URL) -> Saved? {
        saved.first { Self.service($0.phone.server) == Self.service(server) }
    }

    private static func service(_ server: URL) -> URL {
        guard let normalized = NiruxCloud.serverURL(server.standardized.absoluteString),
              var parts = URLComponents(url: normalized, resolvingAgainstBaseURL: false) else { return server }
        if parts.port == (parts.scheme == "https" ? 443 : 80) { parts.port = nil }
        if let host = parts.host, host.hasSuffix(".") { parts.host = String(host.dropLast()) }
        return parts.url ?? normalized
    }

    public mutating func add(_ entry: Saved) throws {
        guard existing(entry.phone.server) == nil, !saved.contains(where: { $0.id == entry.id }) else {
            throw CocoaError(.fileWriteFileExists)
        }
        if !saved.isEmpty { acceptsLegacy = false }
        saved.append(entry)
        selected = entry.id
    }

    public mutating func select(_ id: String) {
        if saved.contains(where: { $0.id == id }) { selected = id }
    }

    public mutating func rename(_ id: String, to name: String) {
        guard let index = saved.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        saved[index].nickname = trimmed.isEmpty ? nil : trimmed
    }

    public mutating func setHidden(_ hidden: [String: HiddenReply], for id: String) {
        guard let index = saved.firstIndex(where: { $0.id == id }) else { return }
        saved[index].hidden = hidden.isEmpty ? nil : hidden
    }

    public mutating func remove(_ id: String) {
        guard let index = saved.firstIndex(where: { $0.id == id }) else { return }
        saved.remove(at: index)
        if selected == id { selected = saved.first?.id }
        // A delayed unmarked push can outlive even the last pairing.
        acceptsLegacy = false
    }

    public func ring(_ payload: [AnyHashable: Any]) -> PhoneRing? {
        guard let task = NiruxCloud.ringingTask(payload), task.wholeMatch(of: /task_[0-9A-Za-z]{10,40}/) != nil else { return nil }
        let wait = NiruxCloud.ringingWait(payload)
        let opened = NiruxCloud.ringingOpened(payload)
        guard payload["wait"] == nil || wait?.isEmpty == false,
              payload["opened"] == nil || (opened ?? 0) > 0 else { return nil }
        let pairing: String
        if let value = payload["pairing"] {
            guard let id = value as? String else { return nil }
            pairing = id
        } else {
            guard let original = saved.first else { return nil }
            pairing = original.id
        }
        let ring = PhoneRing(pairing: pairing, task: task, wait: wait, opened: opened, legacy: payload["pairing"] == nil)
        return destination(for: ring) == nil ? nil : ring
    }

    public func destination(for ring: PhoneRing) -> Saved? {
        guard !ring.legacy || (acceptsLegacy && saved.count == 1) else { return nil }
        return saved.first { $0.id == ring.pairing }
    }
}

extension NiruxCloud.Pairing {
    public static func identifier(_ key: any DeviceKey) -> String {
        Data(SHA256.hash(data: key.point)).base64URL
    }
}

public struct PhoneRing: Equatable, Sendable {
    public let pairing: String
    public let task: String
    public let wait: String?
    public let opened: Int?
    fileprivate let legacy: Bool

    public var thread: String {
        Data(SHA256.hash(data: Data("\(pairing)\n\(task)".utf8))).base64URL
    }

    public var payload: [String: String] { ["pairing": pairing, "taskId": task] }
}
