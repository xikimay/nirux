import XCTest

extension XCTestCase {
    /// A new empty folder, removed when the test ends (before `tearDown`).
    func temporaryFolder(_ name: String = "nirux") throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }
}
