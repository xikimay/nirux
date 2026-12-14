import XCTest
@testable import Nirux

/// The train's composer on real, temporary repositories: `forge` plays
/// GitHub, its branches the pull requests' heads. Offline; git runs without
/// the developer's configuration.
final class MergeQueueComposerTests: XCTestCase {
    private var root: String!
    private var forge: String!
    private let identity = MergeQueue.Identity(name: "Queue Tester", email: "7+tester@users.noreply.github.com")
    private let authoring = [
        "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_AUTHOR_NAME": "Author", "GIT_AUTHOR_EMAIL": "author@example.com",
        "GIT_COMMITTER_NAME": "Author", "GIT_COMMITTER_EMAIL": "author@example.com"
    ]
    private let view = """
    struct TasksTab {
        var tasks: [String] = []
        var needsYou = false

        func title(of task: String) -> String {
            task.capitalized
        }

        func count() -> Int {
            tasks.count
        }
    }

    """

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("nirux-composer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        root = try XCTUnwrap(base.path.realPath)
        forge = root + "/forge"
        try FileManager.default.createDirectory(atPath: forge, withIntermediateDirectories: true)
        try git(["init", "-q", "-b", "main"])
        try commit(["list.txt": list(), "TasksTab.swift": view])
    }

    override func tearDown() {
        if let root { try? FileManager.default.removeItem(atPath: root) }
    }

    // MARK: Composition

    func testEveryRiderIsOneMergeOnTheFirstParentLineByTheQueuesIdentity() throws {
        let one = try head("feat/1", ["a.txt": "a\n"])
        let two = try head("feat/2", ["b.txt": "b\n"])
        let base = try git(["rev-parse", "main"])
        let refs = try git(["for-each-ref"])

        let composition = try compose(request([(1, one), (2, two)]))
        XCTAssertEqual(composition.leftOut, [])
        XCTAssertEqual(composition.base, base)
        XCTAssertEqual(composition.parts.map(\.number), [1, 2])
        XCTAssertEqual(composition.parts.last?.commit, composition.head)
        XCTAssertEqual(composition.commits, [one, two, composition.parts[0].commit, composition.head], "its riders' commits and its own merges")
        // The shape .github/workflows and cancel-rider-runs.sh read: each head the second parent of a merge.
        XCTAssertEqual(try train(["rev-list", "--first-parent", "--parents", "\(base)..\(composition.head)"]), """
        \(composition.head) \(composition.parts[0].commit) \(two)
        \(composition.parts[0].commit) \(base) \(one)
        """)
        XCTAssertEqual(try train(["log", "-1", "--format=%an <%ae>|%cn <%ce>|%s", composition.head]),
                       "Queue Tester <7+tester@users.noreply.github.com>|Queue Tester <7+tester@users.noreply.github.com>|"
                           + "Merge pull request #2 from acme/feat/2")
        XCTAssertEqual(try train(["rev-parse", composition.head + "^{tree}"]), composition.tree)
        XCTAssertEqual(try train(["ls-tree", "--name-only", composition.head]), "TasksTab.swift\na.txt\nb.txt\nlist.txt")
        XCTAssertEqual(try git(["for-each-ref"]), refs, "composing pushes nothing")
        XCTAssertEqual(try train(["for-each-ref"]), "", "nor names anything in its own repository")

        let reversed = try compose(request([(2, two), (1, one)]))
        XCTAssertEqual(reversed.tree, composition.tree, "the same files in any order")
        XCTAssertEqual(reversed.parts.map(\.number), [2, 1])
    }

    /// GitHub's merges refused #1165 of 2026-12-13 for this: they don't follow a rename.
    func testARenameOnOneSideAndAnEditOnTheOtherMerge() throws {
        let renamed = try head("feat/1", ["TasksTab.swift": nil, "TasksView.swift": view.replacingOccurrences(of: "TasksTab", with: "TasksView")])
        let edited = try head("feat/2", ["TasksTab.swift": view.replacingOccurrences(of: "needsYou", with: "needsAnswer")])

        let composition = try compose(request([(1, renamed), (2, edited)]))
        XCTAssertEqual(composition.leftOut, [])
        XCTAssertEqual(try train(["ls-tree", "--name-only", composition.head]), "TasksView.swift\nlist.txt")
        let merged = try train(["show", composition.head + ":TasksView.swift"])
        XCTAssertTrue(merged.contains("struct TasksView") && merged.contains("needsAnswer"), merged)
    }

    /// GitHub's merges refused #1166–#1168 of 2026-12-13 for this: a stack
    /// whose branches each merged the base has two merge bases with a train
    /// that holds its parent.
    func testAStackWhoseChildMergedTheBaseRidesWholeAndNeverWithoutItsParent() throws {
        let parent = try head("feat/1", ["list.txt": list([3: "parent"])])
        try head("feat/2", from: "feat/1", ["list.txt": list([3: "parent", 12: "child"])])
        try git(["switch", "-q", "main"])
        try commit(["list.txt": list([18: "main moved"])])
        try git(["switch", "-q", "feat/2"])
        try git(["merge", "-q", "--no-edit", "main"])
        let child = try git(["rev-parse", "HEAD"])

        let composition = try compose(request([(1, parent), (2, child)]))
        XCTAssertEqual(composition.leftOut, [])
        XCTAssertEqual(composition.parts.map(\.number), [1, 2])
        XCTAssertEqual(try train(["merge-base", "--all", composition.parts[0].commit, child]).split(separator: "\n").count, 2,
                       "the case: two merge bases")
        XCTAssertEqual(try train(["show", composition.head + ":list.txt"]) + "\n", list([3: "parent", 12: "child", 18: "main moved"]))

        // The child first in the order still merges after its parent.
        XCTAssertEqual(try compose(request([(2, child), (1, parent)])).parts.map(\.number), [1, 2])

        // Alone, it would land its parent's commits and mark that pull request merged.
        let alone = try compose(request([(2, child)], open: [1: parent, 2: child]))
        XCTAssertEqual(alone.leftOut, [.init(number: 2, reason: .needs(1))])
        XCTAssertEqual(alone.parts, [])
        XCTAssertEqual(alone.head, alone.base)

        // No open pull request holds the parent's commits any more: they are the child's.
        XCTAssertEqual(try compose(request([(2, child)])).parts.map(\.number), [2])
    }

    /// The train of 2026-12-13 with a seventh pull request first in the
    /// order: tried in order, it would keep the stack out and four would ride.
    func testOneRiderThatConflictsWithAStackDoesNotKeepItOutUnlessItWaited() throws {
        let parent = try head("feat/1", ["list.txt": list([3: "parent"])])
        let child = try head("feat/2", from: "feat/1", ["list.txt": list([3: "parent", 8: "child"])])
        let grandchild = try head("feat/3", from: "feat/2", ["list.txt": list([3: "parent", 8: "child", 14: "grandchild"])])
        let free = try (4...6).map { try head("feat/\($0)", ["file\($0).txt": "\($0)\n"]) }
        let other = try head("feat/9", ["list.txt": list([3: "other"])])
        let riders = [(9, other), (1, parent), (2, child), (3, grandchild), (4, free[0]), (5, free[1]), (6, free[2])]

        let composition = try compose(request(riders))
        XCTAssertEqual(composition.parts.map(\.number), [1, 2, 3, 4, 5, 6])
        XCTAssertEqual(composition.leftOut, [.init(number: 9, reason: .conflicts(with: [1, 2, 3], paths: ["list.txt"]))])
        XCTAssertEqual(try train(["show", composition.head + ":list.txt"]) + "\n", list([3: "parent", 8: "child", 14: "grandchild"]))

        let waited = try compose(request(riders, waited: 1))
        XCTAssertEqual(waited.parts.map(\.number), [9, 4, 5, 6], "it left a train before: no later one takes its place")
        XCTAssertEqual(waited.leftOut, [
            .init(number: 1, reason: .conflicts(with: [9], paths: ["list.txt"])),
            .init(number: 2, reason: .needs(1)),
            .init(number: 3, reason: .needs(1)),
        ])
    }

    func testOfThreeThatChangeTheSameLineOneRidesAndGitNeverPicksASide() throws {
        let heads = try (1...3).map { try head("feat/\($0)", ["list.txt": list([3: "change \($0)"])]) }
        let composition = try compose(request([(1, heads[0]), (2, heads[1]), (3, heads[2])]))
        XCTAssertEqual(composition.parts.map(\.number), [1])
        XCTAssertEqual(composition.leftOut, [
            .init(number: 2, reason: .conflicts(with: [1], paths: ["list.txt"])),
            .init(number: 3, reason: .conflicts(with: [1], paths: ["list.txt"])),
        ])
        XCTAssertEqual(try train(["show", composition.head + ":list.txt"]) + "\n", list([3: "change 1"]))
    }

    /// The pairs are a hint: pull requests that merge two by two may not
    /// merge together, and one the pairs ruled out may then ride.
    func testAConflictOfThreeThatNoPairShowsIsFoundOnTheRealTrain() throws {
        // #1 rewrites half the file and #2 renames it: on both, git no longer finds the file #6 edits.
        let rewritten = try head("feat/1", ["list.txt": list(Dictionary(uniqueKeysWithValues: (1...10).map { ($0, "rewritten \($0)") }))])
        let renamed = try head("feat/2", ["list.txt": nil, "items.txt": list([12: "renamed 12", 13: "renamed 13"])])
        let edited = try head("feat/6", ["list.txt": list([18: "six"]), "other.txt": "six\n"])
        for pair in [[(1, rewritten), (2, renamed)], [(1, rewritten), (6, edited)], [(2, renamed), (6, edited)]] {
            XCTAssertEqual(try compose(request(pair)).leftOut, [], "\(pair.map(\.0)) merge")
        }
        XCTAssertEqual(try compose(request([(1, rewritten), (2, renamed), (6, edited)])).leftOut,
                       [.init(number: 6, reason: .conflicts(with: [1, 2], paths: ["list.txt"]))])

        // #9 is first and conflicts with four; #7 only with #6, which the pairs prefer to it.
        let third = try head("feat/3", ["h1.txt": "three\n"])
        let fourth = try head("feat/4", ["h2.txt": "four\n"])
        let first = try head("feat/9", ["list.txt": list([1: "nine", 12: "nine"]), "h1.txt": "nine\n", "h2.txt": "nine\n"])
        let last = try head("feat/7", ["other.txt": "seven\n"])
        let composition = try compose(request([(9, first), (1, rewritten), (2, renamed), (3, third), (4, fourth), (6, edited), (7, last)]))
        XCTAssertEqual(composition.parts.map(\.number), [1, 2, 3, 4, 7], "#7 rides once #6 is found not to")
        XCTAssertEqual(composition.leftOut.map(\.number), [9, 6])
        guard case .conflicts(with: [1, 2, 3, 4], let paths)? = composition.leftOut.first?.reason else {
            return XCTFail("\(String(describing: composition.leftOut.first))")
        }
        XCTAssertTrue(Set(["h1.txt", "h2.txt", "list.txt"]).isSubset(of: paths), "\(paths)")
        XCTAssertEqual(composition.leftOut.last?.reason, .conflicts(with: [1, 2, 3, 4], paths: ["list.txt"]),
                       "the conflict git found on the train, not the pair with #7, which merged after")
    }

    func testAShallowOrPartialCloneLendsNoObjects() throws {
        try commit(["b.txt": "b\n"])
        try git(["config", "uploadpack.allowFilter", "true"])
        for (name, option) in [("shallow", "--depth=1"), ("partial", "--filter=blob:none")] {
            try BranchReviewRepositoryTestCase.git(["clone", "-q", option, "file://" + forge, root + "/" + name], at: root, environment: authoring)
        }
        XCTAssertTrue(MergeQueue.Composer.holdsWholeHistory(forge + "/.git"))
        XCTAssertFalse(MergeQueue.Composer.holdsWholeHistory(root + "/shallow/.git"), "git would take the commits it lacks for present")
        XCTAssertFalse(MergeQueue.Composer.holdsWholeHistory(root + "/partial/.git"), "and the files a partial clone left on its remote")
    }

    func testAConflictWithTheBaseIsToldFromOneWithARider() throws {
        let behind = try head("feat/1", ["list.txt": list([3: "rider"])])
        let free = try head("feat/2", ["a.txt": "a\n"])
        try git(["switch", "-q", "main"])
        try commit(["list.txt": list([3: "main"])])

        let composition = try compose(request([(1, behind), (2, free)]))
        XCTAssertEqual(composition.parts.map(\.number), [2])
        XCTAssertEqual(composition.leftOut, [.init(number: 1, reason: .conflictsWithBase(paths: ["list.txt"]))])
    }

    func testRidersAtOneHeadShareAMergeAndAHeadTheBaseHoldsTakesNone() throws {
        let one = try head("feat/1", ["a.txt": "a\n"])
        let base = try git(["rev-parse", "main"])

        let twins = try compose(request([(1, one), (2, one)]))
        XCTAssertEqual(twins.parts, [.init(number: 1, commit: twins.head), .init(number: 2, commit: twins.head)])
        XCTAssertEqual(try train(["rev-list", "--count", "--first-parent", "\(base)..\(twins.head)"]), "1")

        // The twin outside the train would read merged with it.
        XCTAssertEqual(try compose(request([(1, one)], open: [1: one, 2: one])).leftOut, [.init(number: 1, reason: .needs(2))])

        let held = try compose(request([(3, base)]))
        XCTAssertEqual(held.parts, [.init(number: 3, commit: base)])
        XCTAssertEqual(held.head, base)
        XCTAssertEqual(held.commits, [])
    }

    /// A draft, or a pull request into another branch, is open too.
    func testAnOpenPullRequestOutsideTheTrainKeepsItsCommitsOut() throws {
        let draft = try head("feat/1", ["a.txt": "a\n"])
        let built = try head("feat/2", from: "feat/1", ["b.txt": "b\n"])
        let free = try head("feat/3", ["c.txt": "c\n"])

        let composition = try compose(request([(2, built), (3, free)], open: [1: draft, 2: built, 3: free]))
        XCTAssertEqual(composition.parts.map(\.number), [3])
        XCTAssertEqual(composition.leftOut, [.init(number: 2, reason: .needs(1))])
        XCTAssertFalse(composition.commits.contains(draft))
    }

    func testPastTheSearchLimitRidersAreOnlyTriedInTheirOrder() throws {
        let other = try head("feat/90", ["list.txt": list([3: "other"])])
        let parent = try head("feat/91", ["list.txt": list([3: "parent"])])
        let child = try head("feat/92", from: "feat/91", ["list.txt": list([3: "parent", 8: "child"])])
        let free = try (1...10).map { ($0, try head("feat/\($0)", ["file\($0).txt": "\($0)\n"])) }

        let composition = try compose(request([(90, other), (91, parent), (92, child)] + free))
        XCTAssertEqual(composition.parts.map(\.number), [90] + Array(1...10), "13 riders: no search for the two a search would add")
        XCTAssertEqual(composition.leftOut, [
            .init(number: 91, reason: .conflicts(with: [90], paths: ["list.txt"])),
            .init(number: 92, reason: .needs(91)),
        ])
    }

    func testAForecastComposesInARepositoryOfItsOwnAndLeavesNone() throws {
        let installed = { (dryRun: Bool, forecast: Bool) in
            MergeQueue.Composer.installed(folders: [], settings: MQ.settings(), dryRun: dryRun, forecast: forecast).directory.lastPathComponent
        }
        XCTAssertEqual([installed(false, false), installed(true, false)], ["widgets.git", "widgets.dry-run.git"])
        let trials = [installed(false, true), installed(true, true)]
        XCTAssertTrue(trials.allSatisfy { $0.hasPrefix("widgets.forecast-") && $0.hasSuffix(".git") }, "\(trials)")
        XCTAssertNotEqual(trials[0], trials[1], "two trials at once never share one")

        var trial = try request([(1, try head("feat/1", ["a.txt": "a\n"]))])
        trial.isForecast = true
        let composer = composer()
        guard case .composed(let composition) = composer.compose(trial) else { return XCTFail("the trial didn't compose") }
        XCTAssertEqual(composition.parts.map(\.number), [1])
        XCTAssertFalse(FileManager.default.fileExists(atPath: composer.directory.path), "gone with its answer")
    }

    func testGitFailingIsNotAConflict() throws {
        let one = try head("feat/1", ["a.txt": "a\n"])
        // A fetch that fails is a read GitHub didn't answer: the queue tries it again.
        let missing = composer().compose(try request([(1, one), (2, String(repeating: "f", count: 40))]))
        guard case .notFetched(let unknown) = missing, case .failure(.noAnswer(let retried)) = missing.read else {
            return XCTFail("a commit the remote lacks composed a train, or stopped the queue: \(missing)")
        }
        XCTAssertTrue(unknown.hasPrefix("git couldn’t fetch the commits"), unknown)
        XCTAssertEqual(retried, unknown)

        try git(["switch", "-q", "--orphan", "elsewhere"])
        let unrelated = try commit(["z.txt": "z\n"])
        guard case .failed(let refused) = composer().compose(try request([(1, one), (5, unrelated)])) else {
            return XCTFail("a merge git refuses read as a conflict")
        }
        XCTAssertTrue(refused.hasPrefix("git couldn’t try the merge of #5"), refused)
    }

    /// Nirux's environment, a hook's or a terminal's, redirects nothing and configures nothing.
    func testNoSettingOrRepositoryOfTheUsersIsReadOrWritten() throws {
        let renamed = try head("feat/1", ["TasksTab.swift": nil, "TasksView.swift": view.replacingOccurrences(of: "TasksTab", with: "TasksView")])
        let edited = try head("feat/2", ["TasksTab.swift": view.replacingOccurrences(of: "needsYou", with: "needsAnswer")])
        let settings = root + "/gitconfig"
        try "[merge]\n\trenames = false\n[user]\n\tname = Mallory\n\temail = mallory@example.com\n[commit]\n\tgpgSign = true\n"
            .write(toFile: settings, atomically: true, encoding: .utf8)

        // A union merge would join both sides of a conflict without a word.
        let one = try head("feat/3", ["list.txt": list([3: "three"])])
        let other = try head("feat/4", ["list.txt": list([3: "four"])])
        try FileManager.default.createDirectory(atPath: root + "/home/.config/git", withIntermediateDirectories: true)
        try "* merge=union\n".write(toFile: root + "/home/.config/git/attributes", atomically: true, encoding: .utf8)
        let state = { [self] in
            try [git(["for-each-ref"]), git(["status", "--porcelain=v2", "--branch"]), git(["stash", "list"]),
                 String(contentsOfFile: forge + "/.git/config", encoding: .utf8),
                 FileManager.default.contentsOfDirectory(atPath: forge + "/.git").sorted().joined(separator: " ")]
        }
        let before = try state()

        let hostile = composer(environment: [
            "HOME": root + "/home", "XDG_CONFIG_HOME": root + "/home/.config",
            "GIT_DIR": forge + "/.git", "GIT_WORK_TREE": forge, "GIT_INDEX_FILE": forge + "/.git/index",
            "GIT_OBJECT_DIRECTORY": root + "/nowhere", "GIT_SHALLOW_FILE": root + "/nowhere", "GIT_ATTR_SOURCE": "feat/1",
            "GIT_TEMPLATE_DIR": root + "/nowhere", "GIT_CONFIG_GLOBAL": settings,
            "GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "merge.renames", "GIT_CONFIG_VALUE_0": "false",
            "GIT_AUTHOR_NAME": "Mallory", "GIT_COMMITTER_EMAIL": "mallory@example.com",
        ])
        guard case .composed(let composition) = hostile.compose(try request([(1, renamed), (2, edited), (3, one), (4, other)])) else {
            return XCTFail("the environment broke the composition")
        }
        XCTAssertEqual(composition.leftOut, [.init(number: 4, reason: .conflicts(with: [3], paths: ["list.txt"]))],
                       "renames are followed whatever merge.renames says, and no attributes file merges a conflict away")
        XCTAssertEqual(try train(["log", "-1", "--format=%an <%ae> %cn <%ce>", composition.head]),
                       "Queue Tester <7+tester@users.noreply.github.com> Queue Tester <7+tester@users.noreply.github.com>")
        XCTAssertEqual(try state(), before)
    }

    func testAClonesObjectsAreBorrowedNotFetched() throws {
        let one = try head("feat/1", ["a.txt": "a\n"])
        let two = try head("feat/2", ["b.txt": "b\n"])
        let fetched = try compose(request([(1, one), (2, two)]))
        XCTAssertGreaterThan(try ownObjects(), 3)

        guard case .composed(let borrowed) = composer(alternates: [forge + "/.git/objects", root + "/gone/objects"])
            .compose(try request([(1, one), (2, two)])) else { return XCTFail("no train") }
        XCTAssertEqual(borrowed.tree, fetched.tree)
        XCTAssertEqual(try ownObjects(), 3, "two merges and the second's tree (the first's is its rider's): the rest is the clone's")
    }

    /// The objects in the composer's own repository, loose or packed.
    private func ownObjects() throws -> Int {
        try train(["count-objects", "-v"]).split(separator: "\n").reduce(0) { sum, line in
            let fields = line.split(separator: " ")
            return ["count:", "in-pack:"].contains(String(fields[0])) ? sum + (Int(fields[1]) ?? 0) : sum
        }
    }

    // MARK: Publication

    func testPublishingCreatesTheBranchAndNeverMovesOneAlreadyThere() throws {
        let one = try head("feat/1", ["a.txt": "a\n"])
        let base = try git(["rev-parse", "main"])
        let origin = root + "/origin.git"
        try BranchReviewRepositoryTestCase.git(["clone", "-q", "--bare", forge, origin], at: root, environment: authoring)
        let remote = { (arguments: [String]) in
            try BranchReviewRepositoryTestCase.git(["--git-dir", origin] + arguments, at: self.root, environment: self.authoring)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let publisher = composer(remote: origin)
        guard case .composed(let composition) = publisher.compose(try request([(1, one)])) else { return XCTFail("no train") }
        let refs = try remote(["for-each-ref"])

        XCTAssertEqual(publisher.publish(branch: "nirux-train/new", commit: composition.head), .sent)
        XCTAssertEqual(try remote(["rev-parse", "refs/heads/nirux-train/new"]), composition.head)
        XCTAssertEqual(try remote(["for-each-ref", "--format=%(refname)"]).split(separator: "\n").count, refs.split(separator: "\n").count + 1,
                       "one branch more, nothing else")

        // The same commit already there: git calls the push a success, but it created nothing.
        guard case .refused(nil, let same) = publisher.publish(branch: "nirux-train/new", commit: composition.head) else {
            return XCTFail("a branch already there read as created")
        }
        XCTAssertTrue(same.contains("already there at that commit"), same)

        // A branch at the base: a plain push would fast-forward it.
        try remote(["update-ref", "refs/heads/nirux-train/taken", base])
        guard case .refused(nil, let taken) = publisher.publish(branch: "nirux-train/taken", commit: composition.head) else {
            return XCTFail("a branch already there was moved")
        }
        XCTAssertTrue(taken.contains("already there, at another commit"), taken)
        XCTAssertEqual(try remote(["rev-parse", "refs/heads/nirux-train/taken"]), base)

        let lost = MergeQueue.Composer(directory: publisher.directory, remote: root + "/nowhere.git", tools: publisher.tools)
        guard case .uncertain = lost.publish(branch: "nirux-train/lost", commit: composition.head) else {
            return XCTFail("no answer from the remote read as an answer")
        }
    }

    // MARK: Fixture

    private func list(_ changes: [Int: String] = [:]) -> String {
        (1...20).map { changes[$0] ?? "line \($0)" }.joined(separator: "\n") + "\n"
    }

    @discardableResult
    private func git(_ arguments: [String]) throws -> String {
        try BranchReviewRepositoryTestCase.git(arguments, at: forge, environment: authoring).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// git in the composer's own repository.
    private func train(_ arguments: [String]) throws -> String {
        try BranchReviewRepositoryTestCase.git(["--git-dir", root + "/train.git"] + arguments, at: root, environment: authoring)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Writes `files` (nil deletes one) and commits them on the branch checked out.
    @discardableResult
    private func commit(_ files: [String: String?]) throws -> String {
        for (name, content) in files {
            if let content {
                try content.write(toFile: forge + "/" + name, atomically: true, encoding: .utf8)
            } else {
                try FileManager.default.removeItem(atPath: forge + "/" + name)
            }
        }
        try git(["add", "-A"])
        try git(["commit", "-q", "-m", "change"])
        return try git(["rev-parse", "HEAD"])
    }

    /// A pull request's head: a new branch from `start` with one commit of `files`.
    @discardableResult
    private func head(_ branch: String, from start: String = "main", _ files: [String: String?]) throws -> String {
        try git(["switch", "-q", "-c", branch, start])
        return try commit(files)
    }

    private func composer(remote: String? = nil, alternates: [String] = [], environment: [String: String] = [:]) -> MergeQueue.Composer {
        MergeQueue.Composer(directory: URL(fileURLWithPath: root + "/train.git"), remote: remote ?? forge, alternates: alternates,
                            tools: WorktreeCleanup.Tools(environment: environment, timeout: 30))
    }

    /// `open`: every open pull request's head; the riders alone when nil.
    private func request(_ riders: [(Int, String)], waited: Int = 0, open: [Int: String]? = nil) throws -> MergeQueue.CompositionRequest {
        MergeQueue.CompositionRequest(
            base: try git(["rev-parse", "main"]),
            riders: riders.map { .init(number: $0.0, head: $0.1, message: "Merge pull request #\($0.0) from acme/feat/\($0.0)") },
            waited: waited, open: open ?? Dictionary(riders, uniquingKeysWith: { first, _ in first }), identity: identity
        )
    }

    private func compose(_ request: MergeQueue.CompositionRequest) throws -> MergeQueue.Composition {
        switch composer().compose(request) {
        case .composed(let composition): return composition
        case .failed(let message), .notFetched(let message):
            throw NSError(domain: "composer", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
    }
}
