import Foundation

/// The `nirux` command, for any terminal: `nirux [folder]` opens the folder
/// (the current one by default) as a workspace in Nirux through its
/// `nirux://` link, never through its binary, which would start a second
/// Nirux. Outside Nirux's terminals Nirux asks first; inside them the script
/// passes `NIRUX_LAUNCH_ID` and `NIRUX_PROFILE_ID` (docs/url-scheme.md).
public enum NiruxCommand {
    /// `~/.local/bin/nirux`, next to Claude Code's own `claude`.
    public static func file(home: String) -> URL {
        URL(fileURLWithPath: home).appendingPathComponent(".local/bin/nirux")
    }

    /// Tells the script from another program's `nirux`.
    static let marker = "# Nirux's command"

    /// Every byte of the folder's path is percent-encoded, so any name
    /// survives the URL; `x` keeps a name's trailing newline from `$(…)`.
    /// In a Nirux terminal, a folder no space has opens in the terminal's.
    public static let script = #"""
    #!/bin/sh
    # Nirux's command: nirux [folder] opens the folder, this one by default, in
    # Nirux through its nirux:// link. Outside Nirux's terminals, Nirux asks first.
    case $# in
    0) folder=. ;;
    1) folder=$1 ;;
    *) echo "usage: nirux [folder]" >&2; exit 64 ;;
    esac
    path=$(CDPATH= cd -- "$folder" 2>/dev/null && pwd -P && echo x) || { echo "nirux: not a folder: $folder" >&2; exit 1; }
    path=${path%?x}
    cwd=$(printf '%s' "$path" | od -An -v -tx1 | tr -d ' \n' | sed 's/../%&/g')
    url="nirux://new-workspace?cwd=$cwd"
    if [ -n "${NIRUX_LAUNCH_ID:-}" ]; then url="$url&launch=$NIRUX_LAUNCH_ID"; fi
    if [ -n "${NIRUX_PROFILE_ID:-}" ]; then url="$url&profile=$NIRUX_PROFILE_ID"; fi
    exec open "$url"

    """#

    public struct Taken: LocalizedError {
        public let file: URL
        public var errorDescription: String? {
            "\(file.path) isn't Nirux's own script, so Nirux left it as it is."
        }
    }

    /// Writes the script, executable, in place of an older copy of it, never
    /// over another program's `nirux` (`Taken`).
    @discardableResult
    public static func install(home: String, files: FileManager) throws -> URL {
        let file = file(home: home)
        if let existing = try? files.attributesOfItem(atPath: file.path) {
            guard existing[.type] as? FileAttributeType == .typeRegular,
                  let contents = files.contents(atPath: file.path),
                  String(decoding: contents, as: UTF8.self).contains(marker)
            else { throw Taken(file: file) }
        }
        try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard files.createFile(atPath: file.path, contents: Data(script.utf8)) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: file.path])
        }
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        return file
    }
}
