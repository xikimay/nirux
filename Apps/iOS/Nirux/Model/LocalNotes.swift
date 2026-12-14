import Foundation
import NiruxCore
import Observation

@MainActor @Observable
final class LocalNotes {
    private enum File {
        case unopened, readOnly(NoteFiles, URL), writable(NoteFiles, URL), erased
    }

    private var file = File.unopened
    private let saves = DispatchQueue(label: "com.xikimay.nirux.task-notes", qos: .utility)
    private(set) var failure: String?
    var value = PhoneNotes() {
        didSet {
            guard case .writable(let files, let url) = file, value != oldValue else { return }
            saves.async { [weak self, value, options = files.writeOptions] in
                let saved: Bool
                do {
                    try JSONEncoder().encode(value).write(to: url, options: options)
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

    func restore(_ phone: NiruxCloud.PairedPhone, in files: NoteFiles) {
        guard case .unopened = file else { return }
        var directory = files.directory
        let url = files.file(for: phone)
        file = .readOnly(files, url)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var properties = URLResourceValues()
            properties.isExcludedFromBackup = true
            try directory.setResourceValues(properties)
            do {
                value = try JSONDecoder().decode(PhoneNotes.self, from: Data(contentsOf: url))
            } catch CocoaError.fileReadNoSuchFile {}
            file = .writable(files, url)
            failure = nil
        } catch {
            failure = "Couldn’t open follows and drafts on this iPhone."
        }
    }

    func finishSaving() { saves.sync {} }

    func erase() {
        let previous = file
        file = .erased
        value = PhoneNotes()
        failure = nil
        switch previous {
        case .unopened, .erased: break
        case .writable(let files, let url), .readOnly(let files, let url):
            finishSaving()
            files.retire(url)
        }
    }
}
