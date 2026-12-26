import CryptoKit
import Foundation

/// The pictures and PDFs the user gave with a fact, copied to
/// `knowledge/documents/` under their content's hash.
extension KnowledgeStore {
    public static let maxDocumentBytes = 20 << 20

    private var documentsFolder: URL { folder.appendingPathComponent("documents", isDirectory: true) }

    /// The proof that names `data`; nil for anything but a picture or a PDF.
    public static func proof(ofDocument data: Data, named name: String) -> Proof? {
        guard data.count <= maxDocumentBytes, documentKind(of: data) != nil else { return nil }
        let shown = name.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return .document(name: String(shown.suffix(KnowledgeBrick.maxDocumentNameLength)), sha256: hash(of: data))
    }

    /// Copies what `proof(ofDocument:named:)` names.
    public func keepDocument(_ data: Data) throws {
        guard let kind = Self.documentKind(of: data) else { return }
        try Self.writePrivately(data, to: documentsFolder.appendingPathComponent("\(Self.hash(of: data)).\(kind)"))
    }

    private static func hash(of data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    /// The copy a proof names, while it is there.
    public func document(_ sha256: String) -> URL? {
        Self.names(in: documentsFolder).first { $0.hasPrefix(sha256 + ".") }.map(documentsFolder.appendingPathComponent)
    }

    /// Those a change let go: a brick that couldn't be read keeps its own.
    func removeDocuments(_ sha256s: Set<String>) {
        for copy in sha256s.compactMap(document) { unlink(copy.path) }
    }

    /// By its first bytes: a name proves nothing.
    static func documentKind(of data: Data) -> String? {
        let head = Data(data.prefix(12))
        let starts: [(kind: String, bytes: [UInt8])] = [
            ("pdf", Array("%PDF-".utf8)), ("png", [0x89, 0x50, 0x4E, 0x47]), ("jpg", [0xFF, 0xD8, 0xFF]), ("gif", Array("GIF8".utf8))
        ]
        if let start = starts.first(where: { head.starts(with: $0.bytes) }) { return start.kind }
        let tail = head.dropFirst(head.starts(with: Array("RIFF".utf8)) ? 8 : 4)
        if tail.starts(with: Array("WEBP".utf8)) { return "webp" }
        return ["ftypheic", "ftypheix", "ftypmif1"].contains(String(decoding: tail, as: UTF8.self)) ? "heic" : nil
    }
}

extension KnowledgeStore.Loaded {
    var documents: Set<String> { KnowledgeBrick.documents(of: Array(bricks.values) + state.proposals.map(\.brick)) }
}

extension KnowledgeBrick {
    static func documents(of bricks: some Sequence<KnowledgeBrick>) -> Set<String> {
        Set(bricks.flatMap(\.proofs).compactMap { if case .document(_, let sha256) = $0 { sha256 } else { nil } })
    }
}
