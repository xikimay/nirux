import Foundation
import NiruxCore

// MARK: - A train composed by git (docs/design/project-board.md, section 3.2)

extension MergeQueue {
    /// Who a train's merge commits are by: gh's account under GitHub's
    /// no-reply address, the author of the merges GitHub made for it.
    struct Identity: Hashable, Sendable {
        let name: String
        let email: String
    }

    struct CompositionRequest: Hashable, Sendable {
        struct Rider: Hashable, Sendable {
            let number: Int
            let head: String
            /// Its merge commit's message.
            let message: String
        }

        /// The base's tip.
        let base: String
        /// In the order they are preferred in.
        let riders: [Rider]
        /// How many of them, the first ones, already left a train for a conflict.
        let waited: Int
        /// The head of every open pull request of the repository.
        let open: [Int: String]
        let identity: Identity
        /// A trial, never published: composed in a repository of its own,
        /// gone with its answer. A train being composed or pushed keeps its,
        /// and another trial may run.
        var isForecast = false
    }

    struct Composition: Equatable, Sendable {
        enum Reason: Equatable, Sendable {
            case conflictsWithBase(paths: [String])
            /// With these riders once merged, though not with the base.
            case conflicts(with: [Int], paths: [String])
            /// It holds the head of this open pull request, which doesn't ride.
            case needs(Int)
        }

        struct LeftOut: Equatable, Sendable {
            let number: Int
            let reason: Reason
        }

        let base: String
        /// The train's tip: the base's when nothing merged.
        let head: String
        let tree: String
        /// In the order they merged, each with the train's commit that holds its head.
        let parts: [Train.Part]
        let leftOut: [LeftOut]
        /// The commits the train brings to the base: the riders' and its own merges.
        let commits: Set<String>
    }

    /// What a trial of the next train's pull requests says, on the commit of
    /// the train that runs.
    struct Forecast: Equatable, Sendable {
        /// git's words, files included: for the journal and the user.
        let text: String
        /// Those git left out.
        let left: [Int]

        init(_ answer: CompositionAnswer) {
            switch answer {
            case .composed(let composition):
                let files = { (paths: [String]) in paths.isEmpty ? "" : " in \(WorktreeCleanup.summarized(paths))" }
                let numbers = { (list: [Int]) in list.map { "#\($0)" }.joined(separator: ", ") }
                let left = composition.leftOut.map { left in
                    switch left.reason {
                    case .conflictsWithBase(let paths): "#\(left.number) conflicts with what the running train lands\(files(paths))"
                    case .conflicts(let others, let paths): "#\(left.number) conflicts with \(numbers(others))\(files(paths))"
                    case .needs(let other): "#\(left.number) holds the head of #\(other), which doesn’t ride with it"
                    }
                }
                let merged = composition.parts.isEmpty ? [] : ["git merges \(numbers(composition.parts.map(\.number)))"]
                self.left = composition.leftOut.map(\.number)
                text = "Forecast on the running train: \((left + merged).joined(separator: "; ")). Their train is composed anew "
                    + "once those before it have landed."
            case .notFetched(let message), .failed(let message):
                left = []
                text = "No forecast on the running train: \(message)"
            }
        }
    }

    enum CompositionAnswer: Equatable, Sendable {
        case composed(Composition)
        /// The remote gave no commits: nothing was merged.
        case notFetched(String)
        /// git failed: nothing to publish.
        case failed(String)

        /// As a read's answer: a fetch that failed is tried again like a read GitHub didn't answer.
        var read: Result<ReadResult, GitHub.CLI.Failure> {
            if case .notFetched(let message) = self { .failure(.noAnswer(message)) } else { .success(.composition(self)) }
        }
    }

    /// Composes a train with git alone, then publishes it as a new branch.
    /// Every command runs in a bare repository of Nirux's own, made anew
    /// for each train, under git's default settings whatever Nirux's
    /// environment says: no checkout, ref or configuration of the user's
    /// is read for a merge, none is written. Runs git: call it off the
    /// main thread.
    struct Composer: Sendable {
        let directory: URL
        /// Where the commits come from and the train goes: a URL, or a path.
        let remote: String
        /// git's options for that remote: how it signs in.
        var remoteOptions: [String] = []
        /// Object folders of local clones: only what they lack is fetched.
        var alternates: [String] = []
        var tools = WorktreeCleanup.Tools.installed

        static let networkTimeout: TimeInterval = 600

        private struct Failure: Error {
            let message: String
            var isFetch = false
        }

        private enum Trial {
            case clean(tree: String)
            case conflict(paths: [String])
        }

        /// What ties riders together, each named by its place in the request.
        private struct Links {
            /// The open pull request outside the train whose head each one holds.
            var stowaway: [Int: Int] = [:]
            /// The riders whose head each one holds.
            var needs: [Int: Set<Int>] = [:]
            /// The riders at the same head.
            var twins: [Int: Set<Int>] = [:]

            /// Those each one rides with, or not at all.
            var together: [Int: Set<Int>] { needs.merging(twins) { $0.union($1) } }
        }

        /// Riders merged in order on the base.
        private struct Attempt {
            var tip: String
            var riders: [Int] = []
            var commits: [Int: String] = [:]
            /// Those git refused, with the riders merged before each.
            var conflicts: [Int: (paths: [String], after: [Int])] = [:]
        }

        /// What the trials of each rider alone, then of each pair, found.
        private struct Hints {
            var base: [Int: [String]] = [:]
            var pairs: [MergeTrain.Pair: [String]] = [:]
        }

        /// `owner/name` on GitHub, over HTTPS.
        static func remote(_ repository: String) -> String {
            "https://\(GitHub.host)/\(repository).git"
        }

        /// Its repository on this Mac for `settings`, signed in to GitHub as gh is.
        static func installed(
            folders: [String], settings: BoardConfig.QueueSettings, dryRun: Bool, forecast: Bool = false,
            tools: WorktreeCleanup.Tools = .installed
        ) -> Composer {
            let repository = settings.gitHubRepository
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("nirux-train", isDirectory: true)
                .appendingPathComponent(repository.owner, isDirectory: true)
                .appendingPathComponent(repository.name + (forecast ? ".forecast-\(UUID().uuidString).git" : dryRun ? ".dry-run.git" : ".git"),
                                        isDirectory: true)
            let clones = ProjectBoard.readLocal(folders: folders, tools: tools).repositories
                .filter { $0.remotes.contains { $0.hasOwnerAndName(of: repository) } }
            // gh's token only, asked by git: never on a command line.
            let signIn = tools.ghPath.map {
                ["-c", "credential.helper=", "-c", "credential.helper=!\(AgentHookInstaller.shellQuoted($0)) auth git-credential"]
            }
            return Composer(
                directory: directory, remote: remote(settings.repository), remoteOptions: signIn ?? [],
                alternates: clones.compactMap(\.commonDir).filter(holdsWholeHistory).map { $0 + "/objects" }, tools: tools
            )
        }

        /// A shallow or partial clone lacks objects that git, borrowing from
        /// it, would take for present and never fetch.
        static func holdsWholeHistory(_ commonDir: String) -> Bool {
            let packs = (try? FileManager.default.contentsOfDirectory(atPath: commonDir + "/objects/pack")) ?? []
            return !FileManager.default.fileExists(atPath: commonDir + "/shallow") && !packs.contains { $0.hasSuffix(".promisor") }
        }

        // MARK: Compose

        func compose(_ request: CompositionRequest) -> CompositionAnswer {
            defer { if request.isForecast { try? FileManager.default.removeItem(at: directory) } }
            do {
                return .composed(try composed(request))
            } catch let failure as Failure {
                return failure.isFetch ? .notFetched(failure.message) : .failed(failure.message)
            } catch {
                return .failed(error.localizedDescription)
            }
        }

        /// Every rider merged in order when git merges them all. On a
        /// conflict, each one is tried alone and each pair together; the
        /// riders those trials allow are merged first, then the others in
        /// turn, and the better of the two trains git really made is kept.
        private func composed(_ request: CompositionRequest) throws -> Composition {
            try start()
            let heads = request.riders.map(\.head)
            try fetch([request.base] + heads)
            let brings = try heads.map { Set(try lines(["rev-list", $0, "--not", request.base])) }
            let all = Array(heads.indices)
            let selected = Set(request.riders.map(\.number))
            let outside = request.open.filter { !selected.contains($0.key) }
            var links = Links()
            for index in all {
                links.stowaway[index] = outside.filter { brings[index].contains($0.value) }.keys.min()
                links.needs[index] = Set(all.filter { heads[$0] != heads[index] && brings[index].contains(heads[$0]) })
                links.twins[index] = Set(all.filter { $0 != index && heads[$0] == heads[index] })
            }
            let first = try attempt(all, request: request, links: links)
            var chosen = first
            var hints = Hints()
            if !first.conflicts.isEmpty {
                hints = try self.hints(request: request, links: links, conflicted: Set(first.conflicts.keys))
                let candidates = MergeTrain.Candidates(
                    count: all.count, waited: request.waited, conflicts: Set(hints.pairs.keys), needs: links.together,
                    barred: Set(links.stowaway.keys).union(hints.base.keys)
                )
                if let picked = MergeTrain.riders(of: candidates), Set(picked) != Set(first.riders) {
                    // The pairs are a hint: what they allow may still conflict together, and what they ruled out may then merge.
                    let second = try attempt(picked + all.filter { !picked.contains($0) }, request: request, links: links)
                    if MergeTrain.isBetter(second.riders.sorted(), than: first.riders.sorted(), waited: request.waited) { chosen = second }
                }
            }
            let riding = Set(chosen.riders)
            let number = { (index: Int) in request.riders[index].number }
            let leftOut = all.filter { !riding.contains($0) }.map { index -> Composition.LeftOut in
                let seen = chosen.conflicts[index]
                // Of the riders merged before it, those it is known not to merge with; none known: all of them.
                let paired = (seen?.after ?? []).filter { hints.pairs[MergeTrain.Pair(index, $0)] != nil }
                let reason: Composition.Reason
                if let stowaway = links.stowaway[index] {
                    reason = .needs(stowaway)
                } else if let missing = links.together[index, default: []].sorted().first(where: { !riding.contains($0) }) {
                    reason = .needs(number(missing))
                } else if let paths = hints.base[index] {
                    reason = .conflictsWithBase(paths: paths)
                } else if !paired.isEmpty {
                    reason = .conflicts(with: paired.map(number),
                                        paths: Set(paired.flatMap { hints.pairs[MergeTrain.Pair(index, $0)] ?? [] }).sorted())
                } else {
                    reason = .conflicts(with: (seen?.after ?? []).map(number), paths: seen?.paths ?? [])
                }
                return Composition.LeftOut(number: number(index), reason: reason)
            }
            return Composition(
                base: request.base, head: chosen.tip,
                tree: try line(["rev-parse", "--verify", chosen.tip + "^{tree}"]),
                parts: chosen.riders.map { Train.Part(number: number($0), commit: chosen.commits[$0] ?? chosen.tip) },
                leftOut: leftOut,
                commits: Set(try lines(["rev-list", chosen.tip, "--not", request.base]))
            )
        }

        /// `riders` merged in their order, each after those it needs: one
        /// stays out when a pull request it rides with did, or on a conflict.
        private func attempt(_ riders: [Int], request: CompositionRequest, links: Links) throws -> Attempt {
            var attempt = Attempt(tip: request.base)
            var tried: Set<Int> = []
            let together = links.together
            for index in MergeTrain.mergeOrder(riders, needs: links.needs) {
                let lacksOne = together[index, default: []].contains {
                    !riders.contains($0) || (tried.contains($0) && !attempt.riders.contains($0))
                }
                tried.insert(index)
                guard links.stowaway[index] == nil, !lacksOne else { continue }
                let rider = request.riders[index]
                // In the train already: the head of a rider merged before it, or one the base holds.
                if try isAncestor(rider.head, of: attempt.tip) {
                    attempt.commits[index] = attempt.tip
                    attempt.riders.append(index)
                    continue
                }
                switch try trial(rider, into: attempt.tip) {
                case .clean(let tree):
                    attempt.tip = try commit(tree, of: rider, onto: attempt.tip, as: request.identity)
                    attempt.commits[index] = attempt.tip
                    attempt.riders.append(index)
                case .conflict(let paths):
                    attempt.conflicts[index] = (paths, attempt.riders)
                }
            }
            return attempt
        }

        /// Each rider alone on the base, then each pair of those that merge
        /// there. Past `MergeTrain.searchLimit`, only the riders that
        /// conflicted are tried alone, to tell the base from the other riders.
        private func hints(request: CompositionRequest, links: Links, conflicted: Set<Int>) throws -> Hints {
            var hints = Hints()
            var alone: [Int: String] = [:]
            let all = Array(request.riders.indices)
            let searches = all.count <= MergeTrain.searchLimit
            for index in all where links.stowaway[index] == nil && (searches || conflicted.contains(index)) {
                switch try trial(request.riders[index], into: request.base) {
                case .clean(let tree): alone[index] = try commit(tree, of: request.riders[index], onto: request.base, as: request.identity)
                case .conflict(let paths): hints.base[index] = paths
                }
            }
            guard searches else { return hints }
            let together = links.together
            for (one, tip) in alone.sorted(by: { $0.key < $1.key }) {
                for other in all where other > one && alone[other] != nil
                    && !together[one, default: []].contains(other) && !together[other, default: []].contains(one) {
                    if case .conflict(let paths) = try trial(request.riders[other], into: tip) {
                        hints.pairs[MergeTrain.Pair(one, other)] = paths
                    }
                }
            }
            return hints
        }

        /// git's own merge of the rider's head into `tip`: exit 0 is a
        /// tree, 1 a conflict, anything else git failing.
        private func trial(_ rider: CompositionRequest.Rider, into tip: String) throws -> Trial {
            let merged = git(["merge-tree", "--write-tree", "--name-only", "--no-messages", tip, rider.head])
            let lines = merged.stdout.split(separator: "\n").map(String.init)
            switch merged.status {
            case 0 where lines.count == 1: return .clean(tree: lines[0])
            case 1 where !lines.isEmpty: return .conflict(paths: Array(lines.dropFirst()))
            default: throw Failure(message: "git couldn’t try the merge of #\(rider.number): \(WorktreeCleanup.output(of: merged)).")
            }
        }

        private func commit(_ tree: String, of rider: CompositionRequest.Rider, onto tip: String, as identity: Identity) throws -> String {
            try line(["commit-tree", tree, "-p", tip, "-p", rider.head, "-m", rider.message], identity: identity)
        }

        private func isAncestor(_ commit: String, of tip: String) throws -> Bool {
            let result = git(["merge-base", "--is-ancestor", commit, tip])
            guard result.status == 0 || result.status == 1 else {
                throw Failure(message: "git couldn’t compare \(WorktreeCleanup.short(commit)) with the train: \(WorktreeCleanup.output(of: result)).")
            }
            return result.status == 0
        }

        // MARK: Repository

        /// A new, empty repository in place of the last train's.
        private func start() throws {
            let parent = directory.deletingLastPathComponent()
            do {
                if FileManager.default.fileExists(atPath: directory.path) { try FileManager.default.removeItem(at: directory) }
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            } catch {
                throw Failure(message: "Nirux couldn’t prepare \(directory.path): \(error.localizedDescription).")
            }
            let made = git(["init", "--quiet", "--bare", "--template="])
            guard made.status == 0 else { throw Failure(message: "git couldn’t make \(directory.path): \(WorktreeCleanup.output(of: made)).") }
            let borrowed = alternates.filter { FileManager.default.fileExists(atPath: $0) }
            guard !borrowed.isEmpty else { return }
            do {
                try (borrowed.joined(separator: "\n") + "\n").write(
                    to: directory.appendingPathComponent("objects/info/alternates"), atomically: true, encoding: .utf8
                )
            } catch {
                throw Failure(message: "Nirux couldn’t prepare \(directory.path): \(error.localizedDescription).")
            }
        }

        /// The commits by name: no ref is written here.
        private func fetch(_ commits: [String]) throws {
            let wanted = commits.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
            let fetched = git(remoteOptions + ["-c", "gc.auto=0", "fetch", "--quiet", "--no-tags", "--no-write-fetch-head", remote] + wanted,
                              timeout: Self.networkTimeout)
            guard fetched.status == 0 else {
                throw Failure(message: "git couldn’t fetch the commits: \(WorktreeCleanup.output(of: fetched)).", isFetch: true)
            }
            for commit in wanted where git(["cat-file", "-e", commit + "^{commit}"]).status != 0 {
                throw Failure(message: "The fetch didn’t bring commit \(WorktreeCleanup.short(commit)).")
            }
        }

        /// Nirux's environment without what steers git (a terminal's or a
        /// hook's `GIT_*`), then git pointed at this repository, with no
        /// configuration or attributes file but its defaults.
        private func environment(as identity: Identity?) -> BoundedProcess.Environment {
            var variables = ProcessInfo.processInfo.environment.merging(tools.environment) { _, given in given }
                .filter { !$0.key.hasPrefix("GIT_") && $0.key != CanaryChannel.tokenKey }
            variables.merge([
                "GIT_DIR": directory.path, "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1", "GIT_ATTR_NOSYSTEM": "1",
                // Unset, git reads ~/.config/git/attributes whatever the global configuration is.
                "GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "core.attributesFile", "GIT_CONFIG_VALUE_0": "/dev/null",
                "GIT_TERMINAL_PROMPT": "0", "GIT_ASKPASS": "/usr/bin/false", "LC_ALL": "C"
            ]) { _, own in own }
            if let identity {
                variables.merge([
                    "GIT_AUTHOR_NAME": identity.name, "GIT_AUTHOR_EMAIL": identity.email,
                    "GIT_COMMITTER_NAME": identity.name, "GIT_COMMITTER_EMAIL": identity.email
                ]) { _, own in own }
            }
            return .replaced(variables)
        }

        private func git(_ arguments: [String], identity: Identity? = nil, timeout: TimeInterval? = nil) -> GitResult {
            WorktreeCleanup.git(arguments, in: directory.deletingLastPathComponent().path, tools: tools, timeout: timeout,
                                environment: environment(as: identity))
        }

        private func lines(_ arguments: [String], identity: Identity? = nil) throws -> [String] {
            let result = git(arguments, identity: identity)
            guard result.status == 0 else {
                throw Failure(message: "git \(arguments.first ?? "") failed: \(WorktreeCleanup.output(of: result)).")
            }
            return result.stdout.split(separator: "\n").map(String.init)
        }

        private func line(_ arguments: [String], identity: Identity? = nil) throws -> String {
            let lines = try lines(arguments, identity: identity)
            guard lines.count == 1 else { throw Failure(message: "git \(arguments.first ?? "") answered \(lines.count) lines.") }
            return lines[0]
        }

        // MARK: Publish

        /// What `publish` runs after git's own options. The lease on no
        /// commit makes the push create the branch or fail: a plain push
        /// would move a branch already there.
        static func publishArguments(branch: String, commit: String, remote: String) -> [String] {
            let ref = "refs/heads/\(branch)"
            return ["push", "--porcelain", "--force-with-lease=\(ref):", remote, "\(commit):\(ref)"]
        }

        /// Creates `branch` at `commit` on the remote. Sent only when git
        /// reports a new branch: one already there, even at that commit, isn't
        /// this train's to open or delete.
        func publish(branch: String, commit: String) -> MutationResult {
            let pushed = git(remoteOptions + Self.publishArguments(branch: branch, commit: commit, remote: remote), timeout: Self.networkTimeout)
            let ref = "refs/heads/\(branch)"
            let report = pushed.stdout.split(separator: "\n").map { $0.split(separator: "\t", maxSplits: 2).map(String.init) }
                .first { $0.count >= 2 && $0[1].hasSuffix(":" + ref) }
            switch report?[0] {
            case "*" where pushed.status == 0:
                return .sent
            case "=":
                return .refused(status: nil, message: "\(branch) is already there at that commit, so this push didn’t create it")
            case "!":
                // The lease on no commit failed: git calls it stale.
                let summary = report?.last ?? "rejected"
                return .refused(status: nil, message: summary.contains("stale info") ? "\(branch) is already there, at another commit" : summary)
            default:
                return .uncertain(WorktreeCleanup.output(of: pushed))
            }
        }
    }
}
