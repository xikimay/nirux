import Foundation
import NiruxCore

/// Stored separately from cloud tokens and ordinary phone pairings.
@MainActor
final class LiveScreenAccess {
    struct Store {
        let read: (URL) throws -> Data?
        let write: (URL, Data) throws -> Void
        let removalDirectory: URL

        static func keychain() -> Self {
            let secrets = KeychainSecrets(service: CloudTokenKeychain.service() + ".screen", label: "Nirux live text")
            return Self(read: { try secrets.read($0.absoluteString) }, write: { server, data in
                try secrets.save(data, for: server.absoluteString, named: NiruxCloud.name(server), thisDeviceOnly: true)
            }, removalDirectory: Persistence.stateDirectory)
        }
    }

    private struct Saved: Codable {
        let installation: UUID
        var grants: [String: LiveScreenGrant]
    }

    private let store: Store
    private var saved: Saved?
    private var pending: [UUID: Set<UUID>] = [:]
    var removalPending: Bool { installation.map { pending[$0] != nil } ?? false }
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
                let revoked = try removals(for: found.installation)
                saved = found
                if !revoked.isEmpty {
                    pending[found.installation] = revoked
                    saved?.grants = found.grants.filter { !revoked.contains($0.value.channel) }
                    try? retryRemoval()
                }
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
        try persist(next, on: server)
        changed()
    }

    func remove(_ device: String, on server: URL) throws {
        guard self.server == server, let installation else { return }
        if let grant = saved?.grants.removeValue(forKey: device) {
            pending[installation, default: []].insert(grant.channel)
            changed()
        }
        try retryRemoval()
    }

    /// Keep only revoked channel IDs outside the Keychain, so a failed deletion cannot restore access on restart.
    private func marker(_ installation: UUID) -> URL {
        store.removalDirectory.appending(path: "screen-removal-\(installation).json")
    }

    private func removals(for installation: UUID) throws -> Set<UUID> {
        var channels = pending[installation] ?? []
        do {
            let data = try Data(contentsOf: marker(installation))
            channels.formUnion(try JSONDecoder().decode(Set<UUID>.self, from: data))
        } catch CocoaError.fileReadNoSuchFile {}
        return channels
    }

    func retryRemoval() throws {
        guard let saved, let server, let channels = pending[saved.installation] else { return }
        // Even if the disk is full, attempt the Keychain deletion.
        try? JSONEncoder().encode(channels).write(to: marker(saved.installation), options: .atomic)
        try persist(saved, on: server)
    }

    private func persist(_ next: Saved, on server: URL) throws {
        try store.write(server, JSONEncoder().encode(next))
        saved = next
        if pending.removeValue(forKey: next.installation) != nil {
            try? FileManager.default.removeItem(at: marker(next.installation))
        }
    }
}
