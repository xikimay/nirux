import Foundation
import NiruxCore

/// Stored separately from cloud tokens and ordinary phone pairings.
@MainActor
final class LiveScreenAccess {
    struct Store {
        let read: (URL) throws -> Data?
        let write: (URL, Data) throws -> Void

        static func keychain() -> Self {
            let secrets = KeychainSecrets(service: CloudTokenKeychain.service() + ".screen", label: "Nirux live text")
            return Self(read: { try secrets.read($0.absoluteString) }, write: { server, data in
                try secrets.save(data, for: server.absoluteString, named: NiruxCloud.name(server), thisDeviceOnly: true)
            })
        }
    }

    private struct Saved: Codable {
        let installation: UUID
        var grants: [String: LiveScreenGrant]
    }

    private let store: Store
    private var saved: Saved?
    private(set) var server: URL?
    var installation: UUID? { saved?.installation }
    var grants: [String: LiveScreenGrant] { saved?.grants ?? [:] }
    var changed: () -> Void = {}

    init(store: Store) { self.store = store }

    func select(_ server: URL?) {
        guard self.server != server || (server != nil && saved == nil) else { return }
        self.server = server
        saved = nil
        defer { changed() }
        guard let server, server.scheme == "https" else { return }
        do {
            if let data = try store.read(server) {
                let found = try JSONDecoder().decode(Saved.self, from: data)
                guard found.grants.count <= 16, found.grants.allSatisfy({ id, grant in
                    grant.installation == found.installation && grant.server == server && grant.device == id
                }) else { return }
                saved = found
            } else {
                let fresh = Saved(installation: UUID(), grants: [:])
                try store.write(server, JSONEncoder().encode(fresh))
                saved = fresh
            }
        } catch { saved = nil }
    }

    func offer(_ device: NiruxCloud.Device, now: Date) -> LiveScreenGrant? {
        guard let server, let installation else { return nil }
        return LiveScreenGrant(server: server, device: device, installation: installation, now: now)
    }

    func confirm(_ grant: LiveScreenGrant, for device: NiruxCloud.Device) throws {
        guard grant.server == server, grant.installation == installation, grant.matches(device),
              var next = saved, let server else { throw CancellationError() }
        next.grants[device.id] = grant
        guard next.grants.count <= 16 else { throw CocoaError(.fileWriteOutOfSpace) }
        try store.write(server, JSONEncoder().encode(next))
        saved = next
        changed()
    }

    func remove(_ device: String, on server: URL) throws {
        guard self.server == server, saved?.grants.removeValue(forKey: device) != nil else { return }
        changed()
        try store.write(server, JSONEncoder().encode(saved))
    }
}
