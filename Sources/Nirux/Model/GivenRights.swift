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

    init() {}

    /// What each space's file says when there is no record yet: trusted that once.
    init(trusting files: [String: SpaceDefaults]) {
        spaces = files.mapValues { Set($0.mergeRights.map(\.rawValue)) }.filter { !$0.value.isEmpty }
    }

    func has(_ right: MergeRight, inSpace id: String) -> Bool { spaces[id]?.contains(right.rawValue) == true }

    /// One that doesn't count reads false: off, and still in the file. Nil is off everywhere.
    func counted(_ defaults: SpaceDefaults, inSpace id: String) -> SpaceDefaults {
        defaults.mergeRights.filter { !has($0, inSpace: id) }.reduce(into: defaults) { $0[keyPath: $1.key] = false }
    }

    func setting(_ right: MergeRight, to given: Bool, inSpace id: String) -> GivenRights {
        var next = self
        if given { next.spaces[id, default: []].insert(right.rawValue) } else { next.spaces[id]?.remove(right.rawValue) }
        return next
    }

    func forgetting(space id: String) -> GivenRights {
        var next = self
        next.spaces[id] = nil
        return next
    }

    /// Where the record is kept.
    struct Store {
        let read: () throws -> Data?
        let write: (Data) throws -> Void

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

        /// As Nirux starts, before an agent runs. Nil: the record can't be read, or the first one written, so no right
        /// counts.
        func take(trusting files: () -> [String: SpaceDefaults]) -> GivenRights? {
            do {
                if let rights = try load() { return rights }
                let trusted = GivenRights(trusting: files())
                try save(trusted)
                return trusted
            } catch {
                NiruxDebugLog.log("GivenRights: no record: \(error)")
                return nil
            }
        }
    }
}
