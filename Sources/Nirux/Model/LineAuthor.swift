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

        var firstRequestUSD: ClosedRange<Double>? { LineAuthor.firstRequestUSD(contextTokens: contextTokens, model: model) }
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
        if let refusal = refusal(contextTokens: context.contextTokens, model: context.model, isBilledPerCall: account.isBilledPerCall) {
            return .unavailable(refusal)
        }
        return .ready(Cost(
            contextTokens: context.contextTokens, model: context.model, account: account.label, isBilledPerCall: account.isBilledPerCall
        ))
    }

    /// What the first request alone costs at API prices: the whole
    /// conversation written to the cache, for 5 minutes or for an hour.
    /// `--max-budget-usd` is checked between requests: it can't stop that one.
    static func firstRequestUSD(contextTokens: Int?, model: String?) -> ClosedRange<Double>? {
        guard let contextTokens, let model else { return nil }
        func usd(hourCacheWrite: Int) -> Double {
            TokenCounts(cacheWrite: contextTokens, hourCacheWrite: hourCacheWrite).weighted(model: model) * TokenCounts.usdPerWeightedToken
        }
        return usd(hourCacheWrite: 0)...usd(hourCacheWrite: contextTokens)
    }

    /// Why an account billed per call isn't asked: a first request that may
    /// pass the budget alone, or one Nirux can't price.
    static func refusal(contextTokens: Int?, model: String?, isBilledPerCall: Bool) -> String? {
        guard isBilledPerCall else { return nil }
        guard let usd = firstRequestUSD(contextTokens: contextTokens, model: model) else {
            return "This account is billed per call, and Nirux can’t tell what this conversation would cost."
        }
        guard usd.upperBound > maxBudgetUSD else { return nil }
        return "This account is billed per call: the first request alone, the whole conversation, would cost up to "
            + String(format: "$%.2f", usd.upperBound) + " at API prices, past the $\(Int(maxBudgetUSD)) an answer may spend."
    }

    /// Asks, and waits for the answer: call it through `ExplainQueue`, one
    /// claude run at a time in the app, stopped at quit. `isBilledPerCall`
    /// is what the card said: a run on another account stops at its first
    /// event.
    static func ask(
        _ question: Question, isBilledPerCall: Bool, spaceID: String, stateDirectory: URL, cancellation: BoundedProcess.Cancellation,
        home: String = NSHomeDirectory(), environment: [String: String] = ProcessInfo.processInfo.environment,
        locate: () -> BranchReview.ClaudeCLI.Located = { BranchReview.ClaudeCLI.locate() }
    ) -> Answer {
        guard let context = context(of: question, spaceID: spaceID, stateDirectory: stateDirectory, isCancelled: { cancellation.isCancelled }),
              let top = WhyThisLine.repository(of: (question.file as NSString).deletingLastPathComponent)?.top
        else {
            return cancellation.isCancelled ? .cancelled : .failed("Nirux no longer has this conversation, or the file’s repository.")
        }
        if let refusal = refusal(contextTokens: context.contextTokens, model: context.model, isBilledPerCall: isBilledPerCall) {
            return .failed(refusal)
        }
        guard case .ready(let cli) = locate() else { return .failed("Nirux couldn’t find claude.") }
        let folder = restoredFolder(home: home, environment: environment)
        guard isOwnFolder(folder) != false else {
            return .failed("Nirux can’t ask: \(folder) isn’t a folder of yours, and Nirux leaves it alone.")
        }
        // Also what a run cut by a quit left.
        removeRestored(folder)
        defer { removeRestored(folder) }
        let projects = (folder as NSString).deletingLastPathComponent
        if !transcriptExists(sessionID: question.sessionID, in: projects) {
            restore(question.sessionID, into: folder, spaceID: spaceID, stateDirectory: stateDirectory)
        }
        if !transcriptExists(sessionID: question.sessionID, in: projects) {
            return .failed("Nirux couldn’t put the conversation back for claude.")
        }
        return run(question, context: context, in: top, cli: cli, requiresSubscription: !isBilledPerCall,
                   environment: environment, cancellation: cancellation)
    }

    /// Its first event is checked as Explain's is (`ExplainStream`): another
    /// account than the card said, other tools or an MCP server stop it
    /// before its first request. So does a stream silent as long as
    /// Explain's.
    private static func run(
        _ question: Question, context: MomentContext, in top: String, cli: BranchReview.ClaudeCLI, requiresSubscription: Bool,
        environment: [String: String], cancellation: BoundedProcess.Cancellation
    ) -> Answer {
        let stopped = BoundedProcess.Cancellation(parent: cancellation)
        let stream = ExplainStream(progress: nil, requiresSubscription: requiresSubscription, refuse: stopped.cancel)
        let idleTimeout = BranchReview.ExplainSettings().idleTimeout
        let process = BoundedProcess.execute(
            executableURL: URL(fileURLWithPath: cli.path),
            arguments: arguments(question, model: context.model, contextTokens: context.contextTokens),
            currentDirectoryURL: URL(fileURLWithPath: top),
            environment: .replaced(cli.environment(from: environment)),
            standardInput: Data(prompt(question, relativeTo: top).utf8),
            timeout: timeout, idleTimeout: idleTimeout, captureStandardError: true,
            maxStandardOutputBytes: 64 << 20, maxStandardErrorBytes: 64 << 10, cancellation: stopped,
            onStandardOutput: { stream.append($0) }, keepsStandardOutput: false
        )
        stream.finish()
        guard let process else { return .failed("Nirux couldn’t start claude at \(cli.path).") }
        if let refusal = stream.refusal { return .failed("Nirux stopped claude: \(refusal)") }
        switch process.stop {
        case .cancelled?: return .cancelled
        case .timedOut?: return .failed(stream.usageLimit != nil ? usageLimitMessage : "The agent took longer than \(Int(timeout / 60)) minutes.")
        case .idle?: return .failed(stream.usageLimit != nil ? usageLimitMessage : "claude stayed silent \(Int(idleTimeout / 60)) minutes.")
        case .outputLimit?, .readFailed?: return .failed("Nirux couldn’t read claude’s answer.")
        case nil: break
        }
        return answer(result: stream.result, usageLimited: stream.usageLimit != nil, error: process.standardError)
    }

    /// Partial messages keep the stream busy while the model thinks, for
    /// the silence timeout.
    static func arguments(_ question: Question, model: String?, contextTokens: Int?) -> [String] {
        var arguments = [
            "-p", "--resume", question.sessionID, "--resume-session-at", question.messageID, "--fork-session",
            "--tools", "Read,Grep,Glob", "--output-format", "stream-json", "--verbose", "--include-partial-messages",
            "--max-budget-usd", String(maxBudgetUSD)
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

    static let usageLimitMessage = "Your Claude plan’s usage limit is reached."

    /// The run's result event, as `ExplainStream` read it. A successful
    /// answer wins over a rate limit event: with extra usage on, the run
    /// goes on, billed.
    static func answer(result: [String: JSONValue]?, usageLimited: Bool, error: Data) -> Answer {
        let text = result?["result"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if result?["subtype"]?.stringValue == "success", result?["is_error"] != .bool(true), !text.isEmpty {
            return .answered(text, costUSD: result?["total_cost_usd"]?.doubleValue)
        }
        if result?["subtype"]?.stringValue == "error_max_budget_usd" {
            return .failed("The answer passed its limit of $\(Int(maxBudgetUSD)) at API prices, and stopped.")
        }
        let errors = result?["errors"]?.arrayValue?.compactMap(\.stringValue).joined(separator: " ") ?? ""
        let message = [text, errors].first { !$0.isEmpty }
            ?? String(decoding: error, as: UTF8.self).split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
        if usageLimited || BranchReview.isUsageLimit(message) { return .failed(usageLimitMessage) }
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

    private static func restore(_ sessionID: String, into folder: String, spaceID: String, stateDirectory: URL) {
        guard UUID(uuidString: sessionID) != nil else { return }
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard isOwnFolder(folder) == true else { return }
        _ = SpaceConversations.archive(spaceID: spaceID, stateDirectory: stateDirectory)?
            .restore(sessionID: sessionID, to: URL(fileURLWithPath: folder).appendingPathComponent(sessionID + ".jsonl"))
    }

    static func restoredFolder(home: String = NSHomeDirectory(), environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        let projects = (ProjectMemory.configDirectory(home: home, environment: environment) as NSString).appendingPathComponent("projects")
        return (projects as NSString).appendingPathComponent(restoredFolderName)
    }

    /// Whether a real directory of this account's is at `path`: nil when
    /// nothing is, false for anything else. A link there could lead to a
    /// real project's transcripts: Nirux neither sweeps nor writes it.
    static func isOwnFolder(_ path: String) -> Bool? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return errno == ENOENT ? nil : false }
        return info.st_mode & S_IFMT == S_IFDIR && info.st_uid == getuid()
    }

    /// Only Nirux writes there, one run at a time: a copy, or the
    /// temporary file of one a quit or a crash cut. Also at launch.
    static func removeRestored(_ folder: String = restoredFolder()) {
        guard isOwnFolder(folder) == true else { return }
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] where name.hasSuffix(".jsonl") || name.hasSuffix(".tmp") {
            unlink((folder as NSString).appendingPathComponent(name))
        }
        rmdir(folder)
    }
}
