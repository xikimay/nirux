import Foundation

/// A return is prepared before its target is checkpointed. Every write after that checkpoint can be replayed.
struct CloudReturn: Sendable {
    private let folder: URL
    private let taken: CloudSnapshot.Taken
    private let extracted: URL?
    private let conversation: [CloudTask.Write]
    private let retry: Bool
    let target: String

    init(session: NiruxCloud.Session, online: CloudTask, cwd: String, home: String) throws {
        folder = URL(fileURLWithPath: cwd).resolvingSymlinksInPath()
        taken = online.taken
        retry = online.restoreTarget != nil
        let memory = ProjectMemory.locate(folder: cwd, home: home, environment: ProcessInfo.processInfo.environment).directory
        conversation = try CloudTask.conversationWrites(session, projectFolder: CloudTask.claudeProjectFolder(cwd: cwd, home: home),
                                                        memory: memory, sent: online.memorySent)
        if let branch = online.branch {
            extracted = nil
            target = try online.restoreTarget ?? CloudSnapshot.returnTip(branch, taken: online.taken, in: cwd)
        } else {
            guard let archive = session.archive.flatMap({ Data(base64Encoded: $0) }) else {
                throw CloudTask.Failure("The server sent no files for this folder task.")
            }
            let stage = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
            do {
                try CloudSnapshot.extract(archive, to: stage)
                target = try CloudSnapshot.digest(of: stage)
                guard online.restoreTarget == nil || online.restoreTarget == target else {
                    throw CloudTask.Failure("The returned archive changed during recovery.")
                }
            } catch {
                try? FileManager.default.removeItem(at: stage)
                throw error
            }
            extracted = stage
        }
    }

    func discard() {
        if let extracted { try? FileManager.default.removeItem(at: extracted) }
    }

    func apply() throws {
        if let extracted {
            try CloudSnapshot.installFolder(extracted, into: folder, taken: taken, retry: retry)
        } else {
            try CloudSnapshot.applyTip(target, taken: taken, in: folder.path, retry: retry)
        }
        for write in conversation { try write.install() }
    }
}
