import Foundation
import os

/// Work on a concurrent queue, `width` jobs at a time, first come first
/// served. A job still running `patience` after it started, while others
/// wait, gives its place up: a git hung on a sleeping volume until its
/// timeout can't hold up the reads behind it, the focused checkout's
/// among them.
final class BoundedWorkQueue: Sendable {
    private typealias Job = @Sendable () -> Void

    private struct State: Sendable {
        /// When each job holding a place started.
        var holders: [UInt64: TimeInterval] = [:]
        var waiting: [Job] = []
        var lastID: UInt64 = 0
        var looksAgain = false
    }

    private let queue: DispatchQueue
    private let width: Int
    private let patience: TimeInterval
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(label: String, width: Int, patience: TimeInterval) {
        queue = DispatchQueue(label: label, qos: .utility, attributes: .concurrent)
        self.width = width
        self.patience = patience
    }

    func async(_ job: @escaping @Sendable () -> Void) {
        advance { $0.waiting.append(job) }
    }

    /// Applies `change`, then gives the free places to the jobs waiting,
    /// oldest first. While some still wait, looks again after `patience`.
    private func advance(_ change: @Sendable (inout State) -> Void) {
        let now = ProcessInfo.processInfo.systemUptime
        let (started, looksAgain) = state.withLock { state -> ([(UInt64, Job)], Bool) in
            change(&state)
            var started: [(UInt64, Job)] = []
            while state.holders.count < width, !state.waiting.isEmpty {
                state.lastID &+= 1
                state.holders[state.lastID] = now
                started.append((state.lastID, state.waiting.removeFirst()))
            }
            let looksAgain = !state.waiting.isEmpty && !state.looksAgain
            if looksAgain { state.looksAgain = true }
            return (started, looksAgain)
        }
        for (id, job) in started {
            queue.async { [self] in
                job()
                advance { $0.holders[id] = nil }
            }
        }
        guard looksAgain else { return }
        queue.asyncAfter(deadline: .now() + patience) { [self] in
            let late = ProcessInfo.processInfo.systemUptime - patience
            advance { state in
                state.looksAgain = false
                state.holders = state.holders.filter { $0.value > late }
            }
        }
    }
}

/// Requests for a key made before its read starts share that read; one
/// made once it has started gets a new one, as the read under way may
/// predate the change behind the request.
final class SharedReads<Key: Hashable & Sendable, Value: Sendable>: Sendable {
    private let waiting = OSAllocatedUnfairLock(initialState: [Key: [@MainActor @Sendable (Value) -> Void]]())
    private let queue: BoundedWorkQueue

    init(on queue: BoundedWorkQueue) {
        self.queue = queue
    }

    func read(_ key: Key, _ read: @escaping @Sendable () -> Value, completion: @escaping @MainActor @Sendable (Value) -> Void) {
        let isFirst = waiting.withLock { waiting -> Bool in
            defer { waiting[key, default: []].append(completion) }
            return waiting[key] == nil
        }
        guard isFirst else { return }
        queue.async { [self] in
            let completions = waiting.withLock { $0.removeValue(forKey: key) ?? [] }
            let value = read()
            DispatchQueue.main.async {
                for completion in completions { completion(value) }
            }
        }
    }
}
