import Foundation
import Security

/// The Access service token of each nirux-cloud server, in the login
/// Keychain: one generic password per server address, both halves in its
/// secret. Nothing else keeps the token: not the state folder, a log or an
/// agent's environment.
struct CloudTokenKeychain: Sendable {
    /// Tests keep their items apart from the app's.
    let service: String

    init(service: String = "com.xikimay.nirux.cloud-access") {
        self.service = service
    }

    struct Failure: LocalizedError {
        let status: OSStatus

        var errorDescription: String? {
            (SecCopyErrorMessageString(status, nil) as String?) ?? "The Keychain answered \(status)."
        }
    }

    /// Without reading the secret, so without asking for access to it.
    func hasToken(for server: URL) -> Bool {
        SecItemCopyMatching(item(server) as CFDictionary, nil) == errSecSuccess
    }

    func token(for server: URL) throws -> NiruxCloud.ServiceToken? {
        var query = item(server)
        query[kSecReturnData as String] = true
        var secret: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &secret)
        guard status != errSecItemNotFound else { return nil }
        guard status == errSecSuccess, let secret = secret as? Data else { throw Failure(status: status) }
        return try? JSONDecoder().decode(NiruxCloud.ServiceToken.self, from: secret)
    }

    func save(_ token: NiruxCloud.ServiceToken, for server: URL) throws {
        let secret: [String: Any] = [kSecValueData as String: try JSONEncoder().encode(token)]
        var status = SecItemUpdate(item(server) as CFDictionary, secret as CFDictionary)
        if status == errSecItemNotFound {
            let label: [String: Any] = [kSecAttrLabel as String: "Nirux Cloud service token (\(server.host ?? server.absoluteString))"]
            status = SecItemAdd(item(server).merging(secret) { $1 }.merging(label) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure(status: status) }
    }

    func delete(for server: URL) throws {
        let status = SecItemDelete(item(server) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(status: status) }
    }

    private func item(_ server: URL) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: server.absoluteString
        ]
    }
}
