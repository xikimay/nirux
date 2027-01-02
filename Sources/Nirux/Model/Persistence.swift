import Darwin
import Foundation

/// Saves/restores workspace layout to ~/Library/Application Support/nirux/state.json
///
/// Recovery copies live next to it:
/// - `state.backup.1…5.json`: 1 mirrors the last state written, 2…5 are the
///   distinct states before it (including any another build wrote).
/// - `state.daily.YYYY-MM-DD.json`: the first save of each day, kept for a
///   week, because an active session cycles through the backups in a minute.
/// - `state.corrupt.<timestamp>.json`: a state.json this build could not
///   read or decode (hand edit, disk damage, a newer build's format), copied
///   (or hard-linked, if unreadable) before a save replaces it. Never read
///   back; kept for manual recovery.
enum Persistence {
    private static let maxBackups = 5
    private static let loadCache = PersistenceLoadCache()
    /// Prefix of the uniquely named files a save stages before renaming them
    /// into place; crash leftovers are swept once a day.
    static let stagingPrefix = "state.tmp-"

    private static func ensureDirectoryExists(_ dir: URL, logErrors: Bool) {
        var info = stat()
        if stat(dir.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR {
            return
        }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch where logErrors {
            NSLog("[Nirux Persistence] Failed to create state dir: %@", error.localizedDescription)
        } catch {}
    }

    private static let defaultStateDir: URL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        .appendingPathComponent("nirux")

    private static var stateURL: URL {
        // Development builds need NIRUX_STATE_DIR: on the real state they
        // would restore AND re-save the installed app's file, duplicating
        // live agent sessions, so RealStateGuard stops them without it.
        // (HOME is not respected by Application Support resolution — this is.)
        if let override = stateDirectoryOverride() {
            let dir = URL(fileURLWithPath: override, isDirectory: true)
            ensureDirectoryExists(dir, logErrors: false)
            return dir.appendingPathComponent("state.json")
        }
        let dir = defaultStateDir
        ensureDirectoryExists(dir, logErrors: true)
        return dir.appendingPathComponent("state.json")
    }

    /// The folder NIRUX_STATE_DIR moves the state to; nil when the state is
    /// the real one. RealStateGuard asks the same question at launch. Without
    /// `environment`, this process's, read without copying it whole.
    static func stateDirectoryOverride(in environment: [String: String]? = nil) -> String? {
        let override = environment.map { $0["NIRUX_STATE_DIR"] } ?? getenv("NIRUX_STATE_DIR").map { String(cString: $0) }
        guard let override, !override.isEmpty else { return nil }
        return override
    }

    /// Whether state.json or any recovery copy exists, readable or not. Tells
    /// a fresh install from one whose state couldn't be loaded.
    static var hasStoredState: Bool {
        let dir = stateDirectory
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.contains { name in
            name == "state.json"
                || (name.hasPrefix("state.backup.") && name.hasSuffix(".json"))
                || (name.hasPrefix("state.daily.") && name.hasSuffix(".json"))
                || (name.hasPrefix("state.corrupt.") && name.hasSuffix(".json"))
        }
    }

    /// The directory holding state.json — also where the hook-events log
    /// lives. Resolves NIRUX_STATE_DIR the same way stateURL does (the hook
    /// receiver process inherits that env from the terminal that spawned it,
    /// so both ends always agree on the location).
    static var stateDirectory: URL {
        stateURL.deletingLastPathComponent()
    }

    /// The space of the workspace `environment` names, as Nirux last saved
    /// it, else its launch's `NIRUX_PROFILE_ID`: a shell keeps that one
    /// after its workspace moves.
    static func spaceID(environment: [String: String], stateDirectory: URL) -> String? {
        func nonEmpty(_ key: String) -> String? { environment[key].flatMap { $0.isEmpty ? nil : $0 } }
        return nonEmpty("NIRUX_WORKSPACE_ID").flatMap { savedSpaceID(ofWorkspace: $0, stateDirectory: stateDirectory) } ?? nonEmpty("NIRUX_PROFILE_ID")
    }

    /// The space `workspaceID` was in at the last save, read from the
    /// state.json in `stateDirectory` without the rest; nil when it can't
    /// tell. For a process beside the app (the MCP server, the hook
    /// receiver), whose launch environment names the space the workspace
    /// was in then.
    static func savedSpaceID(ofWorkspace workspaceID: String, stateDirectory: URL) -> String? {
        savedWorkspace(workspaceID, stateDirectory: stateDirectory)?.spaceID
    }

    /// What the last save says of `workspaceID`, read without the rest.
    struct SavedWorkspace: Equatable {
        let spaceID: String
        let isResident: Bool
        /// Another agent's question to it is open, allowed (`WorkspaceState.asking`).
        var isAsked = false
        /// What each agent of its squad is told of itself, by column (`SquadTools.instructions`).
        var squadRoles: [String: String] = [:]
    }

    static func savedWorkspace(_ workspaceID: String, stateDirectory: URL, conversation: Squad.Conversation? = nil) -> SavedWorkspace? {
        struct Saved: Decodable {
            struct Workspace: Decodable {
                struct Asking: Decodable {
                    let to: String?
                    let waitsForUser: Bool?
                }
                struct Squad: Decodable {
                    struct Member: Decodable {
                        let name, role, agentUUID: String
                        let kept: NiruxCore.Squad.Kept?
                        let seatConversation: NiruxCore.Squad.Conversation?
                        let hasLeft: Bool?
                    }
                    let shares: String
                    let members: [Member]
                }
                let id: String?
                let profileID: String?
                let isResident: Bool?
                struct Column: Decodable {
                    let agentUUID, claudeSessionID, codexSessionID, agySessionID: String?

                    func matches(_ conversation: NiruxCore.Squad.Conversation) -> Bool {
                        switch conversation.cli {
                        case .claude: conversation.matches(claudeSessionID)
                        case .codex: conversation.matches(codexSessionID)
                        case .agy: conversation.matches(agySessionID)
                        }
                    }
                }
                let columns: [Column]?
                let isInactive, isLead, startedOutsideNirux: Bool?
                let asking: Asking?
                let squad: Squad?
            }
            let workspaces: [Workspace]
        }
        guard let data = try? Data(contentsOf: stateDirectory.appendingPathComponent("state.json")),
              let saved = try? JSONDecoder().decode(Saved.self, from: data),
              let workspace = saved.workspaces.first(where: { $0.id == workspaceID })
        else { return nil }
        let spaceID = workspace.profileID ?? WorkspaceProfile.defaultID
        var roles: [String: String] = [:]
        for owner in saved.workspaces where owner.isInactive != true && (owner.profileID ?? WorkspaceProfile.defaultID) == spaceID {
            guard let squad = owner.squad else { continue }
            for member in squad.members where member.hasLeft != true {
                guard let column = workspace.columns?.first(where: { $0.agentUUID == member.agentUUID }) else { continue }
                if let kept = member.kept {
                    guard let expected = kept.conversation, conversation.map({ $0 == expected }) ?? column.matches(expected),
                          kept.workspaceID == workspaceID, kept.spaceID == spaceID, workspace.isResident == true,
                          workspace.isLead != true, workspace.isInactive != true, workspace.startedOutsideNirux != true,
                          workspace.squad == nil else { continue }
                } else {
                    guard owner.id == workspaceID else { continue }
                    if let expected = member.seatConversation {
                        guard conversation.map({ $0 == expected }) ?? column.matches(expected) else { continue }
                    }
                }
                roles[member.agentUUID] = SquadTools.instructions(name: member.name, role: member.role, shares: squad.shares)
            }
        }
        return SavedWorkspace(
            spaceID: workspace.profileID ?? WorkspaceProfile.defaultID, isResident: workspace.isResident ?? false,
            isAsked: saved.workspaces.contains { $0.asking.map { $0.to == workspaceID && $0.waitsForUser == false } == true },
            squadRoles: roles
        )
    }

    private static func backupURL(_ index: Int, in dir: URL) -> URL {
        dir.appendingPathComponent("state.backup.\(index).json")
    }

    /// Writes state.json only when its bytes change, so the 10 s heartbeat
    /// doesn't cycle identical copies through the backups. `now` picks the
    /// daily snapshot's date.
    @discardableResult
    static func save(_ state: PersistedState, now: Date = Date()) -> Bool {
        let url = stateURL
        let dir = url.deletingLastPathComponent()
        do {
            let encoder = JSONEncoder()
            // Stable key order keeps unchanged state byte-identical.
            encoder.outputFormatting = .sortedKeys
            let data = try encoder.encode(state)
            let existing: Data?
            if let stamp = FileStamp(readableFile: url.path), let cached = loadCache.lookup(path: url.path, stamp: stamp) {
                existing = cached.contents
            } else {
                existing = try? Data(contentsOf: url)
            }
            if existing != data {
                guard keepCurrentState(at: url, contents: existing, now: now) else { return false }
                if existing == nil, FileManager.default.fileExists(atPath: url.path) {
                    try replaceUnreadable(url, with: data, in: dir)
                } else {
                    try data.write(to: url, options: .atomic)
                }
                // Read back: another process may have replaced it already. Decoded at the
                // next load, as the decoder normalizes what `state` may hold.
                if let written = FileStamp.read(url.path), written.contents == data {
                    loadCache.store(.init(path: url.path, stamp: written.stamp, contents: data, resolution: .undecoded))
                } else {
                    loadCache.clear()
                }
                // Only after a successful write, so failing retries (disk
                // full) can't cycle the history out.
                pushBackup(data, in: dir)
            }
            writeDailySnapshotIfNeeded(data, in: dir, now: now)
            return true
        } catch {
            NSLog("[Nirux Persistence] Failed to save state: %@", error.localizedDescription)
            return false
        }
    }

    /// Makes what state.json holds survive the write that replaces it,
    /// without moving it: the atomic write swaps it out, so state.json is
    /// never missing. A decodable file already is backup.1 or gets pushed
    /// (another build or a hand edit wrote it); one this build can't decode
    /// is copied to state.corrupt.*; one it can't even read is hard-linked
    /// there, which needs no read access. False when that failed: then it
    /// must not be replaced.
    private static func keepCurrentState(at url: URL, contents: Data?, now: Date) -> Bool {
        let dir = url.deletingLastPathComponent()
        guard let contents else {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return true }
            guard !isDirectory.boolValue else {
                NSLog("[Nirux Persistence] state.json is a directory — not replacing it")
                return false
            }
            return setAsideUnusable(url, contents: nil, now: now)
        }
        let decodable = loadCache.lookup(path: url.path, contents: contents)?.decodedFromContents
            ?? (decode(contents, name: url.lastPathComponent) != nil)
        guard decodable else { return setAsideUnusable(url, contents: contents, now: now) }
        return contents == (try? Data(contentsOf: backupURL(1, in: dir))) || pushBackup(contents, in: dir)
    }

    /// Swaps new contents in for a state.json that can't be read. rename(2)
    /// replaces it atomically, like the usual write, but unlike Data's
    /// atomic write it doesn't carry the unreadable permissions over.
    private static func replaceUnreadable(_ url: URL, with data: Data, in dir: URL) throws {
        let staged = stagingURL(in: dir)
        do {
            try data.write(to: staged)
        } catch {
            try? FileManager.default.removeItem(at: staged)
            throw error
        }
        guard rename(staged.path, url.path) == 0 else {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            try? FileManager.default.removeItem(at: staged)
            throw POSIXError(code)
        }
    }

    /// Unique per call: other processes may share the state directory.
    private static func stagingURL(in dir: URL) -> URL {
        dir.appendingPathComponent("\(stagingPrefix)\(UUID().uuidString).json")
    }

    /// Shift state.backup.N.json → N+1 and put `data` in 1, so backup.1
    /// mirrors the last write and 2…5 are the distinct states before it.
    /// backup.1 moves out of the way first: when it can't (immutable, a
    /// directory), nothing else has moved, so retries can't drain the chain.
    /// False when `data` didn't land in backup.1.
    @discardableResult
    private static func pushBackup(_ data: Data, in dir: URL) -> Bool {
        let fm = FileManager.default
        let newest = backupURL(1, in: dir)
        let staged = stagingURL(in: dir)
        let displaced = stagingURL(in: dir)
        do {
            try data.write(to: staged)
            if fm.fileExists(atPath: newest.path) { try fm.moveItem(at: newest, to: displaced) }
        } catch {
            try? fm.removeItem(at: staged)
            NSLog("[Nirux Persistence] Failed to update %@: %@", newest.lastPathComponent, error.localizedDescription)
            return false
        }
        // rename(2) replaces its destination atomically; a failed one keeps it.
        for index in stride(from: maxBackups - 1, through: 2, by: -1)
        where fm.fileExists(atPath: backupURL(index, in: dir).path) {
            rename(backupURL(index, in: dir).path, backupURL(index + 1, in: dir).path)
        }
        if fm.fileExists(atPath: displaced.path) { rename(displaced.path, backupURL(2, in: dir).path) }
        guard rename(staged.path, newest.path) == 0 else {
            try? fm.removeItem(at: staged)
            return false
        }
        return true
    }

    /// `now` decides which daily snapshots are dated in the future.
    static func load(now: Date = Date()) -> PersistedState? {
        let url = stateURL
        let dir = url.deletingLastPathComponent()
        let stamp = FileStamp(readableFile: url.path)
        var entry = stamp.flatMap { loadCache.lookup(path: url.path, stamp: $0) }
        if entry == nil {
            let contents: Data
            do {
                contents = try Data(contentsOf: url)
            } catch {
                // Missing file is normal on first run — don't log it.
                guard FileManager.default.fileExists(atPath: url.path) else { return nil }
                NSLog("[Nirux Persistence] Failed to load state.json: %@", error.localizedDescription)
                return recoverFromCopies(in: dir, now: now)
            }
            entry = loadCache.lookup(path: url.path, contents: contents)
                ?? .init(path: url.path, stamp: stamp, contents: contents, resolution: .undecoded)
        }
        guard let entry else { return nil }
        switch entry.resolution {
        case .decoded(let state):
            return state
        case .recovered(let state):
            return state
        case .undecoded:
            let decoded = decode(entry.contents, name: url.lastPathComponent)
            let state = decoded ?? recoverFromCopies(in: dir, now: now)
            loadCache.store(.init(
                path: url.path, stamp: entry.stamp, contents: entry.contents,
                resolution: decoded.map { .decoded($0) } ?? .recovered(state)
            ))
            return state
        }
    }

    /// Corruption recovery: the rotating backups newest-first, then the daily
    /// snapshots newest-first.
    private static func recoverFromCopies(in dir: URL, now: Date) -> PersistedState? {
        let candidates = (1...maxBackups).map { backupURL($0, in: dir) } + dailySnapshotURLs(in: dir, now: now)
        for url in candidates {
            if var recovered = load(from: url) {
                // A later save may have revoked access.
                recovered.settings?.liveScreenConsent = nil
                recovered.settings?.leadShares = nil
                recovered.settings?.copiesLeftOn = nil
                recovered.settings?.copiesAnswers = [:]
                // Read since, maybe: the user says whether they go again.
                for index in recovered.workspaces.indices {
                    guard let words = recovered.workspaces[index].wordsToGive else { continue }
                    let space = recovered.workspaces[index].profileID ?? WorkspaceProfile.defaultID
                    recovered.newTaskDrafts = (recovered.newTaskDrafts ?? [:]).merging([space: words.map(\.text)], uniquingKeysWith: +)
                    recovered.workspaces[index].wordsToGive = nil
                }
                NSLog("[Nirux Persistence] state.json unreadable — recovered from %@", url.lastPathComponent)
                return recovered
            }
        }
        return nil
    }

    private static func load(from url: URL) -> PersistedState? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            return decode(try Data(contentsOf: url), name: url.lastPathComponent)
        } catch {
            NSLog("[Nirux Persistence] Failed to load %@: %@", url.lastPathComponent, error.localizedDescription)
            return nil
        }
    }

    private static func decode(_ data: Data, name: String) -> PersistedState? {
        do {
            return try JSONDecoder().decode(PersistedState.self, from: data)
        } catch {
            NSLog("[Nirux Persistence] Failed to load %@: %@", name, error.localizedDescription)
            return nil
        }
    }

    /// Applies `update` to the saved settings, keeping the saved layout. When
    /// nothing loads (state.json missing, or it and every copy unreadable),
    /// they are saved with `liveLayout`, the layout on screen, rather than
    /// with no workspaces, which a relaunch after a crash, or another build,
    /// would restore until the next heartbeat. The layout is empty only when
    /// that is nil.
    /// `liveLayout` is evaluated only then: it scans processes and settles
    /// restored columns.
    @discardableResult
    static func updateSettings(
        liveLayout: @autoclosure () -> PersistedState?,
        _ update: (inout PersistedSettings) -> Void
    ) -> Bool {
        var state = load() ?? liveLayout() ?? PersistedState(workspaces: [], activeWorkspaceIndex: 0)
        var settings = state.settings ?? .unsaved()
        update(&settings)
        state.settings = settings
        return save(state)
    }
}

struct PersistedState: Codable {
    var workspaces: [PersistedWorkspace]
    var activeWorkspaceIndex: Int
    var settings: PersistedSettings?
    /// Written by the user's Quit (`NiruxShellView.quitsByUser`); missing
    /// after an update's relaunch, a crash or a forced quit, when a launch
    /// resumes the work that was going on (`RelaunchResume`).
    var quitByUser: Bool?
    var workspaceProfiles: [WorkspaceProfile]?
    var activeProfileID: String?
    var activeWorkspaceID: String?
    var projectsFileVersion: Int? // mirror/marker rules: see ProjectStore
    var workspaceCwdsAreTaskFolders: Bool?
    var pendingCloudCleanups: [CloudBranchCleanup]?
    /// `NiruxShellView.newTaskDrafts`.
    var newTaskDrafts: [String: [String]]?
    /// `CloudJournalCenter.retiring`.
    var retiringCloudJournals: LossyArray<CloudJournal>?
}

struct LiveScreenConsent: Codable, Equatable {
    let server: URL
    let installation: UUID
}

/// The user's yes to one paired iPhone writing to a space's Lead, until they turn it off.
struct LeadShareConsent: Codable, Equatable {
    /// The thread the server holds for it, which the iPhone keeps from one run of the Lead to the next.
    struct SharedThread: Codable, Equatable {
        let scope: NiruxCloud.LeadScope
        /// As read back (`Line.readBack`).
        var line: NiruxCloud.Line
        /// The Lead's conversation it follows.
        var session: String
        /// What became of the last message taken, until the server hears it.
        var receipt: NiruxCloud.DirectReceipt?
    }
    let server: URL
    let device: String
    /// The pairing as Settings names it.
    var label: String
    /// Nil until the server holds one.
    var thread: SharedThread?
}

struct PersistedSettings: Codable {
    var claudeLaunchMode: ClaudeLaunchMode?
    var claudeNoFlicker: Bool? = true
    var codexLaunchMode: CodexLaunchMode?
    var agyLaunchMode: AgyLaunchMode?
    var sidebarExpanded: Bool?
    var sidebarWidth: Double?
    /// Parent/child messages between worktree agents (Missions). On for a
    /// new install; a state file keeps what it holds (before the Lead it
    /// was an opt-in Experimental setting, always written). A space's Lead
    /// and its tasks use Missions whatever it says (`Mission.reportsToLead`).
    var missionHandoffsEnabled: Bool = true
    /// Answer Claude permission dialogs from the sidebar (see
    /// `PermissionApproval`). On for a new install, as Mission handoffs.
    var sidebarApprovalsEnabled: Bool = true
    /// Mission messages reach Claude Code through Nirux's waiter hook
    /// instead of being typed into its terminal
    /// (docs/design/mission-delivery.md, section 4). On by default: missing
    /// decodes to true.
    var claudeMissionHook: Bool = true
    /// See `KeepAwakeController`. On by default: missing decodes to true.
    var keepMacAwakeWhileAgentsWork: Bool = true
    /// `KeepAwakeController.isAwaitingChecks`, on the power adapter. Missing,
    /// it follows `keepMacAwakeWhileAgentsWork`.
    var keepMacAwakeWhileChecksRun: Bool = true
    /// Lights that breathe and pulse, and the other animations of the
    /// interface. Off, states show without moving. On by default: missing
    /// decodes to true.
    var animatesInterface: Bool = true
    /// The Claude plan usage limits in the title bar (see
    /// `ClaudeUsageLimits`). Opt-in: it makes Nirux Claude Code's status
    /// line. Missing decodes to false.
    var showClaudeUsageLimits: Bool = false
    /// A Claude turn end alerts (banner, Dock) only when its final message
    /// asks something (see `ClaudeTurnEndClassifier`). Off for a new
    /// install, which is offered it once (`turnReadingOfferDue`); missing
    /// decodes to true, the default of the builds that saved without it.
    var alertOnlyWhenClaudeAsks: Bool = false
    /// Each Claude turn end writes where its task stands on its row (see
    /// `ClaudeTurnStatusWriter`). Off for a new install, as
    /// `alertOnlyWhenClaudeAsks`; missing decodes to that one: whoever
    /// turned it off kept final messages away from a model.
    var showTurnStatus: Bool = false
    /// When the offer to let Sonnet read Claude's turn ends (both options
    /// above) is due: a day after a new install's first save. Nil once
    /// answered, chosen in Settings, or for an install from before.
    var turnReadingOfferDue: Double?
    var generateTaskNames: Bool = true
    /// After an absence, a card lists the tasks whose turn ended meanwhile
    /// (see `SidebarCatchUp`). On by default: missing decodes to true.
    var showCatchUp: Bool = true
    /// A pull request whose checks failed says when the failure looks
    /// flaky (see `CITriage`). On by default: missing decodes to true.
    var triageCIFailures: Bool = true
    /// A plan limit's pace notifies before it fills (see `QuotaAlert`). On
    /// by default: missing decodes to true.
    var warnQuotaForecast: Bool = true
    /// Minutes a dialog may wait before its agent reads as stuck; 0 = off.
    var stuckAgentMinutes: Int?
    static let defaultStuckAgentMinutes = 10
    /// What Settings offers.
    static let stuckAgentMinuteChoices = [0, 5, 10, 15, 30, 60]
    /// A working Claude that may be going in circles says so on its row
    /// (see `AgentCirclingHint`). On by default: missing decodes to true.
    var agentCirclingHint: Bool = true
    /// First-launch checklist. Nil in state files that predate it; see
    /// `OnboardingChecklist.launchState`.
    var onboardingChecklist: OnboardingChecklistState?
    /// A value a newer build wrote, kept so saving doesn't erase it.
    private var unknownOnboardingChecklistRawValue: String?
    /// When restored agents start; nil means `AgentResumeOnLaunch.defaultValue`.
    var agentResumeOnLaunch: AgentResumeOnLaunch?
    /// A value a newer build wrote, kept so saving doesn't erase it.
    private var unknownAgentResumeOnLaunchRawValue: String?
    /// How much of the desktop shows through the chrome (Settings ›
    /// Appearance); nil means `InterfaceTransparency.defaultValue`.
    var interfaceTransparency: InterfaceTransparency?
    /// A value a newer build wrote, kept so saving doesn't erase it.
    private var unknownInterfaceTransparencyRawValue: String?
    /// The terminals' background opacity (Settings › Appearance ›
    /// Terminals), 0.6 to 1; nil means 1.
    var terminalOpacity: Double?
    /// Branch Review's Explain: the account each project (space) accepted
    /// the first-use notice for (`ExplainAccount.identity`), by project id.
    /// Asked again when the account changes.
    var explainNoticeAccounts: [String: String] = [:]
    /// Branch Review's Explain: the model and effort it asks for; nil runs
    /// `BranchReview.ExplainSettings`'s defaults.
    var explainModel: String?
    var explainEffort: String?
    /// Where a task without a repository gets its folder (see
    /// NewTask+Folder); nil: `~/Nirux Tasks`.
    var tasksFolder: String?
    /// The editor of the user's that the files they open go to (an
    /// `ExternalEditor.bundleID`); nil: Nirux's.
    var openFilesIn: String?
    /// A task without a repository started once: the ⌘N sheet no longer
    /// says that Claude Code asks to trust each new folder.
    var startedFolderTask: Bool = false
    /// A task started once: the ⌘N sheet no longer asks for the first
    /// task's repository.
    var startedTask: Bool = false
    /// The order of the Board's lines, the Board's switch's. Missing, or
    /// one this build doesn't know, reads as the sidebar's.
    var boardOrder = BoardStages.Order.sidebar
    /// The nirux-cloud server of Settings › Nirux Cloud; its token is in the
    /// Keychain only (`CloudTokenKeychain`). Nil: nothing goes to a server,
    /// and the palette doesn't offer Open Nirux Cloud.
    var cloudServer: String?
    /// Settings › Nirux Cloud, "Show all my spaces": every space's tasks
    /// show there, whatever its own switch says.
    var showsAllSpacesInCloud = false
    /// Settings › Nirux Cloud, "Let paired iPhones start sessions": the
    /// `cloudServer` it was turned on for, another one needs its own yes.
    var phonesStartOn: String?
    /// The same for "Leave a copy of each session on the server".
    var copiesLeftOn: String?
    /// The answer to that for each agent it named beside Claude: whether its sessions leave copies too.
    var copiesAnswers: [String: Bool] = [:]
    var liveScreenConsent: LiveScreenConsent?
    /// By space.
    var leadShares: [String: LeadShareConsent]?
    /// A fresh install's permissions that wait until they serve; nil for an
    /// install from before, which asks at launch.
    var permissionsOnDemand: PermissionsOnDemand?
    /// "Try the team in this space?" (`NiruxShellView.offerTeamIfDue`), by
    /// space ID: not asked before this time. Later sets a week on; Don't Ask
    /// Again and Try the Team, `Date.distantFuture`.
    var teamOfferAfter: [String: Double] = [:]

    init(
        claudeLaunchMode: ClaudeLaunchMode? = nil,
        claudeNoFlicker: Bool? = true,
        codexLaunchMode: CodexLaunchMode? = nil,
        agyLaunchMode: AgyLaunchMode? = nil,
        sidebarExpanded: Bool? = nil,
        missionHandoffsEnabled: Bool = true,
        sidebarApprovalsEnabled: Bool = true,
        claudeMissionHook: Bool = true,
        onboardingChecklist: OnboardingChecklistState? = nil
    ) {
        self.claudeLaunchMode = claudeLaunchMode
        self.claudeNoFlicker = claudeNoFlicker
        self.codexLaunchMode = codexLaunchMode
        self.agyLaunchMode = agyLaunchMode
        self.sidebarExpanded = sidebarExpanded
        self.missionHandoffsEnabled = missionHandoffsEnabled
        self.sidebarApprovalsEnabled = sidebarApprovalsEnabled
        self.claudeMissionHook = claudeMissionHook
        self.onboardingChecklist = onboardingChecklist
    }

    enum CodingKeys: String, CodingKey {
        case claudeLaunchMode
        case claudeNoFlicker
        case codexLaunchMode
        case agyLaunchMode
        case sidebarExpanded
        case sidebarWidth
        case missionHandoffsEnabled
        case sidebarApprovalsEnabled
        case claudeMissionHook
        case keepMacAwakeWhileAgentsWork
        case keepMacAwakeWhileChecksRun
        case animatesInterface
        case showClaudeUsageLimits
        case alertOnlyWhenClaudeAsks
        case showTurnStatus
        case turnReadingOfferDue
        case generateTaskNames
        case showCatchUp
        case triageCIFailures
        case warnQuotaForecast
        case stuckAgentMinutes
        case agentCirclingHint
        case onboardingChecklist
        case agentResumeOnLaunch
        case interfaceTransparency
        case terminalOpacity
        case explainNoticeAccounts
        case explainModel
        case explainEffort
        case tasksFolder
        case openFilesIn
        case startedFolderTask
        case startedTask
        case boardOrder
        case cloudServer
        case cloudAllSpaces
        case phonesStartOn
        case copiesLeftOn
        case copiesAnswers
        case liveScreenConsent
        case leadShares
        case permissionsOnDemand
        case teamOfferAfter
        case claudeManualMode
        case claudeBypassPermissions // legacy
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // A mode this build doesn't know reads as none, not as a file that
        // can't be read.
        if let mode = (try? container.decodeIfPresent(ClaudeLaunchMode.self, forKey: .claudeLaunchMode)) ?? nil {
            claudeLaunchMode = mode
        } else if !container.contains(.claudeLaunchMode),
                  (try? container.decodeIfPresent(Bool.self, forKey: .claudeManualMode)) == true {
            claudeLaunchMode = .manual
        } else if let legacy = (try? container.decodeIfPresent(Bool.self, forKey: .claudeBypassPermissions)) ?? nil {
            // Old `claudeBypassPermissions: true` emitted `--dangerously-skip-permissions`,
            // which `.skipPermissions` keeps.
            claudeLaunchMode = legacy ? .skipPermissions : .default
        } else {
            claudeLaunchMode = nil
        }
        claudeNoFlicker = try container.decodeIfPresent(Bool.self, forKey: .claudeNoFlicker) ?? true
        codexLaunchMode = (try? container.decodeIfPresent(CodexLaunchMode.self, forKey: .codexLaunchMode)) ?? nil
        agyLaunchMode = (try? container.decodeIfPresent(AgyLaunchMode.self, forKey: .agyLaunchMode)) ?? nil
        sidebarExpanded = try container.decodeIfPresent(Bool.self, forKey: .sidebarExpanded)
        sidebarWidth = try? container.decode(Double.self, forKey: .sidebarWidth)
        missionHandoffsEnabled = try container.decodeIfPresent(Bool.self, forKey: .missionHandoffsEnabled) ?? true
        sidebarApprovalsEnabled = try container.decodeIfPresent(Bool.self, forKey: .sidebarApprovalsEnabled) ?? true
        claudeMissionHook = try container.decodeIfPresent(Bool.self, forKey: .claudeMissionHook) ?? true
        keepMacAwakeWhileAgentsWork = try container.decodeIfPresent(Bool.self, forKey: .keepMacAwakeWhileAgentsWork) ?? true
        keepMacAwakeWhileChecksRun = (try? container.decodeIfPresent(Bool.self, forKey: .keepMacAwakeWhileChecksRun)) ?? keepMacAwakeWhileAgentsWork
        animatesInterface = (try? container.decodeIfPresent(Bool.self, forKey: .animatesInterface)) ?? true
        showClaudeUsageLimits = try container.decodeIfPresent(Bool.self, forKey: .showClaudeUsageLimits) ?? false
        alertOnlyWhenClaudeAsks = try container.decodeIfPresent(Bool.self, forKey: .alertOnlyWhenClaudeAsks) ?? true
        showTurnStatus = (try? container.decodeIfPresent(Bool.self, forKey: .showTurnStatus)) ?? alertOnlyWhenClaudeAsks
        turnReadingOfferDue = (try? container.decodeIfPresent(Double.self, forKey: .turnReadingOfferDue)) ?? nil
        generateTaskNames = (try? container.decodeIfPresent(Bool.self, forKey: .generateTaskNames)) ?? true
        showCatchUp = (try? container.decodeIfPresent(Bool.self, forKey: .showCatchUp)) ?? true
        triageCIFailures = try container.decodeIfPresent(Bool.self, forKey: .triageCIFailures) ?? true
        warnQuotaForecast = (try? container.decodeIfPresent(Bool.self, forKey: .warnQuotaForecast)) ?? true
        stuckAgentMinutes = (try? container.decodeIfPresent(Int.self, forKey: .stuckAgentMinutes)).flatMap { $0 }.map { max(0, $0) }
        agentCirclingHint = try container.decodeIfPresent(Bool.self, forKey: .agentCirclingHint) ?? true
        // A value from a newer build must not make the whole state file
        // undecodable: it reads as "no record" and is written back as is.
        if let raw = try? container.decodeIfPresent(String.self, forKey: .onboardingChecklist) {
            onboardingChecklist = OnboardingChecklistState(rawValue: raw)
            if onboardingChecklist == nil { unknownOnboardingChecklistRawValue = raw }
        }
        if let raw = try? container.decodeIfPresent(String.self, forKey: .agentResumeOnLaunch) {
            agentResumeOnLaunch = AgentResumeOnLaunch(rawValue: raw)
            if agentResumeOnLaunch == nil { unknownAgentResumeOnLaunchRawValue = raw }
        }
        if let raw = try? container.decodeIfPresent(String.self, forKey: .interfaceTransparency) {
            interfaceTransparency = InterfaceTransparency(rawValue: raw)
            if interfaceTransparency == nil { unknownInterfaceTransparencyRawValue = raw }
        }
        terminalOpacity = (try? container.decodeIfPresent(Double.self, forKey: .terminalOpacity)).flatMap { $0 }.map(TerminalOpacity.clamped)
        explainNoticeAccounts = (try? container.decodeIfPresent([String: String].self, forKey: .explainNoticeAccounts)) ?? [:]
        explainModel = try? container.decodeIfPresent(String.self, forKey: .explainModel)
        explainEffort = try? container.decodeIfPresent(String.self, forKey: .explainEffort)
        // Only an absolute path: anything else falls back to the default.
        tasksFolder = (try? container.decodeIfPresent(String.self, forKey: .tasksFolder)).flatMap { $0 }.flatMap {
            $0.hasPrefix("/") ? $0 : nil
        }
        openFilesIn = (try? container.decodeIfPresent(String.self, forKey: .openFilesIn)).flatMap { $0 }
        startedFolderTask = (try? container.decodeIfPresent(Bool.self, forKey: .startedFolderTask)) ?? false
        startedTask = (try? container.decodeIfPresent(Bool.self, forKey: .startedTask)) ?? false
        boardOrder = (try? container.decodeIfPresent(String.self, forKey: .boardOrder)).flatMap { $0 }
            .flatMap(BoardStages.Order.init(rawValue:)) ?? .sidebar
        cloudServer = (try? container.decodeIfPresent(String.self, forKey: .cloudServer)).flatMap { $0 }
        showsAllSpacesInCloud = (try? container.decodeIfPresent(Bool.self, forKey: .cloudAllSpaces)) ?? false
        phonesStartOn = try? container.decodeIfPresent(String.self, forKey: .phonesStartOn)
        copiesLeftOn = try? container.decodeIfPresent(String.self, forKey: .copiesLeftOn)
        copiesAnswers = (try? container.decodeIfPresent([String: Bool].self, forKey: .copiesAnswers)).flatMap { $0 } ?? [:]
        liveScreenConsent = try? container.decodeIfPresent(LiveScreenConsent.self, forKey: .liveScreenConsent)
        leadShares = try? container.decodeIfPresent([String: LeadShareConsent].self, forKey: .leadShares)
        permissionsOnDemand = (try? container.decodeIfPresent(PermissionsOnDemand.self, forKey: .permissionsOnDemand)).flatMap { $0 }
        teamOfferAfter = (try? container.decodeIfPresent([String: Double].self, forKey: .teamOfferAfter)).flatMap { $0 } ?? [:]
    }

    /// Custom encoder is required because `CodingKeys` carries the legacy
    /// `claudeBypassPermissions` key, which has no matching stored property —
    /// the synthesized encoder rejects that.
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        // Builds before Manual fail on an unknown `claudeLaunchMode`, and
        // with it the whole state file: they read this key's absence as
        // Claude Code default. This one reads an unknown mode as none, so
        // the next mode needs no key of its own.
        if claudeLaunchMode == .manual {
            try container.encode(true, forKey: .claudeManualMode)
        } else {
            try container.encodeIfPresent(claudeLaunchMode, forKey: .claudeLaunchMode)
        }
        try container.encodeIfPresent(claudeNoFlicker, forKey: .claudeNoFlicker)
        try container.encodeIfPresent(codexLaunchMode, forKey: .codexLaunchMode)
        try container.encodeIfPresent(agyLaunchMode, forKey: .agyLaunchMode)
        try container.encodeIfPresent(sidebarExpanded, forKey: .sidebarExpanded)
        try container.encodeIfPresent(sidebarWidth, forKey: .sidebarWidth)
        try container.encode(missionHandoffsEnabled, forKey: .missionHandoffsEnabled)
        try container.encode(sidebarApprovalsEnabled, forKey: .sidebarApprovalsEnabled)
        try container.encode(claudeMissionHook, forKey: .claudeMissionHook)
        try container.encode(keepMacAwakeWhileAgentsWork, forKey: .keepMacAwakeWhileAgentsWork)
        try container.encode(keepMacAwakeWhileChecksRun, forKey: .keepMacAwakeWhileChecksRun)
        try container.encode(animatesInterface, forKey: .animatesInterface)
        try container.encode(showClaudeUsageLimits, forKey: .showClaudeUsageLimits)
        try container.encode(alertOnlyWhenClaudeAsks, forKey: .alertOnlyWhenClaudeAsks)
        try container.encode(generateTaskNames, forKey: .generateTaskNames)
        try container.encode(showTurnStatus, forKey: .showTurnStatus)
        try container.encodeIfPresent(turnReadingOfferDue, forKey: .turnReadingOfferDue)
        try container.encode(showCatchUp, forKey: .showCatchUp)
        try container.encode(triageCIFailures, forKey: .triageCIFailures)
        try container.encode(warnQuotaForecast, forKey: .warnQuotaForecast)
        try container.encodeIfPresent(stuckAgentMinutes, forKey: .stuckAgentMinutes)
        try container.encode(agentCirclingHint, forKey: .agentCirclingHint)
        try container.encodeIfPresent(
            onboardingChecklist?.rawValue ?? unknownOnboardingChecklistRawValue, forKey: .onboardingChecklist
        )
        try container.encodeIfPresent(
            agentResumeOnLaunch?.rawValue ?? unknownAgentResumeOnLaunchRawValue, forKey: .agentResumeOnLaunch
        )
        try container.encodeIfPresent(
            interfaceTransparency?.rawValue ?? unknownInterfaceTransparencyRawValue, forKey: .interfaceTransparency
        )
        try container.encodeIfPresent(terminalOpacity, forKey: .terminalOpacity)
        if !explainNoticeAccounts.isEmpty { try container.encode(explainNoticeAccounts, forKey: .explainNoticeAccounts) }
        try container.encodeIfPresent(explainModel, forKey: .explainModel)
        try container.encodeIfPresent(explainEffort, forKey: .explainEffort)
        try container.encodeIfPresent(tasksFolder, forKey: .tasksFolder)
        try container.encodeIfPresent(openFilesIn, forKey: .openFilesIn)
        if startedFolderTask { try container.encode(true, forKey: .startedFolderTask) }
        if startedTask { try container.encode(true, forKey: .startedTask) }
        if boardOrder != .sidebar { try container.encode(boardOrder.rawValue, forKey: .boardOrder) }
        try container.encodeIfPresent(cloudServer, forKey: .cloudServer)
        if showsAllSpacesInCloud { try container.encode(true, forKey: .cloudAllSpaces) }
        try container.encodeIfPresent(phonesStartOn, forKey: .phonesStartOn)
        try container.encodeIfPresent(copiesLeftOn, forKey: .copiesLeftOn)
        if !copiesAnswers.isEmpty { try container.encode(copiesAnswers, forKey: .copiesAnswers) }
        try container.encodeIfPresent(liveScreenConsent, forKey: .liveScreenConsent)
        try container.encodeIfPresent(leadShares, forKey: .leadShares)
        try container.encodeIfPresent(permissionsOnDemand, forKey: .permissionsOnDemand)
        if !teamOfferAfter.isEmpty { try container.encode(teamOfferAfter, forKey: .teamOfferAfter) }
    }

    /// What applies: the saved settings, else `unsaved()`.
    static func effective(_ settings: PersistedSettings?) -> PersistedSettings {
        settings ?? unsaved()
    }

    /// What an install from before reads for a setting it never saved.
    static let fromBefore = (try? JSONDecoder().decode(PersistedSettings.self, from: Data("{}".utf8))) ?? PersistedSettings()

    /// Settings nobody saved: a new install's when no state was ever stored,
    /// else an install from before's (its state unreadable, or saved without
    /// settings), so it keeps Sonnet reading turn ends.
    static func unsaved(now: Date = Date()) -> PersistedSettings {
        Persistence.hasStoredState ? fromBefore : newInstall(now: now)
    }

    /// How long a new install goes without Sonnet reading turn ends before
    /// it is offered.
    static let turnReadingOfferDelay: TimeInterval = 86_400

    /// A new install's first settings, saved `now`: the defaults, with the
    /// offer of Sonnet reading turn ends a day later.
    static func newInstall(now: Date) -> PersistedSettings {
        var settings = PersistedSettings()
        settings.turnReadingOfferDue = now.timeIntervalSince1970 + turnReadingOfferDelay
        return settings
    }

    static let turnReadingText = "Sonnet reads each Claude Code turn’s last message on your Claude subscription to show task status and "
        + "alert you when Claude needs input."

    /// The offer of Sonnet reading turn ends shows: it is due, and both
    /// options are still off.
    func offersTurnReading(now: Date) -> Bool {
        guard let due = turnReadingOfferDue else { return false }
        return now.timeIntervalSince1970 >= due && !alertOnlyWhenClaudeAsks && !showTurnStatus
    }
}

struct PersistedWorkspace: Codable {
    var id: String?
    var title: String
    var cwd: String
    var columns: [PersistedColumn]
    var focusedColumnIndex: Int
    var profileID: String?
    var isInactive: Bool
    /// Mission owning this child workspace, when the experimental handoff
    /// flow created it. Optional for backward compatibility.
    var missionID: String?
    /// See `WorkspaceState.parentWorkspaceID`.
    var parentWorkspaceID: String?
    /// See `WorkspaceState.parentIsSettled`. Written only when true.
    var parentIsSettled: Bool
    var purpose: String?
    /// Optional manual phase override. Nil keeps the workspace on automatic
    /// phase derivation.
    var phase: WorkspacePhase?
    var unknownPhaseRawValue: String?
    var lastSummary: String?
    var lastSummaryIsManual: Bool
    /// See `WorkspaceState.lastSummaryIsStatus`. Written only when true.
    var lastSummaryIsStatus: Bool
    var lastActivityAt: TimeInterval?
    var nextStep: String?
    var blocker: String?
    /// See `WorkspaceState.nextStepIsFromLead`. Written only when true: a
    /// build before S13 drops them, and the fields become the user's.
    var nextStepIsFromLead: Bool
    var blockerIsFromLead: Bool
    /// See `WorkspaceState.budgetPassedAt`.
    var budgetPassedAt: TimeInterval?
    /// See `WorkspaceState.keptInTasksAt`.
    var keptInTasksAt: TimeInterval?
    /// See `WorkspaceState.lastFinish`. One this build can't read is dropped.
    var lastFinish: DailyPass.Finish?
    /// See `WorkspaceState.lastMergedAt`.
    var lastMergedAt: TimeInterval?
    var sessionPulls: [SessionPullRequests.Observation]?
    /// `ReviewPass` raw values: a pass this build doesn't know is dropped
    /// on load, never a reason to fail the workspace.
    var reviewRuns: [String: ReviewRun]?
    /// See `WorkspaceState.startedOutsideNirux`. Written only when true.
    var startedOutsideNirux: Bool
    /// See `WorkspaceState.startedByAgent`. Written only when true.
    var startedByAgent: Bool
    /// See `WorkspaceState.taskStart`.
    var taskStart: TaskStart?
    /// See `WorkspaceState.isImported`. Written only when true.
    var isImported: Bool
    /// See `WorkspaceState.isResident`. Written only when true: a build
    /// before it lists the task among the others.
    var isResident: Bool
    /// See `WorkspaceState.wake`. A resident's only.
    var wake: AgentWake?
    /// See `WorkspaceState.character`. A resident's only.
    var character: AgentCharacter?
    /// See `WorkspaceState.wokeAt`. Written only when it holds some.
    var wokeAt: [TimeInterval]?
    /// See `WorkspaceState.last`. Written only when it holds one.
    var last: AgentLast?
    /// See `WorkspaceState.watch`. A resident's only.
    var watch: AgentWake?
    /// See `WorkspaceState.mergeTold`. A resident's only.
    var mergeTold: Int?
    /// See `WorkspaceState.message`. A resident's only.
    var message: AgentWake?
    /// See `WorkspaceState.asking`. A resident's only.
    var asking: AgentQuestion?
    /// See `WorkspaceState.mayAsk`. Written only when it holds some.
    var mayAsk: [String]?
    /// See `WorkspaceState.talkTurn`. A resident's only.
    var talkTurn: AgentTalkTurn?
    /// See `WorkspaceState.isLead`. Written only when true: a build before
    /// the Lead restores it as a plain workspace.
    var isLead: Bool
    /// See `WorkspaceState.leadAgentUUID`. A Lead saved without it takes
    /// its first terminal.
    var leadAgentUUID: String?
    /// See `WorkspaceState.reportsToLead`. Written only when true.
    var reportsToLead: Bool
    /// See `WorkspaceState.reportsToTask`. Written only when true.
    var reportsToTask: Bool
    /// See `WorkspaceState.taskFolder`. A build before it restores the
    /// task as a plain workspace.
    var taskFolder: String?
    var mustVerifyMissionFolder: Bool
    /// See `WorkspaceState.cloudTask`. One this build can't read drops the
    /// mark, never the workspace.
    var cloudTask: CloudTask?
    /// See `WorkspaceState.cloudJournal`. One this build can't read
    /// starts the journal over, never drops the workspace.
    var cloudJournal: CloudJournal?
    var cloudAside: CloudAside?
    /// See `WorkspaceState.mergeWaits`. One this build can't read is
    /// dropped, never the workspace.
    var mergeWaits: [MergeWait]?
    /// See `WorkspaceState.usesChrome`. Written only when true.
    var usesChrome: Bool
    /// See `WorkspaceState.readOnly`. Written only when true.
    var readOnly: Bool
    /// See `WorkspaceState.effort`. One this build can't read is dropped.
    var effort: AgentEffort?
    /// See `WorkspaceState.quotaPreference`. One this build can't read is dropped.
    var quotaPreference: TaskQuotaPreference?
    /// See `WorkspaceState.squad`. One this build can't read is dropped,
    /// never the workspace.
    var squad: Squad?
    var squadPosition: SquadPosition?
    /// See `WorkspaceState.wordsToGive`. Those this build can't read are dropped, never the workspace.
    var wordsToGive: [LeadWords]?

    init(
        id: String? = nil,
        title: String,
        cwd: String,
        columns: [PersistedColumn],
        focusedColumnIndex: Int,
        profileID: String? = nil,
        isInactive: Bool = false,
        missionID: String? = nil,
        parentWorkspaceID: String? = nil,
        parentIsSettled: Bool = false,
        purpose: String? = nil,
        phase: WorkspacePhase? = nil,
        unknownPhaseRawValue: String? = nil,
        lastSummary: String? = nil,
        lastSummaryIsManual: Bool = false,
        lastSummaryIsStatus: Bool = false,
        lastActivityAt: TimeInterval? = nil,
        nextStep: String? = nil,
        blocker: String? = nil,
        nextStepIsFromLead: Bool = false,
        budgetPassedAt: TimeInterval? = nil,
        keptInTasksAt: TimeInterval? = nil,
        lastFinish: DailyPass.Finish? = nil,
        lastMergedAt: TimeInterval? = nil,
        sessionPulls: [SessionPullRequests.Observation]? = nil,
        blockerIsFromLead: Bool = false,
        reviewRuns: [String: ReviewRun]? = nil,
        startedOutsideNirux: Bool = false,
        startedByAgent: Bool = false,
        taskStart: TaskStart? = nil,
        isImported: Bool = false,
        isResident: Bool = false,
        wake: AgentWake? = nil,
        character: AgentCharacter? = nil,
        wokeAt: [TimeInterval]? = nil,
        last: AgentLast? = nil,
        watch: AgentWake? = nil,
        mergeTold: Int? = nil,
        message: AgentWake? = nil,
        asking: AgentQuestion? = nil,
        mayAsk: [String]? = nil,
        talkTurn: AgentTalkTurn? = nil,
        isLead: Bool = false,
        leadAgentUUID: String? = nil,
        reportsToLead: Bool = false,
        reportsToTask: Bool = false,
        taskFolder: String? = nil,
        mustVerifyMissionFolder: Bool = false,
        mergeWaits: [MergeWait]? = nil,
        usesChrome: Bool = false,
        readOnly: Bool = false,
        effort: AgentEffort? = nil,
        quotaPreference: TaskQuotaPreference? = nil,
        cloudTask: CloudTask? = nil,
        cloudJournal: CloudJournal? = nil,
        cloudAside: CloudAside? = nil,
        squad: Squad? = nil,
        squadPosition: SquadPosition? = nil,
        wordsToGive: [LeadWords]? = nil
    ) {
        self.id = id
        self.title = title
        self.cwd = cwd
        self.columns = columns
        self.focusedColumnIndex = focusedColumnIndex
        self.profileID = profileID
        self.isInactive = isInactive
        self.missionID = missionID
        self.parentWorkspaceID = parentWorkspaceID
        self.parentIsSettled = parentIsSettled
        self.purpose = purpose
        self.phase = phase
        self.unknownPhaseRawValue = phase == nil ? unknownPhaseRawValue : nil
        self.lastSummary = lastSummary
        self.lastSummaryIsManual = lastSummaryIsManual
        self.lastSummaryIsStatus = lastSummaryIsStatus
        self.lastActivityAt = lastActivityAt
        self.nextStep = nextStep
        self.blocker = blocker
        self.nextStepIsFromLead = nextStepIsFromLead
        self.budgetPassedAt = budgetPassedAt
        self.keptInTasksAt = keptInTasksAt
        self.lastFinish = lastFinish
        self.lastMergedAt = lastMergedAt
        self.sessionPulls = sessionPulls
        self.blockerIsFromLead = blockerIsFromLead
        self.reviewRuns = reviewRuns
        self.startedOutsideNirux = startedOutsideNirux
        self.startedByAgent = startedByAgent
        self.taskStart = taskStart
        self.isImported = isImported
        self.isResident = isResident
        self.wake = wake
        self.character = character
        self.wokeAt = wokeAt
        self.last = last
        self.watch = watch
        self.mergeTold = mergeTold
        self.message = message
        self.asking = asking
        self.mayAsk = mayAsk
        self.talkTurn = talkTurn
        self.isLead = isLead
        self.leadAgentUUID = leadAgentUUID
        self.reportsToLead = reportsToLead
        self.reportsToTask = reportsToTask
        self.mustVerifyMissionFolder = mustVerifyMissionFolder
        self.taskFolder = taskFolder
        self.mergeWaits = mergeWaits
        self.usesChrome = usesChrome
        self.readOnly = readOnly
        self.effort = effort
        self.quotaPreference = quotaPreference
        self.cloudTask = cloudTask
        self.cloudJournal = cloudJournal
        self.cloudAside = cloudAside
        self.squad = squad
        self.squadPosition = squadPosition
        self.wordsToGive = wordsToGive
    }

    enum CodingKeys: String, CodingKey {
        case id, title, cwd, columns, focusedColumnIndex, profileID, isInactive, missionID, parentWorkspaceID, parentIsSettled
        case purpose, phase, lastSummary, lastSummaryIsManual, lastSummaryIsStatus, lastActivityAt
        case nextStep, blocker, nextStepIsFromLead, blockerIsFromLead, reviewRuns, startedOutsideNirux, startedByAgent, taskStart, isImported, isLead
        case isResident, wake, character, wokeAt, last, watch, mergeTold, message, asking, mayAsk, talkTurn
        case budgetPassedAt, keptInTasksAt, lastFinish, lastMergedAt, sessionPulls
        case leadAgentUUID
        case reportsToLead, reportsToTask
        case taskFolder, mustVerifyMissionFolder, mergeWaits, usesChrome, readOnly, effort, quotaPreference, cloudTask, cloudJournal, cloudAside, squad, squadPosition, wordsToGive
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(String.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        cwd = try container.decode(String.self, forKey: .cwd)
        columns = try container.decode([PersistedColumn].self, forKey: .columns)
        focusedColumnIndex = try container.decode(Int.self, forKey: .focusedColumnIndex)
        profileID = try container.decodeIfPresent(String.self, forKey: .profileID)
        isInactive = try container.decodeIfPresent(Bool.self, forKey: .isInactive) ?? false
        missionID = try container.decodeIfPresent(String.self, forKey: .missionID)
        // Only the sidebar's order: a shape this build can't read never
        // fails the state.
        parentWorkspaceID = (try? container.decodeIfPresent(String.self, forKey: .parentWorkspaceID)) ?? nil
        parentIsSettled = (try? container.decodeIfPresent(Bool.self, forKey: .parentIsSettled)) ?? false
        purpose = try container.decodeIfPresent(String.self, forKey: .purpose)
        let phaseRawValue = try container.decodeIfPresent(String.self, forKey: .phase)
        phase = phaseRawValue.flatMap(WorkspacePhase.init(rawValue:))
        unknownPhaseRawValue = phase == nil ? phaseRawValue : nil
        lastSummary = try container.decodeIfPresent(String.self, forKey: .lastSummary)
        lastSummaryIsManual = try container.decodeIfPresent(Bool.self, forKey: .lastSummaryIsManual) ?? false
        lastSummaryIsStatus = (try? container.decodeIfPresent(Bool.self, forKey: .lastSummaryIsStatus)) ?? false
        lastActivityAt = try container.decodeIfPresent(TimeInterval.self, forKey: .lastActivityAt)
        nextStep = try container.decodeIfPresent(String.self, forKey: .nextStep)
        blocker = try container.decodeIfPresent(String.self, forKey: .blocker)
        nextStepIsFromLead = (try? container.decodeIfPresent(Bool.self, forKey: .nextStepIsFromLead)) ?? false
        budgetPassedAt = (try? container.decodeIfPresent(TimeInterval.self, forKey: .budgetPassedAt)) ?? nil
        keptInTasksAt = (try? container.decodeIfPresent(TimeInterval.self, forKey: .keptInTasksAt)) ?? nil
        lastFinish = (try? container.decodeIfPresent(DailyPass.Finish.self, forKey: .lastFinish)) ?? nil
        sessionPulls = try? container.decodeIfPresent([SessionPullRequests.Observation].self, forKey: .sessionPulls)
        lastMergedAt = (try? container.decodeIfPresent(TimeInterval.self, forKey: .lastMergedAt)) ?? nil
        blockerIsFromLead = (try? container.decodeIfPresent(Bool.self, forKey: .blockerIsFromLead)) ?? false
        // Only badges: a shape this build can't read never fails the state.
        reviewRuns = (try? container.decodeIfPresent([String: ReviewRun].self, forKey: .reviewRuns)) ?? nil
        startedOutsideNirux = (try? container.decodeIfPresent(Bool.self, forKey: .startedOutsideNirux)) ?? false
        startedByAgent = (try? container.decodeIfPresent(Bool.self, forKey: .startedByAgent)) ?? false
        taskStart = (try? container.decodeIfPresent(TaskStart.self, forKey: .taskStart)) ?? nil
        isImported = (try? container.decodeIfPresent(Bool.self, forKey: .isImported)) ?? false
        isResident = (try? container.decodeIfPresent(Bool.self, forKey: .isResident)) ?? false
        wake = (try? container.decodeIfPresent(AgentWake.self, forKey: .wake)) ?? nil
        character = (try? container.decodeIfPresent(AgentCharacter.self, forKey: .character)) ?? nil
        wokeAt = (try? container.decodeIfPresent([TimeInterval].self, forKey: .wokeAt)) ?? nil
        last = (try? container.decodeIfPresent(AgentLast.self, forKey: .last)) ?? nil
        watch = (try? container.decodeIfPresent(AgentWake.self, forKey: .watch)) ?? nil
        mergeTold = (try? container.decodeIfPresent(Int.self, forKey: .mergeTold)) ?? nil
        message = (try? container.decodeIfPresent(AgentWake.self, forKey: .message)) ?? nil
        asking = (try? container.decodeIfPresent(AgentQuestion.self, forKey: .asking)) ?? nil
        mayAsk = (try? container.decodeIfPresent([String].self, forKey: .mayAsk)) ?? nil
        talkTurn = (try? container.decodeIfPresent(AgentTalkTurn.self, forKey: .talkTurn)) ?? nil
        isLead = (try? container.decodeIfPresent(Bool.self, forKey: .isLead)) ?? false
        leadAgentUUID = (try? container.decodeIfPresent(String.self, forKey: .leadAgentUUID)) ?? nil
        reportsToLead = (try? container.decodeIfPresent(Bool.self, forKey: .reportsToLead)) ?? false
        reportsToTask = (try? container.decodeIfPresent(Bool.self, forKey: .reportsToTask)) ?? false
        // Only an absolute path: anything else is no task folder.
        mustVerifyMissionFolder = try container.decodeIfPresent(Bool.self, forKey: .mustVerifyMissionFolder) ?? false
        taskFolder = (try? container.decodeIfPresent(String.self, forKey: .taskFolder)).flatMap { $0 }.flatMap {
            $0.hasPrefix("/") ? $0 : nil
        }
        cloudTask = (try? container.decodeIfPresent(CloudTask.self, forKey: .cloudTask)).flatMap { $0 }
        cloudJournal = (try? container.decodeIfPresent(CloudJournal.self, forKey: .cloudJournal)).flatMap { $0 }
        cloudAside = (try? container.decodeIfPresent(CloudAside.self, forKey: .cloudAside)).flatMap { $0 }
        let waits = Lossy<MergeWait>.array(container, .mergeWaits)
        mergeWaits = waits.isEmpty ? nil : waits
        usesChrome = (try? container.decodeIfPresent(Bool.self, forKey: .usesChrome)) ?? false
        readOnly = (try? container.decodeIfPresent(Bool.self, forKey: .readOnly)) ?? false
        effort = try? container.decodeIfPresent(AgentEffort.self, forKey: .effort)
        quotaPreference = try? container.decodeIfPresent(TaskQuotaPreference.self, forKey: .quotaPreference)
        squad = try? container.decodeIfPresent(Squad.self, forKey: .squad)
        squadPosition = try? container.decodeIfPresent(SquadPosition.self, forKey: .squadPosition)
        wordsToGive = try? container.decodeIfPresent([LeadWords].self, forKey: .wordsToGive)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(id, forKey: .id)
        try container.encode(title, forKey: .title)
        try container.encode(cwd, forKey: .cwd)
        try container.encode(columns, forKey: .columns)
        try container.encode(focusedColumnIndex, forKey: .focusedColumnIndex)
        try container.encodeIfPresent(profileID, forKey: .profileID)
        try container.encode(isInactive, forKey: .isInactive)
        try container.encodeIfPresent(missionID, forKey: .missionID)
        try container.encodeIfPresent(parentWorkspaceID, forKey: .parentWorkspaceID)
        if parentIsSettled { try container.encode(true, forKey: .parentIsSettled) }
        try container.encodeIfPresent(purpose, forKey: .purpose)
        try container.encodeIfPresent(
            phase?.rawValue ?? unknownPhaseRawValue,
            forKey: .phase
        )
        try container.encodeIfPresent(lastSummary, forKey: .lastSummary)
        try container.encode(lastSummaryIsManual, forKey: .lastSummaryIsManual)
        if lastSummaryIsStatus { try container.encode(true, forKey: .lastSummaryIsStatus) }
        try container.encodeIfPresent(lastActivityAt, forKey: .lastActivityAt)
        try container.encodeIfPresent(nextStep, forKey: .nextStep)
        try container.encodeIfPresent(blocker, forKey: .blocker)
        if nextStepIsFromLead { try container.encode(true, forKey: .nextStepIsFromLead) }
        try container.encodeIfPresent(budgetPassedAt, forKey: .budgetPassedAt)
        try container.encodeIfPresent(keptInTasksAt, forKey: .keptInTasksAt)
        try container.encodeIfPresent(lastFinish, forKey: .lastFinish)
        try container.encodeIfPresent(sessionPulls, forKey: .sessionPulls)
        try container.encodeIfPresent(lastMergedAt, forKey: .lastMergedAt)
        if blockerIsFromLead { try container.encode(true, forKey: .blockerIsFromLead) }
        try container.encodeIfPresent(reviewRuns, forKey: .reviewRuns)
        if startedOutsideNirux { try container.encode(true, forKey: .startedOutsideNirux) }
        if startedByAgent { try container.encode(true, forKey: .startedByAgent) }
        try container.encodeIfPresent(taskStart, forKey: .taskStart)
        if isImported { try container.encode(true, forKey: .isImported) }
        if isResident { try container.encode(true, forKey: .isResident) }
        try container.encodeIfPresent(wake, forKey: .wake)
        try container.encodeIfPresent(character, forKey: .character)
        try container.encodeIfPresent(wokeAt, forKey: .wokeAt)
        try container.encodeIfPresent(last, forKey: .last)
        try container.encodeIfPresent(watch, forKey: .watch)
        try container.encodeIfPresent(mergeTold, forKey: .mergeTold)
        try container.encodeIfPresent(message, forKey: .message)
        try container.encodeIfPresent(asking, forKey: .asking)
        try container.encodeIfPresent(mayAsk, forKey: .mayAsk)
        try container.encodeIfPresent(talkTurn, forKey: .talkTurn)
        if isLead { try container.encode(true, forKey: .isLead) }
        try container.encodeIfPresent(leadAgentUUID, forKey: .leadAgentUUID)
        if reportsToLead { try container.encode(true, forKey: .reportsToLead) }
        if reportsToTask { try container.encode(true, forKey: .reportsToTask) }
        if mustVerifyMissionFolder { try container.encode(true, forKey: .mustVerifyMissionFolder) }
        try container.encodeIfPresent(taskFolder, forKey: .taskFolder)
        try container.encodeIfPresent(mergeWaits, forKey: .mergeWaits)
        if usesChrome { try container.encode(true, forKey: .usesChrome) }
        if readOnly { try container.encode(true, forKey: .readOnly) }
        try container.encodeIfPresent(effort, forKey: .effort)
        try container.encodeIfPresent(quotaPreference, forKey: .quotaPreference)
        try container.encodeIfPresent(cloudTask, forKey: .cloudTask)
        try container.encodeIfPresent(cloudJournal, forKey: .cloudJournal)
        try container.encodeIfPresent(cloudAside, forKey: .cloudAside)
        try container.encodeIfPresent(squad, forKey: .squad)
        try container.encodeIfPresent(squadPosition, forKey: .squadPosition)
        try container.encodeIfPresent(wordsToGive, forKey: .wordsToGive)
    }
}

struct PersistedColumn: Codable {
    var widthPreset: Double // raw CGFloat value
    /// The width a column fitted to the window comes back to
    /// (`ColumnState.toggleFit`).
    var unfitPreset: Double?
    var cwd: String
    var columnType: ColumnKind?
    var webViewURL: String? // current URL for webView columns
    var isIsolatedBrowser: Bool?
    /// Absolute paths of all open tabs in this editor column.
    var editorOpenFiles: [String]?
    /// Absolute path of the active tab. Must be present in `editorOpenFiles`.
    var editorActiveFile: String?
    var claudeLaunchMode: ClaudeLaunchMode?
    var codexLaunchMode: CodexLaunchMode?
    var agyLaunchMode: AgyLaunchMode?
    var agentModel: String?
    /// Exact Codex thread formerly attached to this column. Older state files
    /// omit it and restore through Codex's interactive session picker.
    var codexSessionID: String?
    /// Exact Claude session formerly attached to this column. Older state
    /// files omit it and restore through Claude's interactive session picker.
    var claudeSessionID: String?
    /// The Antigravity conversation this column's `agy` ran, from its hooks,
    /// or its last one, for a terminal back at its shell.
    var agySessionID: String?
    var grokSessionID: String?
    /// The column's Claude session was never prompted (a fresh start or
    /// /clear): there is nothing to resume, so restore starts a new one.
    var claudeSessionIsUnprompted: Bool?
    /// Stable hook-routing identity (NIRUX_AGENT_UUID) for terminal columns.
    var agentUUID: String?
    /// The space a Board column shows: its workspace's, written for the
    /// builds that read it (a Board could show another space then). A build
    /// older still restores the column as a terminal in `cwd`.
    var boardProjectID: String?
    /// The branch a Branch Review column reviews, in the worktree at `cwd`.
    /// An older build restores the column as a terminal there.
    var reviewBranch: String?
    /// An agent column's session title and status when last saved with its
    /// agent running: what the column says until its agent resumes.
    var lastAgentTitle: String?
    var lastAgentStatus: PersistedAgentStatus?
    /// The question it asked the user then (`AgentAttentionReason.asked`).
    var lastAgentQuestion: String?

    /// Non-optional accessor — missing or unknown `columnType` means terminal.
    var resolvedType: ColumnKind { columnType ?? .terminal }

    init(
        widthPreset: Double, cwd: String, columnType: ColumnKind?,
        webViewURL: String?,
        isIsolatedBrowser: Bool? = nil,
        editorOpenFiles: [String]? = nil,
        editorActiveFile: String? = nil,
        claudeLaunchMode: ClaudeLaunchMode?,
        codexLaunchMode: CodexLaunchMode?,
        agyLaunchMode: AgyLaunchMode? = nil,
        agentModel: String? = nil,
        codexSessionID: String? = nil,
        claudeSessionID: String? = nil,
        claudeSessionIsUnprompted: Bool? = nil,
        agySessionID: String? = nil,
        grokSessionID: String? = nil,
        agentUUID: String? = nil,
        boardProjectID: String? = nil,
        reviewBranch: String? = nil,
        lastAgentTitle: String? = nil,
        lastAgentStatus: PersistedAgentStatus? = nil,
        lastAgentQuestion: String? = nil
    ) {
        self.widthPreset = widthPreset
        self.cwd = cwd
        self.columnType = columnType
        self.webViewURL = webViewURL
        self.isIsolatedBrowser = isIsolatedBrowser
        self.editorOpenFiles = editorOpenFiles
        self.editorActiveFile = editorActiveFile
        self.claudeLaunchMode = claudeLaunchMode
        self.codexLaunchMode = codexLaunchMode
        self.agyLaunchMode = agyLaunchMode
        self.agentModel = agentModel
        self.codexSessionID = codexSessionID
        self.claudeSessionID = claudeSessionID
        self.claudeSessionIsUnprompted = claudeSessionIsUnprompted
        self.agySessionID = agySessionID
        self.grokSessionID = grokSessionID
        self.agentUUID = agentUUID
        self.boardProjectID = boardProjectID
        self.reviewBranch = reviewBranch
        self.lastAgentTitle = lastAgentTitle
        self.lastAgentStatus = lastAgentStatus
        self.lastAgentQuestion = lastAgentQuestion
    }

    enum CodingKeys: String, CodingKey {
        case widthPreset, unfitPreset, cwd, columnType, webViewURL, isIsolatedBrowser
        case editorOpenFiles, editorActiveFile
        case editorOpenFile // legacy single-file editor state
        case claudeLaunchMode
        case codexLaunchMode, agyLaunchMode, agentModel
        case codexSessionID
        case claudeSessionID
        case claudeSessionIsUnprompted
        case agySessionID
        case grokSessionID
        case agentUUID
        case boardProjectID
        case reviewBranch
        case lastAgentTitle
        case lastAgentStatus
        case lastAgentQuestion
        case claudeBypassPermissions // legacy
    }

    /// Custom decoder: tolerate unknown `columnType` values (from older
    /// builds or hand-edited state files) by falling back to nil instead of
    /// failing the entire decode. Also migrates the legacy
    /// `claudeBypassPermissions` bool and `editorOpenFile` single-file state.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        widthPreset = try container.decode(Double.self, forKey: .widthPreset)
        unfitPreset = try? container.decodeIfPresent(Double.self, forKey: .unfitPreset)
        cwd = try container.decode(String.self, forKey: .cwd)
        columnType = try? container.decodeIfPresent(ColumnKind.self, forKey: .columnType)
        webViewURL = try container.decodeIfPresent(String.self, forKey: .webViewURL)
        isIsolatedBrowser = try container.decodeIfPresent(Bool.self, forKey: .isIsolatedBrowser)

        if let openList = try? container.decodeIfPresent([String].self, forKey: .editorOpenFiles), !openList.isEmpty {
            editorOpenFiles = openList
            editorActiveFile = try container.decodeIfPresent(String.self, forKey: .editorActiveFile) ?? openList.first
        } else if let legacy = try? container.decodeIfPresent(String.self, forKey: .editorOpenFile) {
            // Old format: single file. Promote to a one-tab list.
            editorOpenFiles = [legacy]
            editorActiveFile = legacy
        } else {
            editorOpenFiles = nil
            editorActiveFile = nil
        }

        if let mode = try? container.decodeIfPresent(ClaudeLaunchMode.self, forKey: .claudeLaunchMode) {
            claudeLaunchMode = mode
        } else if let legacy = try? container.decodeIfPresent(Bool.self, forKey: .claudeBypassPermissions) {
            // See PersistedSettings: old bool true emitted `--dangerously-skip-permissions`.
            claudeLaunchMode = legacy ? .skipPermissions : nil
        } else {
            claudeLaunchMode = nil
        }
        codexLaunchMode = try? container.decodeIfPresent(CodexLaunchMode.self, forKey: .codexLaunchMode)
        agyLaunchMode = try? container.decodeIfPresent(AgyLaunchMode.self, forKey: .agyLaunchMode)
        agentModel = try? container.decodeIfPresent(String.self, forKey: .agentModel)
        codexSessionID = try? container.decodeIfPresent(String.self, forKey: .codexSessionID)
        claudeSessionID = try? container.decodeIfPresent(String.self, forKey: .claudeSessionID)
        claudeSessionIsUnprompted = try? container.decodeIfPresent(Bool.self, forKey: .claudeSessionIsUnprompted)
        agySessionID = try? container.decodeIfPresent(String.self, forKey: .agySessionID)
        grokSessionID = try? container.decodeIfPresent(String.self, forKey: .grokSessionID)
        agentUUID = try? container.decodeIfPresent(String.self, forKey: .agentUUID)
        boardProjectID = try? container.decodeIfPresent(String.self, forKey: .boardProjectID)
        reviewBranch = try? container.decodeIfPresent(String.self, forKey: .reviewBranch)
        lastAgentTitle = try? container.decodeIfPresent(String.self, forKey: .lastAgentTitle)
        lastAgentStatus = try? container.decodeIfPresent(PersistedAgentStatus.self, forKey: .lastAgentStatus)
        lastAgentQuestion = try? container.decodeIfPresent(String.self, forKey: .lastAgentQuestion)
    }

    /// Custom encoder is required because `CodingKeys` carries the legacy
    /// `claudeBypassPermissions` / `editorOpenFile` keys with no matching
    /// stored property.
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(widthPreset, forKey: .widthPreset)
        try container.encodeIfPresent(unfitPreset, forKey: .unfitPreset)
        try container.encode(cwd, forKey: .cwd)
        try container.encodeIfPresent(columnType, forKey: .columnType)
        try container.encodeIfPresent(webViewURL, forKey: .webViewURL)
        if isIsolatedBrowser == true { try container.encode(true, forKey: .isIsolatedBrowser) }
        try container.encodeIfPresent(editorOpenFiles, forKey: .editorOpenFiles)
        try container.encodeIfPresent(editorActiveFile, forKey: .editorActiveFile)
        try container.encodeIfPresent(claudeLaunchMode, forKey: .claudeLaunchMode)
        try container.encodeIfPresent(codexLaunchMode, forKey: .codexLaunchMode)
        try container.encodeIfPresent(agyLaunchMode, forKey: .agyLaunchMode)
        try container.encodeIfPresent(agentModel, forKey: .agentModel)
        try container.encodeIfPresent(codexSessionID, forKey: .codexSessionID)
        try container.encodeIfPresent(claudeSessionID, forKey: .claudeSessionID)
        try container.encodeIfPresent(claudeSessionIsUnprompted, forKey: .claudeSessionIsUnprompted)
        try container.encodeIfPresent(agySessionID, forKey: .agySessionID)
        try container.encodeIfPresent(grokSessionID, forKey: .grokSessionID)
        try container.encodeIfPresent(agentUUID, forKey: .agentUUID)
        try container.encodeIfPresent(boardProjectID, forKey: .boardProjectID)
        try container.encodeIfPresent(reviewBranch, forKey: .reviewBranch)
        try container.encodeIfPresent(lastAgentTitle, forKey: .lastAgentTitle)
        try container.encodeIfPresent(lastAgentStatus, forKey: .lastAgentStatus)
        try container.encodeIfPresent(lastAgentQuestion, forKey: .lastAgentQuestion)
    }
}

/// An older build decodes a kind it doesn't know as a terminal.
enum ColumnKind: String, Codable {
    case terminal, webView, claudeCode, codex, editor, projectBoard, branchReview
    /// Antigravity CLI.
    case agy, grok
}

// MARK: - URL History

/// Persists recently visited browser URLs to url_history.json next to
/// state.json (~/Library/Application Support/nirux), so NIRUX_STATE_DIR
/// moves it too.
enum URLHistory {
    private static var fileURL: URL {
        Persistence.stateDirectory.appendingPathComponent("url_history.json")
    }

    private static let maxEntries = 16

    static func load() -> [String] {
        let url = fileURL
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        do {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode([String].self, from: data)
        } catch {
            NSLog("[Nirux URLHistory] Failed to load history: %@", error.localizedDescription)
            return []
        }
    }

    static func save(_ urls: [String]) {
        let trimmed = Array(urls.prefix(maxEntries))
        do {
            let data = try JSONEncoder().encode(trimmed)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            NSLog("[Nirux URLHistory] Failed to save history: %@", error.localizedDescription)
        }
    }

    /// Add a URL to history (most recent first, deduped, keeps full protocol).
    /// Inputs that look like search queries (no `://`, no `.`, not `localhost`)
    /// are silently ignored so we don't fill history with typed search terms.
    static func add(_ url: String) {
        guard let fullURL = normalize(url) else { return }
        var history = load()
        history.removeAll { $0 == fullURL }
        history.insert(fullURL, at: 0)
        save(history)
    }

    /// Normalize a user-entered URL:
    /// - Already has a scheme (`https://foo`) → return verbatim
    /// - Bare host with a dot or starting with `localhost` → prefix `https://`
    /// - Everything else (looks like a search query) → nil
    ///
    /// Pulled out as an internal pure function so it's testable without
    /// touching the on-disk history store.
    static func normalize(_ url: String) -> String? {
        if url.contains("://") { return url }
        if url.contains(".") || url.hasPrefix("localhost") { return "https://" + url }
        return nil
    }
}
