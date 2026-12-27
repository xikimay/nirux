import ImageIO
import NiruxCore
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

extension LocalNotes {
    func draftText(_ task: String, visit: UUID?, wait: String?) -> Binding<String> {
        let token = activation
        return Binding(get: { self.isActive(token, in: task, visit: visit) ? self.value.text(task, wait: wait) : "" }, set: {
            if self.isActive(token, in: task, visit: visit) { self.value.edit($0, in: task, wait: wait) }
        })
    }

    func draftPhotos(_ task: String, visit: UUID?, wait: String?, preparing: Binding<ReplyPhotos.Preparation?>) -> Binding<ReplyPhotos> {
        let token = activation
        return Binding(get: {
            guard self.isActive(token, in: task, visit: visit) else { return ReplyPhotos() }
            return self.draftPhotos(task, wait: wait, preparation: preparing.wrappedValue ?? .init())
        }, set: { updated in
            guard self.isActive(token, in: task, visit: visit) else { return }
            preparing.wrappedValue = updated.preparation
            self.attach(updated.pictures, in: task, wait: wait, missing: updated.missing)
        })
    }
}

extension ReplyPhotos {
    enum Source: Equatable {
        case photo(PhotosPickerItem)
        case file(URL)
    }

    @concurrent static func prepare(_ item: Source) async throws -> NiruxCloud.Picture {
        let source: CGImageSource?
        var accessed: URL?
        defer { accessed?.stopAccessingSecurityScopedResource() }
        switch item {
        case .photo(let photo):
            guard let data = try await photo.loadTransferable(type: Data.self) else { throw CocoaError(.fileReadCorruptFile) }
            source = CGImageSourceCreateWithData(data as CFData, nil)
        case .file(let url):
            if url.startAccessingSecurityScopedResource() { accessed = url }
            source = CGImageSourceCreateWithURL(url as CFURL, nil)
        }
        guard let source else { throw CocoaError(.fileReadCorruptFile) }
        let id = UUID()
        for side in [NiruxCloud.Picture.maxSide, 1400, 960] {
            try Task.checkCancellation()
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: side
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { break }
            let bytes = NSMutableData()
            guard let output = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil) else { break }
            CGImageDestinationAddImage(output, image, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
            if CGImageDestinationFinalize(output), let picture = NiruxCloud.Picture(id: id, format: .jpeg, bytes: bytes as Data) {
                return picture
            }
        }
        throw CocoaError(.fileReadCorruptFile)
    }
}

struct ReplyPhotoPicker: View {
    enum Support {
        case localDraft
        case check(PhoneLink)
    }

    @Binding var photos: ReplyPhotos
    let support: Support
    let notes: LocalNotes
    let activation: UUID?
    let shown: Bool
    var started: () -> Void = {}
    @State private var choosing: UUID?
    @State private var showingPhotos = false
    @State private var showingFiles = false
    @State private var selection: [PhotosPickerItem] = []
    @State private var pending: [ReplyPhotos.Source] = []
    @State private var supported: Bool?

    var body: some View {
        HStack(spacing: 0) {
            if !shown {
                EmptyView()
            } else if photos.preparation.loading {
                ProgressView().accessibilityLabel("Preparing photos")
            } else if supported != false, photos.pictures.count < NiruxCloud.Picture.perMessage {
                Menu {
                    Button("Photo Library", systemImage: "photo.on.rectangle") { choose { showingPhotos = true } }
                    Button("Choose from Files", systemImage: "folder") { choose { showingFiles = true } }
                } label: {
                    Label("Attach images", systemImage: "photo.on.rectangle").labelStyle(.iconOnly)
                }
                .disabled(supported != true || !photos.missing.isEmpty)
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .controlSize(.large)
            }
        }
        .preference(key: ThreadCovered.self, value: showingPhotos || showingFiles)
        .photosPicker(
            isPresented: $showingPhotos, selection: $selection,
            maxSelectionCount: max(1, NiruxCloud.Picture.perMessage - photos.pictures.count),
            selectionBehavior: .ordered, matching: .images
        )
        .onChange(of: selection) {
            guard notes.isActive(choosing), !selection.isEmpty else { return }
            pending = selection.map(ReplyPhotos.Source.photo)
            selection = []
        }
        .fileImporter(isPresented: $showingFiles, allowedContentTypes: [.image], allowsMultipleSelection: true) { result in
            guard notes.isActive(choosing) else { return }
            do {
                pending = try result.get().map(ReplyPhotos.Source.file)
            } catch {
                photos.preparation.failure = String(localized: "Couldn’t open the selected images.")
            }
        }
        .task {
            guard notes.isActive(activation) else { return }
            guard case .check(let link) = support else {
                supported = true
                return
            }
            let version = try? await link.call { try await $0.protocolVersion() }
            guard !Task.isCancelled, notes.isActive(activation) else { return }
            supported = (version ?? 0) >= NiruxCloud.Picture.firstProtocol
        }
        .task(id: pending) {
            guard let token = choosing, notes.isActive(token), !pending.isEmpty else { return }
            photos.preparation.loading = true
            photos.preparation.failure = nil
            defer {
                if notes.isActive(token) {
                    photos.preparation.loading = false
                    pending = []
                }
            }
            guard photos.pictures.count + pending.count <= NiruxCloud.Picture.perMessage else {
                photos.preparation.failure = String(localized: "Up to four images per reply.")
                return
            }
            for item in pending {
                do {
                    try await notes.addPhoto(for: token) {
                        try await ReplyPhotos.prepare(item)
                    } attach: { photos.pictures.append($0) }
                } catch {
                    guard !Task.isCancelled, notes.isActive(token) else { return }
                    photos.preparation.failure = String(localized: "Couldn’t prepare an image. Pick it again or choose another.")
                }
            }
        }
    }

    private func choose(_ present: () -> Void) {
        guard notes.isActive(activation) else { return }
        choosing = activation
        started()
        present()
    }
}

struct ReplyPhotoPreviews: View {
    @Binding var photos: ReplyPhotos

    var body: some View {
        ReplyPhotoProblems(photos: $photos)
        ReplyPhotoThumbnails(photos: $photos)
    }
}

struct ReplyPhotoProblems: View {
    @Binding var photos: ReplyPhotos

    var body: some View {
        if !photos.missing.isEmpty {
            Label("Remove missing photos to replace them or send without them.",
                  systemImage: "exclamationmark.triangle")
                .font(.footnote)
            Button("Remove missing photos") { photos.missing = [] }
        }
        if let failure = photos.preparation.failure {
            Text(failure).font(.footnote).foregroundStyle(.orange)
        }
    }
}

struct PhotoThumbnail: View {
    let photo: NiruxCloud.Picture

    var body: some View {
        if let image = UIImage(data: photo.bytes) {
            Image(uiImage: image).resizable().scaledToFill()
                .frame(width: 60, height: 60)
                .clipShape(.rect(cornerRadius: 12))
        }
    }
}

struct ReplyPhotoThumbnails: View {
    @Binding var photos: ReplyPhotos

    var body: some View {
        if !photos.pictures.isEmpty {
            HStack(spacing: 10) {
                ForEach(photos.pictures) { photo in
                    Button {
                        photos.pictures.removeAll { $0.id == photo.id }
                    } label: {
                        PhotoThumbnail(photo: photo)
                            .overlay(alignment: .topTrailing) {
                                Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette)
                                    .foregroundStyle(.white, .black.opacity(0.65)).padding(3)
                                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove photo")
                }
            }
        }
    }
}

struct ReplyPhoto: View {
    let id: UUID
    let task: String
    let visit: UUID?
    let list: TaskList
    @State private var image: UIImage?
    @State private var failure: String?
    @State private var attempt = 0
    @State private var expanded = false

    var body: some View {
        let token = list.notes.activation
        HStack(spacing: 0) {
            if let image {
                Button { expanded = true } label: {
                    Image(uiImage: image).resizable().scaledToFit()
                        .frame(maxWidth: 250, maxHeight: 240).clipShape(.rect(cornerRadius: 12))
                }
                .buttonStyle(.plain).accessibilityLabel("View photo")
                .preference(key: ThreadCovered.self, value: expanded)
                .sheet(isPresented: $expanded) {
                    NavigationStack {
                        Image(uiImage: image).resizable().scaledToFit()
                            .toolbar { Button("Done") { expanded = false } }
                    }
                }
            } else if let failure {
                VStack {
                    Text(failure).font(.footnote).foregroundStyle(.secondary)
                    Button { attempt += 1 } label: { Label("Retry photo", systemImage: "arrow.clockwise") }
                }
            } else {
                ProgressView().accessibilityLabel("Loading photo")
            }
        }
        .task(id: attempt) {
            guard image == nil, list.notes.isActive(token, in: task, visit: visit) else { return }
            failure = nil
            if list.notes.value.owns(id, in: task), let local = list.notes.pictures([id]).first, let decoded = UIImage(data: local.bytes) {
                image = decoded
                return
            }
            do {
                guard let token else { return }
                let picture = try await list.readPhoto(id, in: task, activation: token)
                guard !Task.isCancelled, list.notes.isActive(token, in: task, visit: visit) else { return }
                guard let decoded = UIImage(data: picture.bytes) else { throw CocoaError(.fileReadCorruptFile) }
                image = decoded
            } catch {
                if !Task.isCancelled, list.notes.isActive(token, in: task, visit: visit) { failure = list.reading(error) }
            }
        }
    }
}
