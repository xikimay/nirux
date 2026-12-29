import CryptoKit
import Foundation
import SQLite3

/// Antigravity's file of one conversation: SQLite, rewritten in place, what it just wrote in a `-wal` beside it.
enum AgyConversation {
    static func folder(home: String) -> URL { URL(fileURLWithPath: home).appendingPathComponent(".gemini/antigravity-cli/conversations") }

    /// What the steps of `file` say; nil when it has none.
    static func digest(of file: URL) throws -> Data? {
        var hash = SHA256(), isEmpty = true
        try opened(file) { database in
            try run("SELECT idx, step_type, step_payload FROM steps ORDER BY idx", in: database) { row in
                isEmpty = false
                let count = Int(sqlite3_column_bytes(row, 2))
                for number in [sqlite3_column_int64(row, 0), sqlite3_column_int64(row, 1), Int64(count)] {
                    withUnsafeBytes(of: number.littleEndian) { hash.update(bufferPointer: $0) }
                }
                if let payload = sqlite3_column_blob(row, 2) { hash.update(bufferPointer: UnsafeRawBufferPointer(start: payload, count: count)) }
            }
        }
        return isEmpty ? nil : Data(hash.finalize())
    }

    /// `packed`'s digest, once it is known to hold the conversation `session`.
    static func digest(of packed: Data, session: String) throws -> Data? {
        try unpacked(packed) { file in
            var ids: [String] = []
            try opened(file) { try run("SELECT cascade_id FROM trajectory_meta", in: $0) { ids.append(sqlite3_column_text($0, 0).map { String(cString: $0) } ?? "") } }
            guard ids == [session] else { throw CloudTask.Failure("The server sent another Antigravity conversation than the one it named.") }
            return try digest(of: file)
        }
    }

    /// All of `file` in `copy`, a new file.
    static func snapshot(_ file: URL, to copy: URL) throws {
        try opened(file) { try run("VACUUM INTO ?", [copy.path], in: $0) }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy.path)
    }

    /// All of `file` as the server takes it, in one text, and its steps' digest; nil past `limit` bytes, compressed.
    static func packed(_ file: URL, within limit: Int) throws -> (text: Data, digest: Data)? {
        try staged { copy in
            try snapshot(file, to: copy)
            guard let gzip = try CloudSnapshot.runWithin(limit, "/usr/bin/gzip", ["-cn", copy.path], in: "/") else { return nil }
            return (gzip.base64EncodedData(), try digest(of: copy) ?? Data())
        }
    }

    /// The conversation that holds all of `file`, whose steps come to `digest`, under an id of its own.
    static func copyAside(_ file: URL, digest: Data) throws -> String {
        let id = UUID(naming: digest).uuidString.lowercased()
        let copy = file.deletingLastPathComponent().appendingPathComponent(id + ".db")
        guard !FileManager.default.fileExists(atPath: copy.path) else { return id }
        try create(copy) { making in
            try snapshot(file, to: making)
            try opened(making) { try run("UPDATE trajectory_meta SET cascade_id = ?", [id], in: $0) }
        }
        return id
    }

    /// Makes `file` whole, or not at all.
    private static func create(_ file: URL, _ fill: (URL) throws -> Void) throws {
        let folder = file.deletingLastPathComponent(), making = folder.appendingPathComponent(".nirux-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: making) }
        try fill(making)
        // Why: SQLite would replay into it the log of a file of that name since removed.
        for log in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: file.path + log) }
        try FileManager.default.moveItem(at: making, to: file)
    }

    /// Puts `packed` in `file` through SQLite's own backup. Why: over a replaced file, the `-wal` beside it brings the old
    /// conversation back. `patience`: how long another program may keep writing there.
    static func install(_ packed: Data, in file: URL, patience: TimeInterval = 10) throws {
        try unpacked(packed) { theirs in
            guard FileManager.default.fileExists(atPath: file.path) else { return try create(file) { try snapshot(theirs, to: $0) } }
            try opened(file) { here in try opened(theirs) { try backUp($0, to: here, by: Date().addingTimeInterval(patience)) } }
        }
    }

    private static func backUp(_ source: OpaquePointer, to target: OpaquePointer, by deadline: Date) throws {
        guard let backup = sqlite3_backup_init(target, "main", source, "main") else { throw failure(target) }
        var step = sqlite3_backup_step(backup, -1)
        while [SQLITE_BUSY, SQLITE_LOCKED].contains(step), Date() < deadline {
            sqlite3_sleep(50)
            step = sqlite3_backup_step(backup, -1)
        }
        sqlite3_backup_finish(backup)
        guard step != SQLITE_BUSY, step != SQLITE_LOCKED else {
            throw CloudTask.Failure("Another program keeps writing in this Antigravity conversation. Quit it, then try again.")
        }
        guard step == SQLITE_DONE else { throw failure(target) }
    }

    private static func unpacked<T>(_ packed: Data, _ body: (URL) throws -> T) throws -> T {
        try staged { file in
            do {
                try CloudSnapshot.run("/bin/sh", ["-c", #"exec /usr/bin/gunzip -c > "$0""#, file.path], in: "/", input: packed)
            } catch {
                // Why: `CloudSnapshot`'s own says the files here changed.
                throw CloudTask.Failure(error.localizedDescription)
            }
            return try body(file)
        }
    }

    private static func staged<T>(_ body: (URL) throws -> T) throws -> T {
        let stage = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: stage) }
        return try body(stage.appendingPathComponent("conversation.db"))
    }

    private static func opened(_ file: URL, _ body: (OpaquePointer) throws -> Void) throws {
        var connection: OpaquePointer?
        // Why: SQLite can't read only a file in WAL mode that no program has open.
        let status = sqlite3_open_v2(file.path, &connection, SQLITE_OPEN_READWRITE, nil)
        defer { sqlite3_close(connection) }
        guard status == SQLITE_OK, let connection else { throw failure(connection) }
        sqlite3_busy_timeout(connection, 5000)
        try body(connection)
    }

    private static func run(_ sql: String, _ values: [String] = [], in database: OpaquePointer, row: (OpaquePointer) -> Void = { _ in }) throws {
        var prepared: OpaquePointer?
        defer { sqlite3_finalize(prepared) }
        guard sqlite3_prepare_v2(database, sql, -1, &prepared, nil) == SQLITE_OK, let statement = prepared else { throw failure(database) }
        for (index, value) in values.enumerated() {
            sqlite3_bind_text(statement, Int32(index + 1), value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        var step = sqlite3_step(statement)
        while step == SQLITE_ROW {
            row(statement)
            step = sqlite3_step(statement)
        }
        guard step == SQLITE_DONE else { throw failure(database) }
    }

    private static func failure(_ database: OpaquePointer?) -> CloudTask.Failure {
        CloudTask.Failure("SQLite couldn’t use the Antigravity conversation: \(database.map { String(cString: sqlite3_errmsg($0)) } ?? "out of memory").")
    }
}
