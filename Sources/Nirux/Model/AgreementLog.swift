import Foundation
import NiruxCore
import os

/// Each space's `Agreement.Line`s, `agreements.jsonl` beside its brief. They
/// never leave this Mac.
final class AgreementLog: Sendable {
    static let shared = AgreementLog()
    /// The longest a write holds back the message it is about.
    static let patience: TimeInterval = 0.1

    let lines = SpaceLog<Agreement.Line>(fileName: "agreements.jsonl", keptDays: 90, maxFileBytes: 16 << 20) { $0.at }

    private struct Held: Sendable {
        let line: Agreement.Line
        let spaceID: String
        let stateDirectory: URL
    }

    /// What the disk hasn't taken, oldest first. Changed on `lines.queue` only.
    private let held = OSAllocatedUnfairLock(initialState: [Held]())

    /// Written when it returns, unless the disk refuses it or takes longer
    /// than `patience`: it still counts then, and is written later.
    func write(_ line: Agreement.Line, spaceID: String, stateDirectory: URL = Persistence.stateDirectory) {
        let work = DispatchWorkItem(qos: .userInteractive, flags: .enforceQoS) { [self] in
            held.withLock { $0.append(Held(line: line, spaceID: spaceID, stateDirectory: stateDirectory)) }
            writeHeld()
        }
        lines.queue.async(execute: work)
        _ = work.wait(timeout: .now() + Self.patience)
    }

    func retry() {
        guard held.withLock({ !$0.isEmpty }) else { return }
        lines.queue.async { [self] in writeHeld() }
    }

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

    /// Off the main thread. `others`: the other spaces.
    func read(spaceID: String, others: [String], stateDirectory: URL = Persistence.stateDirectory) -> Agreement.Log {
        lines.queue.sync { load(spaceID: spaceID, others: others, stateDirectory: stateDirectory) }
    }

    /// The log with the verdicts on `merges` added, and that `repositories`
    /// were read whole, as of `now`. Off the main thread.
    func judge(
        _ merges: [Agreement.Merge], read repositories: [String], spaceID: String, others: [String], at now: TimeInterval,
        stateDirectory: URL = Persistence.stateDirectory
    ) -> Agreement.Log {
        lines.queue.sync {
            var log = load(spaceID: spaceID, others: others, stateDirectory: stateDirectory)
            let new = log.judge(merges, at: now).map(Agreement.Line.judged)
                + repositories.map { .read(at: now, repository: $0.lowercased()) }
            for line in new { lines.append(line, spaceID: spaceID, stateDirectory: stateDirectory, trims: false) }
            return log
        }
    }

    // MARK: On `lines.queue`

    private func load(spaceID: String, others: [String], stateDirectory: URL) -> Agreement.Log {
        writeHeld()
        let waiting = held.withLock { $0 }
        func all(_ space: String) -> [Agreement.Line?] {
            lines.loadWithGaps(spaceID: space, stateDirectory: stateDirectory) + waiting.filter { $0.spaceID == space }.map(\.line)
        }
        let notes = others.flatMap(all).compactMap { line -> Agreement.Note? in
            if case .note(let note)? = line { note } else { nil }
        }
        return Agreement.Log(all(spaceID), others: notes)
    }

    private func writeHeld() {
        let left = held.withLock { $0 }.filter {
            !lines.append($0.line, spaceID: $0.spaceID, stateDirectory: $0.stateDirectory, trims: false)
        }
        held.withLock { $0 = left }
    }
}

extension Agreement {
    /// The pull requests this Mac's GitHub account merged in `repository`
    /// since `since`, the merge queue's trains left out. A failure when
    /// GitHub didn't give them all. Off the main thread.
    static func readMerges(
        of repository: String, since: TimeInterval, gh: GitHub.CLI.Runner = GitHub.CLI.installed
    ) -> Result<[Merge], GitHub.CLI.Failure> {
        var merges: [Merge] = []
        var after: String?
        for _ in 0..<maxPages {
            let strings = GitHub.CLI.repositoryVariables(repository) + (after.map { [("after", $0)] } ?? [])
            let page: Page
            switch gh(.init(GitHub.CLI.graphQL(query, strings: strings))).flatMap(\.result) {
            case .failure(let failure): return .failure(failure)
            case .success(let data):
                guard let read = try? decoder.decode(Answer.self, from: data).data else {
                    return .failure(.noAnswer("GitHub’s list of merges can’t be read"))
                }
                page = read
            }
            let nodes = page.repository.pullRequests.nodes
            merges += nodes.filter {
                !$0.headRefName.hasPrefix(MergeTrain.branchPrefix) && $0.mergedAt.timeIntervalSince1970 >= since
                    && ($0.mergedBy == nil || $0.mergedBy?.login == page.viewer.login)
            }.map {
                Merge(
                    pullRequest: PullRequest(repository: repository, number: $0.number), title: $0.title, url: $0.url, head: $0.headRefOid,
                    openedAt: $0.createdAt.timeIntervalSince1970, mergedAt: $0.mergedAt.timeIntervalSince1970
                )
            }
            let info = page.repository.pullRequests.pageInfo
            guard info.hasNextPage, nodes.allSatisfy({ $0.updatedAt.timeIntervalSince1970 >= since }) else { return .success(merges) }
            after = info.endCursor
        }
        return .failure(.noAnswer("too many merges since the last read"))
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
