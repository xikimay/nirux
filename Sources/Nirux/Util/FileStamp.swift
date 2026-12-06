import Darwin
import Foundation

/// What tells a file changed: which file, its size, and when it was last
/// written. Nil when nothing is there.
struct FileStamp: Hashable, Sendable {
    let device: Int64
    let inode: UInt64
    let size: Int64
    let modified: Int64

    init?(_ url: URL) {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        self.init(info)
    }

    /// What `path` leads to, through any link: a linked file changes
    /// under its link.
    init?(following path: String) {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        self.init(info)
    }

    /// A regular file's (not a link's) that this process can read; nil for
    /// anything else, which callers read without a cache.
    init?(readableFile path: String) {
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, access(path, R_OK) == 0 else { return nil }
        self.init(info)
    }

    init(_ info: stat) {
        device = Int64(info.st_dev)
        inode = UInt64(info.st_ino)
        size = Int64(info.st_size)
        modified = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
    }

    /// The regular file at `path` (not a link) and its stamp, through one
    /// descriptor: they belong together even when another process replaces
    /// the file meanwhile.
    static func read(_ path: String) -> (stamp: FileStamp, contents: Data)? {
        // O_NONBLOCK: a FIFO there would block the open.
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              let contents = try? handle.readToEnd() ?? Data()
        else { return nil }
        return (FileStamp(info), contents)
    }
}
