import Foundation

/// What GitHub says of a repository, for `change_setup` to fill its merge
/// queue's settings (BoardConfig).
struct MergeQueueSetup: Equatable, Sendable {
    /// One of the last pull requests merged into the base.
    struct Merged: Equatable, Sendable {
        /// The last run of each check.
        let runs: [GitHub.Check]
        /// Its commit statuses, which the queue never counts as green alone
        /// (`MergeQueue.judge`).
        let statuses: Set<String>
    }

    /// As the space's checkout names it.
    let repository: String
    let baseBranch: String
    /// gh's account can push there.
    var canMerge = true
    /// Those of Nirux's queue the base takes.
    var mergeMethods = BoardConfig.MergeMethod.allCases
    /// The checks the base's protection and rulesets ask for.
    var required: [String] = []
    var merged: [Merged] = []
    /// The base's.
    var workflows: [String] = []

    static let mergedRead = 10

    // MARK: - Reading

    /// Runs gh a few times: call it off the main thread. `baseBranch` nil:
    /// the repository's default one.
    static func read(_ repository: GitHubRepository, named spelling: String, baseBranch: String?, gh: GitHub.CLI.Runner) throws -> MergeQueueSetup {
        func json<Shape>(_ arguments: [String], as shape: Shape.Type) throws -> Shape {
            let data = try gh(.init(arguments)).flatMap(\.result).get()
            guard let json = (try? JSONSerialization.jsonObject(with: data)) as? Shape else { throw GitHub.CLI.Failure.unreadable(output: data) }
            return json
        }
        func api<Shape>(_ path: String, as shape: Shape.Type) throws -> Shape {
            try json(["api", "--hostname", GitHub.host, "repos/\(spelling)" + path], as: shape)
        }
        /// None where GitHub has nothing (404) or a plan without it (403).
        func list(_ path: String) throws -> [[String: Any]] {
            do {
                return try api(path, as: [[String: Any]].self)
            } catch GitHub.CLI.Failure.refused(status: 403?, _), GitHub.CLI.Failure.refused(status: 404?, _) {
                return []
            }
        }

        let facts = try api("", as: [String: Any].self)
        if let name = facts["full_name"] as? String, GitHubRepository(ownerAndName: name) != repository {
            throw LeadTools.ArgumentProblem(message: "GitHub now names \(spelling) \(name): point the checkout's remote there first (git remote set-url).")
        }
        guard let base = baseBranch ?? facts["default_branch"] as? String, BoardConfig.isValidBranchName(base) else {
            throw LeadTools.ArgumentProblem(message: "GitHub names no default branch for \(spelling): pass base_branch.")
        }
        let branch = GitHubCLIQueueClient.pathComponent(base)
        let protection = try api("/branches/\(branch)", as: [String: Any].self)
        let rules = try list("/rules/branches/\(branch)?per_page=100")
        let merged = try json(
            ["pr", "list", "--repo", "\(GitHub.host)/\(spelling)", "--state", "merged", "--base", base, "--limit", String(mergedRead),
             "--json", "statusCheckRollup"],
            as: [[String: Any]].self
        )
        let files = try list("/contents/.github/workflows?ref=\(branch)")
        return MergeQueueSetup(
            repository: spelling, baseBranch: base, canMerge: GitHub.dig(facts, "permissions", "push") as? Bool ?? true,
            mergeMethods: mergeMethods(facts, rules: rules), required: requiredChecks(protection, rules: rules),
            merged: merged.map(Merged.init(json:)),
            workflows: files.filter { $0["type"] as? String == "file" }.compactMap { $0["name"] as? String }.filter(BoardConfig.isValidWorkflowFile).sorted()
        )
    }

    private static func mergeMethods(_ facts: [String: Any], rules: [[String: Any]]) -> [BoardConfig.MergeMethod] {
        BoardConfig.MergeMethod.allCases.filter { method in
            // Null without the right to see it.
            facts["allow_\(method.rawValue)_\(method == .merge ? "commit" : "merge")"] as? Bool != false
                && !(method == .merge && rules.contains { $0["type"] as? String == "required_linear_history" })
                && rules.allSatisfy { (GitHub.dig($0, "parameters", "allowed_merge_methods") as? [String])?.contains(method.rawValue) != false }
        }
    }

    private static func requiredChecks(_ protection: [String: Any], rules: [[String: Any]]) -> [String] {
        let classic = GitHub.dig(protection, "protection", "required_status_checks", "contexts") as? [String] ?? []
        let ruled = rules.flatMap { GitHub.dig($0, "parameters", "required_status_checks") as? [[String: Any]] ?? [] }.compactMap { $0["context"] as? String }
        return unique(classic + ruled).filter(BoardConfig.isValidCheckName)
    }

    // MARK: - Filling

    /// Every check run seen on those pull requests, by name.
    var seen: [String] { Self.unique(merged.flatMap(\.runs).map(\.name)).filter(BoardConfig.isValidCheckName) }

    /// Those green on each of them.
    var alwaysGreen: [String] {
        seen.filter { name in
            merged.allSatisfy { pullRequest in
                let runs = pullRequest.runs.filter { $0.matches(name) }
                return !runs.isEmpty && runs.allSatisfy { $0.result == .success }
            }
        }
    }

    /// Required by GitHub, but only ever a commit status: the queue would
    /// wait for it for ever, and GitHub holds the merge without it anyway.
    var requiredStatuses: [String] {
        let statuses = merged.reduce(into: Set<String>()) { $0.formUnion($1.statuses) }
        return required.filter { statuses.contains($0) && !hasRun($0) }
    }

    private var requiredRuns: [String] { required.filter { !requiredStatuses.contains($0) } }

    /// The checks the queue starts with when the user chose none.
    var defaultChecks: [String] { requiredRuns.isEmpty ? alwaysGreen : requiredRuns }

    private func hasRun(_ name: String) -> Bool { merged.contains { $0.runs.contains { $0.matches(name) } } }

    /// `saved` with what it lacks: nothing the user chose is replaced or left
    /// out. `checks` only adds, and only those GitHub has.
    func fill(_ saved: BoardConfig?, checks: [String], postMergeWorkflow: BoardConfig.PostMergeWorkflow) throws -> BoardConfig {
        func refuse(_ message: String) -> LeadTools.ArgumentProblem { .init(message: message) }
        guard canMerge else { throw refuse("gh's account can't push to \(repository): its merge queue couldn't merge there.") }
        let unknown = checks.filter { !hasRun($0) && !required.contains($0) || requiredStatuses.contains($0) }
        guard unknown.isEmpty else {
            throw refuse("No check run named \(Self.quoted(unknown)) on the last \(merged.count) pull requests merged into \(baseBranch). "
                + (seen.isEmpty ? "None ran there." : "Those that ran: \(Self.quoted(seen))."))
        }
        var config = saved ?? BoardConfig(requiredChecks: defaultChecks)
        config.repository = saved?.repository ?? repository
        config.baseBranch = saved?.baseBranch ?? baseBranch
        config.requiredChecks = Self.unique(config.requiredChecks + requiredRuns + checks)
        guard !config.requiredChecks.isEmpty else {
            throw refuse("The queue needs a check to wait for before each merge, and no check was green on each of the last \(merged.count) pull requests "
                + "merged into \(baseBranch). " + (seen.isEmpty ? "None ran there: the repository needs one first (a GitHub Actions workflow on pull_request)."
                    : "Those that ran: \(Self.quoted(seen)). Pass those that must be green as checks."))
        }
        if saved == nil {
            guard let method = mergeMethods.first else {
                throw refuse("\(repository) takes only rebase merges into \(baseBranch), which Nirux's queue doesn't make.")
            }
            config.mergeMethod = method
        }
        if case .workflow(let file) = postMergeWorkflow, !workflows.contains(file) {
            throw refuse("\(baseBranch) has no workflow \(file). " + (workflows.isEmpty ? "It has none." : "It has \(workflows.joined(separator: ", "))."))
        }
        switch config.postMergeWorkflow {
        case .unset: config.postMergeWorkflow = postMergeWorkflow
        case let chosen where postMergeWorkflow != .unset && postMergeWorkflow != chosen:
            throw refuse("The user already chose what the queue waits for after a merge (\(chosen.storedValue ?? "")): only they change it, in "
                + "Space Settings › Board.")
        default: break
        }
        return config
    }

    // MARK: - Saying it

    /// The settings `config` holds, for the agent to tell the user.
    func text(_ config: BoardConfig) -> String {
        let source = requiredRuns.isEmpty ? "GitHub requires none: these were green on each of the last \(merged.count) pull requests merged there"
            : "GitHub requires them"
        let after = switch config.postMergeWorkflow {
        case .unset:
            "not chosen, and the queue doesn't start without it. "
                + (workflows.isEmpty ? "\(baseBranch) has no workflow: call again with post_merge_workflow \"none\"."
                    : "\(baseBranch) has \(workflows.joined(separator: ", ")). Read which one checks \(baseBranch) after a push, then call again with it as "
                        + "post_merge_workflow, or with \"none\" when there is none, and tell the user which you chose and why.")
        case .noWorkflow: "nothing: the next merge follows at once"
        case .workflow(let file): "\(file), before the next merge"
        }
        return [
            "- Repository: \(config.repository ?? ""), base branch \(config.baseBranch ?? "")",
            "- Checks that must be green before a merge: \(config.requiredChecks.joined(separator: ", "))"
                + (config.requiredChecks == defaultChecks ? " (\(source))" : ""),
            requiredStatuses.isEmpty ? nil : "- Left out: \(requiredStatuses.joined(separator: ", ")), a commit status, which only GitHub waits for",
            "- After each merge it waits for: \(after)",
            "- Merge method: \(config.mergeMethod.rawValue)",
        ].compactMap(\.self).joined(separator: "\n")
    }

    private static func quoted(_ names: [String]) -> String { names.map { "“\($0)”" }.joined(separator: ", ") }

    private static func unique(_ names: [String]) -> [String] {
        var seen = Set<String>()
        return names.filter { seen.insert($0).inserted }
    }
}

private extension MergeQueueSetup.Merged {
    init(json: [String: Any]) {
        let rollup = json["statusCheckRollup"] as? [[String: Any]] ?? []
        self.init(
            runs: GitHub.latest(rollup.filter { $0["context"] == nil }.compactMap(GitHub.check(from:))),
            statuses: Set(rollup.compactMap { $0["context"] as? String })
        )
    }
}
