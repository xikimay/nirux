import Foundation

enum QuotaAccess {
    private static let overrides = BranchReview.ClaudeCLI.accountVariables.union([
        "OPENAI_API_KEY", "CODEX_API_KEY", "OPENAI_BASE_URL", "CODEX_HOME", "CLAUDE_CONFIG_DIR"
    ])
    private static let agyOverrides: Set<String> = [
        "GOOGLE_API_KEY", "GEMINI_API_KEY", "GOOGLE_CLOUD_PROJECT", "GOOGLE_APPLICATION_CREDENTIALS",
        "CLOUDSDK_CORE_PROJECT", "CLOUDSDK_AUTH_ACCESS_TOKEN", "AGY_CONFIG_DIR", "VERTEX_API_KEY",
        "GOOGLE_GENAI_USE_VERTEXAI"
    ]

    static func usesPlan(_ agent: CodingAgent, executable: String, environment: [String: String], cwd: String, home: String) -> Bool {
        guard allows(environment, for: agent), !TurnEndText.settingsUseOtherAccount(environment: environment, cwd: cwd, home: home) else { return false }
        let arguments: [String]
        switch agent {
        case .claude: arguments = ["auth", "status", "--json"]
        case .codex: arguments = ["login", "status"]
        case .agy:
            guard hasEnabledAgyHooks(home: home) else { return false }
            arguments = ["--version"]
        default: return false
        }
        let env = agent == .agy ? environment.merging(["AGY_CLI_DISABLE_AUTO_UPDATE": "1"]) { _, flag in flag } : environment
        guard let result = BoundedProcess.run(
            executableURL: URL(fileURLWithPath: executable), arguments: arguments, currentDirectoryURL: URL(fileURLWithPath: cwd),
            environment: env, standardInput: Data(), timeout: 5, captureStandardError: true, maxStandardOutputBytes: 32 * 1024
        ), result.terminationStatus == 0 else { return false }
        return subscription(agent, output: result.standardOutput, error: result.standardError)
    }

    static func allows(_ environment: [String: String]) -> Bool {
        overrides.allSatisfy { environment[$0]?.isEmpty != false }
    }

    static func allows(_ environment: [String: String], for agent: CodingAgent) -> Bool {
        let checked = agent == .agy ? overrides.union(agyOverrides) : overrides
        return checked.allSatisfy { environment[$0]?.isEmpty != false }
    }

    static func hasEnabledAgyHooks(home: String) -> Bool {
        let url = URL(fileURLWithPath: home).appendingPathComponent(".gemini/config/hooks.json")
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entry = root["nirux"] as? [String: Any] else { return false }
        if entry["enabled"] as? Bool == false { return false }
        return (entry["SessionStart"] as? [[String: Any]])?.isEmpty == false
            && (entry["Stop"] as? [[String: Any]])?.isEmpty == false
    }

    /// Login shell startup files can add a billing override after preflight.
    static func guarded(_ command: String, for agent: CodingAgent = .codex) -> String {
        let checked = agent == .agy ? overrides.union(agyOverrides) : overrides
        let variables = checked.sorted().map { "${\($0)-}" }.joined()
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
        case .agy:
            let version = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return AgyQuota.supportsRootConversationHooks(version)
        default: return false
        }
    }

    /// What an agent may do without asking. `unknown` counts as read-only.
    enum Prior: String, Codable {
        case unknown, readOnly, workspaceEdits, auto
    }

    /// The access of the agent to replace: what Claude's hooks or Codex's
    /// last turn said, else what it was launched with.
    static func prior(of source: ForegroundProcess?, claudeMode: ClaudeLaunchMode?, codexRollout: String?) -> Prior {
        guard let source else { return .unknown }
        switch source.interactiveAgent {
        case .claude:
            switch claudeMode ?? ClaudeLaunchMode.detect(arguments: source.arguments) {
            case .acceptEdits: return .workspaceEdits
            case .auto, .bypassPermissions, .skipPermissions: return .auto
            case .plan, .dontAsk, .manual, .default: return .readOnly
            case nil: return .unknown
            }
        case .codex:
            if let access = codexRollout.flatMap(CodexTurnEnd.access(inRolloutAt:)) { return access }
            switch CodexLaunchMode.detect(arguments: source.arguments) {
            case .workspaceWrite: return .workspaceEdits
            case .fullAccess, .fullAuto, .bypass: return .auto
            case .readOnly, .default: return .readOnly
            case nil: return .unknown
            }
        case .agy:
            switch AgyLaunchMode.detect(arguments: source.arguments) {
            case .acceptEdits: return .workspaceEdits
            case .auto, .bypassPermissions: return .auto
            case .plan, .default: return .readOnly
            case nil: return .unknown
            }
        default: return .unknown
        }
    }

    /// `configured`, brought down to what `prior` allowed and to a mode that
    /// still asks: no switch gives an agent more than its predecessor had.
    /// Nil where the space skips every check.
    static func launch(_ configured: AgentLaunch, prior: Prior) -> AgentLaunch? {
        let readsOnly = prior == .readOnly || prior == .unknown
        switch configured {
        case .codex(nil, let mode, let model):
            guard mode != .bypass else { return nil }
            return .codex(resume: nil, mode: readsOnly || mode == .readOnly ? .readOnly : .workspaceWrite, model: model)
        case .claude(nil, let mode, let model):
            guard ![.bypassPermissions, .skipPermissions, .dontAsk].contains(mode) else { return nil }
            return .claude(resume: nil, mode: readsOnly || mode == .plan ? .plan : .manual, model: model)
        case .agy(nil, let mode, let model):
            guard mode == .plan || mode == .acceptEdits || mode == .auto else { return nil }
            if readsOnly || mode == .plan { return .agy(resume: nil, mode: .plan, model: model) }
            return .agy(resume: nil, mode: mode == .acceptEdits || prior == .workspaceEdits ? .acceptEdits : .auto, model: model)
        default: return nil
        }
    }
}
