import Foundation

/// A project started in one gesture: a folder picked or dropped, a GitHub
/// repository cloned, or a new folder with git. Clones and new folders go
/// in `~/Developer` (docs/design/spaces.md, "One door: ⌘N").
public enum NewProject {
    /// The home folder's subfolder projects are cloned and made in.
    public static let parentFolderName = "Developer"

    public enum Source: Equatable, Sendable {
        case folder(String)
        case gitHub(GitHubLink)
        /// A new folder with git, named so.
        case named(String)
    }

    /// A GitHub repository named by a pasted link: any page of it, a clone
    /// URL, or `owner/name` when `ownerAndNameAlone` (typed, not dropped
    /// text, which "feat/parser" would be too). Case kept: the clone's
    /// folder takes the name.
    public struct GitHubLink: Equatable, Sendable {
        public let owner: String
        public let name: String

        /// github.com's own pages, never an owner.
        static let reservedOwners: Set<String> = [
            "about", "account", "apps", "codespaces", "collections", "copilot", "customer-stories", "dashboard", "enterprise",
            "explore", "features", "issues", "login", "marketplace", "new", "notifications", "orgs", "pricing", "pulls",
            "readme", "search", "security", "settings", "sponsors", "topics", "trending", "users"
        ]

        public init?(_ text: String, ownerAndNameAlone: Bool = true) {
            var rest = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasScheme = rest.contains("://")
            if let scheme = rest.range(of: "://") { rest = String(rest[scheme.upperBound...]) }
            if let at = rest.firstIndex(of: "@"), !rest[..<at].contains("/") { rest = String(rest[rest.index(after: at)...]) }
            let path: Substring
            if let host = rest.range(of: #"^(www\.)?github\.com[:/]"#, options: [.regularExpression, .caseInsensitive]) {
                path = rest[host.upperBound...].prefix { $0 != "?" && $0 != "#" }
            } else if ownerAndNameAlone, !hasScheme, rest.split(separator: "/", omittingEmptySubsequences: false).count == 2 {
                path = Substring(rest)
            } else {
                return nil
            }
            let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count >= 2 else { return nil }
            let owner = String(parts[0])
            var name = String(parts[1])
            if name.lowercased().hasSuffix(".git") { name.removeLast(4) }
            // GitHub's characters, as GitHubRepository.isValid(ownerAndName:).
            guard (1...39).contains(owner.count), !owner.hasPrefix("-"), !Self.reservedOwners.contains(owner.lowercased()),
                  owner.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }),
                  (1...100).contains(name.count), name != ".", name != "..",
                  name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-._".contains($0)) })
            else { return nil }
            self.owner = owner
            self.name = name
        }

        public var ownerAndName: String { "\(owner)/\(name)" }
        /// The clone's folder: the name, kept visible (`acme/.github` makes
        /// `acme.github`).
        public var folderName: String { name.hasPrefix(".") ? owner + name : name }
        /// Over https, which needs no account for a public repository.
        public var cloneURL: String { "https://github.com/\(ownerAndName).git" }
    }

    /// The folder a typed project name makes; nil when it can't name one
    /// (empty, hidden, or holding a path separator).
    public static func folderName(_ typed: String) -> String? {
        let name = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.hasPrefix("."), name.utf8.count <= 255,
              !name.contains(where: { $0 == "/" || $0 == ":" || $0.isNewline })
        else { return nil }
        return name
    }

    /// git's last `fatal:` or `error:` line without its prefix, else the
    /// last line.
    public static func lastError(in output: String) -> String {
        let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let error = lines.last { $0.hasPrefix("fatal: ") || $0.hasPrefix("error: ") }.map { String($0.drop { $0 != " " }.dropFirst()) }
        return error ?? lines.last ?? ""
    }

    /// Why a clone failed, read from what git or gh printed.
    public enum CloneFailure: Equatable, Sendable {
        /// GitHub answers alike for a private repository and a missing one.
        case noAccess
        case signedOut
        case unreachable
        case other(String)

        public init(output: String) {
            let lowered = output.lowercased()
            let has = { (needles: [String]) in needles.contains { lowered.contains($0) } }
            if has(["gh auth login"]) {
                self = .signedOut
            } else if has(["repository not found", "could not read username", "authentication failed",
                           "could not resolve to a repository", "returned error: 401", "returned error: 403",
                           "permission denied (publickey)", "host key verification failed"]) {
                self = .noAccess
            } else if has(["could not resolve host", "failed to connect", "couldn't connect", "network is unreachable", "timed out",
                           "connection refused"]) {
                self = .unreachable
            } else if has(["could not read from remote repository"]) {
                // Another SSH failure (a git config sending github.com over
                // SSH): gh may still reach it.
                self = .noAccess
            } else {
                self = .other(NewProject.lastError(in: output))
            }
        }

        /// What the sheet says. `hasGitHubCLI`: gh tried the repository too,
        /// signed in to the user's account; without it a private one can't be cloned.
        public func message(cloning link: GitHubLink, hasGitHubCLI: Bool) -> String {
            switch self {
            case .noAccess where hasGitHubCLI:
                return "\(link.ownerAndName) isn’t on GitHub, or gh’s account can’t read it."
            case .noAccess:
                return "\(link.ownerAndName) isn’t on GitHub, or it’s private: "
                    + "cloning a private repository needs the GitHub CLI (gh), signed in."
            case .signedOut:
                return "\(link.ownerAndName) may be private: sign gh in (gh auth login), then clone it again."
            case .unreachable:
                return "github.com can’t be reached: check the connection, then clone \(link.ownerAndName) again."
            case .other(let reason):
                return "Cloning \(link.ownerAndName) failed" + (reason.isEmpty ? "." : ": \(reason)" + (reason.hasSuffix(".") ? "" : "."))
            }
        }
    }
}
