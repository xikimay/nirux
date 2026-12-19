import Foundation
import NiruxCore
import Observation

struct ReplyPhotos {
    struct Preparation {
        var loading = false
        var failure: String?
    }

    var pictures: [NiruxCloud.Picture] = []
    var missing: [UUID] = []
    var preparation = Preparation()

    func canSend(_ text: String) -> Bool {
        guard !preparation.loading, missing.isEmpty else { return false }
        return !pictures.isEmpty || !ThreadQuote.removing(from: text).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

@MainActor @Observable
final class LocalNotes {
    private enum File {
        case unopened, readOnly(NoteFiles, URL), writable(NoteFiles, URL), erased
    }

    let readings = ThreadReadings()
    private(set) var activation: UUID? = UUID()

    func setActive(_ active: Bool) {
        if case .erased = file { return }
        guard active != (activation != nil) else { return }
        if !active { readings.reconcile(tasks: [], identities: [:]) }
        activation = active ? UUID() : nil
    }

    func isActive(_ token: UUID?) -> Bool { token != nil && token == activation }

    func isActive(_ token: UUID?, in task: String, visit: UUID?) -> Bool {
        isActive(token) && visit != nil && readings.visit(task) == visit
    }

    private var file = File.unopened
    private let saves: DispatchQueue
    @ObservationIgnored private var latestSave = 0
    private var images: [UUID: NiruxCloud.Picture] = [:]
    private(set) var failure: String?

    init(saves: DispatchQueue = DispatchQueue(label: "com.xikimay.nirux.task-notes", qos: .utility)) {
        self.saves = saves
    }

    private var stored = PhoneNotes() {
        didSet {
            let kept = stored.imageIDs
            if kept != oldValue.imageIDs { images = images.filter { kept.contains($0.key) } }
            if !failedSends.isEmpty {
                failedSends = failedSends.filter { draft, _ in
                    stored.text(draft.task, wait: draft.wait) == oldValue.text(draft.task, wait: draft.wait)
                        && stored.pictures(draft.task, wait: draft.wait) == oldValue.pictures(draft.task, wait: draft.wait)
                }
            }
        }
    }

    private struct Draft: Hashable {
        let task: String
        let wait: String?
    }
    /// Why a draft didn't go, until it changes. A question can open again under the same id.
    private var failedSends: [Draft: (opened: Int?, reason: String)] = [:]

    func sendFailure(in task: String, to wait: NiruxCloud.Wait?) -> String? {
        failedSends[Draft(task: task, wait: wait?.id)].flatMap { $0.opened == wait?.opened ? $0.reason : nil }
    }

    func recordSend(of text: String, images: [UUID], in task: String, to wait: NiruxCloud.Wait?, failure: String?) {
        let unchanged = value.text(task, wait: wait?.id).trimmingCharacters(in: .whitespacesAndNewlines) == text
            && value.pictures(task, wait: wait?.id) == images
        failedSends[Draft(task: task, wait: wait?.id)] = unchanged ? failure.map { (wait?.opened, $0) } : nil
    }

    var value: PhoneNotes {
        get { stored }
        set {
            guard newValue != stored else { return }
            if case .erased = file { return }
            stored = newValue
            if case .writable = file { save() }
        }
    }

    func belongs(to phone: NiruxCloud.PairedPhone) -> Bool {
        guard case .writable(let files, let url) = file else { return false }
        return files.file(for: phone) == url
    }

    func addPhoto(
        for token: UUID?, prepare: () async throws -> NiruxCloud.Picture, attach: (NiruxCloud.Picture) -> Void
    ) async throws {
        guard isActive(token) else { throw CancellationError() }
        let photo = try await prepare()
        try Task.checkCancellation()
        guard isActive(token) else { throw CancellationError() }
        attach(photo)
    }

    func update(_ draft: PhoneNotes.RecoveredDraft, with photos: ReplyPhotos) {
        guard activation != nil, case .writable = file, value.recoveredDrafts.contains(draft) else { return }
        for picture in photos.pictures { images[picture.id] = picture }
        value.editRecovered(draft, text: draft.text, images: photos.pictures.map(\.id) + photos.missing)
    }

    func draftPhotos(_ task: String, wait: String?, preparation: ReplyPhotos.Preparation = .init()) -> ReplyPhotos {
        let ids = value.pictures(task, wait: wait)
        return ReplyPhotos(pictures: pictures(ids), missing: missing(ids), preparation: preparation)
    }

    func clearSubmitted(_ submission: ThreadSubmission, in task: String) {
        let wait = submission.wait
        guard submission.matches(draft: value.text(task, wait: wait), images: value.pictures(task, wait: wait)) else { return }
        var updated = value
        updated.edit("", in: task, wait: wait)
        updated.attach([], in: task, wait: wait)
        if let wait { updated.setSentReply(nil, to: wait, in: task) }
        value = updated
    }

    func attach(_ pictures: [NiruxCloud.Picture], in task: String, wait: String?, missing: [UUID] = []) {
        guard activation != nil else { return }
        for picture in pictures { images[picture.id] = picture }
        value.attach(pictures.map(\.id) + missing, in: task, wait: wait)
    }

    func pictures(_ ids: [UUID]) -> [NiruxCloud.Picture] {
        ids.compactMap { images[$0] }
    }

    func missing(_ ids: [UUID]) -> [UUID] {
        ids.filter { images[$0] == nil }
    }

    nonisolated private static func write(
        _ value: PhoneNotes, images: [UUID: NiruxCloud.Picture], to url: URL, options: Data.WritingOptions
    ) throws {
        let folder = url.appendingPathExtension("images")
        let manager = FileManager.default
        let referenced = value.imageIDs
        if !referenced.isEmpty { try manager.createDirectory(at: folder, withIntermediateDirectories: true) }
        for (id, picture) in images where referenced.contains(id) {
            let path = folder.appending(path: id.uuidString)
            if !manager.fileExists(atPath: path.path) { try JSONEncoder().encode(picture).write(to: path, options: options) }
        }
        try JSONEncoder().encode(value).write(to: url, options: options)
        for name in (try? manager.contentsOfDirectory(atPath: folder.path)) ?? [] {
            if let id = UUID(uuidString: name), !referenced.contains(id) { try? manager.removeItem(at: folder.appending(path: name)) }
        }
    }

    // Only release the last local copy once the replacement is on disk.
    func commit(_ change: (inout PhoneNotes) -> Bool) -> Bool {
        guard activation != nil, case .writable(let files, let url) = file else { return false }
        var updated = value
        guard change(&updated) else { return false }
        latestSave += 1
        do {
            try saves.sync { try Self.write(updated, images: images, to: url, options: files.writeOptions) }
            stored = updated
            failure = nil
            return true
        } catch {
            failure = String(localized: "Couldn’t save changes. The original is still on this iPhone.")
            return false
        }
    }

    private func save(done: (@MainActor @Sendable (Bool) -> Void)? = nil) {
        guard case .writable(let files, let url) = file else {
            done?(false)
            return
        }
        latestSave += 1
        saves.async { [weak self, value, images, options = files.writeOptions, request = latestSave] in
            let saved = (try? Self.write(value, images: images, to: url, options: options)) != nil
            Task { @MainActor [weak self] in
                guard let self, case .writable = file else {
                    done?(false)
                    return
                }
                if request == latestSave { failure = saved ? nil : String(localized: "Couldn’t save messages and drafts on this iPhone.") }
                done?(saved)
            }
        }
    }

    func checkpoint() async -> Bool {
        guard let activation else { return false }
        let saved = await withCheckedContinuation { result in save { result.resume(returning: $0) } }
        return isActive(activation) && saved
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
                guard let picture = try? JSONDecoder().decode(NiruxCloud.Picture.self, from: Data(contentsOf: path)),
                      picture.id == id else { continue }
                images[id] = NiruxCloud.Picture(id: id, format: picture.format, bytes: picture.bytes)
            }
            file = .writable(files, url)
            failure = nil
            for task in Set(value.letters.map(\.task)) { value.holdLeadDrafts(in: task) }
            if value.letters.contains(where: { $0.message == nil }) { save() }
        } catch {
            failure = String(localized: "Couldn’t open follows and drafts on this iPhone.")
        }
    }

    func finishSaving() { saves.sync {} }

    func erase() {
        let previous = file
        file = .erased
        readings.reconcile(tasks: [], identities: [:])
        activation = nil
        stored = PhoneNotes()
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
