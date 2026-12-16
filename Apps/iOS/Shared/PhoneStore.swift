import Foundation
import NiruxCore
import Security

struct PhoneStore {
    struct Failure: LocalizedError {
        let status: OSStatus
        var errorDescription: String? { "The Keychain couldn’t access the pairings (\(status))." }
    }

    var service = "com.xikimay.nirux.pairing"

    func load() throws -> PhonePairings {
        var found: CFTypeRef?
        let read = query.merging([kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]) { $1 }
        let status = SecItemCopyMatching(read as CFDictionary, &found)
        guard status != errSecItemNotFound else { return PhonePairings() }
        guard status == errSecSuccess, let data = found as? Data else { throw Failure(status: status) }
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
        let changes: [CFString: Any] = [kSecValueData: try JSONEncoder().encode(pairings)]
        var status = SecItemUpdate(query as CFDictionary, changes as CFDictionary)
        if status == errSecItemNotFound {
            var item = query.merging(changes) { $1 }
            item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure(status: status) }
    }

    private var query: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: "paired"]
    }
}
