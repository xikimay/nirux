import Foundation
import NiruxCore

/// The steps a Claude transcript records as it grows (`TranscriptLineReader`),
/// for Nirux Cloud: each tool the main thread calls, on its short target
/// (`target`), and what Claude wrote before it. What Claude writes after
/// its last call is its final message, which the journal takes at the
/// turn's end: it never becomes a step. Tool output isn't parsed; a line
/// that looks like a secret is withheld.
struct CloudStepParser: TranscriptLineParser {
    private(set) var steps: [NiruxCloud.Step] = []
    /// What Claude wrote since its last call: steps once it calls a tool.
    private var unsent: [String] = []
    private var cwd: String?
    private var home: String?

    init() {}

    init(cwd: String?, home: String?) {
        self.cwd = cwd
        self.home = home
    }

    mutating func consume(line: Data) {
        guard let object = line.withUnsafeBytes({ bytes in
            bytes.isEmpty || TranscriptSearch.isSkippablePrefix(bytes) || TranscriptSearch.isToolResult(bytes) ? nil : TranscriptSearch.object(bytes)
        }), object["isSidechain"] as? Bool != true else { return }
        switch object["type"] as? String {
        // Whoever wrote it (the user, a task notification, a hook), a turn
        // goes on from there.
        case "user":
            unsent = []
        case "assistant" where !TranscriptSearch.isAside(object):
            let body = object["message"] as? [String: Any]
            guard body?["model"] as? String != "<synthetic>" else { return }
            for part in body?["content"] as? [[String: Any]] ?? [] {
                switch part["type"] as? String {
                case "text":
                    if let text = part["text"] as? String { unsent.append(text) }
                case "tool_use":
                    guard let name = part["name"] as? String else { continue }
                    steps += unsent.compactMap { NiruxCloud.Step(text: TranscriptLastMessage.withholdingSecrets($0).text) }
                    unsent = []
                    let target = Self.target(of: name, input: part["input"] as? [String: Any] ?? [:], cwd: cwd, home: home)
                    steps += [NiruxCloud.Step(tool: name, target: target)].compactMap { $0 }
                default:
                    continue
                }
            }
        default:
            return
        }
    }

    /// What a step says a call works on: a shell command's program alone,
    /// as its arguments may carry a secret; a URL without its query or
    /// credentials; the call's summary otherwise.
    static func target(of tool: String, input: [String: Any], cwd: String?, home: String?) -> String {
        let raw: String? = switch tool {
        case _ where AgentToolInput.shellTools.contains(tool):
            (input["command"] as? String).flatMap { AgentShellCommand($0).family }
        case "WebFetch":
            (input["url"] as? String).flatMap(URLComponents.init(string:)).flatMap { url in
                var bare = url
                (bare.user, bare.password, bare.query, bare.fragment) = (nil, nil, nil, nil)
                return bare.string
            }
        default:
            AgentToolInput.summary(toolName: tool, input: input, cwd: cwd, home: home)
        }
        return raw.map { TranscriptLastMessage.withholdingSecrets($0).text } ?? ""
    }

    /// The steps read since the last call.
    mutating func takeSteps() -> [NiruxCloud.Step] {
        defer { steps = [] }
        return steps
    }
}

typealias CloudStepReader = TranscriptLineReader<CloudStepParser>
