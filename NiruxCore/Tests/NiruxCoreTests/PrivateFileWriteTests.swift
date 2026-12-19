import Foundation
import Testing
@testable import NiruxCore

struct PrivateFileWriteTests {
    /// The file is 0600 before its first byte, also over one others could
    /// read, and nothing else is left in the folder.
    @Test func theFileIsPrivateWhileItIsWritten() throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("private-file-write-\(UUID().uuidString)")
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }
        let url = folder.appendingPathComponent("file.json")
        try Data("old".utf8).write(to: url)
        try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)

        func permissions(_ name: String) throws -> Int? {
            try files.attributesOfItem(atPath: folder.appendingPathComponent(name).path)[.posixPermissions] as? Int
        }
        try PrivateFileWrite.write(to: url) { handle in
            let written = try files.contentsOfDirectory(atPath: folder.path).filter { $0 != "file.json" }
            #expect(written.count == 1)
            #expect(try written.map(permissions) == [0o600])
            try handle.write(contentsOf: Data("new".utf8))
        }
        #expect(try files.contentsOfDirectory(atPath: folder.path) == ["file.json"])
        #expect(try permissions("file.json") == 0o600)
        #expect(try Data(contentsOf: url) == Data("new".utf8))
    }
}
