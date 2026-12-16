import CryptoKit
import Foundation
import NiruxCore
import Observation

@MainActor @Observable
final class NoteFiles {
    let directory: URL
    let writeOptions: Data.WritingOptions
    private let defaults: UserDefaults
    private let key = "retiredTaskNotes"
    private(set) var needsCleanup = false

    init(root: URL, defaults: UserDefaults, protection: Data.WritingOptions = .completeFileProtection) {
        writeOptions = protection.union(.atomic)
        directory = root.appending(path: "TaskNotes", directoryHint: .isDirectory)
        self.defaults = defaults
        retry()
    }

    func file(for phone: NiruxCloud.PairedPhone) -> URL {
        let pairing = Data((phone.server.absoluteString + "\n" + phone.device).utf8)
        return directory.appending(path: SHA256.hash(data: pairing).map { String(format: "%02x", $0) }.joined())
    }

    func retire(_ file: URL) {
        guard !remove(file) else { return }
        let pending = defaults.stringArray(forKey: key) ?? []
        let name = file.lastPathComponent
        if !pending.contains(name) { defaults.set(pending + [name], forKey: key) }
        needsCleanup = true
    }

    func retry() {
        let pending = defaults.stringArray(forKey: key) ?? []
        let remaining = pending.filter { name in
            name.count == 64 && name.allSatisfy(\.isHexDigit) && !remove(directory.appending(path: name))
        }
        needsCleanup = !remaining.isEmpty
        if remaining != pending {
            if remaining.isEmpty { defaults.removeObject(forKey: key) } else { defaults.set(remaining, forKey: key) }
        }
    }

    private func remove(_ file: URL) -> Bool {
        let photos = delete(file.appendingPathExtension("images"))
        return delete(file) && photos
    }

    private func delete(_ file: URL) -> Bool {
        do {
            try FileManager.default.removeItem(at: file)
            return true
        } catch CocoaError.fileNoSuchFile {
            return true
        } catch {
            return false
        }
    }
}
