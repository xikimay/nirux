import Foundation

/// The personal API key of each Linear workspace, in the login Keychain and nowhere else: not a journal, a log or an
/// agent's environment.
struct LinearKeychain: LinearKeyStore {
    private let secrets: KeychainSecrets

    init(service: String = KeychainSecrets.service("com.xikimay.nirux.linear")) {
        secrets = KeychainSecrets(service: service, label: "Nirux Linear key")
    }

    func hasKey(for workspace: String) -> Bool { secrets.has(workspace) }
    func key(for workspace: String) throws -> String? { try secrets.read(workspace).map { String(decoding: $0, as: UTF8.self) } }
    func save(_ key: String, for workspace: String) throws { try secrets.save(Data(key.utf8), for: workspace, named: workspace) }
    func deleteKey(for workspace: String) throws { try secrets.delete(workspace) }
}

/// Keeps a key per Linear workspace, named as in its addresses (linear.app/acme).
protocol LinearKeyStore: Sendable {
    /// Without reading the key, so without asking for access to it.
    func hasKey(for workspace: String) -> Bool
    func key(for workspace: String) throws -> String?
    func save(_ key: String, for workspace: String) throws
    func deleteKey(for workspace: String) throws
}
