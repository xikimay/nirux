import Foundation

/// Antigravity reads MCP servers separately from its per-session --settings.
enum AgySquad {
    static func check(executable: String?, home: String, environment: [String: String]) throws {
        guard let executable else { throw AgentModels.Refusal("Install agy to start an Antigravity squad member.") }
        let directory = URL(fileURLWithPath: home)
        let config = directory.appendingPathComponent(".gemini/config/mcp_config.json")
        guard let data = try? Data(contentsOf: config),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let server = NiruxMCPServer.localServer(in: root),
              let command = server["command"] as? String, command.hasPrefix("/"), AgentCLILocator.isExecutableFile(command)
        else { throw AgentModels.Refusal("Check nirux in ~/.gemini/config/mcp_config.json." + SquadTools.agySetup) }
        if server["disabled"] as? Bool == true {
            throw AgentModels.Refusal("The nirux MCP server is off. Run agy mcp enable nirux in a Nirux terminal, then retry.")
        }
        if (server["disabledTools"] as? [String])?.contains(SquadTools.say) == true {
            throw AgentModels.Refusal("Enable say for the nirux server in Antigravity’s /mcp, then retry.")
        }
        if let env = server["env"] as? [String: Any], let key = NiruxMCPServer.terminalIdentity.first(where: { env[$0] != nil }) {
            throw AgentModels.Refusal("Remove \(key) from the nirux server’s env in ~/.gemini/config/mcp_config.json. Each terminal supplies its own identity.")
        }
        guard let help = BoundedProcess.run(
            executableURL: URL(fileURLWithPath: executable), arguments: ["--help"], currentDirectoryURL: directory,
            environment: environment.merging(["AGY_CLI_DISABLE_AUTO_UPDATE": "1"]) { _, flag in flag },
            timeout: 5, captureStandardError: true, maxStandardOutputBytes: 128 << 10
        ), help.terminationStatus == 0,
            String(decoding: help.standardOutput + help.standardError, as: UTF8.self).contains("--no-server")
        else { throw AgentModels.Refusal("Update Antigravity to a version with agy --no-server so each member speaks from its own terminal.") }
    }
}
