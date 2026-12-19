import Foundation

public extension String {
    /// The path with the home folder as "~".
    func tildePath(home: String = NSHomeDirectory()) -> String {
        let home = home.hasSuffix("/") ? String(home.dropLast()) : home
        return isInside(home) ? "~" + dropFirst(home.count) : self
    }

    /// Abbreviate a file path: replace $HOME with ~, keep last N components.
    func abbreviatedPath(maxComponents: Int = 3) -> String {
        let path = tildePath()
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        if components.count > maxComponents {
            let kept = components.suffix(maxComponents)
            return (path.hasPrefix("~") ? "~/" : "/") + ".../" + kept.joined(separator: "/")
        }
        return path
    }

    /// realpath(3): the absolute path with every symlink resolved, or nil
    /// if it doesn't exist. Unlike `resolvingSymlinksInPath`, keeps the
    /// `/private` prefix, so /tmp/x and /private/tmp/x compare equal.
    /// Absolute paths only: a relative one would silently resolve against
    /// the app's working directory.
    var realPath: String? {
        guard hasPrefix("/"), let resolved = Darwin.realpath(self, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Darwin's system aliases can prefix a workspace or state directory.
    /// O_NOFOLLOW_ANY still checks every component of the path under them.
    var expandingSystemAliases: String {
        for alias in ["/tmp", "/var", "/etc"] where self == alias || hasPrefix(alias + "/") {
            return "/private" + self
        }
        return self
    }

    var comparablePath: String {
        realPath ?? URL(fileURLWithPath: self).standardizedFileURL.path
    }

    /// Whether the path is `folder` or inside it; both `comparablePath`s.
    func isInside(_ folder: String) -> Bool {
        self == folder || hasPrefix(folder.hasSuffix("/") ? folder : folder + "/")
    }

    /// One word for a POSIX shell or fish, in single quotes. A `\` goes
    /// outside them, as a quote does: fish reads it inside. By scalar: a
    /// quote followed by a combining mark is one `Character`, but still a
    /// quote to the shell.
    var shellQuoted: String {
        unicodeScalars.reduce(into: "'") { quoted, scalar in
            quoted += scalar == "'" || scalar == "\\" ? "'\\\(scalar)'" : String(scalar)
        } + "'"
    }
}
