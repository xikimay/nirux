import CryptoKit
import Foundation
import NiruxCore
import Observation

@MainActor @Observable
final class LocalNotes {
    private enum File {
        case unopened, readOnly(URL), writable(URL), erased
    }

    private var file = File.unopened
    private let saves = DispatchQueue(label: "com.xikimay.nirux.task-notes", qos: .utility)
    private(set) var failure: String?
    var value = PhoneNotes() {
        didSet {
            guard case .writable(let url) = file, value != oldValue else { return }
            saves.async { [weak self, value] in
                let saved: Bool
                do {
                    try JSONEncoder().encode(value).write(to: url, options: [.atomic, .completeFileProtection])
                    saved = true
                } catch {
                    saved = false
                }
                Task { @MainActor [weak self] in
                    guard let self, case .writable = file, self.value == value else { return }
                    failure = saved ? nil : "Couldn’t save follows and drafts on this iPhone."
                }
            }
        }
    }

    func restore(_ phone: NiruxCloud.PairedPhone, in root: URL) {
        guard case .unopened = file else { return }
        let pairing = Data((phone.server.absoluteString + "\n" + phone.device).utf8)
        let name = SHA256.hash(data: pairing).map { String(format: "%02x", $0) }.joined()
        var directory = root.appending(path: "TaskNotes", directoryHint: .isDirectory)
        let url = directory.appending(path: name)
        file = .readOnly(url)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var properties = URLResourceValues()
            properties.isExcludedFromBackup = true
            try directory.setResourceValues(properties)
            do {
                value = try JSONDecoder().decode(PhoneNotes.self, from: Data(contentsOf: url))
            } catch CocoaError.fileReadNoSuchFile {}
            file = .writable(url)
            failure = nil
        } catch {
            failure = "Couldn’t open follows and drafts on this iPhone."
        }
    }

    func finishSaving() { saves.sync {} }

    @discardableResult
    func erase(removing remove: (URL) throws -> Void = FileManager.default.removeItem(at:)) -> String? {
        let previous = file
        file = .erased
        value = PhoneNotes()
        failure = nil
        switch previous {
        case .unopened, .erased: break
        case .writable(let url), .readOnly(let url):
            do {
                try saves.sync { try remove(url) }
            } catch CocoaError.fileNoSuchFile {
            } catch {
                file = .readOnly(url)
                failure = "Couldn’t remove this pairing’s follows and drafts from this iPhone."
            }
        }
        return failure
    }
}
