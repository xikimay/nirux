import Foundation

/// A right to merge without the user's click. `defaults.json` holds it, which any program on this Mac can write: it
/// counts only when `GivenRights` has it too.
enum MergeRight: String, CaseIterable, Sendable {
    case leadStartsQueue = "leadStartsMergeQueue"
    case leadSkipsLocalReview = "leadStartsMergeQueueWithoutLocalReview"
    case tasksQueue = "tasksQueuePullRequests"

    var key: WritableKeyPath<SpaceDefaults, Bool?> {
        switch self {
        case .leadStartsQueue: \.leadStartsMergeQueue
        case .leadSkipsLocalReview: \.leadStartsMergeQueueWithoutLocalReview
        case .tasksQueue: \.tasksQueuePullRequests
        }
    }
}

extension SpaceDefaults {
    /// Of defaults read from a file: what it says, whoever wrote it. `NiruxShellView.spaceDefaults(_:)` keeps what counts.
    var mergeRights: Set<MergeRight> { Set(MergeRight.allCases.filter { self[keyPath: $0.key] == true }) }
}

/// The rights the user gave with a click in Nirux, by space (docs/design/agreements.md, "The mark on a right"), each for
/// good or until a moment (Specs/Agreements/Rule.tla).
struct GivenRights: Codable, Equatable, Sendable {
    /// By raw value: a newer build's stay.
    private var spaces: [String: Set<String>] = [:]
    /// Those with an end, never in `spaces`: a Nirux that knows no end gives none of them.
    private var ends: [String: [String: Date]] = [:]
    /// Their files couldn't be read when the others were trusted: each is, the first time it can.
    private(set) var unread: Set<String> = []

    init() {}

    /// A record from before the ends has none.
    init(from decoder: Decoder) throws {
        let record = try decoder.container(keyedBy: CodingKeys.self)
        spaces = try record.decode([String: Set<String>].self, forKey: .spaces)
        ends = try record.decodeIfPresent([String: [String: Date]].self, forKey: .ends) ?? [:]
        unread = try record.decode(Set<String>.self, forKey: .unread)
    }

    /// What each space's file says when there is no record yet: trusted that once.
    init(trusting files: [String: SpaceDefaults?], at now: Date) {
        unread = Set(files.keys)
        self = keeping(files, at: now)
    }

    /// Until when each was given, one that ended since too; for good, `.distantFuture`.
    func given(inSpace id: String) -> [MergeRight: Date] {
        let known = MergeRight.allCases.compactMap { right in end(of: right.rawValue, inSpace: id).map { (right, $0) } }
        return Dictionary(uniqueKeysWithValues: known)
    }

    private func end(of right: String, inSpace id: String) -> Date? {
        ends[id]?[right] ?? (spaces[id]?.contains(right) == true ? .distantFuture : nil)
    }

    /// One that doesn't count reads false: off, and still in the file. Nil is off everywhere.
    func counted(_ defaults: SpaceDefaults, inSpace id: String, at now: Date) -> SpaceDefaults {
        let given = given(inSpace: id)
        return defaults.mergeRights.filter { given[$0, default: .distantPast] <= now }.reduce(into: defaults) { $0[keyPath: $1.key] = false }
    }

    /// When the first of those that count stops to.
    func firstEnd(after now: Date) -> Date? { ends.values.flatMap(\.values).filter { $0 > now }.min() }

    /// The space's are `given`, each until then, and no other this build knows.
    func setting(_ given: [MergeRight: Date], inSpace id: String) -> GivenRights {
        let known = Set(MergeRight.allCases.map(\.rawValue))
        let always = (spaces[id] ?? []).subtracting(known).union(given.filter { $0.value == .distantFuture }.map(\.key.rawValue))
        let ending = (ends[id] ?? [:]).filter { !known.contains($0.key) }
            .merging(given.filter { $0.value != .distantFuture }.map { ($0.key.rawValue, $0.value) }) { $1 }
        var next = self
        next.spaces[id] = always.isEmpty ? nil : always
        next.ends[id] = ending.isEmpty ? nil : ending
        next.unread.remove(id)
        return next
    }

    /// It gives nothing `other` doesn't, nor for longer.
    func isWithin(_ other: GivenRights) -> Bool {
        spaces.allSatisfy { id, rights in rights.allSatisfy { other.end(of: $0, inSpace: id) == .distantFuture } }
            && ends.allSatisfy { id, ends in ends.allSatisfy { $0.value <= other.end(of: $0.key, inSpace: id) ?? .distantPast } }
    }

    func forgetting(space id: String) -> GivenRights {
        var next = self
        next.spaces[id] = nil
        next.ends[id] = nil
        next.unread.remove(id)
        return next
    }

    /// Without those a space's file no longer has, or a space no longer there: back in it, they would be the file's word again.
    func keeping(_ files: [String: SpaceDefaults?], at now: Date) -> GivenRights {
        let left = unread.union(spaces.keys).union(ends.keys).subtracting(files.keys).reduce(self) { $0.forgetting(space: $1) }
        return files.reduce(left) { rights, file in file.value.map { rights.following($0, ofSpace: file.key, at: now) } ?? rights }
    }

    /// As the space's file has them now. One that ended stays, to say so, whatever the file has.
    func following(_ defaults: SpaceDefaults, ofSpace id: String, at now: Date) -> GivenRights {
        let held = defaults.mergeRights
        guard !unread.contains(id) else { return setting(.init(uniqueKeysWithValues: held.map { ($0, .distantFuture) }), inSpace: id) }
        return setting(given(inSpace: id).filter { held.contains($0.key) || $0.value <= now }, inSpace: id)
    }

    struct NoAnswerYet: LocalizedError {
        var errorDescription: String? { "it hasn’t answered yet. If macOS asks about “Nirux rights”, answer, then try again." }
    }

    /// Where the record is kept.
    struct Store: Sendable {
        let read: @Sendable () throws -> Data?
        let write: @Sendable (Data) throws -> Void

        /// The installed app's is in the Keychain. Another copy (a debug build, a state folder of its own) uses a file
        /// beside its state, which protects nothing: the Keychain asks before it lets an unsigned build read.
        static func forThisCopy() -> Store {
            let name = "com.xikimay.nirux.rights"
            guard KeychainSecrets.service(name) == name else { return .file(in: Persistence.stateDirectory) }
            let secrets = KeychainSecrets(service: name, label: "Nirux rights")
            return Store(
                read: { try secrets.read("merge") },
                write: { try secrets.save($0, for: "merge", named: "merging without asking", thisDeviceOnly: true) }
            )
        }

        static func file(in folder: URL) -> Store {
            let url = folder.appendingPathComponent("given-rights.json")
            return Store(
                read: { FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil },
                write: { data in
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try data.write(to: url, options: .atomic)
                }
            )
        }

        /// Nil without a record. One that isn't Nirux's gives nothing.
        func load() throws -> GivenRights? {
            try read().map { (try? JSONDecoder().decode(GivenRights.self, from: $0)) ?? GivenRights() }
        }

        func save(_ rights: GivenRights) throws { try write(JSONEncoder().encode(rights)) }

        /// The record, given what the spaces' files hold: the first one trusts them.
        func take(_ record: GivenRights?, given files: [String: SpaceDefaults?], at now: Date) throws -> GivenRights {
            guard let record else {
                let rights = GivenRights(trusting: files, at: now)
                try save(rights)
                return rights
            }
            let rights = record.keeping(files, at: now)
            // Not written, it is dropped again at the next launch.
            if rights != record, (try? save(rights)) == nil { NiruxDebugLog.log("GivenRights: could not write what the files lost") }
            return rights
        }

        func take(at now: Date) throws -> GivenRights { try take(Result { try load() }, at: now) }

        /// Given what every space's file holds now.
        func take(_ read: Result<GivenRights?, any Error>, at now: Date) throws -> GivenRights {
            do { return try take(read.get(), given: SpaceDefaultsStore.all(), at: now) } catch {
                NiruxDebugLog.log("GivenRights: no record: \(error)")
                throw error
            }
        }
    }
}
