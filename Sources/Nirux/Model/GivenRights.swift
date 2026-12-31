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

/// The rights the user gave with a click in Nirux, by space (docs/design/agreements.md, "The mark on a right").
struct GivenRights: Codable, Equatable, Sendable {
    /// By raw value: a newer build's stay.
    private var spaces: [String: Set<String>] = [:]
    /// Their files couldn't be read when the others were trusted: each is, the first time it can.
    private(set) var unread: Set<String> = []

    init() {}

    /// What each space's file says when there is no record yet: trusted that once.
    init(trusting files: [String: SpaceDefaults?]) {
        unread = Set(files.keys)
        self = keeping(files)
    }

    func has(_ right: MergeRight, inSpace id: String) -> Bool { spaces[id]?.contains(right.rawValue) == true }

    func given(inSpace id: String) -> Set<MergeRight> { Set(MergeRight.allCases.filter { has($0, inSpace: id) }) }

    /// One that doesn't count reads false: off, and still in the file. Nil is off everywhere.
    func counted(_ defaults: SpaceDefaults, inSpace id: String) -> SpaceDefaults {
        defaults.mergeRights.filter { !has($0, inSpace: id) }.reduce(into: defaults) { $0[keyPath: $1.key] = false }
    }

    /// The space's are `given`, and no other this build knows.
    func setting(_ given: Set<MergeRight>, inSpace id: String) -> GivenRights {
        let left = (spaces[id] ?? []).subtracting(MergeRight.allCases.map(\.rawValue)).union(given.map(\.rawValue))
        var next = self
        next.spaces[id] = left.isEmpty ? nil : left
        next.unread.remove(id)
        return next
    }

    /// Without `taken` of the space's.
    func removing(_ taken: Set<MergeRight>, fromSpace id: String) -> GivenRights {
        taken.isEmpty ? self : setting(given(inSpace: id).subtracting(taken), inSpace: id)
    }

    func isWithin(_ other: GivenRights) -> Bool {
        spaces.allSatisfy { other.spaces[$0.key, default: []].isSuperset(of: $0.value) }
    }

    func forgetting(space id: String) -> GivenRights {
        var next = self
        next.spaces[id] = nil
        next.unread.remove(id)
        return next
    }

    /// Without those a space's file no longer has, or a space no longer there: back in it, they would be the file's word again.
    func keeping(_ files: [String: SpaceDefaults?]) -> GivenRights {
        let left = unread.union(spaces.keys).subtracting(files.keys).reduce(self) { $0.forgetting(space: $1) }
        return files.reduce(left) { rights, file in
            guard let held = file.value?.mergeRights else { return rights }
            return rights.setting(unread.contains(file.key) ? held : held.intersection(given(inSpace: file.key)), inSpace: file.key)
        }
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
        func take(_ record: GivenRights?, given files: [String: SpaceDefaults?]) throws -> GivenRights {
            guard let record else {
                let rights = GivenRights(trusting: files)
                try save(rights)
                return rights
            }
            let rights = record.keeping(files)
            // Not written, it is dropped again at the next launch.
            if rights != record, (try? save(rights)) == nil { NiruxDebugLog.log("GivenRights: could not write what the files lost") }
            return rights
        }

        func take() throws -> GivenRights { try take(Result { try load() }) }

        /// Given what every space's file holds now.
        func take(_ read: Result<GivenRights?, any Error>) throws -> GivenRights {
            do { return try take(read.get(), given: SpaceDefaultsStore.all()) } catch {
                NiruxDebugLog.log("GivenRights: no record: \(error)")
                throw error
            }
        }
    }
}
