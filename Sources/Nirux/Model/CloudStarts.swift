import Foundation
import NiruxCore

/// The sessions paired iPhones start on this Mac through one server. Each
/// one is on disk before the server gives it to this Mac, and again before
/// it begins: whatever stops Nirux, none begins twice.
@MainActor
final class CloudStarts {
    private struct Entry: Codable, Sendable {
        enum Step: Codable, Equatable, Sendable {
            case taking, starting
            case ended(NiruxCloud.StartEnd)
        }
        let id: UUID
        var step: Step
    }

    private struct Ledger: Codable, Sendable {
        var revision = 0
        var acknowledged = 0
        var offer: NiruxCloud.StartOffer?
        var entries: [Entry] = []
    }

    /// What the shell gives a sync.
    struct Shell {
        let offer: @MainActor () -> NiruxCloud.StartOffer
        /// Whether a start that had begun before Nirux quit left its session.
        let opened: @MainActor (UUID) -> Bool
        let start: @MainActor (NiruxCloud.StartRequest) async -> NiruxCloud.StartEnd
        /// After each exchange: what went wrong, if anything.
        let synced: @MainActor (Error?) -> Void
    }

    static let pollInterval: TimeInterval = 10
    /// The switch off: the server forgets an offer in 30 days.
    static let offInterval: TimeInterval = 3600

    private let file: URL
    private var ledger: Ledger
    private var beginning: UUID?
    private var syncing = false
    private(set) var next = Date.distantPast
    /// The last one used: a server no longer set hears the rest with it, its token gone from the Keychain.
    var client: NiruxCloudClient?
    var supported = false
    /// Whether the server takes where to clone each place (`machinesV1`).
    var takesRepositories = false

    /// The server may still offer sessions here, or wait for how one ended.
    var pending: Bool { ledger.offer?.on == true || ledger.acknowledged != ledger.revision || !ledger.entries.isEmpty }

    init(server: URL) throws {
        file = Persistence.stateDirectory.appendingPathComponent("CloudStarts/" + CloudTask.digest(server.absoluteString))
        do {
            ledger = try JSONDecoder().decode(Ledger.self, from: Data(contentsOf: file))
        } catch CocoaError.fileReadNoSuchFile {
            ledger = Ledger()
        } catch is DecodingError {
            // Safe to lose: the server gives each request once, and revisions follow the clock.
            ledger = Ledger()
        }
    }

    func syncSoon() { next = .distantPast }

    /// Where a machine clones `place`, as last offered.
    func repository(of place: String, in space: String) -> NiruxCloud.StartOffer.Repository? {
        ledger.offer?.spaces?.first { $0.id == space }?.places.first { $0.id == place }?.repository
    }

    func sync(_ client: NiruxCloudClient, secret: String, now: Date, retry: TimeInterval, shell: Shell) {
        guard !syncing, now >= next else { return }
        syncing = true
        self.client = client
        next = now.addingTimeInterval(retry)
        Task {
            defer { syncing = false }
            do {
                try await report(to: client, secret: secret, opened: shell.opened)
                let offer = shell.offer()
                let head = try await publish(offer, to: client, secret: secret, now: now)
                let changed = shell.offer() != offer || ledger.entries.contains { $0.id != beginning }
                next = changed ? .distantPast : now.addingTimeInterval(offer.on ? Self.pollInterval : Self.offInterval)
                if let head, beginning == nil, offer.takes(head) { begin(head, client: client, secret: secret, shell: shell) }
                shell.synced(nil)
            } catch {
                shell.synced(error)
            }
        }
    }

    private func publish(
        _ offer: NiruxCloud.StartOffer, to client: NiruxCloudClient, secret: String, now: Date
    ) async throws -> NiruxCloud.StartRequest? {
        if offer != ledger.offer {
            // Ahead of the last one even when the ledger was lost.
            try change { $0.revision = max($0.revision + 1, Int(now.timeIntervalSince1970 * 1000)); $0.offer = offer }
        }
        let revision = ledger.revision
        do {
            let head = try await client.pollStarts(offer, revision: revision, secret: secret)
            if ledger.acknowledged != revision { try change { $0.acknowledged = revision } }
            return head
        } catch let error as NiruxCloudClient.Failure {
            // The server holds a later revision than a ledger read back from a backup.
            if case .answered(status: 409, _) = error { try change { $0.offer = nil; $0.acknowledged = 0 } }
            // One from before machines, or stricter than this Mac: starts here go on without them.
            if case .answered(status: 400, _) = error { takesRepositories = false }
            throw error
        }
    }

    private func report(to client: NiruxCloudClient, secret: String, opened: (UUID) -> Bool) async throws {
        // Read again after each answer: one can end meanwhile.
        while let entry = ledger.entries.first(where: { $0.id != beginning }) {
            let end: NiruxCloud.StartEnd = switch entry.step {
            case .taking: .refused("The connection to the Mac was lost before the session started.")
            case .starting: opened(entry.id) ? .started : .uncertain
            case .ended(let end): end
            }
            try await client.finishStart(entry.id, end, secret: secret)
            try change { $0.entries.removeAll { $0.id == entry.id } }
        }
    }

    private func begin(_ request: NiruxCloud.StartRequest, client: NiruxCloudClient, secret: String, shell: Shell) {
        beginning = request.id
        Task {
            do {
                try change { $0.entries.append(Entry(id: request.id, step: .taking)) }
                if try await client.takeStart(request.id, secret: secret) {
                    try move(request.id, to: .starting)
                    let end = await shell.start(request)
                    try move(request.id, to: .ended(end))
                }
                beginning = nil
                syncSoon()
                shell.synced(nil)
            } catch {
                beginning = nil
                shell.synced(error)
            }
        }
    }

    private func move(_ id: UUID, to step: Entry.Step) throws {
        try change { ledger in
            for index in ledger.entries.indices where ledger.entries[index].id == id { ledger.entries[index].step = step }
        }
    }

    /// On disk first: what Nirux remembers is never ahead of it.
    private func change(_ edit: (inout Ledger) -> Void) throws {
        var changed = ledger
        edit(&changed)
        try PrivateFileWrite.write(JSONEncoder().encode(changed), to: file)
        ledger = changed
    }
}
