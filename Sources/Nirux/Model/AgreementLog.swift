import Foundation
import NiruxCore
import os

/// Each space's `Agreement.Line`s, `agreements.jsonl` beside its brief. They
/// never leave this Mac.
final class AgreementLog: Sendable {
    static let shared = AgreementLog()
    /// The longest a write holds back the message it is about.
    static let patience: TimeInterval = 0.1
    /// How late a message sent from elsewhere may be noted
    /// (`PtySession.readTranscriptPrompts`): a verdict on what is younger is
    /// shown, not kept.
    static let settling: TimeInterval = 60

    let lines: SpaceLog<Agreement.Line>

    init(maxFileBytes: Int = 16 << 20) {
        lines = SpaceLog(fileName: "agreements.jsonl", keptDays: 90, maxFileBytes: maxFileBytes) { $0.at }
    }

    private struct Held: Sendable {
        let line: Agreement.Line
        let spaceID: String
        let stateDirectory: URL
    }

    /// What the disk hasn't taken, oldest first. Changed on `lines.queue` only.
    private let held = OSAllocatedUnfairLock(initialState: [Held]())
    /// The ids of the acts this Nirux began and didn't end. As `held`.
    private let underway = OSAllocatedUnfairLock(initialState: Set<String>())

    /// Written when it returns, unless the disk refuses it or takes longer
    /// than `patience`: it still counts then, and is written later.
    func write(_ new: [Agreement.Line], spaceID: String, stateDirectory: URL = Persistence.stateDirectory) {
        let work = DispatchWorkItem(qos: .userInteractive, flags: .enforceQoS) { [self] in
            held.withLock { $0 += new.map { Held(line: $0, spaceID: spaceID, stateDirectory: stateDirectory) } }
            for case .act(let act) in new {
                underway.withLock { if act.state == .underway { $0.insert(act.id) } else { $0.remove(act.id) } }
            }
            writeHeld()
        }
        lines.queue.async(execute: work)
        _ = work.wait(timeout: .now() + Self.patience)
    }

    func retry() {
        guard held.withLock({ !$0.isEmpty }) else { return }
        lines.queue.async { [self] in writeHeld() }
    }

    /// A deleted space's messages go with it, those the disk hasn't taken too;
    /// its tasks go on in `heir`.
    func forget(
        spaceID: String, heir: String, at now: TimeInterval = Date().timeIntervalSince1970, stateDirectory: URL = Persistence.stateDirectory
    ) {
        lines.queue.sync { held.withLock { $0.removeAll { $0.spaceID == spaceID } } }
        write([.gap(at: now)], spaceID: heir, stateDirectory: stateDirectory)
    }

    /// As Nirux quits: what was noted is on disk, or the disk refused it again.
    func flush() { lines.queue.sync { writeHeld() } }

    /// Trims the spaces' logs, and starts those that have none.
    func begin(
        spaceIDs: [String], at now: TimeInterval = Date().timeIntervalSince1970, stateDirectory: URL = Persistence.stateDirectory
    ) {
        lines.queue.async { [self] in
            for spaceID in spaceIDs {
                lines.trim(spaceID: spaceID, now: now, stateDirectory: stateDirectory)
                guard lines.size(spaceID: spaceID, stateDirectory: stateDirectory) == 0 else { continue }
                lines.append(.began(at: now), spaceID: spaceID, stateDirectory: stateDirectory, trims: false)
            }
        }
    }

    /// The log with the verdicts on Nirux's own acts and on `merges` added, and
    /// that `repositories` were read whole, as of `now`. `isWhole`: no merge is
    /// missing. Until then one may have taken an act's yes: the act's verdict
    /// is shown, not kept. `others`: the other spaces. Off the main thread.
    func judge(
        _ merges: [Agreement.Merge], read repositories: [String], isWhole: Bool, spaceID: String, others: [String], at now: TimeInterval,
        stateDirectory: URL = Persistence.stateDirectory
    ) -> Agreement.Log {
        lines.queue.sync {
            var log = load(spaceID: spaceID, others: others, stateDirectory: stateDirectory)
            let kept = log.judge(merges, underway: underway.withLock { $0 }, at: now).filter { verdict in
                guard verdict.subject.at <= now - Self.settling else { return false }
                return if case .act = verdict.subject { isWhole } else { true }
            }
            let new = kept.map(Agreement.Line.judged) + repositories.map { .read(at: now, repository: $0.lowercased()) }
            for line in new { lines.append(line, spaceID: spaceID, stateDirectory: stateDirectory, trims: false) }
            return log
        }
    }

    /// What merged while the user was away and they are to be told of. Off the main thread.
    func recap(spaceID: String, stateDirectory: URL = Persistence.stateDirectory) -> Agreement.Recap {
        lines.queue.sync { Agreement.Recap(allLines(spaceID: spaceID, stateDirectory: stateDirectory)) }
    }

    /// They asked not to be told: of what is in the logs, answered or not.
    func dropRecaps(
        spaceIDs: [String], at now: TimeInterval = Date().timeIntervalSince1970, stateDirectory: URL = Persistence.stateDirectory
    ) {
        lines.queue.async { [self] in
            for spaceID in spaceIDs {
                let recap = Agreement.Recap(allLines(spaceID: spaceID, stateDirectory: stateDirectory))
                let owed = (recap.merged + recap.unanswered).map(\.pullRequest)
                guard !owed.isEmpty else { continue }
                held.withLock { $0.append(Held(line: .told(at: now, owed), spaceID: spaceID, stateDirectory: stateDirectory)) }
            }
            writeHeld()
        }
    }

    // MARK: On `lines.queue`

    private func load(spaceID: String, others: [String], stateDirectory: URL) -> Agreement.Log {
        Agreement.Log(
            allLines(spaceID: spaceID, stateDirectory: stateDirectory), others: others.map { allLines(spaceID: $0, stateDirectory: stateDirectory) }
        )
    }

    private func allLines(spaceID: String, stateDirectory: URL) -> [Agreement.Line?] {
        writeHeld()
        // A full file may have refused lines before a restart.
        return lines.loadWithGaps(spaceID: spaceID, stateDirectory: stateDirectory) + held.withLock { $0 }.filter { $0.spaceID == spaceID }.map(\.line)
            + (lines.isFull(spaceID: spaceID, stateDirectory: stateDirectory) ? [nil] : [])
    }

    /// Each space's in order, up to the first the disk refuses.
    private func writeHeld() {
        var refusing: Set<String> = []
        let left = held.withLock { $0 }.filter {
            if !refusing.contains($0.spaceID), lines.append($0.line, spaceID: $0.spaceID, stateDirectory: $0.stateDirectory, trims: false) {
                return false
            }
            refusing.insert($0.spaceID)
            return true
        }
        held.withLock { $0 = left }
    }
}

extension Agreement {
    /// The pull requests this Mac's GitHub account merged in `repository`
    /// since `since`, the merge queue's trains left out, the last updated
    /// first; and why some may be missing. Off the main thread.
    static func readMerges(
        of repository: String, since: TimeInterval, gh: GitHub.CLI.Runner = GitHub.CLI.installed
    ) -> (merges: [Merge], failure: GitHub.CLI.Failure?) {
        var merges: [Merge] = []
        var after: String?
        for _ in 0..<maxPages {
            let strings = GitHub.CLI.repositoryVariables(repository) + (after.map { [("after", $0)] } ?? [])
            let page: Page
            switch gh(.init(GitHub.CLI.graphQL(query, strings: strings))).flatMap(\.result) {
            case .failure(let failure): return (merges, failure)
            case .success(let data):
                guard let read = try? decoder.decode(Answer.self, from: data).data else {
                    return (merges, .noAnswer("GitHub’s list of merges can’t be read"))
                }
                page = read
            }
            let nodes = page.repository.pullRequests.nodes
            merges += nodes.filter {
                !$0.headRefName.hasPrefix(MergeTrain.branchPrefix) && $0.mergedAt.timeIntervalSince1970 >= since
                    && ($0.mergedBy == nil || $0.mergedBy?.login == page.viewer.login)
            }.map {
                // Its link has the repository's name of today, the remote may have an older one.
                let name = GitHubRepository(pullRequestURL: $0.url)?.ownerAndName ?? repository
                return Merge(
                    pullRequest: PullRequest(repository: name, number: $0.number), title: $0.title, url: $0.url, head: $0.headRefOid,
                    openedAt: $0.createdAt.timeIntervalSince1970, mergedAt: $0.mergedAt.timeIntervalSince1970
                )
            }
            let info = page.repository.pullRequests.pageInfo
            guard info.hasNextPage, nodes.allSatisfy({ $0.updatedAt.timeIntervalSince1970 >= since }) else { return (merges, nil) }
            after = info.endCursor
        }
        return (merges, .noAnswer("too many merges since the last read"))
    }

    private static let maxPages = 20
    /// Last updated first: a merge updates its pull request.
    private static let query = """
        query($owner:String!,$name:String!,$after:String){viewer{login} repository(owner:$owner,name:$name){\
        pullRequests(states:MERGED,first:100,after:$after,orderBy:{field:UPDATED_AT,direction:DESC}){pageInfo{hasNextPage endCursor} \
        nodes{number title url headRefOid headRefName createdAt updatedAt mergedAt mergedBy{login}}}}}
        """

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private struct Answer: Decodable { let data: Page }

    private struct Page: Decodable {
        struct Account: Decodable { let login: String }
        struct Repository: Decodable { let pullRequests: PullRequests }
        struct PullRequests: Decodable {
            let pageInfo: PageInfo
            let nodes: [Node]
        }
        struct PageInfo: Decodable {
            let hasNextPage: Bool
            let endCursor: String?
        }
        struct Node: Decodable {
            let number: Int
            let title: String
            let url: String
            let headRefOid: String
            let headRefName: String
            let createdAt: Date
            let updatedAt: Date
            let mergedAt: Date
            let mergedBy: Account?
        }
        let viewer: Account
        let repository: Repository
    }
}
