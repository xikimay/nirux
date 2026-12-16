import Foundation

/// The Access service token of each nirux-cloud server, in the login
/// Keychain: one generic password per server address, both halves in its
/// secret. Nothing else keeps the token: not the state folder, a log or an
/// agent's environment.
struct CloudTokenKeychain: CloudTokenStore, Sendable {
    typealias Failure = KeychainSecrets.Failure

    private let secrets: KeychainSecrets
    var service: String { secrets.service }

    init(service: String = CloudTokenKeychain.service(), label: String = "Nirux Cloud service token") {
        secrets = KeychainSecrets(service: service, label: label)
    }

    /// The phones' token (Settings › Nirux Cloud › Devices), apart from the Mac's.
    static func phones() -> CloudTokenKeychain {
        CloudTokenKeychain(service: service() + ".phones", label: "Nirux Cloud phones’ token")
    }

    static func service(
        environment: [String: String] = ProcessInfo.processInfo.environment, bundleURL: URL = Bundle.main.bundleURL
    ) -> String {
        KeychainSecrets.service("com.xikimay.nirux.cloud-access", environment: environment, bundleURL: bundleURL)
    }

    func hasToken(for server: URL) -> Bool { secrets.has(server.absoluteString) }

    func token(for server: URL) throws -> NiruxCloud.ServiceToken? {
        try secrets.read(server.absoluteString).flatMap { try? JSONDecoder().decode(NiruxCloud.ServiceToken.self, from: $0) }
    }

    func save(_ token: NiruxCloud.ServiceToken, for server: URL) throws {
        try secrets.save(JSONEncoder().encode(token), for: server.absoluteString, named: server.host ?? server.absoluteString)
    }

    func delete(for server: URL) throws { try secrets.delete(server.absoluteString) }
}

/// Where Settings › Nirux Cloud keeps each server's token.
protocol CloudTokenStore {
    /// Without reading the secret, so without asking for access to it.
    func hasToken(for server: URL) -> Bool
    func token(for server: URL) throws -> NiruxCloud.ServiceToken?
    func save(_ token: NiruxCloud.ServiceToken, for server: URL) throws
    func delete(for server: URL) throws
}
