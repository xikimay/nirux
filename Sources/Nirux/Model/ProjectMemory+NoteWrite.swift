import CryptoKit
import Foundation

extension ProjectMemory {
    enum NoteChange: Codable, Equatable {
        case expectedEdit(Data)
        case written(AgentNoteSource.Revision, filePath: String?)
    }

    static func noteChange(
        _ payload: [String: Any], environment: [String: String], managed: ManagedFolders = .system
    ) -> NoteChange? {
        let hook = payload["hook_event_name"] as? String
        guard payload["agent_id"] as? String == nil,
              let tool = payload["tool_name"] as? String, ["Write", "Edit"].contains(tool),
              hook == "PostToolUse" || (hook == "PreToolUse" && tool == "Edit"),
              let input = payload["tool_input"] as? [String: Any],
              let path = input["file_path"] as? String, path.hasPrefix("/"), !path.contains("\0"), path.hasSuffix(".md"),
              let home = environment["HOME"], let folder = environment["CLAUDE_PROJECT_DIR"] ?? payload["cwd"] as? String
        else { return nil }
        let directory = locate(folder: folder, home: home, environment: environment, managed: managed).directory
        guard let root = directory.path.realPath, let resolved = path.realPath, resolved.hasPrefix(root + "/") else { return nil }
        let parts = resolved.dropFirst(root.count + 1).split(separator: "/")
        guard let name = parts.last, name != indexFileName, !parts.contains(where: { $0.hasPrefix(".") }),
              parts.count <= maxDepth, parts.count == 1 || !skippedFolders.contains(folderKey(String(parts[0]))) else { return nil }
        let file = URL(fileURLWithPath: path)
        guard let bytes = RegularFileRead.read(file, maxBytes: maxFileBytes).contents else { return nil }
        if hook == "PreToolUse" {
            guard let before = String(data: bytes, encoding: .utf8), let edited = editedText(before, input: input) else { return nil }
            return .expectedEdit(Data(SHA256.hash(data: Data(edited.utf8))))
        }
        let response = payload["tool_response"] as? [String: Any]
        guard response?["userModified"] as? Bool != true, response?["interrupted"] as? Bool != true else { return nil }
        if tool == "Write" {
            guard let written = input["content"] as? String, bytes.elementsEqual(written.utf8) else { return nil }
        }
        return AgentNoteSource.Revision(file: file, bytes: bytes).map { .written($0, filePath: resolved) }
    }

    private static func editedText(_ original: String, input: [String: Any]) -> String? {
        guard let old = input["old_string"] as? String, !old.isEmpty, let new = input["new_string"] as? String,
              new.utf8.count <= maxFileBytes, let first = original.range(of: old, options: .literal) else { return nil }
        guard input["replace_all"] as? Bool == true else { return original.replacingCharacters(in: first, with: new) }
        let parts = original.components(separatedBy: old)
        guard (parts.count - 1) * new.utf8.count <= maxFileBytes else { return nil }
        return parts.joined(separator: new)
    }
}
