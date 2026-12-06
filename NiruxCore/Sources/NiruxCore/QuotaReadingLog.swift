import Foundation
import os

/// Claude's plan usage readings over the last days, as its status line
/// reported them: one line per reading in a file per UTC day,
/// `limits-<yyyy-MM-dd>.jsonl`, with the window's name, its percentage, its
/// reset and the time. Numbers only.
public enum QuotaReadingLog {
    public static let filePrefix = "limits-"
    /// Day files untouched for longer go when a new day's file starts.
    public static let keptDays = 8

    public static func fileName(at time: TimeInterval) -> String {
        filePrefix + Date(timeIntervalSince1970: time).formatted(.iso8601.year().month().day()) + ".jsonl"
    }

    /// One O_APPEND write per call; the caller's lock
    /// (`ClaudeUsageLimitsFile.record`) keeps concurrent writers apart.
    public static func append(_ readings: [String: QuotaReading], in folder: String) {
        guard let time = readings.values.map(\.time).max() else { return }
        var data = Data()
        for (window, reading) in readings.sorted(by: { $0.key < $1.key }) {
            let object: [String: Any] = ["window": window, "time": reading.time, "used": reading.usedPercent, "resets_at": reading.resetsAt]
            guard let line = try? JSONSerialization.data(withJSONObject: object, options: .sortedKeys) else { return }
            data.append(line)
            data.append(0x0A)
        }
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
        _ = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    }

    private struct FileKey: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let mtimeSec: Int
        let mtimeNsec: Int
    }

    private struct CachedFile: Sendable {
        let key: FileKey
        let entries: [(window: String, reading: QuotaReading)]
    }

    private static let fileCache = OSAllocatedUnfairLock(initialState: [String: CachedFile]())

    /// The readings since `since`, by window, oldest first.
    public static func read(in folder: String, since: TimeInterval) -> [String: [QuotaReading]] {
        var readings: [String: [QuotaReading]] = [:]
        for path in files(in: folder) {
            guard let st = FileStatus(path), st.isFile, st.modifiedAt >= since else { continue }
            let key = FileKey(device: st.device, inode: st.inode, size: st.size, mtimeSec: st.mtimeSec, mtimeNsec: st.mtimeNsec)
            let entries: [(window: String, reading: QuotaReading)]
            if let hit = fileCache.withLock({ $0[path] }), hit.key == key {
                entries = hit.entries
            } else {
                guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { continue }
                var parsed: [(window: String, reading: QuotaReading)] = []
                data.forEachLine { line in
                    if let entry = parseLine(line) { parsed.append(entry) }
                }
                let snapshot = parsed
                fileCache.withLock { cache in
                    if cache.count >= 32 { cache.removeAll(keepingCapacity: true) }
                    cache[path] = CachedFile(key: key, entries: snapshot)
                }
                entries = snapshot
            }
            for entry in entries where entry.reading.time >= since {
                readings[entry.window, default: []].append(entry.reading)
            }
        }
        return readings.mapValues { $0.sorted { $0.time < $1.time } }
    }

    private static func parseLine(_ line: Data) -> (String, QuotaReading)? {
        guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let window = object["window"] as? String,
              let time = (object["time"] as? NSNumber)?.doubleValue,
              let used = (object["used"] as? NSNumber)?.doubleValue,
              let resetsAt = (object["resets_at"] as? NSNumber)?.doubleValue
        else { return nil }
        return (window, QuotaReading(time: time, usedPercent: used, resetsAt: resetsAt))
    }

    public static func removeAll(in folder: String) {
        for path in files(in: folder) {
            try? FileManager.default.removeItem(atPath: path)
            _ = fileCache.withLock { $0.removeValue(forKey: path) }
        }
    }

    private static func files(in folder: String) -> [String] {
        PosixDirectory.list(folder)
            .compactMap { $0.name.hasPrefix(filePrefix) && $0.name.hasSuffix(".jsonl") ? folder + "/" + $0.name : nil }
    }

    private static func prune(_ folder: String, before cutoff: TimeInterval) {
        for path in files(in: folder) {
            if let status = FileStatus(path), status.isFile, status.modifiedAt < cutoff {
                try? FileManager.default.removeItem(atPath: path)
            }
        }
    }
}
