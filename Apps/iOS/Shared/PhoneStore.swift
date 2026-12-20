import Foundation
import NiruxCore
import Security

struct PhoneStore {
    struct Failure: LocalizedError {
        let status: OSStatus
        var errorDescription: String? { "The Keychain couldn’t access the pairings (\(status))." }
    }

    var service = "com.xikimay.nirux.pairing"

    private func read(_ query: [CFString: Any]) throws -> Data? {
        var found: CFTypeRef?
        let read = query.merging([kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]) { $1 }
        let status = SecItemCopyMatching(read as CFDictionary, &found)
        guard status != errSecItemNotFound else { return nil }
        guard status == errSecSuccess, let data = found as? Data else { throw Failure(status: status) }
        return data
    }

    func load() throws -> PhonePairings {
        guard let data = try read(query) else { return PhonePairings() }
        return try PhonePairings(reading: data, restore: PhoneKey.restore)
    }

    func link(for ring: PhoneRing) throws -> PhoneLink? {
        guard let item = try load().destination(for: ring) else { return nil }
        return try PhoneLink(item.phone, key: item.restore(using: PhoneKey.restore))
    }

    func hides(_ wait: NiruxCloud.Wait, for ring: PhoneRing) -> Bool {
        guard let item = try? load().destination(for: ring) else { return true }
        return item.hides(wait, in: ring.task)
    }

    func contains(_ ring: PhoneRing) -> Bool {
        (try? load().destination(for: ring)) != nil
    }

    func save(_ pairings: PhonePairings) throws {
        try save(pairings, to: query, access: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
    }

    func liveGrant(_ id: String) throws -> LiveScreenGrant? {
        try read(screenQuery(id)).map { try JSONDecoder().decode(LiveScreenGrant.self, from: $0) }
    }

    func saveGrant(_ id: String, _ grant: LiveScreenGrant?) throws {
        if let grant {
            try save(grant, to: screenQuery(id), access: kSecAttrAccessibleWhenUnlockedThisDeviceOnly)
        } else {
            let status = SecItemDelete(screenQuery(id) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(status: status) }
        }
    }

    private func screenQuery(_ id: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service + ".screen", kSecAttrAccount: id]
    }

    private func save(_ value: some Encodable, to query: [CFString: Any], access: CFString) throws {
        let changes: [CFString: Any] = [kSecValueData: try JSONEncoder().encode(value)]
        var status = SecItemUpdate(query as CFDictionary, changes as CFDictionary)
        if status == errSecItemNotFound {
            var item = query.merging(changes) { $1 }
            item[kSecAttrAccessible] = access
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure(status: status) }
    }

    private var query: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: "paired"]
    }
}
