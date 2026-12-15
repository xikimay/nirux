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
    private var images: [UUID: NiruxCloud.Picture] = [:]
    private(set) var failure: String?
    var value = PhoneNotes() {
        didSet {
            guard case .writable = file, value != oldValue else { return }
            if value.imageIDs != oldValue.imageIDs { images = images.filter { value.imageIDs.contains($0.key) } }
            save()
        }
    }

    func attach(_ pictures: [NiruxCloud.Picture], in task: String, wait: String?) {
        for picture in pictures { images[picture.id] = picture }
        value.attach(pictures.map(\.id), in: task, wait: wait)
    }

    func pictures(_ ids: [UUID]) -> [NiruxCloud.Picture] {
        ids.compactMap { images[$0] }
    }

    private func save(done: (@MainActor @Sendable (Bool) -> Void)? = nil) {
        guard case .writable(let files, let url) = file else {
            done?(false)
            return
        }
        let folder = url.appendingPathExtension("images")
        saves.async { [weak self, value, images, options = files.writeOptions] in
            let saved: Bool
            do {
                let manager = FileManager.default
                if !images.isEmpty { try manager.createDirectory(at: folder, withIntermediateDirectories: true) }
                for (id, picture) in images {
                    let path = folder.appending(path: id.uuidString)
                    if !manager.fileExists(atPath: path.path) { try JSONEncoder().encode(picture).write(to: path, options: options) }
                }
                try JSONEncoder().encode(value).write(to: url, options: options)
                for name in (try? manager.contentsOfDirectory(atPath: folder.path)) ?? [] {
                    if let id = UUID(uuidString: name), images[id] == nil { try? manager.removeItem(at: folder.appending(path: name)) }
                }
                saved = true
            } catch {
                saved = false
            }
            Task { @MainActor [weak self] in
                guard let self, case .writable = file else {
                    done?(false)
                    return
                }
                if self.value == value { failure = saved ? nil : "Couldn’t save messages and drafts on this iPhone." }
                done?(saved)
            }
        }
    }

    func checkpoint() async -> Bool {
        await withCheckedContinuation { result in save { result.resume(returning: $0) } }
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
            for id in value.imageIDs {
                let path = url.appendingPathExtension("images").appending(path: id.uuidString)
                let picture = try JSONDecoder().decode(NiruxCloud.Picture.self, from: Data(contentsOf: path))
                guard picture.id == id else { throw CocoaError(.fileReadCorruptFile) }
                images[id] = picture
            }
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
        images = [:]
        failure = nil
        switch previous {
        case .unopened, .erased: break
        case .writable(let files, let url), .readOnly(let files, let url):
            finishSaving()
            files.retire(url)
        }
    }
}
