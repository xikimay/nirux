import CryptoKit
import Foundation
import NiruxCore
import Observation

@MainActor @Observable
final class LocalNotes {
    private var file: URL?
    private var active = true
    private(set) var failure: String?
    var value = PhoneNotes() {
        didSet {
            guard active, let file, value != oldValue else { return }
            do {
                try JSONEncoder().encode(value).write(to: file, options: [.atomic, .completeFileProtection])
                failure = nil
            } catch {
                failure = "Couldn’t save follows and drafts on this iPhone."
            }
        }
    }

    func restore(_ phone: NiruxCloud.PairedPhone) {
        guard active, file == nil else { return }
        let pairing = Data((phone.server.absoluteString + "\n" + phone.device).utf8)
        let name = SHA256.hash(data: pairing).map { String(format: "%02x", $0) }.joined()
        do {
            var directory = URL.applicationSupportDirectory.appending(path: "TaskNotes", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var properties = URLResourceValues()
            properties.isExcludedFromBackup = true
            try directory.setResourceValues(properties)
            let url = directory.appending(path: name)
            if FileManager.default.fileExists(atPath: url.path) {
                value = try JSONDecoder().decode(PhoneNotes.self, from: Data(contentsOf: url))
            }
            file = url
            failure = nil
        } catch {
            failure = "Couldn’t open follows and drafts on this iPhone."
        }
    }

    func erase() {
        active = false
        if let file { try? FileManager.default.removeItem(at: file) }
        file = nil
        value = PhoneNotes()
    }
}
