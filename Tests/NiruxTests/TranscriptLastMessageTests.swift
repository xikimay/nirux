import XCTest
@testable import Nirux

/// The last message of a Claude Code transcript, from invented lines in its
/// format (never a real transcript).
final class TranscriptLastMessageTests: XCTestCase {
    private func line(_ object: [String: Any]) throws -> String {
        try XCTUnwrap(String(data: JSONSerialization.data(withJSONObject: object), encoding: .utf8))
    }

    private func assistant(_ id: String, _ parts: [[String: Any]], at time: String = "2026-11-17T10:00:00.000Z") -> [String: Any] {
        ["type": "assistant", "timestamp": time, "message": ["id": id, "role": "assistant", "content": parts]]
    }

    private func text(_ text: String) -> [String: Any] { ["type": "text", "text": text] }

    private let toolCall: [String: Any] = ["type": "tool_use", "id": "t1", "name": "Bash", "input": ["command": "ls"]]

    private func reading(_ lines: [[String: Any]]) throws -> TranscriptLastMessage.Reading? {
        TranscriptLastMessage.last(in: Data(try lines.map(line).joined(separator: "\n").utf8))
    }

    private func message(_ reading: TranscriptLastMessage.Reading?) -> TranscriptSearch.Message? {
        if case .message(let message)? = reading { return message }
        return nil
    }

    /// Every text line of the last message, a tool call between them and a
    /// later tool call aside; a subagent's words and an API error aren't
    /// the agent's.
    func testTheLastMessageIsEveryTextOfItsLines() throws {
        var sidechain = assistant("s1", [text("A subagent's words.")])
        sidechain["isSidechain"] = true
        var failure = assistant("e1", [text("API Error: overloaded")])
        failure["isApiErrorMessage"] = true
        // Claude Code's own placeholder, after a prompt queued meanwhile.
        let placeholder: [String: Any] = [
            "type": "assistant", "message": ["id": "p1", "model": "<synthetic>", "role": "assistant", "content": [text("No response requested.")]]
        ]
        let lines = [
            assistant("m1", [text("An earlier answer.")]),
            ["type": "user", "message": ["role": "user", "content": "Go on."]],
            assistant("m2", [text("Part one.")]),
            assistant("m2", [toolCall]),
            assistant("m2", [text("Part two.")], at: "2026-11-17T10:06:00.000Z"),
            sidechain,
            ["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "t1", "content": "ok"]]]],
            failure,
            assistant("m3", [toolCall]),
            placeholder
        ]
        let message = try XCTUnwrap(message(try reading(lines)))
        XCTAssertEqual(message.text, "Part one.\n\nPart two.")
        XCTAssertEqual(message.timestamp, ISO8601DateFormatter().date(from: "2026-11-17T10:06:00Z"))
    }

    /// Only the end of the file is read, its first line cut short.
    func testOnlyTheEndIsRead() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("nirux-transcript-\(UUID().uuidString).jsonl").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        let early = try line(assistant("m1", [text(String(repeating: "x", count: 10_000))]))
        let last = try line(assistant("m2", [text("The end.")]))
        try (early + "\n" + last + "\n").write(toFile: path, atomically: true, encoding: .utf8)
        XCTAssertEqual(message(TranscriptLastMessage.read(path: path, tailBytes: 2_000))?.text, "The end.")
        XCTAssertEqual(message(TranscriptLastMessage.read(path: path, tailBytes: last.utf8.count + 1))?.text, "The end.", "a window starting a line keeps it")
        XCTAssertEqual(TranscriptLastMessage.read(path: path, tailBytes: 20), .noText, "a window inside the last line holds no message")
    }

    /// Never an answer to an earlier prompt as the latest: a turn that only
    /// ran tools since its prompt gives that prompt; a window of tool output
    /// says so; a conversation with neither gives nothing.
    func testTheNewestPromptBoundsTheMessage() throws {
        let toolOutput: [String: Any] = ["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "t1", "content": "ok"]]]]
        let prompt: [String: Any] = ["type": "user", "timestamp": "2026-11-17T11:00:00.000Z", "message": ["role": "user", "content": "Check the tests.\nThen push."]]
        let ranTools = try reading([assistant("m1", [text("An earlier answer.")]), prompt, assistant("m2", [toolCall]), toolOutput])
        guard case .unanswered(let asked)? = ranTools else { return XCTFail("\(String(describing: ranTools))") }
        XCTAssertEqual(asked.text, "Check the tests.\nThen push.")
        XCTAssertEqual(asked.timestamp, ISO8601DateFormatter().date(from: "2026-11-17T11:00:00Z"))
        XCTAssertEqual(message(try reading([prompt, assistant("m2", [text("Done.")]), assistant("m2", [toolCall])]))?.text, "Done.")
        let filler = try line(toolOutput)
        XCTAssertEqual(TranscriptLastMessage.last(in: Data((filler + "\n" + filler).utf8), startsMidLine: true), .noText)
        XCTAssertNil(try reading([assistant("m1", [toolCall]), toolOutput]), "a conversation not started")
    }

    /// A line holding a secret is withheld, a private key's block whole.
    func testSecretsAreWithheldByTheLine() {
        let text = ["Done.", "API_TOKEN=abcd1234efgh5678", "-----BEGIN RSA PRIVATE KEY-----", "MIIEowIBAAKCAQEA", "-----END RSA PRIVATE KEY-----", "Bye."]
            .joined(separator: "\n")
        let (shown, withheld) = TranscriptLastMessage.withholdingSecrets(text)
        XCTAssertEqual(withheld, 4)
        XCTAssertEqual(shown.components(separatedBy: "\n").first, "Done.")
        XCTAssertEqual(shown.components(separatedBy: "\n").last, "Bye.")
        XCTAssertFalse(shown.contains("MIIE") || shown.contains("abcd1234"), shown)
        XCTAssertEqual(TranscriptLastMessage.withholdingSecrets("Plain.").withheld, 0)
    }

    /// A named value is withheld in any case when it holds 8 characters or
    /// more without a space, a letter and a digit among them.
    func testAnAssignmentIsWithheldWhenItsValueIsNoProse() {
        for secret in [
            "api_token=abcd1234efgh5678", #""api_key": "abcd1234efgh5678","#, "password: hunter2hunter2", "apiKey = 'abcd1234'",
            "x-api-key: abcd1234efgh", "API key: abcd1234efgh", "**Token:** `abcd1234efgh`", #"{\"secret-key\": \"abcd1234efgh\"}"#,
            "secretAccessKey: 'abcd1234efgh'", "token := abcd1234", "password: Pa$$w0rd", "API_TOKEN=abcdefgh",
            "API_TOKEN      = abcd1234efgh5678", "api_token      = abcd1234efgh5678", "API_TOKEN:\t\t\t\tabcdefgh", "api_key =      'abcd1234'",
            "TOKEN" + String(repeating: " ", count: 40) + "= abcdefgh", "token" + String(repeating: " ", count: 40) + "= abcd1234"
        ] {
            XCTAssertEqual(
                TranscriptLastMessage.withholdingSecrets("Use this:\n\(secret)\nThen go on.").text,
                "Use this:\n[withheld: it looks like a secret]\nThen go on.", secret
            )
            XCTAssertEqual(TaskResumeHandover.withholdingSecrets("Fix it.\n\(secret)"), "Fix it.\n[withheld: it looks like a secret]", secret)
            XCTAssertEqual(DailyPass.quote(secret), DailyPass.quote("[withheld: it looks like a secret]"), secret)
        }
        for prose in [
            "Token: refreshed daily", "Token          : refreshed daily", "the key is in the README",
            "password: correcthorse", "token: 1,234,567", "token: abc123",
            "Secret: see step 2", "api_token=$API_TOKEN_2", "tokens: 400-970k", "tokenizer: cl100k_base",
            "Fix the refresh token:\nOAuth2Session.swift keeps it."
        ] {
            XCTAssertEqual(TranscriptLastMessage.withholdingSecrets(prose).withheld, 0, prose)
            XCTAssertEqual(TaskResumeHandover.withholdingSecrets(prose), prose)
        }
        XCTAssertEqual(
            TaskResumeHandover.withholdingSecrets("Fix the refresh token:\nOAuth2Session.swift\napi_token=abcd1234"),
            "Fix the refresh token:\nOAuth2Session.swift\n[withheld: it looks like a secret]", "the request stays"
        )
        for gap in ["\n    ", "\n\n  ", " \n  "] {
            let block = "Fix the CI file:\nAPI_TOKEN:" + gap + "required: true\n"
            XCTAssertEqual(
                TaskResumeHandover.withholdingSecrets(block + "api_token=abcd1234"), block + "[withheld: it looks like a secret]",
                "with a block under a name"
            )
        }
        XCTAssertEqual(
            TaskResumeHandover.withholdingSecrets("API_TOKEN:\nabcdefgh\napi_token=abcd1234"), "[withheld: it looks like a secret]",
            "a value right under its name"
        )
        // A pattern ICU gives up on counts as a match: none on a long run.
        for run in ["token_", "a1", "api_token=", "Password: ", "TOKEN" + String(repeating: " ", count: 41)] {
            XCTAssertFalse(HistorySearch.holdsOrAssignsSecret(String(repeating: run, count: 40_000)), run)
        }
    }

    /// The interrupt is read only from what was written after the Esc, once
    /// the message Claude may go on with had time to follow it.
    func testTheInterruptIsReadPastTheEsc() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("nirux-interrupt-\(UUID().uuidString).jsonl").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        let sentAt = Date()
        let stoppedAt = Date(timeInterval: 1, since: sentAt)
        let stamp = stoppedAt.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        let marker = #"{"type":"user","timestamp":"\#(stamp)","message":{"role":"user","content":"[Request interrupted by user]"}}"#
        func shown(after offset: UInt64, readAfter delay: TimeInterval = 1) -> TranscriptLastMessage.Interrupt? {
            TranscriptLastMessage.interrupt(path: path, since: sentAt, after: offset, now: stoppedAt.addingTimeInterval(delay))
        }
        // Stamped after the Esc, yet written before it: not this Esc's.
        try (marker + "\n").write(toFile: path, atomically: true, encoding: .utf8)
        let offset = TranscriptLastMessage.size(of: path)
        XCTAssertNil(shown(after: offset))
        XCTAssertEqual(shown(after: 0), .stopped)
        func write(_ line: String) throws {
            let handle = try XCTUnwrap(FileHandle(forWritingAtPath: path))
            defer { try? handle.close() }
            handle.seekToEndOfFile()
            handle.write(Data((line + "\n").utf8))
        }
        try write(marker)
        XCTAssertEqual(shown(after: offset), .stopped)
        XCTAssertNil(shown(after: offset, readAfter: 0.05))
        try write(#"{"type":"user","timestamp":"\#(stamp)","promptSource":"queued","message":{"role":"user","content":"Go on"}}"#)
        XCTAssertEqual(shown(after: offset, readAfter: 0.05), .resumed)
    }
}
