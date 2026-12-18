import Foundation

// MARK: - Parsing gh's output

extension MergeQueue {
    private static func object(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// `gh api rate_limit`.
    static func parseRateLimit(_ data: Data) -> RateLimit? {
        let resources = GitHub.dig(object(data), "resources")
        guard let core = GitHub.dig(resources, "core") as? [String: Any], let graphQL = GitHub.dig(resources, "graphql") as? [String: Any],
              let coreRemaining = core["remaining"] as? Int, let coreReset = core["reset"] as? Double,
              let graphQLRemaining = graphQL["remaining"] as? Int, let graphQLReset = graphQL["reset"] as? Double
        else { return nil }
        return RateLimit(
            coreRemaining: coreRemaining, coreReset: Date(timeIntervalSince1970: coreReset),
            graphQLRemaining: graphQLRemaining, graphQLReset: Date(timeIntervalSince1970: graphQLReset)
        )
    }

    /// `rules/branches/{branch}`: whether a `merge_queue` rule applies.
    static func parseRulesRequireMergeQueue(_ data: Data) -> Bool? {
        guard let rules = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return nil }
        return rules.contains { $0["type"] as? String == "merge_queue" }
    }

    /// GraphQL `repository.mergeQueue(branch:)`: whether it isn't null.
    /// A missing field is unreadable, not "none".
    static func parseMergeQueue(_ data: Data) -> Bool? {
        guard let repository = GitHub.dig(object(data), "data", "repository") as? [String: Any],
              let mergeQueue = repository["mergeQueue"]
        else { return nil }
        return !(mergeQueue is NSNull)
    }

    /// Every field asked for must be there: a missing one would read as
    /// "no auto-merge" or "not a draft".
    static func parsePullRequest(_ data: Data) -> PullRequestSnapshot? {
        (GitHub.dig(object(data), "data", "repository", "pullRequest") as? [String: Any]).flatMap(pullRequest)
    }

    /// `pullRequests(headRefName:)`: every node must read in full.
    static func parsePullRequests(_ data: Data) -> [PullRequestSnapshot]? {
        guard let nodes = GitHub.dig(object(data), "data", "repository", "pullRequests", "nodes") as? [[String: Any]] else { return nil }
        let pullRequests = nodes.compactMap(pullRequest)
        return pullRequests.count == nodes.count ? pullRequests : nil
    }

    /// `repository.ref(qualifiedName:)`: its commit, nil when the ref is
    /// `null` (no such branch). A missing field is unreadable.
    static func parseBranchTip(_ data: Data) -> String?? {
        guard let repository = GitHub.dig(object(data), "data", "repository") as? [String: Any],
              let ref = repository["ref"] else { return nil }
        if ref is NSNull { return .some(nil) }
        return GitHub.objectID(GitHub.dig(ref, "target", "oid")).map { .some($0) }
    }

    private static func pullRequest(_ json: [String: Any]) -> PullRequestSnapshot? {
        guard let number = json["number"] as? Int,
              let isDraft = json["isDraft"] as? Bool,
              let isInMergeQueue = json["isInMergeQueue"] as? Bool,
              let autoMerge = json["autoMergeRequest"],
              json["mergeCommit"] != nil,
              let state = GitHub.PullRequestState(json["state"] as? String),
              let headRefName = json["headRefName"] as? String,
              let headOid = GitHub.objectID(json["headRefOid"]),
              let baseRefName = json["baseRefName"] as? String,
              let url = json["url"] as? String
        else { return nil }
        let headRepository = (GitHub.dig(json, "headRepository", "owner", "login") as? String).flatMap { owner in
            (GitHub.dig(json, "headRepository", "name") as? String).map { GitHubRepository(owner: owner, name: $0) }
        }
        let mergeCommit = json["mergeCommit"] as? [String: Any]
        let parents = (GitHub.dig(mergeCommit, "parents", "nodes") as? [[String: Any]] ?? []).compactMap { GitHub.objectID($0["oid"]) }
        return PullRequestSnapshot(
            number: number,
            state: state,
            isDraft: isDraft,
            headRefName: headRefName,
            headOid: headOid,
            baseRefName: baseRefName,
            diffBase: GitHub.objectID(json["baseRefOid"]),
            baseTip: GitHub.objectID(GitHub.dig(json, "baseRef", "target", "oid")),
            headRepository: headRepository,
            mergeable: (json["mergeable"] as? String)?.uppercased() ?? "UNKNOWN",
            hasAutoMerge: !(autoMerge is NSNull),
            isInMergeQueue: isInMergeQueue,
            mergeCommit: GitHub.objectID(mergeCommit?["oid"]),
            mergeCommitParents: parents,
            url: url
        )
    }

    struct FileRevision: Decodable, Equatable {
        let number: Int
        let headRefOid: String
        let baseRefName: String
        let baseRefOid: String
        let changedFiles: Int
    }

    struct FilePage: Decodable {
        struct Node: Decodable {
            let path: String
            let changeType: String

            var restStatus: RESTFile.Status? {
                switch changeType {
                case "ADDED": .added
                case "MODIFIED": .modified
                case "DELETED": .removed
                case "RENAMED": .renamed
                default: nil
                }
            }
        }

        struct PageInfo: Decodable {
            let hasNextPage: Bool
            let endCursor: String?
        }

        struct Files: Decodable {
            let nodes: [Node]
            let pageInfo: PageInfo
        }

        let revision: FileRevision
        let title: String
        let files: Files
        let baseTip: String?

        private struct BaseRef: Decodable {
            struct Target: Decodable { let oid: String }
            let target: Target
        }
        private enum CodingKeys: CodingKey { case title, files, baseRef }

        init(from decoder: Decoder) throws {
            revision = try FileRevision(from: decoder)
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            let ref = try fields.decodeIfPresent(BaseRef.self, forKey: .baseRef)
            baseTip = GitHub.objectID(ref?.target.oid)
            title = try fields.decode(String.self, forKey: .title)
            files = try fields.decode(Files.self, forKey: .files)
        }

        func details(nodes: [Node], allPathsKnown: Bool, movedFrom: [String] = []) -> PullRequestDetails {
            let more = files.pageInfo.hasNextPage || revision.changedFiles > PullRequestDetails.maxFiles
            return PullRequestDetails(
                title: title, files: nodes.map(\.path), hasMoreFiles: !allPathsKnown && more,
                head: GitHub.objectID(revision.headRefOid), baseBranch: revision.baseRefName,
                allPathsKnown: allPathsKnown, changedFiles: revision.changedFiles, number: revision.number,
                diffBase: GitHub.objectID(revision.baseRefOid), baseTip: baseTip, movedFrom: movedFrom
            )
        }
    }

    static func parsePullRequestDetails(_ data: Data) -> FilePage? {
        struct Response: Decodable {
            struct Payload: Decodable {
                struct Repository: Decodable { let pullRequest: FilePage }
                let repository: Repository
            }
            let data: Payload
            struct GraphQLError: Decodable { let message: String }
            let errors: [GraphQLError]?
        }
        guard let response = try? JSONDecoder().decode(Response.self, from: data), response.errors == nil else { return nil }
        return response.data.repository.pullRequest
    }

    struct RESTFile: Decodable {
        enum Status: String, Decodable { case added, modified, removed, renamed }
        let filename: String
        let previousFilename: String?
        let status: Status
    }

    static func validFilePath(_ path: String) -> Bool {
        !path.isEmpty && !path.utf8.contains(0) && path.split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    /// REST alone names the source of a rename. Match by path, since the two APIs can order files differently.
    static func renameSources(_ files: [RESTFile], matching nodes: [FilePage.Node]) -> [String]? {
        var expected: [String: RESTFile.Status] = [:]
        for node in nodes {
            guard let status = node.restStatus, expected.updateValue(status, forKey: node.path) == nil else { return nil }
        }
        guard files.count == nodes.count, files.allSatisfy({ expected[$0.filename] == $0.status }) else { return nil }
        return renameSources(files)
    }

    private static func renameSources(_ files: [RESTFile]) -> [String]? {
        var sources: [String] = []
        var paths = Set<String>()
        for file in files {
            guard validFilePath(file.filename), paths.insert(file.filename).inserted else { return nil }
            if file.status == .renamed {
                guard let old = file.previousFilename, validFilePath(old), paths.insert(old).inserted else { return nil }
                sources.append(old)
            } else if file.previousFilename != nil { return nil }
        }
        return sources
    }

    /// The checks query: every suite's latest check runs, and the commit
    /// statuses. More than one page of suites or runs can't be judged:
    /// a check left unread could be red.
    static func parseChecks(_ data: Data, sha: String) -> Result<CommitChecks, GitHub.CLI.Failure> {
        guard let repository = GitHub.dig(object(data), "data", "repository") as? [String: Any] else {
            return .failure(.unreadable("checks of \(sha.prefix(7))"))
        }
        guard let commit = repository["object"] as? [String: Any] else {
            return .failure(.refused(status: nil, message: "GitHub doesn’t know commit \(sha.prefix(7))."))
        }
        let unreadable = Result<CommitChecks, GitHub.CLI.Failure>.failure(.unreadable("checks of \(sha.prefix(7))"))
        let tooMany = Result<CommitChecks, GitHub.CLI.Failure>.failure(
            .refused(status: nil, message: "\(sha.prefix(7)) has more checks than Nirux reads.")
        )
        // A connection or page left unread could hold a red check.
        guard let suites = commit["checkSuites"] as? [String: Any], let suiteNodes = suites["nodes"] as? [[String: Any]],
              let moreSuites = GitHub.dig(suites, "pageInfo", "hasNextPage") as? Bool, commit["status"] != nil
        else { return unreadable }
        if moreSuites { return tooMany }
        var checks = CommitChecks()
        for suite in suiteNodes {
            guard let runs = suite["checkRuns"] as? [String: Any], let runNodes = runs["nodes"] as? [[String: Any]],
                  let moreRuns = GitHub.dig(runs, "pageInfo", "hasNextPage") as? Bool
            else { return unreadable }
            if moreRuns { return tooMany }
            let workflowRun = suite["workflowRun"] as? [String: Any]
            let workflow = GitHub.dig(workflowRun, "workflow", "name") as? String
            let workflowID = GitHub.dig(workflowRun, "workflow", "databaseId") as? Int
            for run in runNodes {
                guard let id = run["databaseId"] as? Int, let name = run["name"] as? String,
                      let status = run["status"] as? String
                else { return .failure(.unreadable("a check run of \(sha.prefix(7))")) }
                checks.runs.append(CommitChecks.CheckRun(
                    id: id,
                    name: name,
                    workflow: workflow,
                    workflowID: workflowID,
                    app: GitHub.dig(suite, "app", "slug") as? String,
                    workflowRunID: workflowRun?["databaseId"] as? Int,
                    status: status.uppercased(),
                    conclusion: (run["conclusion"] as? String)?.uppercased()
                ))
            }
        }
        let status = commit["status"] as? [String: Any]
        if status != nil, status?["contexts"] as? [[String: Any]] == nil { return unreadable }
        for context in status?["contexts"] as? [[String: Any]] ?? [] {
            guard let name = context["context"] as? String, let state = context["state"] as? String else {
                return .failure(.unreadable("a commit status of \(sha.prefix(7))"))
            }
            checks.statuses.append(CommitChecks.Status(context: name, state: state.uppercased()))
        }
        return .success(checks)
    }

    static func parseComparison(_ data: Data, includeFiles: Bool = false) -> Comparison? {
        struct Summary: Decodable {
            let status: String
            let aheadBy: Int
            let behindBy: Int
            let baseCommit: String
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let summary = try? decoder.decode(Summary.self, from: data), let base = GitHub.objectID(summary.baseCommit) else { return nil }
        var comparison = Comparison(status: summary.status, aheadBy: summary.aheadBy, behindBy: summary.behindBy, baseCommit: base)
        if includeFiles { comparison.diff = comparisonDiff(data, decoder: decoder, comparison: comparison) }
        return comparison
    }

    /// Compare stops at 300 files with no indication whether there were more.
    private static func comparisonDiff(_ data: Data, decoder: JSONDecoder, comparison: Comparison) -> Comparison.Diff? {
        struct Diff: Decodable {
            let head: String
            let mergeBase: String
            let files: [RESTFile]
        }
        guard let diff = try? decoder.decode(Diff.self, from: data),
              let head = GitHub.objectID(diff.head), let mergeBase = GitHub.objectID(diff.mergeBase),
              comparison.aheadBy > 0, comparison.behindBy >= 0,
              comparison.status == (comparison.behindBy == 0 ? "ahead" : "diverged"),
              (mergeBase == comparison.baseCommit) == (comparison.behindBy == 0),
              head != mergeBase, head != comparison.baseCommit,
              (1..<300).contains(diff.files.count), let old = renameSources(diff.files) else { return nil }
        return Comparison.Diff(head: head, paths: diff.files.map(\.filename) + old)
    }

    /// The commit filter's `{sha, committer, parents, tree}`.
    static func parseCommit(_ data: Data) -> CommitInfo? {
        guard let json = object(data), let sha = GitHub.objectID(json["sha"]), let parents = json["parents"] as? [Any] else { return nil }
        let ids = parents.compactMap(GitHub.objectID)
        guard ids.count == parents.count else { return nil }
        return CommitInfo(sha: sha, committerLogin: json["committer"] as? String, parents: ids, tree: GitHub.objectID(json["tree"]))
    }

    /// The job filter's `{conclusion, steps, runner}` and the annotations filter's messages.
    static func parseJob(_ job: Data, failures: Data) -> Job? {
        guard let json = object(job), let steps = json["steps"] as? Int, let hasRunner = json["runner"] as? Bool,
              let messages = (try? JSONSerialization.jsonObject(with: failures)) as? [String]
        else { return nil }
        return Job(conclusion: json["conclusion"] as? String, steps: steps, hasRunner: hasRunner, failures: messages)
    }

    /// The open pull requests filter's lines, `<number> <head>`: nil when a line is anything else.
    static func parseOpenHeads(_ data: Data) -> [Int: String]? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        var heads: [Int: String] = [:]
        for line in text.split(separator: "\n") {
            let fields = line.split(separator: " ")
            guard fields.count == 2, let number = Int(fields[0]), let head = GitHub.objectID(String(fields[1])) else { return nil }
            heads[number] = head
        }
        return heads
    }

    /// The account filter's `{id, login, name}`: the name GitHub shows, else the login.
    static func parseViewer(_ data: Data) -> Identity? {
        guard let json = object(data), let id = json["id"] as? Int, let login = json["login"] as? String, !login.isEmpty else { return nil }
        let name = (json["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return Identity(name: name ?? login, email: "\(id)+\(login)@users.noreply.\(GitHub.host)")
    }
}
