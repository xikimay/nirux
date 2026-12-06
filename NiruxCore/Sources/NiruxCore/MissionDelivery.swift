import Foundation

/// How a Mission message reaches its agent (docs/design/mission-delivery.md),
/// from the most to the least wanted.
public enum MissionTransport: Int, Comparable, CaseIterable, Sendable {
    /// The agent's own interface starts it, idle or mid-turn.
    case push
    /// A hook of the agent takes it from its `MissionMailbox`.
    case hook
    /// The agent's own queue starts it once its turn ends (`codex queue`).
    case queue
    /// Pasted into its prompt, then Enter.
    case typed

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

public enum MissionDeliveryPolicy {
    /// What carries a message to an agent `carriers` reach now: the most
    /// wanted, typing only when none other does. nil: it waits.
    public static func transport(carriers: Set<MissionTransport>, typingRefused: Bool) -> MissionTransport? {
        if let best = carriers.subtracting([.typed]).min() { return best }
        return carriers.contains(.typed) && !typingRefused ? .typed : nil
    }

    /// The next step for a message to an agent whose hook may wait on its
    /// conversation, from where its letter is (`MissionMailbox.places`).
    /// `recipient`: the conversation the agent runs now, if known;
    /// `ended`: the conversation of its claim runs nowhere any more;
    /// `sentTo`: the one a `tell` was sent to, posted nowhere else.
    public static func hookStep(
        place: MissionLetterPlace?, recipient: String?, ended: Bool, sentTo: String? = nil, isArmed: (String) -> Bool
    ) -> MissionHookStep {
        switch place {
        case .claimed?:
            return ended ? .release : .leave
        case .owed?:
            return .type
        case .waiting(let conversation)?:
            return conversation == recipient && isArmed(conversation) ? .leave : .retract(conversation)
        case nil:
            guard let recipient, sentTo == nil || sentTo == recipient, isArmed(recipient) else { return .type }
            return .post(recipient)
        }
    }
}

/// Where a Mission message's letter is.
public enum MissionLetterPlace: Equatable, Sendable {
    case waiting(conversation: String)
    case claimed(conversation: String, at: TimeInterval)
    /// Nirux took it back: typing carries it (`MissionMailbox.markTyped`).
    case owed(conversation: String)
}

/// See `MissionDeliveryPolicy.hookStep`.
public enum MissionHookStep: Equatable, Sendable {
    /// Its hook has it, or is about to.
    case leave
    /// Its claim's session ended before the turn that took it: drop the
    /// claim, then take the next step.
    case release
    /// Its waiter left that conversation: take it back, then take the next step.
    case retract(String)
    /// A waiter waits on that conversation.
    case post(String)
    /// No hook takes it: typing does.
    case type
}

/// Mission messages for a conversation's hook (a Claude session, a Codex
/// thread, an agy conversation), one folder each:
///
///     <root>/<conversation>/ids/<id>                   the letter is here
///     <root>/<conversation>/waiting/<id>.json          for its hook
///     <root>/<conversation>/claimed/<ms>-<id>.json     its hook took it
///     <root>/<conversation>/owed/<id>.json             Nirux took it back to type it
///
/// A letter moves only by rename(2), so the hook that claims it and Nirux,
/// taking it back, can't both have it; its id's marker, created exclusively,
/// keeps it from being posted twice until Nirux is done with it.
public struct MissionMailbox: Sendable {
    public struct Letter: Codable, Hashable, Sendable {
        public var id: String
        public var text: String
        public var postedAt: TimeInterval
        /// The size of its conversation's transcript when it was posted: a
        /// reader looks for it only past there.
        public var transcriptOffset: UInt64?

        public init(id: String, text: String, postedAt: TimeInterval, transcriptOffset: UInt64? = nil) {
            self.id = id
            self.text = text
            self.postedAt = postedAt
            self.transcriptOffset = transcriptOffset
        }
    }

    /// A letter a hook took, kept until Nirux records or frees it
    /// (`forget`): never swept.
    public struct Claim: Hashable, Sendable {
        public let conversation: String
        public let letter: Letter
        public let claimedAt: TimeInterval
        let file: URL
    }

    /// A letter Nirux took back and owes to typing (`markTyped`).
    public struct Owed: Hashable, Sendable {
        public let conversation: String
        public let letter: Letter
    }

    /// What `retract` found.
    public enum Retraction: Equatable, Sendable {
        /// Taken back: owed to typing (`owed`) until `markTyped`.
        case retracted
        /// A hook has it.
        case claimed
        /// Nothing of that id: never posted, posted and failed, or done with.
        case unknown
    }

    /// Typed Missions give up after a day: so do the letters no hook took (`sweep`).
    public static let lifetime: TimeInterval = 86_400
    /// A draft or a marker with no letter this old is a crash's.
    public static let leftoverAge: TimeInterval = 60

    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    /// Leaves `letter` for `conversation`'s hook. False: a letter of that id
    /// is there already, waiting, claimed or owed. Throws with nothing left
    /// behind, for Nirux to type it.
    @discardableResult
    public func post(_ letter: Letter, to conversation: String, now: TimeInterval = Date().timeIntervalSince1970) throws -> Bool {
        try Self.requireName(letter.id)
        let marker = try folder(.ids, of: conversation).appendingPathComponent(letter.id)
        guard try Self.mark(marker) || (place(of: letter.id, in: conversation) == nil
            && Self.age(of: marker, now: now) >= Self.leftoverAge && (try? FileManager.default.removeItem(at: marker)) != nil
            && Self.mark(marker))
        else { return false }
        do {
            let manager = FileManager.default
            let waiting = try folder(.waiting, of: conversation)
            try manager.createDirectory(at: drafts, withIntermediateDirectories: true)
            try manager.createDirectory(at: waiting, withIntermediateDirectories: true)
            let draft = drafts.appendingPathComponent(UUID().uuidString)
            defer { try? manager.removeItem(at: draft) }
            try JSONEncoder().encode(letter).write(to: draft)
            let code = Self.move(draft, to: waiting.appendingPathComponent("\(letter.id).json"))
            guard code == 0 else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
            return true
        } catch {
            try? FileManager.default.removeItem(at: marker)
            throw error
        }
    }

    /// The letters waiting for `conversation`, oldest first, left in place.
    public func waiting(for conversation: String) -> [Letter] {
        guard let folder = try? folder(.waiting, of: conversation) else { return [] }
        return Self.oldestFirst(Self.names(in: folder).compactMap { Self.letter(at: folder.appendingPathComponent($0)) })
    }

    /// Takes the letters waiting for `conversation`, oldest first: each one
    /// only this call gets. One it can't read stays, for Nirux to type.
    public func claim(_ conversation: String, at time: TimeInterval) -> [Letter] {
        guard let waiting = try? folder(.waiting, of: conversation), let claimed = try? folder(.claimed, of: conversation) else { return [] }
        let names = Self.names(in: waiting)
        guard !names.isEmpty, (try? FileManager.default.createDirectory(at: claimed, withIntermediateDirectories: true)) != nil
        else { return [] }
        return Self.oldestFirst(names.compactMap { name in
            let source = waiting.appendingPathComponent(name)
            guard let letter = Self.letter(at: source),
                  Self.move(source, to: claimed.appendingPathComponent("\(Self.stamp(time))-\(name)")) == 0
            else { return nil }
            return letter
        })
    }

    /// Takes the letter `id` back from `conversation`, for Nirux to type
    /// it. A letter taken back earlier and not typed yet is still `.retracted`.
    /// Any other failure throws, so a disk error never reads as a hook's.
    public func retract(_ id: String, from conversation: String) throws -> Retraction {
        try Self.requireName(id)
        let waiting = try folder(.waiting, of: conversation).appendingPathComponent("\(id).json")
        let owed = try folder(.owed, of: conversation)
        if FileManager.default.fileExists(atPath: waiting.path) {
            try FileManager.default.createDirectory(at: owed, withIntermediateDirectories: true)
        }
        switch Self.move(waiting, to: owed.appendingPathComponent("\(id).json")) {
        case 0: return .retracted
        case ENOENT:
            switch place(of: id, in: conversation) {
            case .owed?: return .retracted
            case .claimed?: return .claimed
            case .waiting?, .ids?, nil: return .unknown
            }
        case let code: throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    /// The letters Nirux took back and hasn't typed yet, oldest first.
    public func owed() -> [Owed] {
        conversations().flatMap { conversation -> [Owed] in
            guard let folder = try? folder(.owed, of: conversation) else { return [] }
            return Self.oldestFirst(Self.names(in: folder).compactMap { Self.letter(at: folder.appendingPathComponent($0)) })
                .map { Owed(conversation: conversation, letter: $0) }
        }
        .sorted { ($0.letter.postedAt, $0.conversation, $0.letter.id) < ($1.letter.postedAt, $1.conversation, $1.letter.id) }
    }

    /// Nirux typed the letter `id` it took back: done with it.
    public func markTyped(_ id: String, in conversation: String) throws {
        try Self.requireName(id)
        try Self.remove(try folder(.owed, of: conversation).appendingPathComponent("\(id).json"))
        try Self.remove(try folder(.ids, of: conversation).appendingPathComponent(id))
    }

    /// The letters hooks took that Nirux hasn't recorded yet, oldest claim first.
    public func claims() -> [Claim] {
        let decoder = JSONDecoder()
        return conversations().compactMap { try? folder(.claimed, of: $0) }.flatMap { folder -> [Claim] in
            let conversation = folder.deletingLastPathComponent().lastPathComponent
            return Self.names(in: folder).compactMap { name in
                let file = folder.appendingPathComponent(name)
                guard let stamp = Self.claimedStamp(of: name), let letter = Self.letter(at: file, decoder: decoder) else { return nil }
                return Claim(conversation: conversation, letter: letter, claimedAt: stamp / 1000, file: file)
            }
        }
        .sorted {
            ($0.claimedAt, $0.letter.postedAt, $0.conversation, $0.letter.id) < ($1.claimedAt, $1.letter.postedAt, $1.conversation, $1.letter.id)
        }
    }

    /// Drops a claim Nirux recorded: done with it.
    public func forget(_ claim: Claim) throws {
        try Self.remove(claim.file)
        try Self.remove(try folder(.ids, of: claim.conversation).appendingPathComponent(claim.letter.id))
    }

    /// Where each letter waits, was claimed or is owed, by its id.
    public func places() -> [String: MissionLetterPlace] {
        var places: [String: MissionLetterPlace] = [:]
        var claimedEntries: [(stamp: Double, conversation: String, id: String)] = []
        for conversation in conversations() {
            if let waiting = try? folder(.waiting, of: conversation) {
                let place = MissionLetterPlace.waiting(conversation: conversation)
                for name in Self.names(in: waiting) { places[String(name.dropLast(5))] = place }
            }
            if let owed = try? folder(.owed, of: conversation) {
                let place = MissionLetterPlace.owed(conversation: conversation)
                for name in Self.names(in: owed) { places[String(name.dropLast(5))] = place }
            }
            if let claimed = try? folder(.claimed, of: conversation) {
                for name in Self.names(in: claimed) {
                    guard let (stamp, id) = Self.claimedParts(of: name) else { continue }
                    claimedEntries.append((stamp, conversation, id))
                }
            }
        }
        for entry in claimedEntries.sorted(by: { ($0.stamp, $0.conversation, $0.id) < ($1.stamp, $1.conversation, $1.id) }) {
            places[entry.id] = .claimed(conversation: entry.conversation, at: entry.stamp / 1000)
        }
        return places
    }

    /// A hook waiting on a conversation's letters: one at a time per
    /// conversation, holding its lock while it lives (`isArmed`).
    public final class Waiter: Sendable {
        let descriptor: Int32

        init(descriptor: Int32) {
            self.descriptor = descriptor
        }

        deinit {
            close(descriptor)
        }
    }

    /// `conversation`'s waiter, or nil while another one waits there.
    /// `isArmed` takes the lock for an instant: a few tries ride it out.
    public func arm(_ conversation: String) throws -> Waiter? {
        let lock = try lockFile(of: conversation)
        for attempt in 1...5 {
            try FileManager.default.createDirectory(at: try folder(.waiting, of: conversation), withIntermediateDirectories: true)
            let descriptor = open(lock.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            // Still the file at its path: `prune` may have removed the one it opened.
            if flock(descriptor, LOCK_EX | LOCK_NB) == 0, Self.isFile(descriptor, at: lock.path) { return Waiter(descriptor: descriptor) }
            close(descriptor)
            if attempt < 5 { usleep(20_000) }
        }
        return nil
    }

    /// Marks `conversation` as the one `process` runs now: a waiter on its
    /// earlier one leaves (`letters`), as after `/clear`.
    public func noteRunning(_ conversation: String, in process: pid_t) throws {
        try Self.requireName(conversation)
        try FileManager.default.createDirectory(at: processes, withIntermediateDirectories: true)
        try Data(conversation.utf8).write(to: processes.appendingPathComponent(String(process)), options: .atomic)
    }

    /// The conversation `process` runs, as its last waiter noted it.
    public func running(in process: pid_t) -> String? {
        (try? Data(contentsOf: processes.appendingPathComponent(String(process)))).flatMap { String(data: $0, encoding: .utf8) }
    }

    /// The processes alive, stopped ones too, whose last waiter noted they run
    /// `conversation`.
    public func processes(running conversation: String) -> [pid_t] {
        ((try? FileManager.default.contentsOfDirectory(atPath: processes.path)) ?? []).compactMap { name in
            guard let process = pid_t(name), running(in: process) == conversation, kill(process, 0) == 0 || errno == EPERM else { return nil }
            return process
        }
    }

    /// Notes where `conversation`'s agent keeps its transcript, for Nirux to
    /// see whether a claimed letter reached the model (`transcript(of:)`).
    public func noteTranscript(_ path: String, of conversation: String) throws {
        try Self.requireName(conversation)
        let note = root.appendingPathComponent(conversation, isDirectory: true).appendingPathComponent("transcript")
        try FileManager.default.createDirectory(at: note.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(path.utf8).write(to: note, options: .atomic)
    }

    public func transcript(of conversation: String) -> String? {
        guard Self.isName(conversation) else { return nil }
        let note = root.appendingPathComponent(conversation, isDirectory: true).appendingPathComponent("transcript")
        return (try? Data(contentsOf: note)).flatMap { String(data: $0, encoding: .utf8) }
    }

    /// Whether a waiter waits on `conversation` now.
    public func isArmed(_ conversation: String) -> Bool {
        guard let lock = try? lockFile(of: conversation) else { return false }
        let descriptor = open(lock.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        return flock(descriptor, LOCK_SH | LOCK_NB) != 0 && errno == EWOULDBLOCK
    }

    /// Claims `conversation`'s letters once there are any, waiting while
    /// `parent` runs it (`noteRunning`), until `deadline`; empty when it
    /// stopped first.
    public func letters(for conversation: String, whileRunning parent: pid_t, until deadline: Date) -> [Letter] {
        guard let waiting = try? folder(.waiting, of: conversation),
              (try? FileManager.default.createDirectory(at: waiting, withIntermediateDirectories: true)) != nil,
              (try? FileManager.default.createDirectory(at: processes, withIntermediateDirectories: true)) != nil
        else { return [] }
        let queue = kqueue()
        guard queue >= 0 else { return [] }
        defer { close(queue) }
        let watched = [waiting, processes].map { open($0.path, O_EVTONLY | O_CLOEXEC) }
        defer { watched.filter { $0 >= 0 }.forEach { close($0) } }
        guard watched.allSatisfy({ $0 >= 0 }) else { return [] }
        var changes = watched.map {
            kevent(ident: UInt($0), filter: Int16(EVFILT_VNODE), flags: UInt16(EV_ADD | EV_CLEAR), fflags: UInt32(NOTE_WRITE), data: 0, udata: nil)
        } + [kevent(ident: UInt(parent), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT), fflags: UInt32(NOTE_EXIT), data: 0, udata: nil)]
        // ESRCH: the parent is gone already.
        guard kevent(queue, &changes, Int32(changes.count), nil, 0, nil) == 0 else { return [] }
        while running(in: parent).map({ $0 == conversation }) ?? true {
            let letters = claim(conversation, at: Date().timeIntervalSince1970)
            let left = deadline.timeIntervalSinceNow
            guard letters.isEmpty, left > 0 else { return letters }
            let wait = min(left, 60)
            var timeout = timespec(tv_sec: Int(wait), tv_nsec: Int((wait - wait.rounded(.down)) * 1e9))
            var event = kevent()
            let count = kevent(queue, nil, 0, &event, 1, &timeout)
            if count < 0, errno != EINTR { return [] }
            if count > 0, event.filter == Int16(EVFILT_PROC) { return [] }
        }
        return []
    }

    /// Drops the letters waiting or owed `lifetime` after they were posted,
    /// then what a crash left `leftoverAge` ago (a draft, a marker with no
    /// letter), and the folders left empty. Never a claim, which Nirux
    /// settles, and an answer claimed but unrecorded would go again.
    public func sweep(now: TimeInterval) {
        let manager = FileManager.default
        let expired = now - Self.lifetime
        let decoder = JSONDecoder()
        for conversation in conversations() {
            guard let waiting = try? folder(.waiting, of: conversation), let owed = try? folder(.owed, of: conversation),
                  let claimed = try? folder(.claimed, of: conversation),
                  let markers = try? folder(.ids, of: conversation) else { continue }
            var activeIDs = Set<String>()
            for name in Self.names(in: waiting) {
                let id = String(name.dropLast(5))
                if Self.postedAt(waiting.appendingPathComponent(name), decoder: decoder) < expired {
                    // Out of reach first: a hook may be claiming it.
                    let taken = drafts.appendingPathComponent(UUID().uuidString)
                    guard (try? manager.createDirectory(at: drafts, withIntermediateDirectories: true)) != nil,
                          Self.move(waiting.appendingPathComponent(name), to: taken) == 0 else {
                        activeIDs.insert(id)
                        continue
                    }
                    try? manager.removeItem(at: taken)
                    try? manager.removeItem(at: markers.appendingPathComponent(id))
                } else {
                    activeIDs.insert(id)
                }
            }
            for name in Self.names(in: owed) {
                let id = String(name.dropLast(5))
                if Self.postedAt(owed.appendingPathComponent(name), decoder: decoder) < expired {
                    try? markTyped(id, in: conversation)
                } else {
                    activeIDs.insert(id)
                }
            }
            for name in Self.names(in: claimed) {
                if let (_, id) = Self.claimedParts(of: name) { activeIDs.insert(id) }
            }
            for entry in PosixDirectory.list(markers.path) where !activeIDs.contains(entry.name) {
                let markerURL = markers.appendingPathComponent(entry.name)
                if place(of: entry.name, in: conversation) == nil && Self.age(of: markerURL, now: now) >= Self.leftoverAge {
                    try? manager.removeItem(at: markerURL)
                }
            }
            // rmdir(2) leaves a folder something just went into.
            for state in [State.waiting, .claimed, .owed, .ids] { rmdir((try? folder(state, of: conversation))?.path ?? "") }
            dropNotes(of: conversation)
            rmdir(root.appendingPathComponent(conversation, isDirectory: true).path)
        }
        for name in (try? manager.contentsOfDirectory(atPath: processes.path)) ?? [] {
            guard let process = pid_t(name), kill(process, 0) != 0, errno == ESRCH else { continue }
            try? manager.removeItem(at: processes.appendingPathComponent(name))
        }
        for name in (try? manager.contentsOfDirectory(atPath: drafts.path)) ?? []
        where Self.age(of: drafts.appendingPathComponent(name), now: now) >= Self.leftoverAge {
            try? manager.removeItem(at: drafts.appendingPathComponent(name))
        }
    }

    /// A conversation or letter id that could leave its folder.
    public struct InvalidName: Error, Equatable {
        public let name: String
    }

    private enum State: String {
        case waiting, claimed, owed, ids
    }

    private var drafts: URL { root.appendingPathComponent(".drafts", isDirectory: true) }
    private var processes: URL { root.appendingPathComponent(".processes", isDirectory: true) }

    /// The transcript note and the waiter's lock of a conversation that has
    /// nothing else left, while no waiter holds it: `arm` checks it holds
    /// the file at its path, so one arming meanwhile starts over.
    private func dropNotes(of conversation: String) {
        let folder = root.appendingPathComponent(conversation, isDirectory: true)
        guard let lock = try? lockFile(of: conversation),
              Set((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).isSubset(of: ["waiter.lock", "transcript"])
        else { return }
        let descriptor = open(lock.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { return }
        unlink(folder.appendingPathComponent("transcript").path)
        unlink(lock.path)
    }

    private func lockFile(of conversation: String) throws -> URL {
        try Self.requireName(conversation)
        return root.appendingPathComponent(conversation, isDirectory: true).appendingPathComponent("waiter.lock")
    }

    private func folder(_ state: State, of conversation: String) throws -> URL {
        try Self.requireName(conversation)
        return root.appendingPathComponent(conversation, isDirectory: true).appendingPathComponent(state.rawValue, isDirectory: true)
    }

    private func conversations() -> [String] {
        PosixDirectory.list(root.path).compactMap { Self.isName($0.name) ? $0.name : nil }
    }

    /// Where the letter `id` is in `conversation`, if anywhere.
    private func place(of id: String, in conversation: String) -> State? {
        let file = "\(id).json"
        if let waiting = try? folder(.waiting, of: conversation), Self.names(in: waiting).contains(file) { return .waiting }
        if let owed = try? folder(.owed, of: conversation), Self.names(in: owed).contains(file) { return .owed }
        if let claimed = try? folder(.claimed, of: conversation),
           Self.names(in: claimed).contains(where: { Self.claimedStamp(of: $0) != nil && $0.split(separator: "-", maxSplits: 1).last == file[...] }) {
            return .claimed
        }
        return nil
    }

    private static func requireName(_ text: String) throws {
        guard isName(text) else { throw InvalidName(name: text) }
    }

    /// A session, thread or conversation id, or a Mission event's: a file
    /// name that can't climb out of its folder.
    static func isName(_ text: String) -> Bool {
        var copy = text
        return copy.withUTF8 { buf in
            guard let first = buf.first, first != 0x2E, buf.count <= 128 else { return false }
            for b in buf {
                let ok = (b >= 0x30 && b <= 0x39)
                    || (b >= 0x41 && b <= 0x5A)
                    || (b >= 0x61 && b <= 0x7A)
                    || b == 0x2D || b == 0x5F || b == 0x2E
                if !ok { return false }
            }
            return true
        }
    }

    private static func oldestFirst(_ letters: [Letter]) -> [Letter] {
        letters.sorted { ($0.postedAt, $0.id) < ($1.postedAt, $1.id) }
    }

    /// Milliseconds.
    private static func stamp(_ time: TimeInterval) -> String {
        String(time.isFinite ? Int64(min(max(0, time * 1000), 1e15).rounded()) : 0)
    }

    /// The milliseconds a claimed letter's name starts with.
    private static func claimedStamp(of name: String) -> Double? {
        guard let dash = name.firstIndex(of: "-") else { return nil }
        return Double(name[..<dash])
    }

    private static func claimedParts(of name: String) -> (stamp: Double, id: String)? {
        guard name.hasSuffix(".json"),
              let dash = name.firstIndex(of: "-"),
              let stamp = Double(name[..<dash])
        else { return nil }
        let idStart = name.index(after: dash)
        let idEnd = name.index(name.endIndex, offsetBy: -5)
        guard idStart < idEnd else { return nil }
        return (stamp, String(name[idStart..<idEnd]))
    }

    /// Creates `marker` unless it exists: false then.
    private static func mark(_ marker: URL) throws -> Bool {
        try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
        let descriptor = open(marker.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            guard errno == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            return false
        }
        close(descriptor)
        return true
    }

    private static func isFile(_ descriptor: Int32, at path: String) -> Bool {
        var opened = stat(), named = stat()
        return fstat(descriptor, &opened) == 0 && stat(path, &named) == 0 && opened.st_ino == named.st_ino && opened.st_dev == named.st_dev
    }

    /// rename(2) that leaves an existing `destination` alone: 0, or the errno.
    private static func move(_ source: URL, to destination: URL) -> Int32 {
        renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
    }

    /// Removes `file`; one already gone is fine.
    private static func remove(_ file: URL) throws {
        guard unlink(file.path) == 0 || errno == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    private static func age(of file: URL, now: TimeInterval) -> TimeInterval {
        now - (FileStatus(file.path)?.modifiedAt ?? now)
    }

    /// When a letter was posted; an unreadable one, when it was written.
    private static func postedAt(_ file: URL, decoder: JSONDecoder = JSONDecoder()) -> TimeInterval {
        letter(at: file, decoder: decoder)?.postedAt ?? FileStatus(file.path)?.modifiedAt ?? 0
    }

    private static func names(in folder: URL) -> [String] {
        PosixDirectory.list(folder.path).compactMap { $0.name.hasSuffix(".json") ? $0.name : nil }
    }

    private static func letter(at file: URL, decoder: JSONDecoder = JSONDecoder()) -> Letter? {
        (try? Data(contentsOf: file)).flatMap { try? decoder.decode(Letter.self, from: $0) }
    }
}