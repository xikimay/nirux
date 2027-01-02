import Foundation

enum TaskResumeHandover {
    static func localContext(workspaceID: String, spaceID: String, previous: AgentSessionRecord?) -> [String] {
        var lines = threadContext(workspaceID: workspaceID, spaceID: spaceID)
        if previous?.agent == .claude, let path = previous?.transcriptPath,
           (try? FileManager.default.attributesOfItem(atPath: path)[.type]) as? FileAttributeType == .typeRegular,
           let reading = TranscriptLastMessage.read(path: path) {
            switch reading {
            case .message(let message), .unanswered(let message):
                let text = TranscriptLastMessage.withholdingSecrets(message.text).text
                if let excerpt = AgentText.clean(text, maxLength: 900) { lines.append("Last conversation entry: " + excerpt) }
            case .noText: break
            }
        }
        return lines
    }

    /// Task thread's append-only request and status records. Older tasks have only the card and Mission.
    static func threadContext(workspaceID: String, spaceID: String) -> [String] {
        guard UUID(uuidString: workspaceID) != nil, let file = TaskThread.Store.fileURL(
            workspaceID: workspaceID, spaceID: spaceID, stateDirectory: Persistence.stateDirectory
        ) else { return [] }
        guard let data = RegularFileRead.read(file, maxBytes: 2_065_536).contents else { return [] }
        struct Entry: Decodable {
            let kind: String
            let text: String?
        }
        var request: String?
        var statuses: [String] = []
        let decoder = JSONDecoder()
        for line in data.split(separator: 10) {
            guard let entry = try? decoder.decode(Entry.self, from: line), let text = entry.text else { continue }
            switch entry.kind {
            case "request": request = AgentText.clean(withholdingSecrets(text), maxLength: 1_500)
            case "status":
                if let line = AgentText.clean(withholdingSecrets(text), maxLength: 240), statuses.last != line { statuses.append(line) }
            default: break
            }
        }
        return [request.map { "Original request: \($0)" }].compactMap { $0 } + statuses.suffix(3).map { "Progress: \($0)" }
    }

    /// The thread keeps only the start of a long request.
    static func wholeRequest(in cwd: String) -> [String] {
        let files = HandoverFile.existing(in: cwd)
        return files.isEmpty ? [] : ["The whole request the task started with: \(files.joined(separator: ", ")) in this folder."]
    }

    static func checkout(_ cwd: String) -> String {
        switch GitDetect.observe(at: cwd, timeout: 3) {
        case .failure: return "Checkout unknown. Verify the branch and changes before acting."
        case .notRepository: return "No repository detected. Keep the existing files."
        case .observed(let context):
            let changes = context.identity.isDirty ? "local changes — preserve them" : "clean at last check"
            let branch = MissionAnswerContext.clipped(withholdingSecrets(context.branch), 180)
            return "Checkout: \(branch), HEAD \(context.identity.head ?? "unknown"), \(changes)."
        }
    }

    /// Only the sentences that hold one go: the rest of a request still says
    /// what to do.
    static func withholdingSecrets(_ text: String) -> String {
        let text = text.replacingOccurrences(
            of: #"\b([A-Z_][A-Z_0-9]{2,})=(?:"[^"]*"|'[^']*'|\S+)"#, with: "$1=[withheld]", options: .regularExpression
        )
        guard HistorySearch.holdsOrAssignsSecret(text) else { return text }
        let sentences = text.replacingOccurrences(of: #"(?<=[.!?;])\s+"#, with: "\n", options: .regularExpression)
        let kept = TranscriptLastMessage.withholdingSecrets(sentences).text
        // One cut in two by the split shows once the lines are joined again:
        // close ones only, a blank line or an indent starts a block of its own.
        let joined = kept.replacingOccurrences(of: #"(?<!\s)\s{1,3}(?!\s)"#, with: " ", options: .regularExpression)
        return HistorySearch.holdsSecret(joined) ? "[withheld: it looks like a secret]" : kept
    }
}
