import Foundation
import NiruxCore

enum CloudReplyPictures {
    case tooLong(stop: String)
    case fetching(Int)
    case ready(Int, [URL])
    case failed(Int, retryAt: Date)

    func needsFetch(_ seq: Int, now: Date) -> Bool {
        switch self {
        case .fetching(seq): false
        case .ready(seq, let paths): !Self.readable(paths)
        case .failed(seq, let retry): retry <= now
        default: true
        }
    }

    private static func readable(_ paths: [URL]) -> Bool {
        paths.allSatisfy {
            let attributes = try? FileManager.default.attributesOfItem(atPath: $0.path)
            return attributes?[.type] as? FileAttributeType == .typeRegular && (attributes?[.size] as? Int ?? 0) > 0
                && FileManager.default.isReadableFile(atPath: $0.path)
        }
    }

    private static func header(in folder: URL, names: [String]) -> String {
        "Open these images in \(folder.path) in order: \(names.joined(separator: ", "))\n\n"
    }

    static func fetch(
        _ ids: [UUID], task: String, client: NiruxCloudClient, under directory: URL, fallback: URL = URL(fileURLWithPath: "/tmp")
    ) async throws -> [URL] {
        let name = "nirux-reply-\(UUID().uuidString)"
        let preferred = directory.appending(path: name, directoryHint: .isDirectory)
        let longest = header(in: preferred, names: ids.map { "\($0.uuidString).jpeg" })
        let fits = longest.unicodeScalars.count + NiruxCloud.Picture.maxCaption <= TypedPromptSanitizer.maxCharacters
        let folder = fits ? preferred : fallback.appending(path: name, directoryHint: .isDirectory)
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            var paths: [URL] = []
            for id in ids {
                let image = try await client.image(id, of: task)
                let file = folder.appending(path: "\(id.uuidString).\(image.format.fileExtension)")
                try image.bytes.write(to: file, options: .withoutOverwriting)
                paths.append(file)
            }
            return paths
        } catch {
            try? files.removeItem(at: folder)
            throw error
        }
    }

    static func shared(_ text: String) -> String {
        guard text.contains("nirux-reply-") else { return text }
        return text.components(separatedBy: .newlines).map {
            $0.contains("nirux-reply-") ? "[attached image]" : $0
        }.joined(separator: "\n")
    }

    static func words(_ reply: NiruxCloud.Runner.Reply) -> String? {
        guard case .text(let raw, let images) = reply else { return nil }
        if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !images.isEmpty { return "" }
        guard let text = TypedPromptSanitizer.sanitize(raw), !TypedPromptSanitizer.readsAsCommand(text) else { return nil }
        return text
    }

    static func prompt(_ answer: NiruxCloud.Runner.Answer, pictures: Self?) -> String? {
        prompt(answer.reply, seq: answer.seq, pictures: pictures)
    }

    static func prompt(_ reply: NiruxCloud.Runner.Reply, seq: Int, pictures: Self?) -> String? {
        guard let text = words(reply), case .text(let raw, let ids) = reply else { return nil }
        guard !ids.isEmpty else { return text }
        guard NiruxCloud.Picture.captionFits(raw),
              case .ready(seq, let paths) = pictures, paths.count == ids.count,
              let first = paths.first, readable(paths) else { return nil }
        let files = paths.map(\.path).joined(separator: "\n")
        let full = "Images attached to this reply (open each file):\n\(files)\n\n\(text)"
        if full.unicodeScalars.count <= TypedPromptSanitizer.maxCharacters { return full }
        let folder = first.deletingLastPathComponent()
        let short = header(in: folder, names: paths.map(\.lastPathComponent)) + text
        return short.unicodeScalars.count <= TypedPromptSanitizer.maxCharacters ? short : nil
    }
}
