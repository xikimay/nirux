import Foundation

/// "Ask the author": a question about a line, answered by a copy of the
/// agent that wrote it, as of the reply that wrote it (`claude -p --resume
/// <session> --resume-session-at <reply> --fork-session`). Only on the
/// user's gesture, once told what it sends; read-only and confined like
/// Branch Review's Explain (`BranchReview.ClaudeCLI`), never saved. See
/// "Why This Line?" in docs/design/projects.md.
enum LineAuthor {
    struct Question: Equatable, Sendable {
        let sessionID: String
        let messageID: String
        /// The file, absolute.
        let file: String
        let line: Int
        let text: String
        let question: String
    }

    /// What asking sends, said before it is sent.
    struct Cost: Equatable, Sendable {
        var contextTokens: Int?
        var model: String?
        /// `ExplainAccount.label`: "claude.ai, Max".
        var account: String
        var isBilledPerCall: Bool
    }

    enum Preparation: Equatable, Sendable {
        case ready(Cost)
        case unavailable(String)
    }

    enum Answer: Equatable, Sendable {
        case answered(String, costUSD: Double?)
        case failed(String)
        case cancelled
    }

    /// A conversation past a model's 200,000 tokens ran on its 1M context:
    /// only then `[1m]`, which a model without one refuses.
    static let longContext = 200_000
    static let timeout: TimeInterval = 6 * 60
    static let maxBudgetUSD = 3.0
    /// Where a conversation Claude deleted is put back for the fork, then
    /// removed: `<config dir>/projects/<this>/<session>.jsonl`.
    static let restoredFolderName = "-nirux-why-this-line"

    /// One question at a time: a restored transcript is one file per
    /// session, and two with the same id stop `--resume`.
    nonisolated static let queue = DispatchQueue(label: "Nirux.LineAuthor", qos: .userInitiated)

    /// The conversation's model and size at the moment, and the account
    /// claude runs on. Runs claude (`--help`, `auth status`): call it off
    /// the main thread.
    static func prepare(_ question: Question, spaceID: String, stateDirectory: URL) -> Preparation {
        guard let context = context(of: question, spaceID: spaceID, stateDirectory: stateDirectory) else {
            return .unavailable("Nirux no longer has this conversation.")
        }
        guard case .ready(let cli) = BranchReview.ClaudeCLI.locate() else {
            return .unavailable("Asking needs Claude Code 2.1.284 or later, installed where a Nirux terminal finds it.")
        }
        guard let account = cli.account(), account.isLoggedIn else {
            return .unavailable("claude isn’t logged in. Run `claude` in a terminal and log in, then ask again.")
        }
        return .ready(Cost(
            contextTokens: context.contextTokens, model: context.model, account: account.label, isBilledPerCall: account.isBilledPerCall
        ))
    }

    /// Asks, and waits for the answer: call it on `queue`.
    static func ask(
        _ question: Question, spaceID: String, stateDirectory: URL, cancellation: BoundedProcess.Cancellation,
        home: String = NSHomeDirectory(), environment: [String: String] = ProcessInfo.processInfo.environment,
        locate: () -> BranchReview.ClaudeCLI.Located = { BranchReview.ClaudeCLI.locate() }
    ) -> Answer {
        guard let context = context(of: question, spaceID: spaceID, stateDirectory: stateDirectory, isCancelled: { cancellation.isCancelled }),
              let top = WhyThisLine.repository(of: (question.file as NSString).deletingLastPathComponent)?.top
        else {
            return cancellation.isCancelled ? .cancelled : .failed("Nirux no longer has this conversation, or the file’s repository.")
        }
        guard case .ready(let cli) = locate() else { return .failed("Nirux couldn’t find claude.") }
        let projects = (ProjectMemory.configDirectory(home: home, environment: environment) as NSString).appendingPathComponent("projects")
        // Also what a run cut by a quit left.
        removeRestored(in: projects)
        defer { removeRestored(in: projects) }
        if !transcriptExists(sessionID: question.sessionID, in: projects) {
            restore(question.sessionID, into: projects, spaceID: spaceID, stateDirectory: stateDirectory)
        }
        if !transcriptExists(sessionID: question.sessionID, in: projects) {
            return .failed("Nirux couldn’t put the conversation back for claude.")
        }
        let process = BoundedProcess.execute(
            executableURL: URL(fileURLWithPath: cli.path),
            arguments: arguments(question, model: context.model, contextTokens: context.contextTokens),
            currentDirectoryURL: URL(fileURLWithPath: top),
            environment: .replaced(cli.environment(from: environment)),
            standardInput: Data(prompt(question, relativeTo: top).utf8),
            timeout: timeout, captureStandardError: true,
            maxStandardOutputBytes: 8 << 20, maxStandardErrorBytes: 64 << 10, cancellation: cancellation
        )
        guard let process else { return .failed("Nirux couldn’t start claude at \(cli.path).") }
        switch process.stop {
        case .cancelled?: return .cancelled
        case .timedOut?, .idle?: return .failed("The agent took longer than \(Int(timeout / 60)) minutes.")
        case .outputLimit?, .readFailed?: return .failed("Nirux couldn’t read claude’s answer.")
        case nil: break
        }
        return answer(output: process.standardOutput, error: process.standardError)
    }

    static func arguments(_ question: Question, model: String?, contextTokens: Int?) -> [String] {
        var arguments = [
            "-p", "--resume", question.sessionID, "--resume-session-at", question.messageID, "--fork-session",
            "--tools", "Read,Grep,Glob", "--output-format", "json", "--max-budget-usd", String(maxBudgetUSD)
        ]
        if let model {
            let isLong = (contextTokens ?? 0) > longContext && !model.hasSuffix("[1m]")
            arguments += ["--model", isLong ? model + "[1m]" : model]
        }
        return arguments + BranchReview.ClaudeCLI.confinementArguments
    }

    static func prompt(_ question: Question, relativeTo top: String) -> String {
        let file = WhyThisLine.Repository.resolved(question.file)
        let path = file.hasPrefix(top + "/") ? String(file.dropFirst(top.count + 1)) : file
        return """
        Someone reading \(path) asks about line \(question.line), which your last tool call wrote. That call went through; its result just isn't part of this copy of our conversation. You now run in \(top): the file as it is today is \(file). The line:

        \(question.text.trimmingCharacters(in: .whitespaces))

        Their question: \(question.question)

        Answer from what you knew and decided then, in a few sentences. The code may have changed since: you can read it, not change it.
        """
    }

    /// claude's `--output-format json` result.
    static func answer(output: Data, error: Data) -> Answer {
        let parsed = try? JSONSerialization.jsonObject(with: output)
        // Verbose output, on in the user's settings, is every message, the result last.
        let result = parsed as? [String: Any] ?? (parsed as? [[String: Any]])?.last { $0["type"] as? String == "result" }
        let text = (result?["result"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if result?["subtype"] as? String == "success", result?["is_error"] as? Bool != true, !text.isEmpty {
            return .answered(text, costUSD: result?["total_cost_usd"] as? Double)
        }
        if result?["subtype"] as? String == "error_max_budget_usd" {
            return .failed("The answer reached its limit of $\(Int(maxBudgetUSD)) at API prices.")
        }
        let message = text.isEmpty
            ? String(decoding: error, as: UTF8.self).split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
            : text
        if BranchReview.isUsageLimit(message) { return .failed("Your Claude plan’s usage limit is reached.") }
        return .failed(message.isEmpty ? "claude stopped without an answer." : "claude: \(message)")
    }

    private static func context(
        of question: Question, spaceID: String, stateDirectory: URL, isCancelled: () -> Bool = { false }
    ) -> MomentContext? {
        let record = HistorySearch.ledgerRecords(spaceID: spaceID, stateDirectory: stateDirectory).first { $0.sessionID == question.sessionID }
        let context = SpaceConversations.archive(spaceID: spaceID, stateDirectory: stateDirectory)?.read(
            sessionID: question.sessionID, transcriptPath: record?.transcriptPath, into: MomentContext(messageID: question.messageID),
            isCancelled: isCancelled
        )
        return context?.model != nil || context?.contextTokens != nil ? context : nil
    }

    /// Claude's own transcript of the session, in any project folder.
    private static func transcriptExists(sessionID: String, in projects: String) -> Bool {
        ((try? FileManager.default.contentsOfDirectory(atPath: projects)) ?? []).contains { folder in
            FileManager.default.fileExists(atPath: "\(projects)/\(folder)/\(sessionID).jsonl")
        }
    }

    private static func restore(_ sessionID: String, into projects: String, spaceID: String, stateDirectory: URL) {
        let folder = URL(fileURLWithPath: projects).appendingPathComponent(restoredFolderName, isDirectory: true)
        guard UUID(uuidString: sessionID) != nil,
              (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])) != nil
        else { return }
        _ = SpaceConversations.archive(spaceID: spaceID, stateDirectory: stateDirectory)?
            .restore(sessionID: sessionID, to: folder.appendingPathComponent(sessionID + ".jsonl"))
    }

    /// Only Nirux writes there, one run at a time: a copy, or the
    /// temporary file of one a quit cut.
    private static func removeRestored(in projects: String) {
        let folder = (projects as NSString).appendingPathComponent(restoredFolderName)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] where name.hasSuffix(".jsonl") || name.hasSuffix(".tmp") {
            unlink((folder as NSString).appendingPathComponent(name))
        }
        rmdir(folder)
    }
}
