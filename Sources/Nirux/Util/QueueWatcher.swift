import Foundation

/// Says when to read the `QueueFile` at `url`: at start, then a moment after
/// it changes. Two watchers, because vnode events don't cover both cases:
/// the folder's fire when the queue is created, renamed or deleted, the
/// file's when a writer appends to it.
@MainActor
final class QueueWatcher {
    private let url: URL
    private let name: String
    private let drain: () -> Void
    private var folderSource: DispatchSourceFileSystemObject?
    private var fileSource: DispatchSourceFileSystemObject?
    private var scheduled: DispatchWorkItem?
    private var started = false

    init(url: URL, name: String, drain: @escaping () -> Void) {
        self.url = url
        self.name = name
        self.drain = drain
    }

    func start() {
        guard !started else { return }
        started = true

        let folder = url.deletingLastPathComponent().path
        let descriptor = open(folder, O_RDONLY | O_DIRECTORY)
        if descriptor >= 0 {
            folderSource = watch(descriptor, for: [.write, .extend, .rename, .delete]) { [weak self] _ in
                self?.watchFileIfPresent()
                self?.schedule()
            }
        } else {
            NSLog("[%@] cannot watch state dir %@", name, folder)
        }
        watchFileIfPresent()

        // What was queued while the app was closed.
        drain()
    }

    func stop() {
        cancelScheduled()
        folderSource?.cancel()
        folderSource = nil
        fileSource?.cancel()
        fileSource = nil
        started = false
    }

    /// Drains once after `delay`; nothing more when a drain is scheduled
    /// already, so a burst of lines makes one read.
    func schedule(after delay: TimeInterval = 0.15) {
        guard scheduled == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            self?.scheduled = nil
            self?.drain()
        }
        scheduled = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    func cancelScheduled() {
        scheduled?.cancel()
        scheduled = nil
    }

    private func watchFileIfPresent() {
        guard fileSource == nil else { return }
        let descriptor = open(url.path, O_RDONLY)
        guard descriptor >= 0 else { return } // not created yet: the folder's watcher calls back
        fileSource = watch(descriptor, for: [.write, .extend, .delete, .rename, .revoke]) { [weak self] events in
            guard let self else { return }
            // The drain renames the file aside: the next folder event
            // watches the fresh one.
            guard events.isDisjoint(with: [.delete, .rename, .revoke]) else {
                self.fileSource?.cancel()
                self.fileSource = nil
                return
            }
            self.schedule()
        }
    }

    /// Closes `descriptor` once the source is cancelled.
    private func watch(
        _ descriptor: Int32, for events: DispatchSource.FileSystemEvent,
        onEvent: @escaping @MainActor (DispatchSource.FileSystemEvent) -> Void
    ) -> DispatchSourceFileSystemObject {
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: events, queue: .main)
        source.setEventHandler { onEvent(source.data) }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        return source
    }
}
