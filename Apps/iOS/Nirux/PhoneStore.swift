import Foundation
import NiruxCore
import Security

/// The pairing in the Keychain, on this iPhone only: never in a backup or
/// on another device.
struct PhoneStore {
    struct Saved: Codable {
        let phone: NiruxCloud.PairedPhone
        let keyData: Data
    }

    struct Failure: LocalizedError {
        let status: OSStatus
        var errorDescription: String? { "The Keychain refused to keep the pairing (\(status))." }
    }

    var service = "com.xikimay.nirux.pairing"

    func load() throws -> (phone: NiruxCloud.PairedPhone, key: any DeviceKey)? {
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query.merging([kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]) { $1 } as CFDictionary, &found)
        guard status != errSecItemNotFound else { return nil }
        guard status == errSecSuccess, let data = found as? Data else { throw Failure(status: status) }
        let saved = try JSONDecoder().decode(Saved.self, from: data)
        return (saved.phone, try PhoneKey.restore(saved.keyData))
    }

    func save(_ saved: Saved) throws {
        delete()
        let item = query.merging([
            kSecValueData: try JSONEncoder().encode(saved),
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]) { $1 }
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw Failure(status: status) }
    }

    func delete() {
        SecItemDelete(query as CFDictionary)
    }

    private var query: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: "paired"]
    }
}
