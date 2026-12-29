import Foundation

/// Lines a space keeps for a while, one JSON object each, in the order
/// they came: `<state dir>/projects/<space id>/<fileName>`, 0600. Lines
/// older than `keptDays` go at launch and at the next append once the
/// oldest is past it; what is kept then starts a day later, so the file is
/// rewritten at most once a day. A line this build can't read goes with the
/// old ones before it; a file it can't read is never rewritten. Past `maxFileBytes`
/// nothing is added until old lines go (`isFull`).
struct SpaceLog<Entry: Codable & Sendable>: Sendable {
    let fileName: String
    let keptDays: Int
    /// Appends stop there; a file past it by more than a line, or anything
    /// but a regular file, isn't read.
    let maxFileBytes: Int
    let time: @Sendable (Entry) -> TimeInterval
    /// Appends and their trims, off the main thread, in order.
    let queue: DispatchQueue

    private var readLimit: Int { maxFileBytes + 65_536 }
    private static var day: TimeInterval { 86_400 }

    init(fileName: String, keptDays: Int, maxFileBytes: Int, time: @escaping @Sendable (Entry) -> TimeInterval) {
        self.fileName = fileName
        self.keptDays = keptDays
        self.maxFileBytes = maxFileBytes
        self.time = time
        queue = DispatchQueue(label: "nirux.space-log.\(fileName)")
    }

    func fileURL(spaceID: String, stateDirectory: URL = Persistence.stateDirectory) -> URL? {
        SpaceBrief.directory(spaceID: spaceID, stateDirectory: stateDirectory)?.appendingPathComponent(fileName)
    }

    /// `append` on `queue`.
    func appendInBackground(_ entry: Entry, spaceID: String, stateDirectory: URL = Persistence.stateDirectory) {
        queue.async { append(entry, spaceID: spaceID, stateDirectory: stateDirectory) }
    }

    /// `trim` for each space on `queue`, after the appends already on it.
    func trimInBackground(spaceIDs: [String], stateDirectory: URL = Persistence.stateDirectory) {
        queue.async { for spaceID in spaceIDs { trim(spaceID: spaceID, stateDirectory: stateDirectory) } }
    }

    /// The file reached `maxFileBytes`: nothing more is added.
    func isFull(spaceID: String, stateDirectory: URL = Persistence.stateDirectory) -> Bool {
        size(spaceID: spaceID, stateDirectory: stateDirectory) >= maxFileBytes
    }

    /// 0 for no file.
    func size(spaceID: String, stateDirectory: URL = Persistence.stateDirectory) -> Int {
        fileURL(spaceID: spaceID, stateDirectory: stateDirectory)
            .flatMap { (try? FileManager.default.attributesOfItem(atPath: $0.path))?[.size] as? Int } ?? 0
    }

    /// Whether the line was written. `trims` false for a writer beside the
    /// app: a trim replaces the file another process may be appending to.
    @discardableResult
    func append(_ entry: Entry, spaceID: String, stateDirectory: URL = Persistence.stateDirectory, trims: Bool = true) -> Bool {
        guard let url = fileURL(spaceID: spaceID, stateDirectory: stateDirectory),
              var line = try? JSONEncoder().encode(entry) else { return false }
        if trims { trim(spaceID: spaceID, now: time(entry), stateDirectory: stateDirectory) }
        guard !isFull(spaceID: spaceID, stateDirectory: stateDirectory) else { return false }
        line.append(UInt8(ascii: "\n"))
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let descriptor = open(url.path, O_RDWR | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            // A line a full disk cut short ends there.
            var last = UInt8(ascii: "\n")
            if lseek(descriptor, -1, SEEK_END) >= 0, Darwin.read(descriptor, &last, 1) == 1, last != UInt8(ascii: "\n") {
                line.insert(UInt8(ascii: "\n"), at: line.startIndex)
            }
            try handle.write(contentsOf: line)
            return true
        } catch {
            NiruxDebugLog.log("\(fileName): could not append to \(url.path): \(error)")
            return false
        }
    }

    /// The file's first line, read in chunks up to the read limit; nil for
    /// an empty or unreadable file.
    private func firstLine(of url: URL) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var head = Data()
        while head.count < readLimit, let chunk = try? handle.read(upToCount: 4096), !chunk.isEmpty {
            head.append(chunk)
            if chunk.contains(UInt8(ascii: "\n")) { break }
        }
        return head.split(separator: UInt8(ascii: "\n"), maxSplits: 1).first.map { Data($0) }
    }

    /// The lines it can read, in the order they came.
    func load(spaceID: String, stateDirectory: URL = Persistence.stateDirectory) -> [Entry] {
        loadWithGaps(spaceID: spaceID, stateDirectory: stateDirectory).compactMap { $0 }
    }

    /// The same, nil in the place of each line it can't read; one nil for a
    /// file it can't read.
    func loadWithGaps(spaceID: String, stateDirectory: URL = Persistence.stateDirectory) -> [Entry?] {
        guard let url = fileURL(spaceID: spaceID, stateDirectory: stateDirectory) else { return [] }
        switch RegularFileRead.read(url, maxBytes: readLimit) {
        case .data(let data): return decode(data)
        case .missing: return []
        case .notARegularFile, .tooLarge, .unreadableBytes: return [nil]
        }
    }

    private func decode(_ data: Data) -> [Entry?] {
        let decoder = JSONDecoder()
        var out: [Entry?] = []
        data.forEachLine { line in out.append(try? decoder.decode(Entry.self, from: line)) }
        return out
    }

    /// Reads only the first line, unless it is past `keptDays` (or can't be
    /// read): lines come in time order, but for a queue replayed late.
    func trim(spaceID: String, now: TimeInterval = Date().timeIntervalSince1970, stateDirectory: URL = Persistence.stateDirectory) {
        guard let url = fileURL(spaceID: spaceID, stateDirectory: stateDirectory),
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let first = firstLine(of: url) else { return }
        let firstTime = (try? JSONDecoder().decode(Entry.self, from: first)).map(time) ?? -.infinity
        guard firstTime < now - Double(keptDays) * Self.day else { return }
        // Never over a file it couldn't read.
        guard case .data(let data) = RegularFileRead.read(url, maxBytes: readLimit) else { return }
        let kept = data.split(separator: UInt8(ascii: "\n")).drop { line in
            guard let entry = try? JSONDecoder().decode(Entry.self, from: line) else { return true }
            return time(entry) < now - Double(keptDays - 1) * Self.day
        }
        do {
            try PrivateFileWrite.write(Data(kept.map { $0 + [UInt8(ascii: "\n")] }.joined()), to: url)
        } catch {
            NiruxDebugLog.log("\(fileName): could not trim \(url.path): \(error)")
        }
    }
}
