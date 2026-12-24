import Foundation
import NiruxCore

/// A repository's code as what a commit of origin lacks, so that a clone of origin and a small pack make it whole.
extension CloudSnapshot {
    struct Code: Equatable, Sendable {
        /// origin as a machine clones it (`originURL`).
        let url: String
        /// The commit of origin the pack builds on.
        let base: String
        /// "fix/csv"
        let branch: String
        let head: String
        /// Every file but those git ignores, the work in progress included. A repository nested there, a submodule or not,
        /// is only the commit it is at.
        let tree: String
        /// What `head` and `tree` need and `base` lacks.
        let pack: Data
        /// The repositories nested there that a machine can't have whole.
        var nested: [String] = []
    }

    /// The code in `cwd`, read without writing to its repository. A staged version the file no longer has is left out.
    /// `patience`: how long git may read the files changed there, whose size says little about what they add to origin.
    static func code(in cwd: String, limit: Int = NiruxCloud.maxArchiveLength, patience: TimeInterval = 120) throws -> Code {
        let url = try originURL(in: cwd)
        let place = try place(of: cwd)
        let head = try git(["rev-parse", "HEAD"], in: place.root)
        let origin = try bases(of: head, in: place.root)
        return try withScratchFolder { scratch in
            let apart = try writingApart(from: place, in: scratch)
            try showHiddenChanges(in: place.root, apart: apart)
            do {
                try git(["add", "--all", "--sparse"], in: place.root, environment: apart, timeout: patience)
            } catch {
                throw explained(error, in: place.root, apart: apart)
            }
            let submodules = submodules(in: place.root)
            let nested = try values(in: run("/usr/bin/git", ["ls-files", "--stage", "-z"], in: place.root, environment: apart))
                .filter { $0.hasPrefix("160000") }.compactMap { $0.split(separator: "\t", maxSplits: 1).last.map(String.init) }
                .filter { !submodules.contains($0) || holdsWork(at: place.root + "/" + $0) }
            let tree = try git(["write-tree"], in: place.root, environment: apart)
            // Why: git leaves out what a base's files hold only for a commit that descends from it, not for a tree alone.
            let tip = try git(
                ["commit-tree", tree, "-p", head, "-m", "Nirux Cloud: the work in progress"], in: place.root, environment: apart.merging(identity) { $1 }
            )
            try requireNoLargeFile(in: tip, root: place.root, apart: apart)
            let most = limit / 4 * 3
            let tooMuch = Failure("What this branch adds to origin is too much to send: Nirux Cloud takes \(size(most)) at most.")
            func code(over base: String) throws -> Code {
                let pack = try runWithin(
                    most, "/usr/bin/git", ["pack-objects", "--quiet", "--revs", "--thin", "--stdout"], in: place.root,
                    environment: apart, input: Data("\(tip)\n^\(base)\n".utf8), timeout: 120
                )
                guard let pack else { throw tooMuch }
                return Code(url: url, base: base, branch: place.branch, head: head, tree: tree, pack: pack, nested: nested)
            }
            if let left = origin.left, left != origin.last, let code = try? code(over: left) { return code }
            return try code(over: origin.last)
        }
    }

    /// Brings `code` into this repository, its base fetched from origin if it isn't here, and returns what `applyReturn` puts
    /// in place of `taken`. Nothing is checked out, and `returnedRef` holds the commits.
    static func receive(_ code: Code, over taken: Taken, sessionID: String, in cwd: String) throws -> (head: String, tree: String) {
        guard let head = taken.head else { throw Failure("This task went online as a folder.") }
        guard [code.base, code.head, code.tree].allSatisfy(isObjectID) else { throw Failure("The copy names no commit.") }
        let root = try git(["rev-parse", "--show-toplevel"], in: cwd)
        if (try? git(["cat-file", "-e", code.base + "^{commit}"], in: root)) == nil {
            try git(["fetch", "--quiet", "--no-tags", "--no-write-fetch-head", "origin", code.base], in: root, timeout: 600)
        }
        try run("/usr/bin/git", ["index-pack", "--stdin", "--fix-thin", "--strict"], in: root, input: code.pack)
        guard try git(["cat-file", "-t", code.head], in: root) == "commit", try git(["cat-file", "-t", code.tree], in: root) == "tree" else {
            throw Failure("The copy names no commit.")
        }
        try git(["update-ref", returnedRef(sessionID), code.head], in: root)
        return try (installable(code.head, over: head, in: root), keepingHere(from: taken.content, in: code.tree, of: code.head, root: root))
    }

    /// `tree` where only this checkout can speak: the repositories nested in it, whose files never travel, stay as they are; the
    /// files of `sent` a new .gitignore leaves out stay too, for putting `tree` in place would delete them; and what this Mac
    /// leaves out on its own doesn't come in, unless `head` holds it.
    private static func keepingHere(from sent: String, in tree: String, of head: String, root: String) throws -> String {
        let here = try entries(in: sent, cwd: root), returned = try entries(in: tree, cwd: root), committed = try entries(in: head, cwd: root)
        let shared = "--exclude-per-directory=.gitignore"
        let newlyIgnored = try ignored(shared, by: tree, in: sent, root: root).subtracting(ignored(shared, by: sent, in: sent, root: root))
        let ignoredHere = try ignored("--exclude-standard", by: tree, in: tree, root: root).subtracting(ignored(shared, by: tree, in: tree, root: root))
        let folders = Set(returned.keys.flatMap(parents))
        func isRepository(_ entry: String) -> Bool { entry.hasPrefix("160000") }
        func isFree(_ path: String) -> Bool { !folders.contains(path) && parents(of: path).allSatisfy { returned[$0] == nil } }
        let kept = try here.filter { path, entry in
            guard isRepository(entry) else { return returned[path] == nil && newlyIgnored.contains(path) && isFree(path) }
            guard returned[path].map(isRepository) ?? isFree(path) else {
                throw Failure("\(path) is a repository here, and files where the session was.")
            }
            return true
        }
        let left = ignoredHere.filter { here[$0] == nil && committed[$0] == nil }
        return try withIndex(in: root, seededFrom: tree) { index in
            let changes = kept.map { "\($1)\t\($0)" } + left.map { "0 \(String(repeating: "0", count: tree.count))\t\($0)" }
            try run("/usr/bin/git", ["update-index", "-z", "--index-info"], in: root, environment: index, input: lines(changes))
            return try git(["write-tree"], in: root, environment: index)
        }
    }

    /// The files of `tree` that the .gitignore files of `rules` match, with `exclude` as `git ls-files` takes it.
    private static func ignored(_ exclude: String, by rules: String, in tree: String, root: String) throws -> Set<String> {
        try withScratchFolder { folder in
            let apart = ["GIT_DIR": try git(["rev-parse", "--absolute-git-dir"], in: root), "GIT_WORK_TREE": folder.path]
            let files = try entries(in: rules, cwd: root).keys.filter { ($0 as NSString).lastPathComponent == ".gitignore" }
            try withIndex(in: root, seededFrom: rules) {
                try run("/usr/bin/git", ["checkout-index", "-z", "--stdin"], in: folder.path, environment: $0.merging(apart) { $1 }, input: lines(files))
            }
            return try withIndex(in: root, seededFrom: tree) {
                let list = ["ls-files", "--cached", "--ignored", exclude, "-z"]
                return try Set(values(in: run("/usr/bin/git", list, in: folder.path, environment: $0.merging(apart) { $1 })))
            }
        }
    }

    /// "a/b/c" is in "a/b" and "a".
    private static func parents(of path: String) -> [String] {
        path.indices.filter { path[$0] == "/" }.map { String(path[..<$0]) }
    }

    // As git reads and writes them with `-z`.
    private static func lines(_ values: [String]) -> Data { Data(values.map { $0 + "\0" }.joined().utf8) }
    private static func values(in output: Data) -> [String] { output.split(separator: 0).map { String(decoding: $0, as: UTF8.self) } }

    /// The files here, those of `known` and of `staged` too where a .gitignore leaves them out: a copy takes what was staged by force.
    static func tree(in cwd: String, staged: String, known: String) throws -> String {
        // Why: the tree of a copy was written apart, unlike the one an earlier try left here.
        let isHere = (try? git(["cat-file", "-e", known + "^{tree}"], in: cwd)) != nil
        let here = try tree(in: cwd, seededFrom: isHere ? known : "HEAD"), files = try entries(in: here, cwd: cwd)
        guard try entries(in: staged, cwd: cwd).keys.contains(where: { files[$0] == nil }) else { return here }
        let forced = try entries(in: tree(in: cwd, seededFrom: staged), cwd: cwd).filter { files[$0.key] == nil }
        return try withIndex(in: cwd, seededFrom: here) { index in
            try run("/usr/bin/git", ["update-index", "-z", "--index-info"], in: cwd, environment: index, input: lines(forced.map { "\($1)\t\($0)" }))
            return try git(["write-tree"], in: cwd, environment: index)
        }
    }

    // MARK: - Reading

    struct Place {
        let root: String
        let index: String
        let objects: String
        let branch: String
    }

    /// Refused while a merge, a rebase or the like is under way: the copy couldn't say so, and its half-done files would pass for finished.
    static func place(of cwd: String) throws -> Place {
        let paths = try git(
            ["rev-parse", "--path-format=absolute", "--show-toplevel", "--git-path", "index", "--git-path", "objects"]
                + BranchReview.inProgressMarkers.flatMap { ["--git-path", $0.file] }, in: cwd
        ).split(separator: "\n").map(String.init)
        guard paths.count == 3 + BranchReview.inProgressMarkers.count else { throw Failure("Nirux couldn’t find this repository’s index.") }
        guard !paths.dropFirst(3).contains(where: FileManager.default.fileExists) else {
            throw Failure("A merge, rebase, cherry-pick or revert is under way here.")
        }
        let heads = "refs/heads/"
        guard let ref = try? git(["symbolic-ref", "-q", "HEAD"], in: cwd), ref.hasPrefix(heads) else { throw Failure("No branch is checked out here.") }
        return Place(root: paths[0], index: paths[1], objects: paths[2], branch: String(ref.dropFirst(heads.count)))
    }

    /// The commits of origin `head` descends from: where it left the default branch, which stays on origin, and the last any branch has.
    private static func bases(of head: String, in root: String) throws -> (left: String?, last: String) {
        let left = ["HEAD", "main", "master"].lazy.compactMap { try? git(["merge-base", head, "refs/remotes/origin/" + $0], in: root) }.first
        let unpushed = try git(["rev-list", "--boundary", head, "--not", "--remotes=origin"], in: root).split(separator: "\n")
        guard !unpushed.isEmpty else { return (left, head) }
        let pushed = unpushed.filter { $0.hasPrefix("-") }.map { $0.dropFirst() }
        guard !pushed.isEmpty else { throw Failure("Nothing of this branch is on origin yet.") }
        // Why: where the branch started and the commit of the same branch it merged since are both listed.
        let apart = try git(["merge-base", "--independent"] + pushed.prefix(100).map(String.init), in: root)
        return (left, apart.firstLine ?? String(pushed[0]))
    }

    /// The environment that sends what git writes to `scratch`: a copy of the index, which spares reading every file again,
    /// and an object folder that borrows the repository's.
    private static func writingApart(from place: Place, in scratch: URL) throws -> [String: String] {
        let index = scratch.appendingPathComponent("index"), objects = scratch.appendingPathComponent("objects")
        try FileManager.default.copyItem(atPath: place.index, toPath: index.path)
        try FileManager.default.createDirectory(at: objects.appendingPathComponent("info"), withIntermediateDirectories: true)
        // Why: GIT_ALTERNATE_OBJECT_DIRECTORIES splits a folder's name on ":".
        try Data((place.objects + "\n").utf8).write(to: objects.appendingPathComponent("info/alternates"))
        // Why: git writes a split index's shared part in the repository, and runs a hook at each index it writes.
        return [
            "GIT_INDEX_FILE": index.path, "GIT_OBJECT_DIRECTORY": objects.path, "GIT_CONFIG_COUNT": "2",
            "GIT_CONFIG_KEY_0": "core.hooksPath", "GIT_CONFIG_VALUE_0": "/dev/null", "GIT_CONFIG_KEY_1": "core.splitIndex", "GIT_CONFIG_VALUE_1": "false"
        ]
    }

    /// Lets `git add` see the files the user told git to take as unchanged: `applyReturn` compares and replaces them too.
    private static func showHiddenChanges(in root: String, apart: [String: String]) throws {
        let entries = try values(in: run("/usr/bin/git", ["ls-files", "-v", "-z"], in: root, environment: apart))
        guard !entries.contains(where: { $0.hasPrefix("M") }) else { throw Failure("Some files here have conflicts to settle.") }
        let hidden = entries.filter { !$0.hasPrefix("H") }.map { String($0.dropFirst(2)) }.filter {
            var info = stat()
            return lstat(root + "/" + $0, &info) == 0
        }
        guard !hidden.isEmpty else { return }
        for flag in ["--no-assume-unchanged", "--no-skip-worktree"] {
            try run("/usr/bin/git", ["update-index", flag, "-z", "--stdin"], in: root, environment: apart, input: lines(hidden))
        }
    }

    /// By path. A repository only cloned there has no address in the code.
    private static func submodules(in root: String) -> Set<String> {
        let listed = try? run("/usr/bin/git", ["config", "-z", "--file", ".gitmodules", "--get-regexp", #"^submodule\..*\.path$"#], in: root)
        return Set(listed.map(values)?.compactMap { $0.split(separator: "\n", maxSplits: 1).last.map(String.init) } ?? [])
    }

    /// Whether the submodule at `folder` has files not committed, or a commit its origin lacks.
    private static func holdsWork(at folder: String) -> Bool {
        // Why: git answers for the repository around a submodule that was never checked out.
        guard FileManager.default.fileExists(atPath: folder + "/.git") else { return false }
        let left = [["--no-optional-locks", "status", "--porcelain", "--untracked-files=normal"],
                    ["rev-list", "--max-count=1", "HEAD", "--not", "--remotes=origin"]]
        return left.contains { (try? git($0, in: folder)) != "" }
    }

    /// What stopped `git add`, for the user.
    private static func explained(_ error: Error, in root: String, apart: [String: String]) -> Error {
        if error as? Failure == unfinished("git add") {
            return Failure("The files changed here take too long to read. Commit and push them, or leave out with .gitignore those that needn’t travel.")
        }
        let others = try? run("/usr/bin/git", ["ls-files", "-z", "--others", "--exclude-standard"], in: root, environment: apart)
        let empty = others.map(values)?.first { path in
            func answers(_ arguments: String...) -> Bool { (try? git(arguments, in: root + "/" + path)) != nil }
            return path.hasSuffix("/") && answers("symbolic-ref", "--quiet", "HEAD") && !answers("rev-parse", "--verify", "--quiet", "HEAD")
        }
        return empty.map { Failure("\($0.dropLast()) is a repository without a commit: commit there first, or leave it out with .gitignore.") } ?? error
    }

    /// Why: the pack would hold only the name of a file kept in Git LFS, whose contents nobody but this Mac has yet.
    private static func requireNoLargeFile(in tip: String, root: String, apart: [String: String]) throws {
        let new = try git(["rev-list", "--objects", "--filter=object:type=blob", tip, "--not", "--remotes=origin"], in: root, environment: apart)
        let paths = new.split(separator: "\n").map { $0.split(separator: " ", maxSplits: 1) }.filter { $0.count == 2 }.map { String($0[1]) }
        let filters = try values(in: run("/usr/bin/git", ["check-attr", "-z", "--stdin", "filter"], in: root, input: lines(paths)))
        guard let value = stride(from: 2, to: filters.count, by: 3).first(where: { filters[$0] == "lfs" }) else { return }
        throw Failure("\(filters[value - 2]) is kept in Git LFS and isn’t on origin yet.")
    }
}
