import XCTest
@testable import Nirux

/// When a queue is read, on a real folder: at start, after a line, after a
/// new queue, and never once stopped.
@MainActor
final class QueueWatcherTests: XCTestCase {
    /// Reads the queue and leaves it in place, unlike a real drain: the next
    /// line then goes through the file's own watcher.
    @MainActor
    private final class Queue {
        let url: URL
        private(set) var reads: [String] = []
        private(set) lazy var watcher = QueueWatcher(url: url, name: "QueueWatcherTests") { [weak self] in
            guard let self else { return }
            self.reads.append((try? String(contentsOf: self.url, encoding: .utf8)) ?? "")
        }

        init(_ url: URL) { self.url = url }
    }

    private var folder: URL!
    private var url: URL { folder.appendingPathComponent("events.jsonl") }

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("queue-watcher-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func append(_ line: String) {
        XCTAssertNil(QueueFile.append(Data(line.utf8), to: url))
    }

    func testReadsWhatWaitedAtStart() {
        append("a")
        let queue = Queue(url)
        queue.watcher.start()
        defer { queue.watcher.stop() }
        XCTAssertEqual(queue.reads, ["a"])
        queue.watcher.start()
        XCTAssertEqual(queue.reads, ["a"], "started once")
    }

    func testReadsALineAddedToTheQueueAndToTheOneMadeAfterARename() throws {
        let queue = Queue(url)
        queue.watcher.start()
        defer { queue.watcher.stop() }
        append("a")
        waitUntil("the queue made after the start is read") { queue.reads.last == "a" }
        append("b")
        waitUntil("the line added to it is read") { queue.reads.last == "ab" }

        try FileManager.default.moveItem(at: url, to: folder.appendingPathComponent("events.processing"))
        waitUntil("the rename is seen") { queue.reads.last == "" }
        append("c")
        waitUntil("the new queue is read") { queue.reads.last == "c" }
        append("d")
        waitUntil("the line added to the new queue is read") { queue.reads.last == "cd" }
    }

    /// A second watcher, still running, shows when the stopped one would
    /// have read.
    func testReadsNothingOnceStopped() {
        append("a")
        let (stopped, running) = (Queue(url), Queue(url))
        stopped.watcher.start()
        running.watcher.start()
        defer { running.watcher.stop() }
        stopped.watcher.schedule()
        stopped.watcher.stop()
        for text in ["ab", "abc"] {
            append(String(text.suffix(1)))
            waitUntil("the other watcher reads \(text)") { running.reads.last == text }
        }
        XCTAssertEqual(stopped.reads, ["a"])
    }
}
