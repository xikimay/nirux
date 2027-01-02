import Foundation

enum QuotaAccess {
    private static let overrides = BranchReview.ClaudeCLI.accountVariables.union([
        "OPENAI_API_KEY", "CODEX_API_KEY", "OPENAI_BASE_URL", "CODEX_HOME", "CLAUDE_CONFIG_DIR"
    ])

    static func usesPlan(_ agent: CodingAgent, executable: String, environment: [String: String], cwd: String, home: String) -> Bool {
        guard allows(environment), !TurnEndText.settingsUseOtherAccount(environment: environment, cwd: cwd, home: home) else { return false }
        let arguments: [String]
        switch agent {
        case .claude: arguments = ["auth", "status", "--json"]
        case .codex: arguments = ["login", "status"]
        default: return false
        }
        guard let result = BoundedProcess.run(
            executableURL: URL(fileURLWithPath: executable), arguments: arguments, currentDirectoryURL: URL(fileURLWithPath: cwd),
            environment: environment, standardInput: Data(), timeout: 5, captureStandardError: true, maxStandardOutputBytes: 32 * 1024
        ), result.terminationStatus == 0 else { return false }
        return subscription(agent, output: result.standardOutput, error: result.standardError)
    }

    static func allows(_ environment: [String: String]) -> Bool {
        overrides.allSatisfy { environment[$0]?.isEmpty != false }
    }

    /// Login shell startup files can add a billing override after preflight.
    static func guarded(_ command: String) -> String {
        let variables = overrides.sorted().map { "${\($0)-}" }.joined()
        let check = "test -z \"\(variables)\""
        return "command /bin/sh -c \(check.shellQuoted) && " + command
    }

    static func subscription(_ agent: CodingAgent, output: Data, error: Data) -> Bool {
        switch agent {
        case .claude:
            guard let status = try? JSONSerialization.jsonObject(with: output) as? [String: Any] else { return false }
            return status["loggedIn"] as? Bool == true && status["authMethod"] as? String == "claude.ai"
                && status["apiProvider"] as? String == "firstParty"
        case .codex:
            return String(decoding: output + error, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "Logged in using ChatGPT"
        default: return false
        }
    }

    static func launch(_ configured: AgentLaunch, source: ForegroundProcess?) -> AgentLaunch? {
        switch configured {
        case .codex(nil, let mode, let model):
            guard mode == .default || mode == .workspaceWrite || mode == .readOnly else { return nil }
            let prior = source.flatMap { ClaudeLaunchMode.detect(arguments: $0.arguments) }
            if mode == .readOnly || prior == .plan || prior == .dontAsk || prior == .manual || prior == nil {
                return .codex(resume: nil, mode: .readOnly, model: model)
            }
            return .codex(resume: nil, mode: .workspaceWrite, model: model)
        case .claude(nil, let mode, let model):
            let prior = source.flatMap { CodexLaunchMode.detect(arguments: $0.arguments) }
            if mode == .plan || prior == .readOnly || (prior == nil && (mode == .default || mode == .manual)) {
                return .claude(resume: nil, mode: .plan, model: model)
            }
            guard mode == .default || mode == .manual else { return nil }
            return .claude(resume: nil, mode: .manual, model: model)
        default: return nil
        }
    }
}
