import Foundation

/// The personal API key of each Linear workspace, in the login Keychain and nowhere else: not a journal, a log or an
/// agent's environment.
struct LinearKeychain: LinearKeyStore {
    private let secrets: KeychainSecrets

    init(service: String = KeychainSecrets.service("com.xikimay.nirux.linear")) {
        secrets = KeychainSecrets(service: service, label: "Nirux Linear key")
    }

    func access(for workspace: String) throws -> String? { try secrets.tag(of: workspace) }
    func renewAccess(for workspace: String) throws { try secrets.setTag(UUID().uuidString, of: workspace) }
    func key(for workspace: String) throws -> String? { try secrets.read(workspace).map { String(decoding: $0, as: UTF8.self) } }
    func save(_ key: String, for workspace: String) throws {
        try secrets.save(Data(key.utf8), for: workspace, named: workspace, tag: UUID().uuidString)
    }
    func deleteKey(for workspace: String) throws { try secrets.delete(workspace) }
}

/// Keeps a key per Linear workspace, named as in its addresses (linear.app/acme).
protocol LinearKeyStore: Sendable {
    /// Names what the saved key opens, nil without one: each key saved has its own. Doesn't read the key, so doesn't
    /// ask for access to it.
    func access(for workspace: String) throws -> String?
    /// Another name for the same key: what was read before isn't its any more.
    func renewAccess(for workspace: String) throws
    func key(for workspace: String) throws -> String?
    func save(_ key: String, for workspace: String) throws
    func deleteKey(for workspace: String) throws
}

extension LinearKeyStore {
    /// Away from the main actor: the Keychain may ask the user first.
    func givenKey(for workspace: String) async throws -> String {
        guard let key = try key(for: workspace) else { throw LinearClient.Failure.keyRefused }
        return key
    }
}
