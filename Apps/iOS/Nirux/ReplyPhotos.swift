import ImageIO
import NiruxCore
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

extension LocalNotes {
    func draftText(_ task: String, wait: String?) -> Binding<String> {
        Binding(get: { self.value.text(task, wait: wait) }, set: { self.value.edit($0, in: task, wait: wait) })
    }

    func draftPhotos(_ task: String, wait: String?, preparing: Binding<ReplyPhotos.Preparation?>) -> Binding<ReplyPhotos> {
        Binding(get: {
            self.draftPhotos(task, wait: wait, preparation: preparing.wrappedValue ?? .init())
        }, set: { updated in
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
    @Binding var photos: ReplyPhotos
    let link: PhoneLink
    @State private var showingPhotos = false
    @State private var showingFiles = false
    @State private var selection: [PhotosPickerItem] = []
    @State private var pending: [ReplyPhotos.Source] = []
    @State private var supported: Bool?

    var body: some View {
        HStack(spacing: 0) {
            if photos.preparation.loading {
                ProgressView().accessibilityLabel("Preparing photos")
            } else if supported != false, photos.pictures.count < NiruxCloud.Picture.perMessage {
                Menu {
                    Button("Photo Library", systemImage: "photo.on.rectangle") { showingPhotos = true }
                    Button("Choose from Files", systemImage: "folder") { showingFiles = true }
                } label: {
                    Label("Attach images", systemImage: "photo.on.rectangle").labelStyle(.iconOnly)
                }
                .disabled(supported != true || !photos.missing.isEmpty)
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .controlSize(.large)
            }
        }
        .photosPicker(
            isPresented: $showingPhotos, selection: $selection,
            maxSelectionCount: max(1, NiruxCloud.Picture.perMessage - photos.pictures.count),
            selectionBehavior: .ordered, matching: .images
        )
        .onChange(of: selection) {
            guard !selection.isEmpty else { return }
            pending = selection.map(ReplyPhotos.Source.photo)
            selection = []
        }
        .fileImporter(isPresented: $showingFiles, allowedContentTypes: [.image], allowsMultipleSelection: true) { result in
            do {
                pending = try result.get().map(ReplyPhotos.Source.file)
            } catch {
                photos.preparation.failure = "Couldn’t open the selected images."
            }
        }
        .task {
            let version = try? await link.call { try await $0.protocolVersion() }
            supported = (version ?? 0) >= NiruxCloud.Picture.firstProtocol
        }
        .task(id: pending) {
            guard !pending.isEmpty else { return }
            photos.preparation.loading = true
            photos.preparation.failure = nil
            defer {
                photos.preparation.loading = false
                pending = []
            }
            guard photos.pictures.count + pending.count <= NiruxCloud.Picture.perMessage else {
                photos.preparation.failure = "Attach up to four images per reply."
                return
            }
            for item in pending {
                do {
                    let picture = try await ReplyPhotos.prepare(item)
                    try Task.checkCancellation()
                    photos.pictures.append(picture)
                } catch {
                    if Task.isCancelled { return }
                    photos.preparation.failure = "An image couldn’t be prepared. Pick it again or try another."
                }
            }
        }
    }
}

struct ReplyPhotoPreviews: View {
    @Binding var photos: ReplyPhotos

    var body: some View {
        if !photos.missing.isEmpty {
            Label("This draft has missing photos. Remove them to attach replacements or send without them.",
                  systemImage: "exclamationmark.triangle")
                .font(.footnote)
            Button("Remove missing photos") { photos.missing = [] }
        }
        if let failure = photos.preparation.failure {
            Text(failure).font(.footnote).foregroundStyle(.orange)
        }
        if !photos.pictures.isEmpty {
            HStack(spacing: 10) {
                ForEach(photos.pictures) { photo in
                    if let image = UIImage(data: photo.bytes) {
                        Button {
                            photos.pictures.removeAll { $0.id == photo.id }
                        } label: {
                            Image(uiImage: image).resizable().scaledToFill()
                                .frame(width: 60, height: 60)
                                .clipShape(.rect(cornerRadius: 12))
                                .overlay(alignment: .topTrailing) {
                                    Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette)
                                        .foregroundStyle(.white, .black.opacity(0.65)).padding(3)
                                }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove photo")
                    }
                }
            }
        }
    }
}

struct ReplyPhoto: View {
    let id: UUID
    let task: String
    let list: TaskList
    @State private var image: UIImage?
    @State private var failure: String?
    @State private var attempt = 0
    @State private var expanded = false

    var body: some View {
        HStack(spacing: 0) {
            if let image {
                Button { expanded = true } label: {
                    Image(uiImage: image).resizable().scaledToFit()
                        .frame(maxWidth: 250, maxHeight: 240).clipShape(.rect(cornerRadius: 12))
                }
                .buttonStyle(.plain).accessibilityLabel("View photo")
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
            guard image == nil else { return }
            failure = nil
            if let local = list.notes.pictures([id]).first, let decoded = UIImage(data: local.bytes) {
                image = decoded
                return
            }
            do {
                let picture = try await list.link.call { [id, task] in try await $0.image(id, of: task) }
                guard let decoded = UIImage(data: picture.bytes) else { throw CocoaError(.fileReadCorruptFile) }
                image = decoded
            } catch {
                if !Task.isCancelled { failure = list.reading(error) }
            }
        }
    }
}
