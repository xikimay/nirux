import Foundation
import Security

/// The Access service token of each nirux-cloud server, in the login
/// Keychain: one generic password per server address, both halves in its
/// secret. Nothing else keeps the token: not the state folder, a log or an
/// agent's environment.
struct CloudTokenKeychain: CloudTokenStore, Sendable {
    let service: String
    /// What Keychain Access shows the item as, before the server's name.
    let label: String

    init(service: String = CloudTokenKeychain.service(), label: String = "Nirux Cloud service token") {
        self.service = service
        self.label = label
    }

    /// The phones' token (Settings › Nirux Cloud › Devices), apart from the Mac's.
    static func phones() -> CloudTokenKeychain {
        CloudTokenKeychain(service: service() + ".phones", label: "Nirux Cloud phones’ token")
    }

    /// The installed app's item: an app bundle on the real state. Any other
    /// copy (a debug run, a test, a bundle on a state folder of its own)
    /// keeps its own, so it never reads, overwrites or deletes the app's
    /// token: the Keychain is shared by every copy.
    static func service(
        environment: [String: String] = ProcessInfo.processInfo.environment, bundleURL: URL = Bundle.main.bundleURL
    ) -> String {
        let installed = "com.xikimay.nirux.cloud-access"
        if let state = Persistence.stateDirectoryOverride(in: environment) { return installed + ".state:" + state }
        return bundleURL.pathExtension == "app" ? installed : installed + ".build:" + bundleURL.path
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
            let named: [String: Any] = [kSecAttrLabel as String: "\(label) (\(server.host ?? server.absoluteString))"]
            status = SecItemAdd(item(server).merging(secret) { $1 }.merging(named) { $1 } as CFDictionary, nil)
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

/// Where Settings › Nirux Cloud keeps each server's token.
protocol CloudTokenStore {
    /// Without reading the secret, so without asking for access to it.
    func hasToken(for server: URL) -> Bool
    func token(for server: URL) throws -> NiruxCloud.ServiceToken?
    func save(_ token: NiruxCloud.ServiceToken, for server: URL) throws
    func delete(for server: URL) throws
}
