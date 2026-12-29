import Foundation

/// Each pull request's follow-up (`PRFollowUp.Entry`), by URL, in
/// `pr-follow-up.json` in the state directory: its rounds outlive a
/// relaunch and a workspace opened again.
struct PRFollowUpStore: Codable, Equatable {
    var pullRequests: [String: PRFollowUp.Entry] = [:]
    /// The agents that wait for a GitHub Actions run, by its url.
    var runs: [String: [ChecksAsk]] = [:]
    /// By space: when its follow-up was turned on, where a pull request
    /// first seen since starts (`Entry.since`).
    var spacesOnSince: [String: TimeInterval] = [:]
    /// When this build's follow-up first ran: a space that never set the
    /// option counts as turned on then, so an upgrade doesn't sweep in
    /// every task's old feedback.
    var firstLaunchAt: TimeInterval?

    /// Where a space's follow-up starts: when it was turned on, else the
    /// first launch.
    func followedSince(space: String) -> TimeInterval? {
        spacesOnSince[space] ?? firstLaunchAt
    }

    /// Keeps `time` as the first launch, unless one is kept already.
    mutating func noteLaunch(at time: TimeInterval) {
        if firstLaunchAt == nil { firstLaunchAt = time }
    }

    /// An entry nothing changed for this long goes (`prune`), unless it
    /// holds a stop or its pull request is open in a workspace: it merged
    /// or closed while no workspace followed it. One read merged or closed
    /// goes at once (the shell's part).
    static let lifetime: TimeInterval = 30 * 24 * 60 * 60

    /// Changes the entry of `url` (a new one follows from `since`, else
    /// `now`), stamped `now` when that changed anything; returns whether
    /// it did, and so whether to save.
    @discardableResult
    mutating func update(
        _ url: String, now: TimeInterval, since: TimeInterval? = nil, _ change: (inout PRFollowUp.Entry) -> Void
    ) -> Bool {
        let before = pullRequests[url]
        var entry = before ?? PRFollowUp.Entry(since: since ?? now)
        change(&entry)
        guard entry != before else { return false }
        entry.updatedAt = now
        pullRequests[url] = entry
        return true
    }

    /// Everything an agent waits for, by the url of the pull request or run.
    var asked: [String: [ChecksAsk]] {
        pullRequests.mapValues(\.asks).merging(runs) { $0 + $1 }.filter { !$0.value.isEmpty }
    }

    mutating func end(_ ask: ChecksAsk, of url: String, now: TimeInterval) {
        if runs[url] != nil {
            runs[url]?.removeAll { $0 == ask }
            if runs[url]?.isEmpty == true { runs[url] = nil }
        } else {
            update(url, now: now) { $0.asks.removeAll { $0 == ask } }
        }
    }

    /// Drops the entries quiet for `lifetime`, but those holding a stop and
    /// those of `open` pull requests: a quiet one still followed keeps its
    /// rounds and the feedback it handed.
    mutating func prune(now: TimeInterval, keeping open: Set<String>) {
        pullRequests = pullRequests.filter { url, entry in
            entry.stop != nil || open.contains(url) || now - entry.updatedAt < Self.lifetime
        }
        runs = runs.filter { $0.value.contains { now - $0.askedAt < Self.lifetime } }
    }

    static let fileName = "pr-follow-up.json"
    static var url: URL { Persistence.stateDirectory.appendingPathComponent(fileName) }

    /// Empty for a missing or unreadable file.
    static func load(from url: URL = url) -> PRFollowUpStore {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(PRFollowUpStore.self, from: $0) } ?? PRFollowUpStore()
    }

    /// 0600: it lists the user's pull requests.
    func save(to url: URL = url) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        do {
            try PrivateFileWrite.write(encoder.encode(self), to: url)
        } catch {
            NiruxDebugLog.log("PRFollowUpStore: could not save \(url.path): \(error)")
        }
    }

    /// One entry another build wrote differently is dropped, not the file:
    /// the others keep their rounds.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        pullRequests = values.lenient(.pullRequests, [String: LenientValue<PRFollowUp.Entry>]()).compactMapValues(\.value)
        runs = values.lenient(.runs, [String: [LenientValue<ChecksAsk>]]()).mapValues { $0.compactMap(\.value) }.filter { !$0.value.isEmpty }
        spacesOnSince = values.lenient(.spacesOnSince, [:])
        firstLaunchAt = values.lenient(.firstLaunchAt, nil)
    }

    init() {}
}


/// A value decoded if it can be: one another build wrote differently
/// takes a default rather than failing the whole file.
struct LenientValue<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) throws {
        value = try? Value(from: decoder)
    }
}

extension KeyedDecodingContainer {
    /// The value at `key`, or `fallback` when it is missing or unreadable.
    func lenient<Value: Decodable>(_ key: Key, _ fallback: Value) -> Value {
        ((try? decodeIfPresent(LenientValue<Value>.self, forKey: key)) ?? nil)?.value ?? fallback
    }
}
