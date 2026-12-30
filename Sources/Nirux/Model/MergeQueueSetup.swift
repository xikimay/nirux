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

    /// What GitHub keeps from gh's account: not the same as none.
    enum Unread: String {
        case merging = "how pull requests may be merged"
        case rulesets = "the rulesets"
        case workflows = "the workflows"
    }

    var unread: Set<Unread> = []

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
        var unread = Set<Unread>()
        /// Nil where GitHub has nothing (404, or a plan without rulesets), or keeps it from this account.
        func optional<Shape>(_ path: String, _ part: Unread, as shape: Shape.Type) throws -> Shape? {
            do {
                return try api(path, as: shape)
            } catch GitHub.CLI.Failure.refused(status: 404?, _) {
                return nil
            } catch GitHub.CLI.Failure.refused(status: 403?, let message) {
                if !message.hasPrefix("Upgrade to GitHub Pro") { unread.insert(part) }
                return nil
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
        let isProtected = GitHub.dig(protection, "protection", "enabled") as? Bool == true
        let details = isProtected ? try optional("/branches/\(branch)/protection", .merging, as: [String: Any].self) : [:]
        // 404 too, to an account that isn't an administrator.
        if details == nil || !(facts["allow_merge_commit"] is Bool) { unread.insert(.merging) }
        let rules = try optional("/rules/branches/\(branch)?per_page=100", .rulesets, as: [[String: Any]].self) ?? []
        let queue = try json(GitHubCLIQueueClient.mergeQueueArguments(repository: spelling, branch: base), as: [String: Any].self)
        guard !rules.contains(where: { $0["type"] as? String == "merge_queue" }), !(GitHub.dig(queue, "data", "repository", "mergeQueue") is [String: Any]) else {
            throw LeadTools.ArgumentProblem(message: "\(base) requires GitHub's own merge queue: Nirux's doesn't run on such a base.")
        }
        let merged = try json(
            ["pr", "list", "--repo", "\(GitHub.host)/\(spelling)", "--state", "merged", "--base", base, "--limit", String(mergedRead),
             "--json", "mergedAt,statusCheckRollup"],
            as: [[String: Any]].self
        )
        let files = try optional("/contents/.github/workflows?ref=\(branch)", .workflows, as: [[String: Any]].self) ?? []
        let isLinear = GitHub.dig(details, "required_linear_history", "enabled") as? Bool == true
            || rules.contains { $0["type"] as? String == "required_linear_history" }
        return MergeQueueSetup(
            repository: spelling, baseBranch: base, canMerge: GitHub.dig(facts, "permissions", "push") as? Bool ?? true,
            mergeMethods: mergeMethods(facts, rules: rules, isLinear: isLinear), required: requiredChecks(protection, rules: rules),
            merged: merged.map(Merged.init(json:)),
            workflows: files.filter { $0["type"] as? String == "file" }.compactMap { $0["name"] as? String }.filter(BoardConfig.isValidWorkflowFile).sorted(),
            unread: unread
        )
    }

    private static func mergeMethods(_ facts: [String: Any], rules: [[String: Any]], isLinear: Bool) -> [BoardConfig.MergeMethod] {
        BoardConfig.MergeMethod.allCases.filter { method in
            facts["allow_\(method.rawValue)_\(method == .merge ? "commit" : "merge")"] as? Bool != false && !(method == .merge && isLinear)
                && rules.allSatisfy { (GitHub.dig($0, "parameters", "allowed_merge_methods") as? [String])?.contains(method.rawValue) != false }
        }
    }

    private static func requiredChecks(_ protection: [String: Any], rules: [[String: Any]]) -> [String] {
        let classic = GitHub.dig(protection, "protection", "required_status_checks", "contexts") as? [String] ?? []
        let ruled = rules.flatMap { GitHub.dig($0, "parameters", "required_status_checks") as? [[String: Any]] ?? [] }.compactMap { $0["context"] as? String }
        return unique(classic + ruled).filter(BoardConfig.isValidCheckName)
    }

    // MARK: - Filling

    /// Every check run seen on those pull requests, by its full run's name.
    var seen: [String] { Self.unique(merged.flatMap(\.runs).map { Self.fullRun($0.name) }).filter(BoardConfig.isValidCheckName) }

    private static func fullRun(_ name: String) -> String {
        let suffix = " (selected)"
        return name.hasSuffix(suffix) ? String(name.dropLast(suffix.count)) : name
    }

    /// Those green on each of them.
    var alwaysGreen: [String] {
        seen.filter { name in
            merged.allSatisfy { pullRequest in
                let runs = pullRequest.runs(of: name)
                return !runs.isEmpty && runs.allSatisfy { $0.result == .success }
            }
        }
    }

    private var requiredRuns: [String] { required.filter(hasRun) }

    /// Required by GitHub, but only ever a commit status: the queue would
    /// wait for it for ever, and GitHub holds the merge without it anyway.
    var requiredStatuses: [String] { required.filter { name in !hasRun(name) && merged.contains { $0.statuses.contains(name) } } }

    /// Required too, and seen as neither.
    var requiredUnseen: [String] { required.filter { !hasRun($0) && !requiredStatuses.contains($0) } }

    /// GitHub takes a skipped or neutral check for green; the queue doesn't.
    private func isSometimesSkipped(_ name: String) -> Bool {
        merged.contains { $0.runs(of: name).contains { [.skipped, .neutral].contains($0.result) } }
    }

    /// The checks the queue starts with when the user chose none.
    var defaultChecks: [String] { requiredRuns.isEmpty ? alwaysGreen : requiredRuns }

    private func hasRun(_ name: String) -> Bool { merged.contains { !$0.runs(of: name).isEmpty } }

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
        var config = saved ?? BoardConfig(requiredChecks: [])
        config.repository = saved?.repository ?? repository
        config.baseBranch = saved?.baseBranch ?? baseBranch
        // A saved "Tests / test" already is GitHub's `test`, of that workflow alone.
        let missing = requiredRuns.filter { name in
            !merged.contains { $0.runs(of: name).contains { run in run.qualifiedName.map { config.requiredChecks.contains(Self.fullRun($0)) } == true } }
        }
        let known = config.requiredChecks.isEmpty ? defaultChecks : config.requiredChecks + missing
        config.requiredChecks = Self.unique(known + checks.map { required.contains($0) ? $0 : Self.fullRun($0) })
        guard !config.requiredChecks.isEmpty else {
            throw refuse("The queue needs a check to wait for before each merge, and no check was green on each of the last \(merged.count) pull requests "
                + "merged into \(baseBranch). " + (!requiredUnseen.isEmpty ? "GitHub requires \(Self.quoted(requiredUnseen)): pass as checks those that are check runs, not commit statuses."
                    : seen.isEmpty ? "None ran there: the repository needs one first (a GitHub Actions workflow on pull_request)."
                    : "Those that ran: \(Self.quoted(seen)). Pass those that must be green as checks."))
        }
        if saved == nil {
            guard let method = mergeMethods.first else {
                throw refuse("\(repository) takes only rebase merges into \(baseBranch), which Nirux's queue doesn't make.")
            }
            config.mergeMethod = method
        }
        if case .workflow(let file) = postMergeWorkflow, !workflows.contains(file) {
            throw refuse(unread.contains(.workflows) ? "gh's account can't read the workflows of \(baseBranch): the user sets it in Space Settings › Board."
                : "\(baseBranch) has no workflow \(file). " + (workflows.isEmpty ? "It has none." : "It has \(workflows.joined(separator: ", "))."))
        }
        switch config.postMergeWorkflow {
        case .unset: config.postMergeWorkflow = postMergeWorkflow
        case let chosen where postMergeWorkflow != .unset && postMergeWorkflow != chosen:
            throw Self.alreadySet("post_merge_workflow", to: chosen.storedValue ?? "")
        default: break
        }
        guard config.problems.isEmpty else {
            throw refuse("\(config.problems.joined(separator: " ")) The user corrects it in Space Settings › Board.")
        }
        return config
    }

    /// By the user, or by an agent before.
    static func alreadySet(_ name: String, to value: String) -> LeadTools.ArgumentProblem {
        .init(message: "\(name) is already \(value), which this tool doesn't replace: the user changes it in Space Settings › Board, or with Undo on "
            + "your row if you set it.")
    }

    /// Only starting it is left.
    func isReady(_ config: BoardConfig) -> Bool { config.postMergeWorkflow != .unset && mergeMethods.contains(config.mergeMethod) }

    // MARK: - Saying it

    /// The settings `config` holds, for the agent to tell the user.
    func text(_ config: BoardConfig) -> String {
        let source = !requiredRuns.isEmpty ? "GitHub requires them"
            : (required.isEmpty && !unread.contains(.rulesets) ? "GitHub requires none: " : "") + "these were green on each of the last \(merged.count) pull requests merged there"
        let unseen = requiredUnseen.filter { !config.requiredChecks.contains($0) }
        let skipped = config.requiredChecks.filter(isSometimesSkipped)
        let method = !mergeMethods.contains(config.mergeMethod) ? ", which GitHub refuses on \(baseBranch): the user picks another in Space Settings › Board"
            : ""
        let after = switch config.postMergeWorkflow {
        case .unset:
            "not chosen, and the queue doesn't start without it. "
                + (unread.contains(.workflows) ? "The user says which, in Space Settings › Board: gh's account can't list them." : workflows.isEmpty ? "\(baseBranch) has no workflow: call again with post_merge_workflow \"none\"."
                    : "\(baseBranch) has \(workflows.joined(separator: ", ")). Read which one checks \(baseBranch) after a push, then call again with it as "
                        + "post_merge_workflow, or with \"none\" when there is none, and tell the user which you chose and why.")
        case .noWorkflow: "nothing: the next merge follows at once"
        case .workflow(let file): "\(file), before the next merge"
        }
        return [
            "- Repository: \(config.repository ?? ""), base branch \(config.baseBranch ?? "")",
            "- Checks that must be green before a merge: \(config.requiredChecks.joined(separator: ", "))"
                + (config.requiredChecks == defaultChecks ? " (\(source))" : ""),
            skipped.isEmpty ? nil : "- Skipped on some of the last \(merged.count): \(skipped.joined(separator: ", ")). GitHub merges such a pull request, "
                + "this queue stops on it: tell the user",
            requiredStatuses.isEmpty ? nil : "- Left out: \(requiredStatuses.joined(separator: ", ")), a commit status, which only GitHub waits for",
            unseen.isEmpty ? nil : "- Left out: \(unseen.joined(separator: ", ")), which GitHub requires but which ran on none of the last "
                + "\(merged.count) pull requests merged there. If it is a check run, not a commit status, call again with it in checks",
            "- After each merge it waits for: \(after)",
            "- Merge method: \(config.mergeMethod.rawValue)\(method)",
            unread.isEmpty ? nil : "- gh's account can't read \(unread.map(\.rawValue).sorted().joined(separator: ", ")) of \(baseBranch) on GitHub: tell the user",
        ].compactMap(\.self).joined(separator: "\n")
    }

    private static func quoted(_ names: [String]) -> String { names.map { "“\($0)”" }.joined(separator: ", ") }

    private static func unique(_ names: [String]) -> [String] {
        var seen = Set<String>()
        return names.filter { seen.insert($0).inserted }
    }
}

private extension MergeQueueSetup.Merged {
    /// Those the queue reads `name` by (`MergeQueue.selectedStandIns`).
    func runs(of name: String) -> [GitHub.Check] {
        let read = MergeQueue.selectedStandIns([name]) { name in runs.contains { $0.matches(name) } }
        return runs.filter { run in read.contains { run.matches($0) } }
    }

    /// Without what ran once it was merged (a clean-up on its closing).
    init(json: [String: Any]) {
        let mergedAt = json["mergedAt"] as? String
        let rollup = (json["statusCheckRollup"] as? [[String: Any]] ?? []).filter { check in
            guard let mergedAt, let startedAt = check["startedAt"] as? String else { return true }
            return startedAt <= mergedAt
        }
        self.init(
            runs: GitHub.latest(rollup.filter { $0["context"] == nil }.compactMap(GitHub.check(from:))),
            statuses: Set(rollup.compactMap { $0["context"] as? String })
        )
    }
}
