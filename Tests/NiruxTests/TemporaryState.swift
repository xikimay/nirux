import XCTest

extension XCTestCase {
    /// A new empty folder, removed when the test ends (before `tearDown`).
    func temporaryFolder(_ name: String = "nirux") throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    /// Nirux saves its state in `folder` until the test ends.
    func useStateFolder(_ folder: String) {
        let previous = ProcessInfo.processInfo.environment["NIRUX_STATE_DIR"]
        setenv("NIRUX_STATE_DIR", folder, 1)
        addTeardownBlock {
            if let previous { setenv("NIRUX_STATE_DIR", previous, 1) } else { unsetenv("NIRUX_STATE_DIR") }
        }
    }
}
