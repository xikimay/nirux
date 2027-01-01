import Foundation

/// Tells each Antigravity conversation of a kept agent, once, its role and
/// its tools: agy reads no MCP server's instructions. The state folder has a
/// folder for each kept task, so agy's hook command starts the receiver
/// nowhere else, and in it a file for each conversation told.
enum AgyRoleHook {
    static let folderName = "kept-agents"

    static func folder(ofTask id: String, stateDirectory: URL) -> URL {
        stateDirectory.appendingPathComponent(folderName, isDirectory: true).appendingPathComponent(id, isDirectory: true)
    }

    /// Leaves a folder for each of `kept` alone.
    static func mirror(kept: Set<String>, stateDirectory: URL = Persistence.stateDirectory) {
        let files = FileManager.default
        let root = stateDirectory.appendingPathComponent(folderName, isDirectory: true)
        let there = Set((try? files.contentsOfDirectory(atPath: root.path)) ?? [])
        for id in there.subtracting(kept) { try? files.removeItem(at: root.appendingPathComponent(id)) }
        for id in kept.subtracting(there) {
            try? files.createDirectory(
                at: folder(ofTask: id, stateDirectory: stateDirectory), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
        }
    }

    /// With its hooks off, agy still names its conversation in a tool call, but Nirux never sees which one is on screen.
    static func reached(_ conversation: String, ofTask id: String, stateDirectory: URL = Persistence.stateDirectory) -> Bool {
        UUID(uuidString: conversation) != nil
            && FileManager.default.fileExists(atPath: folder(ofTask: id, stateDirectory: stateDirectory).appendingPathComponent(conversation).path)
    }

    /// What the hook of `payload` prints: `answer` so far, then the role.
    static func output(
        payload: [String: Any], environment: [String: String], launch: [String], after answer: Data?,
        stateDirectory: URL = Persistence.stateDirectory
    ) -> Data? {
        guard payload["hookEventName"] as? String == "PreInvocation", let conversation = payload["conversationId"] as? String,
              UUID(uuidString: conversation) != nil, let task = environment["NIRUX_WORKSPACE_ID"], !task.isEmpty,
              !TurnEndText.isHeadless(environment), !CodingAgent.agy.isHeadless(launch) else { return answer }
        let told = folder(ofTask: task, stateDirectory: stateDirectory).appendingPathComponent(conversation)
        guard FileManager.default.fileExists(atPath: told.deletingLastPathComponent().path),
              (try? Data().write(to: told, options: .withoutOverwriting)) != nil,
              payload["rootConversationId"] as? String ?? conversation == conversation else { return answer }
        let role = environment["NIRUX_AGENT_UUID"].flatMap {
            Persistence.savedWorkspace(task, stateDirectory: stateDirectory, conversation: .init(cli: .agy, id: conversation))?.squadRoles[$0]
        }
        let instructions = [AgentToolCLI.instructions(for: conversation), role].compactMap(\.self).joined(separator: "\n")
        return AgyMessageHook.adding([["systemMessage": ["systemMessage": instructions]]], to: answer)
    }
}
