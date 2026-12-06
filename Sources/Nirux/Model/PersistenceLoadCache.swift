import Foundation

/// The state.json `load()` last read or `save()` last wrote, found by its
/// stamp or its contents, so its hot callers (every terminal launch,
/// launch-mode lookups, the heartbeat save) skip reading and decoding it
/// while the file is unchanged.
final class PersistenceLoadCache: @unchecked Sendable {
    struct Entry {
        enum Resolution {
            /// Written by `save()`: the next load decodes it, as the decoder
            /// normalizes what the saved struct may hold.
            case undecoded
            case decoded(PersistedState)
            /// `contents` didn't decode: a recovery copy's state, or none.
            case recovered(PersistedState?)
        }

        let path: String
        let stamp: FileStamp?
        let contents: Data
        let resolution: Resolution

        /// Nil until decoded.
        var decodedFromContents: Bool? {
            switch resolution {
            case .undecoded: nil
            case .decoded: true
            case .recovered: false
            }
        }
    }

    private let lock = NSLock()
    private var entry: Entry?

    func lookup(path: String, stamp: FileStamp) -> Entry? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry, entry.path == path, entry.stamp == stamp else { return nil }
        return entry
    }

    func lookup(path: String, contents: Data) -> Entry? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry, entry.path == path, entry.contents == contents else { return nil }
        return entry
    }

    func store(_ newEntry: Entry) {
        lock.lock()
        entry = newEntry
        lock.unlock()
    }

    func clear() {
        lock.lock()
        entry = nil
        lock.unlock()
    }
}
