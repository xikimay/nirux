import Foundation
import Security

/// The generic passwords of one `service` in the login Keychain, one per account.
struct KeychainSecrets: Sendable {
    let service: String
    /// What Keychain Access shows an item as, before its own name.
    let label: String

    struct Failure: LocalizedError {
        let status: OSStatus

        var errorDescription: String? {
            (SecCopyErrorMessageString(status, nil) as String?) ?? "The Keychain answered \(status)."
        }
    }

    /// `installed` for the installed app: an app bundle on the real state. Any other copy (a debug run, a test, a
    /// bundle on a state folder of its own) keeps its own items, so it never reads, overwrites or deletes the app's:
    /// the Keychain is shared by every copy.
    static func service(
        _ installed: String, environment: [String: String] = ProcessInfo.processInfo.environment, bundleURL: URL = Bundle.main.bundleURL
    ) -> String {
        if let state = Persistence.stateDirectoryOverride(in: environment) { return installed + ".state:" + state }
        return bundleURL.pathExtension == "app" ? installed : installed + ".build:" + bundleURL.path
    }

    /// Without reading the secret, so without asking for access to it.
    func has(_ account: String) -> Bool {
        SecItemCopyMatching(item(account) as CFDictionary, nil) == errSecSuccess
    }

    func read(_ account: String) throws -> Data? {
        var query = item(account)
        query[kSecReturnData as String] = true
        var secret: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &secret)
        guard status != errSecItemNotFound else { return nil }
        guard status == errSecSuccess, let secret = secret as? Data else { throw Failure(status: status) }
        return secret
    }

    /// What `account`'s item was tagged with, without reading its secret; nil without an item.
    func tag(of account: String) throws -> String? {
        var query = item(account)
        query[kSecReturnAttributes as String] = true
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &found)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(status: status) }
        return ((found as? [String: Any])?[kSecAttrGeneric as String] as? Data).map { String(decoding: $0, as: UTF8.self) }
    }

    func setTag(_ tag: String, of account: String) throws {
        let status = SecItemUpdate(item(account) as CFDictionary, [kSecAttrGeneric as String: Data(tag.utf8)] as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(status: status) }
    }

    func save(_ secret: Data, for account: String, named name: String, tag: String? = nil, thisDeviceOnly: Bool = false) throws {
        var secret: [String: Any] = [kSecValueData as String: secret]
        secret[kSecAttrGeneric as String] = tag.map { Data($0.utf8) }
        var status = SecItemUpdate(item(account) as CFDictionary, secret as CFDictionary)
        if status == errSecItemNotFound {
            if thisDeviceOnly { secret[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly }
            let named: [String: Any] = [kSecAttrLabel as String: "\(label) (\(name))"]
            status = SecItemAdd(item(account).merging(secret) { $1 }.merging(named) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure(status: status) }
    }

    func delete(_ account: String) throws {
        let status = SecItemDelete(item(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(status: status) }
    }

    private func item(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }
}
