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
        /// The files `git add --all` stages on top of the index: the work in progress, never what git ignores.
        let tree: String
        /// What `head` and `tree` need and `base` lacks.
        let pack: Data
    }

    /// The code in `cwd`, read without writing to its repository. A staged version the file no longer has is left out.
    static func code(in cwd: String, limit: Int = NiruxCloud.maxArchiveLength) throws -> Code {
        let url = try originURL(in: cwd)
        guard let branch = try? git(["symbolic-ref", "--short", "-q", "HEAD"], in: cwd), !branch.isEmpty else {
            throw Failure("No branch is checked out here.")
        }
        let head = try git(["rev-parse", "HEAD"], in: cwd)
        let bases = try bases(of: head, in: cwd)
        return try withScratchFolder { scratch in
            let apart = try writingApart(from: cwd, in: scratch)
            try git(["-c", "core.hooksPath=/dev/null", "-c", "core.splitIndex=false", "add", "--all"], in: cwd, environment: apart)
            let tree = try git(["write-tree"], in: cwd, environment: apart)
            // Why: git leaves out what a base's files hold only for a commit that descends from it, not for a tree alone.
            let tip = try git(
                ["commit-tree", tree, "-p", head, "-m", "Nirux Cloud: the work in progress"], in: cwd, environment: apart.merging(identity) { $1 }
            )
            var smallest = Int.max
            for base in bases {
                let pack = try run(
                    "/usr/bin/git", ["pack-objects", "--quiet", "--revs", "--thin", "--stdout"], in: cwd,
                    environment: apart, input: Data("\(tip)\n^\(base)\n".utf8)
                )
                if base64Length(pack.count) <= limit {
                    return Code(url: url, base: base, branch: branch, head: head, tree: tree, pack: pack)
                }
                smallest = min(smallest, pack.count)
            }
            throw Oversize(archive: smallest, limit: limit)
        }
    }

    /// Brings `code` into this repository, its base fetched from origin if it isn't here, ready for `applyReturn`.
    /// Nothing is checked out, and `returnedRef` holds its commits.
    static func receive(_ code: Code, sessionID: String, in cwd: String) throws {
        guard [code.base, code.head, code.tree].allSatisfy(isObjectID) else { throw Failure("The copy names no commit.") }
        if (try? git(["cat-file", "-e", code.base + "^{commit}"], in: cwd)) == nil {
            try git(["fetch", "--quiet", "--no-tags", "--no-write-fetch-head", "origin", code.base], in: cwd, timeout: 600)
        }
        try run("/usr/bin/git", ["index-pack", "--stdin", "--fix-thin", "--strict"], in: cwd, input: code.pack)
        guard try git(["cat-file", "-t", code.head], in: cwd) == "commit", try git(["cat-file", "-t", code.tree], in: cwd) == "tree" else {
            throw Failure("The copy names no commit.")
        }
        try git(["update-ref", returnedRef(sessionID), code.head], in: cwd)
    }

    /// The commits of origin `head` descends from that a pack can build on: where it left the default branch, which stays on
    /// origin, then, for when that is too far, the last one pushed on any branch.
    private static func bases(of head: String, in cwd: String) throws -> [String] {
        let left = try? git(["merge-base", head, "refs/remotes/origin/HEAD"], in: cwd)
        let unpushed = try git(["rev-list", "--topo-order", "--boundary", head, "--not", "--remotes=origin"], in: cwd).split(separator: "\n")
        let pushed = unpushed.isEmpty ? head : unpushed.first { $0.hasPrefix("-") }.map { String($0.dropFirst()) }
        let bases = [left, pushed].compactMap(\.self)
        guard !bases.isEmpty else { throw Failure("Nothing of this branch is on origin yet.") }
        return bases
    }

    /// The environment that sends what git writes to `scratch`: a copy of the index, which spares reading every file again,
    /// and an object folder that borrows the repository's.
    private static func writingApart(from cwd: String, in scratch: URL) throws -> [String: String] {
        let paths = try git(["rev-parse", "--path-format=absolute", "--git-path", "index", "--git-path", "objects"], in: cwd).split(separator: "\n")
        guard paths.count == 2 else { throw Failure("Nirux couldn’t find this repository’s index.") }
        let index = scratch.appendingPathComponent("index"), objects = scratch.appendingPathComponent("objects")
        try FileManager.default.copyItem(atPath: String(paths[0]), toPath: index.path)
        try FileManager.default.createDirectory(at: objects.appendingPathComponent("info"), withIntermediateDirectories: true)
        // Why: GIT_ALTERNATE_OBJECT_DIRECTORIES splits a folder's name on ":".
        try Data((paths[1] + "\n").utf8).write(to: objects.appendingPathComponent("info/alternates"))
        return ["GIT_INDEX_FILE": index.path, "GIT_OBJECT_DIRECTORY": objects.path]
    }
}
