import Foundation
import NiruxCore

enum CloudReplyPictures {
    case fetching(Int)
    case ready(Int, [URL])
    case failed(Int, retryAt: Date)

    func needsFetch(_ seq: Int, now: Date) -> Bool {
        switch self {
        case .fetching(seq), .ready(seq, _): false
        case .failed(seq, let retry): retry <= now
        default: true
        }
    }

    static func fetch(_ ids: [UUID], task: String, client: NiruxCloudClient, under directory: URL) async throws -> [URL] {
        let folder = directory.appending(path: "nirux-reply-\(UUID().uuidString)", directoryHint: .isDirectory)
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
        guard let text = words(answer.reply), case .text(_, let ids) = answer.reply else { return nil }
        guard !ids.isEmpty else { return text }
        guard case .ready(answer.seq, let paths) = pictures, paths.count == ids.count else { return nil }
        let files = paths.map { $0.path }.joined(separator: "\n")
        return TypedPromptSanitizer.sanitize("Images attached to this reply (open each file):\n\(files)\n\n\(text)")
    }
}
