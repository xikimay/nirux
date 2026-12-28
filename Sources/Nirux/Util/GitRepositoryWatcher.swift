import CoreServices
import Foundation
import os

/// What a filesystem event means for a workspace's git context.
enum GitRepositoryChange: Int, Comparable, Sendable {
    /// A working-tree file changed: at most the dirty bit moved.
    case worktree
    /// HEAD, the index, the checked-out branch ref or the repository config
    /// changed: branch, head, dirty bit or upstream may all have moved.
    case metadata
    /// The remote-tracking ref of the checked-out branch moved (a push or a
    /// fetch): the local context is unchanged, but its pull request and CI
    /// status are about to change on GitHub.
    case remoteBranch

    static func < (lhs: GitRepositoryChange, rhs: GitRepositoryChange) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// On-disk layout of a checkout: the working tree plus its private and
/// shared git directories (distinct for linked worktrees). Resolved by
/// reading `.git` directly, so watching a repository never spawns git.
struct GitRepositoryLayout: Equatable, Sendable {
    let worktreeRoot: String
    /// `$GIT_DIR`: HEAD and the index of this checkout live here.
    let gitDirectory: String?
    /// Refs, packed-refs and config shared by every worktree. Equal to
    /// `gitDirectory` for a plain checkout.
    let commonDirectory: String?

    init(worktreeRoot: String, gitDirectory: String?, commonDirectory: String?) {
        self.worktreeRoot = worktreeRoot
        self.gitDirectory = gitDirectory
        self.commonDirectory = commonDirectory
    }

    /// The tip of `branch`'s remote-tracking ref that moved last: a push or
    /// a fetch writes it as a loose file. It is what the pull request's head
    /// reads once GitHub has it. Nil when none is loose.
    func remoteTrackingTip(of branch: String) -> String? { remoteTrackingRef(of: branch)?.tip }

    /// The same, with when it moved.
    func remoteTrackingRef(of branch: String) -> (tip: String, movedAt: Date)? {
        guard let commonDirectory else { return nil }
        let remotes = (commonDirectory as NSString).appendingPathComponent("refs/remotes")
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: remotes)) ?? []).map {
            ((remotes as NSString).appendingPathComponent($0) as NSString).appendingPathComponent(branch)
        }
        let modified = { (path: String) in
            (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        }
        guard let newest = files.compactMap({ path in modified(path).map { (path, $0) } }).max(by: { $0.1 < $1.1 }),
              let tip = ProjectMemory.readText(newest.0, limit: 128)?.trimmingCharacters(in: .whitespacesAndNewlines),
              [40, 64].contains(tip.count), tip.allSatisfy(\.isHexDigit)
        else { return nil }
        return (tip, newest.1)
    }

    private struct LayoutCacheEntry: Sendable {
        let dotGitStamp: FileStamp?
        let commondirStamp: FileStamp?
        let layout: GitRepositoryLayout
    }

    private static let layoutCache = OSAllocatedUnfairLock(initialState: [String: LayoutCacheEntry]())

    static func resolve(worktreeRoot: String) -> GitRepositoryLayout {
        let dotGitRaw = (worktreeRoot as NSString).appendingPathComponent(".git")
        var dotGitInfo = stat()
        let hasDotGit = lstat(dotGitRaw, &dotGitInfo) == 0
        let dotGitStamp = hasDotGit ? FileStamp(dotGitInfo) : nil
        if let cached = layoutCache.withLock({ $0[worktreeRoot] }), cached.dotGitStamp == dotGitStamp {
            if let gitDir = cached.layout.gitDirectory, gitDir != cached.layout.commonDirectory {
                let cdStamp = FileStamp(following: gitDir + "/commondir")
                if cdStamp == cached.commondirStamp { return cached.layout }
            } else {
                return cached.layout
            }
        }
        let root = canonicalPath(worktreeRoot)
        let dotGit = (root as NSString).appendingPathComponent(".git")
        var isDirectory: ObjCBool = false
        let resolved: GitRepositoryLayout
        var commondirStamp: FileStamp?
        if !FileManager.default.fileExists(atPath: dotGit, isDirectory: &isDirectory) {
            resolved = GitRepositoryLayout(worktreeRoot: root, gitDirectory: nil, commonDirectory: nil)
        } else if isDirectory.boolValue {
            let gitDirectory = canonicalPath(dotGit)
            resolved = GitRepositoryLayout(worktreeRoot: root, gitDirectory: gitDirectory, commonDirectory: gitDirectory)
        } else if let gitDirectory = referencedPath(in: dotGit, prefix: "gitdir:", relativeTo: root) {
            let commondirPath = (gitDirectory as NSString).appendingPathComponent("commondir")
            commondirStamp = FileStamp(following: commondirPath)
            let commonDirectory = referencedPath(in: commondirPath, prefix: nil, relativeTo: gitDirectory) ?? gitDirectory
            resolved = GitRepositoryLayout(worktreeRoot: root, gitDirectory: gitDirectory, commonDirectory: commonDirectory)
        } else {
            resolved = GitRepositoryLayout(worktreeRoot: root, gitDirectory: nil, commonDirectory: nil)
        }
        if !hasDotGit || (dotGitInfo.st_mode & S_IFMT) != S_IFLNK {
            let entry = LayoutCacheEntry(dotGitStamp: dotGitStamp, commondirStamp: commondirStamp, layout: resolved)
            layoutCache.withLock { cache in
                if cache.count >= 256 { cache.removeAll(keepingCapacity: true) }
                cache[worktreeRoot] = entry
                cache[root] = entry
            }
        }
        return resolved
    }

    /// Roots FSEvents must watch. A git directory nested in the working
    /// tree (plain checkout) or in the common directory (linked worktree)
    /// is already covered by that recursive watch.
    var watchedPaths: [String] {
        var paths = [worktreeRoot]
        for directory in [commonDirectory, gitDirectory].compactMap({ $0 })
        where !paths.contains(where: { Self.relativePath(directory, in: $0) != nil }) {
            paths.append(directory)
        }
        return paths
    }

    /// Classify one event path. `nil` means the event cannot change this
    /// checkout's git context (object writes, reflogs, other worktrees'
    /// HEAD/index, other branches' refs, lock files) or is written by git's
    /// own reads (fsmonitor/watchman cookies), which would otherwise make
    /// every read schedule the next one.
    func classify(_ path: String, branch: String?) -> GitRepositoryChange? {
        if (path as NSString).lastPathComponent.hasPrefix(".watchman-cookie-") { return nil }
        if let gitDirectory, let entry = Self.relativePath(path, in: gitDirectory) {
            let isShared = gitDirectory == commonDirectory
            return Self.classifyGitEntry(entry, branch: branch, ownsCheckout: true, ownsSharedState: isShared)
        }
        if let commonDirectory, let entry = Self.relativePath(path, in: commonDirectory) {
            return Self.classifyGitEntry(entry, branch: branch, ownsCheckout: false, ownsSharedState: true)
        }
        return .worktree
    }

    private static func classifyGitEntry(
        _ entry: String,
        branch: String?,
        ownsCheckout: Bool,
        ownsSharedState: Bool
    ) -> GitRepositoryChange? {
        if entry.isEmpty { return .metadata }
        if entry.hasSuffix(".lock") { return nil }
        let components = entry.split(separator: "/", omittingEmptySubsequences: true)
        guard let first = components.first else { return .metadata }
        if first.hasPrefix("fsmonitor--daemon") { return nil }
        switch first {
        case "objects", "logs", "hooks", "lfs", "modules", "worktrees",
             "FETCH_HEAD", "ORIG_HEAD", "COMMIT_EDITMSG", "gc.log", "gc.pid":
            return nil
        case "refs":
            guard ownsSharedState else { return nil }
            return classifyRef(components, branch: branch)
        case "packed-refs", "config", "info":
            return ownsSharedState ? .metadata : nil
        default:
            // HEAD, index, config.worktree, rebase/merge state: private to
            // the checkout that owns this git dir.
            return ownsCheckout ? .metadata : nil
        }
    }

    private static func classifyRef(_ components: [Substring], branch: String?) -> GitRepositoryChange? {
        // `symbolic-ref --short` says "heads/main" when a tag is also named
        // "main": accept both spellings of the checked-out branch.
        func isBranch(_ name: [Substring]) -> Bool {
            guard let branch else { return false }
            let joined = name.joined(separator: "/")
            return joined == branch || "heads/" + joined == branch
        }
        guard components.count > 2 else {
            // A bare `refs` or `refs/heads` directory event may hide a
            // branch update.
            return components.count == 1 || components[1] == "heads" ? .metadata : nil
        }
        switch components[1] {
        case "heads":
            return branch == nil || isBranch(Array(components.dropFirst(2))) ? .metadata : nil
        case "remotes":
            // refs/remotes/<remote>/<branch>; tags, notes and other
            // branches never matter.
            return components.count > 3 && isBranch(Array(components.dropFirst(3))) ? .remoteBranch : nil
        default:
            return nil
        }
    }

    /// realpath(3), not `resolvingSymlinksInPath`: Foundation strips the
    /// `/private` prefix that FSEvents reports (`/tmp` → `/private/tmp`).
    static func canonicalPath(_ path: String) -> String {
        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        guard let resolved = realpath(standardized, nil) else { return standardized }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Path of `path` relative to `directory`, or nil when it lies outside.
    static func relativePath(_ path: String, in directory: String) -> String? {
        guard path.hasPrefix(directory) else { return nil }
        let remainder = path.dropFirst(directory.count)
        if remainder.isEmpty { return "" }
        guard remainder.hasPrefix("/") else { return nil }
        return String(remainder.dropFirst())
    }

    private static func referencedPath(in file: String, prefix: String?, relativeTo base: String) -> String? {
        guard let contents = ProjectMemory.readText(file, limit: 64 * 1024) else { return nil }
        let line = contents.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let value: Substring
        if let prefix {
            guard line.hasPrefix(prefix) else { return nil }
            value = line.dropFirst(prefix.count)
        } else {
            value = Substring(line)
        }
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        let absolute = trimmed.hasPrefix("/") ? trimmed : (base as NSString).appendingPathComponent(trimmed)
        return canonicalPath(absolute)
    }
}

/// FSEvents stream over one repository layout. Canonical watched paths share
/// one underlying `FSEventStreamRef` running on a dedicated background serial
/// queue; batches are classified off the main thread and only matching changes
/// dispatch to `@MainActor`.
@MainActor
final class GitRepositoryWatcher {
    let layout: GitRepositoryLayout
    var branch: String? {
        didSet {
            guard branch != oldValue else { return }
            for subscription in subscriptions {
                subscription.box.updateBranch(branch, for: subscription.id)
            }
        }
    }
    private let onChange: @MainActor (GitRepositoryChange) -> Void
    private var subscriptions: [SharedStreamPool.Subscription] = []
    private var isStopped = false

    /// Rescans, dropped events and a volume mounted or unmounted below all
    /// mean "assume anything changed".
    private nonisolated static let rescanFlags = FSEventStreamEventFlags(
        kFSEventStreamEventFlagMustScanSubDirs
            | kFSEventStreamEventFlagUserDropped
            | kFSEventStreamEventFlagKernelDropped
            | kFSEventStreamEventFlagMount
            | kFSEventStreamEventFlagUnmount
    )

    /// At the checkout's own path: it was renamed, moved or deleted, and
    /// its branch is to read again as after a change to git's files.
    private nonisolated static let movedOrRemovedFlags = FSEventStreamEventFlags(
        kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemRemoved
    )

    init?(
        layout: GitRepositoryLayout,
        branch: String?,
        latency: CFTimeInterval = 0.3,
        onChange: @escaping @MainActor (GitRepositoryChange) -> Void
    ) {
        self.layout = layout
        self.branch = branch
        self.onChange = onChange

        let paths = layout.watchedPaths
        guard !paths.isEmpty else { return nil }
        var acquired: [SharedStreamPool.Subscription] = []
        acquired.reserveCapacity(paths.count)
        let deliver: @Sendable (Bool, GitRepositoryChange?) -> Void = { [weak self] remoteMoved, strongest in
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isStopped else { return }
                if remoteMoved { self.onChange(.remoteBranch) }
                if let strongest { self.onChange(strongest) }
            }
        }
        for path in paths {
            guard let sub = SharedStreamPool.shared.subscribe(
                path: path,
                latency: latency,
                layout: layout,
                branch: branch,
                deliver: deliver
            ) else {
                for existing in acquired { SharedStreamPool.shared.unsubscribe(existing) }
                return nil
            }
            acquired.append(sub)
        }
        self.subscriptions = acquired
    }

    func stop() {
        guard !isStopped else { return }
        isStopped = true
        let active = subscriptions
        subscriptions.removeAll()
        for sub in active {
            SharedStreamPool.shared.unsubscribe(sub)
        }
    }

    nonisolated static func change(
        for path: String,
        flags: FSEventStreamEventFlags,
        layout: GitRepositoryLayout,
        branch: String?
    ) -> GitRepositoryChange? {
        if flags & FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone) != 0 { return nil }
        if flags & rescanFlags != 0 { return .metadata }
        if flags & movedOrRemovedFlags != 0, path == layout.worktreeRoot { return .metadata }
        return layout.classify(path, branch: branch)
    }

    nonisolated fileprivate static func classifyBatch(
        paths: [String],
        flags: UnsafePointer<FSEventStreamEventFlags>,
        count: Int,
        layout: GitRepositoryLayout,
        branch: String?
    ) -> (remoteMoved: Bool, strongest: GitRepositoryChange?) {
        var strongest: GitRepositoryChange?
        var remoteBranchMoved = false
        let limit = min(paths.count, count)
        for index in 0..<limit {
            switch change(for: paths[index], flags: flags[index], layout: layout, branch: branch) {
            case nil: continue
            case .remoteBranch: remoteBranchMoved = true
            case let change?: strongest = max(strongest ?? change, change)
            }
            if strongest == .metadata, remoteBranchMoved { break }
        }
        return (remoteBranchMoved, strongest)
    }
}

private final class SharedStreamBox: Sendable {
    struct Subscriber: Sendable {
        let layout: GitRepositoryLayout
        var branch: String?
        let deliver: @Sendable (Bool, GitRepositoryChange?) -> Void
    }

    private let subscribers = OSAllocatedUnfairLock(initialState: [UInt64: Subscriber]())

    func insert(_ subscriber: Subscriber, id: UInt64) {
        subscribers.withLock { $0[id] = subscriber }
    }

    func updateBranch(_ branch: String?, for id: UInt64) {
        subscribers.withLock { $0[id]?.branch = branch }
    }

    func remove(id: UInt64) -> Bool {
        subscribers.withLock { map in
            map.removeValue(forKey: id)
            return map.isEmpty
        }
    }

    func dispatch(paths: [String], flags: UnsafePointer<FSEventStreamEventFlags>, count: Int) {
        let snapshot = subscribers.withLock { Array($0.values) }
        for subscriber in snapshot {
            let outcome = GitRepositoryWatcher.classifyBatch(
                paths: paths,
                flags: flags,
                count: count,
                layout: subscriber.layout,
                branch: subscriber.branch
            )
            if outcome.remoteMoved || outcome.strongest != nil {
                subscriber.deliver(outcome.remoteMoved, outcome.strongest)
            }
        }
    }
}

@MainActor
private final class SharedStreamPool {
    static let shared = SharedStreamPool()

    private static let eventQueue = DispatchQueue(
        label: "nirux.git-fsevents",
        qos: .utility
    )

    struct Key: Hashable {
        let path: String
        let latencyMs: Int
    }

    struct Subscription {
        let key: Key
        let id: UInt64
        let box: SharedStreamBox
    }

    private struct Entry {
        let stream: FSEventStreamRef
        let box: SharedStreamBox
    }

    private var entries: [Key: Entry] = [:]
    private var nextID: UInt64 = 1

    func subscribe(
        path: String,
        latency: CFTimeInterval,
        layout: GitRepositoryLayout,
        branch: String?,
        deliver: @escaping @Sendable (Bool, GitRepositoryChange?) -> Void
    ) -> Subscription? {
        let key = Key(path: path, latencyMs: Int((latency * 1_000).rounded()))
        let id = nextID
        nextID &+= 1
        let subscriber = SharedStreamBox.Subscriber(layout: layout, branch: branch, deliver: deliver)
        if let existing = entries[key] {
            existing.box.insert(subscriber, id: id)
            return Subscription(key: key, id: id, box: existing.box)
        }
        let box = SharedStreamBox()
        box.insert(subscriber, id: id)
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(box).toOpaque(),
            retain: retainWatcher,
            release: releaseWatcher,
            copyDescription: nil
        )
        // Not kFSEventStreamCreateFlagWatchRoot: it keeps a descriptor on
        // every folder above each watched path, per stream, and every
        // process Nirux starts then pays for them all (the kernel closes
        // each one in the child). A folder above that moves sends nothing:
        // the sidebar's fallback poll sees it, Branch Review its next read.
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes
                | kFSEventStreamCreateFlagFileEvents
                | kFSEventStreamCreateFlagNoDefer
        )
        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            watcherCallback,
            &context,
            [path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            latency,
            flags
        ) else { return nil }
        FSEventStreamSetDispatchQueue(stream, Self.eventQueue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return nil
        }
        entries[key] = Entry(stream: stream, box: box)
        return Subscription(key: key, id: id, box: box)
    }

    func unsubscribe(_ subscription: Subscription) {
        let becameEmpty = subscription.box.remove(id: subscription.id)
        guard becameEmpty, let entry = entries[subscription.key], entry.box === subscription.box else { return }
        entries.removeValue(forKey: subscription.key)
        // On the stream's own queue, where its callbacks run: none can run
        // while it is freed. Its address crosses over, used there only.
        let address = UInt(bitPattern: entry.stream)
        Self.eventQueue.async {
            guard let stream = FSEventStreamRef(bitPattern: address) else { return }
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }
}

private func retainWatcher(_ info: UnsafeRawPointer?) -> UnsafeRawPointer? {
    guard let info else { return nil }
    _ = Unmanaged<AnyObject>.fromOpaque(info).retain()
    return info
}

private func releaseWatcher(_ info: UnsafeRawPointer?) {
    guard let info else { return }
    Unmanaged<AnyObject>.fromOpaque(info).release()
}

// swiftlint:disable:next function_parameter_count
private func watcherCallback(
    _ stream: ConstFSEventStreamRef,
    _ info: UnsafeMutableRawPointer?,
    _ count: Int,
    _ eventPaths: UnsafeMutableRawPointer,
    _ eventFlags: UnsafePointer<FSEventStreamEventFlags>,
    _ eventIds: UnsafePointer<FSEventStreamEventId>
) {
    guard let info, count > 0 else { return }
    let paths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue() as? [String] ?? []
    Unmanaged<SharedStreamBox>.fromOpaque(info).takeUnretainedValue()
        .dispatch(paths: paths, flags: eventFlags, count: count)
}
