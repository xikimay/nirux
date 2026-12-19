import Foundation

/// A log kept as one file per UTC day, `<filePrefix><yyyy-MM-dd>.jsonl`.
struct DailyLog: Sendable {
    let filePrefix: String
    /// Day files untouched for longer go when a new day's file starts.
    let keptDays: Int

    func fileName(at time: TimeInterval) -> String {
        filePrefix + Date(timeIntervalSince1970: time).formatted(.iso8601.year().month().day()) + ".jsonl"
    }

    func files(in folder: String) -> [String] {
        PosixDirectory.list(folder)
            .compactMap { $0.name.hasPrefix(filePrefix) && $0.name.hasSuffix(".jsonl") ? folder + "/" + $0.name : nil }
    }

    /// Adds `lines` to the file of `time`'s day, in one O_APPEND write.
    func append(_ lines: Data, at time: TimeInterval, in folder: String) {
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let path = folder + "/" + fileName(at: time)
        var fd = open(path, O_WRONLY | O_APPEND | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if fd >= 0 {
            prune(folder, before: time - Double(keptDays) * 86_400)
        } else {
            fd = open(path, O_WRONLY | O_APPEND | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else { return }
        defer { close(fd) }
        _ = lines.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    }

    private func prune(_ folder: String, before cutoff: TimeInterval) {
        for path in files(in: folder) {
            if let status = FileStatus(path), status.isFile, status.modifiedAt < cutoff {
                try? FileManager.default.removeItem(atPath: path)
            }
        }
    }
}
