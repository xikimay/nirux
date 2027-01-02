import Foundation
import os

/// Reads and writes a space's `defaults.json` (see SpaceDefaults), next to
/// its brief and board.json in `<state dir>/projects/<space id>/`. Its own
/// file rather than a key of projects.json: environment values may be
/// secrets, which must stay out of state.json's mirror and of what older
/// builds rewrite, and an older Nirux never reads or rewrites this file.
///
/// It follows BoardConfigStore's rules:
/// - decoding is lenient: a launch uses whatever decodes, whatever else the
///   file holds;
/// - a file this build can't write back as it found it (a newer
///   `schemaVersion`, keys or values it doesn't know) is read but never
///   written;
/// - an unreadable file is copied aside before a save replaces it;
/// - anything but a regular file, or a file over 1 MB, is neither read nor
///   replaced;
/// - it is created 0600 and replaced atomically, so a secret is never
///   readable by others, even for a moment.
struct SpaceDefaultsStore: Sendable {
    static let fileName = "defaults.json"
    static let schemaVersion = 1
    static let maxFileBytes = SpaceBrief.maxFileBytes

    let spaceID: String
    let fileURL: URL

    /// Nil for a space id that isn't a plain name (see `SpaceBrief.directory`).
    init?(spaceID: String, stateDirectory: URL = Persistence.stateDirectory) {
        guard let folder = SpaceBrief.directory(spaceID: spaceID, stateDirectory: stateDirectory) else { return nil }
        self.spaceID = spaceID
        fileURL = folder.appendingPathComponent(Self.fileName)
    }

    /// What a launch uses for the space: what the file holds, or nothing.
    static func defaults(forSpace spaceID: String, stateDirectory: URL = Persistence.stateDirectory) -> SpaceDefaults {
        SpaceDefaultsStore(spaceID: spaceID, stateDirectory: stateDirectory)?.load().defaults ?? SpaceDefaults()
    }

    /// Every space's, by id: nil when its file isn't read whole.
    static func all(stateDirectory: URL = Persistence.stateDirectory) throws -> [String: SpaceDefaults?] {
        let folder = stateDirectory.appendingPathComponent("projects", isDirectory: true)
        guard FileManager.default.fileExists(atPath: folder.path) else { return [:] }
        return try FileManager.default.contentsOfDirectory(atPath: folder.path).reduce(into: [:]) { all, id in
            guard let loaded = SpaceDefaultsStore(spaceID: id, stateDirectory: stateDirectory)?.load() else { return }
            all[id] = .some([.loaded, .missing].contains(loaded.status) ? loaded.defaults : nil)
        }
    }

    /// A deleted space's defaults (copies set aside included) and setup
    /// scripts, which may hold secrets, go with it, and the rules its Lead
    /// proposed, its prompts' log, its review findings and checklist log, its daily pass, its plan and its agreements;
    /// its brief stays. Its Claude settings
    /// are emptied, not removed: its workspaces go on in General, and their
    /// columns' launch lines name the file.
    static func removeFiles(ofSpace spaceID: String, stateDirectory: URL = Persistence.stateDirectory) {
        do {
            try ClaudeSpaceSettings.empty(spaceID: spaceID, stateDirectory: stateDirectory)
        } catch {
            NiruxDebugLog.log("SpaceDefaultsStore: could not empty the Claude settings of a deleted space: \(error)")
        }
        guard let folder = SpaceBrief.directory(spaceID: spaceID, stateDirectory: stateDirectory),
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path)
        else { return }
        for name in names where name == fileName || name.hasPrefix("defaults.corrupt.") || name == SpaceSetupScript.folderName
            || [RuleProposalStore.fileName, AskStore.fileName, LoopLog.lines.fileName, ReviewFindings.lines.fileName, ReviewChecklist.reaches.fileName,
                DailyPassState.fileName, Plan.Store.fileName, Plan.Store.historyFileName, AgreementLog.shared.lines.fileName].contains(name) {
            do {
                try FileManager.default.removeItem(at: folder.appendingPathComponent(name))
            } catch {
                NiruxDebugLog.log("SpaceDefaultsStore: could not remove \(name) of a deleted space: \(error)")
            }
        }
    }

    // MARK: - Loading

    struct Loaded: Equatable, Sendable {
        typealias Status = SpaceFileStatus<ReadOnlyReason>

        var defaults: SpaceDefaults
        var status: Status
        /// The bytes read, so a save can tell whether the file changed since.
        var contents: Data?

        var isWritable: Bool {
            if case .readOnly = status { return false }
            return true
        }

        /// Whether `defaults` says what the file does, or its absence: not
        /// the values that stand in for a file that can't be read.
        var isRead: Bool {
            switch status {
            case .missing, .loaded, .readOnly(.newerSchema), .readOnly(.unknownSettings): true
            case .unreadable, .readOnly(.notARegularFile), .readOnly(.tooLarge): false
            }
        }

        /// Why the file is used only in part, or not at all.
        var problem: String? {
            switch status {
            case .readOnly(let reason): return reason.message
            case .unreadable: return "defaults.json can’t be read: the next change keeps a copy of it (defaults.corrupt.….json) and replaces it."
            case .missing, .loaded: return nil
            }
        }
    }

    enum ReadOnlyReason: SpaceFileReadOnlyReason {
        case newerSchema(Int)
        /// Keys, or values of known keys, this build doesn't know.
        case unknownSettings([String])
        case notARegularFile
        case tooLarge

        var message: String {
            switch self {
            case .newerSchema(let version):
                return "A newer Nirux saved these defaults (schema \(version)): this version uses what it can read "
                    + "and won’t change them."
            case .unknownSettings(let names):
                return "These defaults hold settings this version of Nirux doesn’t know (\(names.joined(separator: ", "))): "
                    + "it uses what it can read and won’t change them."
            case .notARegularFile:
                return "defaults.json isn’t a regular file (a folder or a link, say): Nirux won’t read or replace it."
            case .tooLarge:
                return "defaults.json is larger than 1 MB: Nirux won’t read or replace it."
            }
        }
    }

    /// What a file, or a switch, Nirux can't read holds is unknown: each
    /// switch takes its safe side (`SpaceDefaults.switches`), and a save
    /// replacing the file keeps it.
    static var unreadDefaults: SpaceDefaults {
        var defaults = SpaceDefaults()
        for item in SpaceDefaults.switches { defaults[keyPath: item.key] = item.safe }
        defaults.quotaContinuityMode = .off
        defaults.quotaContinuityDestinations = nil
        return defaults
    }

    /// Each readable file's last reading, by its stamp taken before the read.
    private static let loadCache = OSAllocatedUnfairLock(initialState: [String: (stamp: FileStamp, loaded: Loaded)]())

    func load() -> Loaded {
        let path = fileURL.path
        let stamp = FileStamp(readableFile: path)
        if let stamp, let cached = Self.loadCache.withLock({ $0[path] }), cached.stamp == stamp {
            return cached.loaded
        }
        let loaded: Loaded
        switch RegularFileRead.read(fileURL, maxBytes: Self.maxFileBytes) {
        case .missing: loaded = Loaded(defaults: SpaceDefaults(), status: .missing)
        case .notARegularFile: loaded = Loaded(defaults: Self.unreadDefaults, status: .readOnly(.notARegularFile))
        case .tooLarge: loaded = Loaded(defaults: Self.unreadDefaults, status: .readOnly(.tooLarge))
        case .unreadableBytes: loaded = Loaded(defaults: Self.unreadDefaults, status: .unreadable)
        case .data(let data): loaded = Self.decode(data)
        }
        if let stamp {
            Self.loadCache.withLock { cache in
                if cache.count >= 128 { cache.removeAll(keepingCapacity: true) }
                cache[path] = (stamp, loaded)
            }
        }
        return loaded
    }

    static func decode(_ data: Data) -> Loaded {
        guard let top = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              var defaults = try? JSONDecoder().decode(SpaceDefaults.self, from: data)
        else { return Loaded(defaults: unreadDefaults, status: .unreadable, contents: data) }
        // A null sets nothing, as a missing key.
        let set = top.filter { !($0.value is NSNull) }
        let unknown = unknownSettings(in: top, set: set, decoded: defaults)
        for item in SpaceDefaults.switches where defaults[keyPath: item.key] == nil && set[item.name.rawValue] != nil {
            defaults[keyPath: item.key] = item.safe
        }
        // An hour it can't read: off, as a switch it can't read.
        if set["leadDailyPassHour"] != nil, defaults.leadDailyPassHour == nil { defaults.leadDailyPass = false }
        if unknown.contains("quotaContinuityMode") || unknown.contains("quotaContinuityDestinations") {
            defaults.quotaContinuityMode = .off
            defaults.continueAtPlanLimit = false
            defaults.quotaContinuityDestinations = nil
            defaults.quotaContinuityLead = false
            defaults.quotaContinuityKept = false
            defaults.quotaContinuitySquads = false
        }
        let readOnly: ReadOnlyReason
        if let version = top["schemaVersion"] as? NSNumber, CFGetTypeID(version) != CFBooleanGetTypeID(),
           version.doubleValue > Double(schemaVersion) {
            let newer = Int(exactly: version.doubleValue.rounded(.down)) ?? Int.max
            readOnly = .newerSchema(newer)
        } else if !unknown.isEmpty {
            readOnly = .unknownSettings(unknown)
        } else {
            return Loaded(defaults: defaults, status: .loaded, contents: data)
        }
        for right in MergeRight.allCases { defaults[keyPath: right.key] = nil }
        return Loaded(defaults: defaults, status: .readOnly(readOnly), contents: data)
    }

    /// What a rewrite would drop: unknown keys, a mode or agent this build
    /// doesn't have, variables it can't read back as name and value.
    private static func unknownSettings(in top: [String: Any], set: [String: Any], decoded: SpaceDefaults) -> [String] {
        let known = Set(SpaceDefaults.CodingKeys.allCases.map(\.rawValue))
        var unknown = Set(top.keys).subtracting(known)
        if let value = set["schemaVersion"] {
            let number = value as? NSNumber
            if number == nil || CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID() || number?.doubleValue != Double(schemaVersion) {
                unknown.insert("schemaVersion")
            }
        }
        let unread: [(key: SpaceDefaults.CodingKeys, isUnread: Bool)] = [
            (.agent, decoded.agent == nil), (.leadAgent, decoded.leadAgent == nil),
            (.claudeLaunchMode, decoded.claudeLaunchMode == nil), (.codexLaunchMode, decoded.codexLaunchMode == nil),
            (.agyLaunchMode, decoded.agyLaunchMode == nil), (.leadDailyPassHour, decoded.leadDailyPassHour == nil),
            (.taskBudget, decoded.taskBudget == nil), (.cloudLeadProfileID, decoded.cloudLeadProfileID == nil),
            (.quotaContinuityMode, decoded.quotaContinuityMode == nil)
        ] + SpaceDefaults.switches.map { ($0.name, decoded[keyPath: $0.key] == nil) }
        for (key, isUnread) in unread where isUnread && set[key.rawValue] != nil { unknown.insert(key.rawValue) }
        if let rawDestinations = set["quotaContinuityDestinations"] {
            let entries = rawDestinations as? [Any] ?? []
            let validKeys: Set<String> = ["provider", "model", "modelGroup"]
            let readable = (rawDestinations is [Any]) && entries.allSatisfy { entry in
                guard let object = entry as? [String: Any],
                      let provider = object["provider"] as? String, QuotaProvider(rawValue: provider) != nil,
                      Set(object.keys).isSubset(of: validKeys) else { return false }
                let modelOK = object["model"] == nil || object["model"] is NSNull || object["model"] is String
                let groupOK = object["modelGroup"] == nil || object["modelGroup"] is NSNull || object["modelGroup"] is String
                return modelOK && groupOK
            }
            if !readable || entries.count != decoded.quotaContinuityDestinations?.count {
                unknown.insert("quotaContinuityDestinations")
            }
        }
        for key in [SpaceDefaults.CodingKeys.claudeAllow, .claudeEnvironment] {
            if let value = set[key.rawValue], !(value is [String]) { unknown.insert(key.rawValue) }
        }
        if let variables = set["environment"] {
            let entries = variables as? [Any] ?? []
            let readable = entries.allSatisfy { entry in
                guard let object = entry as? [String: Any] else { return false }
                return object["name"] is String && object["value"] is String && Set(object.keys) == ["name", "value"]
            }
            if !(variables is [Any]) || !readable || entries.count != decoded.environment.count {
                unknown.insert("environment")
            }
        }
        return unknown.sorted()
    }

    // MARK: - Saving

    enum SaveError: SpaceFileSaveError, Equatable {
        /// The file isn't what was loaded: another Nirux saved it since.
        case changedSinceLoaded
        case readOnly(ReadOnlyReason)
        case couldNotSetAside(String)
        case couldNotWrite(String)

        var message: String {
            switch self {
            case .changedSinceLoaded:
                return "The space’s defaults changed since this window read them, perhaps in another Nirux. "
                    + "They now show what the file holds: make the change again."
            case .readOnly(let reason):
                return reason.message
            case .couldNotSetAside(let error):
                return "defaults.json can’t be read, and Nirux couldn’t keep a copy of it before replacing it: \(error)"
            case .couldNotWrite(let error):
                return "Nirux couldn’t save the space’s defaults: \(error)"
            }
        }
    }

    /// Writes `defaults`, after reading the file again: with `expected`,
    /// a file changed since is left alone; a read-only one always is; an
    /// unreadable one is copied aside first.
    func save(_ defaults: SpaceDefaults, replacing expected: Loaded? = nil) -> Result<Loaded, SaveError> {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return SpaceFile(url: fileURL, maxBytes: Self.maxFileBytes).replace(
            when: { expected == nil || $0 == expected?.contents },
            status: { Self.decode($0).status },
            encode: { try encoder.encode(defaults) }
        ).map { Loaded(defaults: defaults, status: .loaded, contents: $0.data) }
    }
}
