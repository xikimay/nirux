import Foundation
import Testing
@testable import NiruxCore

/// What the phone's task list reads of a task, and what it sends back.
struct NiruxCloudDigestTests {
    static func entries(_ json: String) throws -> [NiruxCloud.Entry] {
        try JSONDecoder().decode([NiruxCloud.Entry].self, from: Data(json.utf8))
    }

    @Test func aDigestHoldsTheOpenWaits() throws {
        let journal = try Self.entries(#"""
        [{"seq":1,"type":"message","data":{"from":"agent","text":"First question?"}},
         {"seq":2,"type":"wait.opened","data":{"wait":"w1"}},
         {"seq":3,"type":"wait.closed","data":{"wait":"w1","by":4}},
         {"seq":4,"type":"steps","data":{"steps":[{"kind":"tool","tool":"Read","target":"a.swift"}],"skipped":0}},
         {"seq":5,"type":"permission.requested","data":{"requestId":"w2","tool":"Bash","summary":"swift test"}},
         {"seq":6,"type":"steps","data":{"steps":[{"kind":"tool","tool":"Edit","target":"b.swift"},{"kind":"text","text":"Done."},{"kind":"todo","what":"x"}],"skipped":3}},
         {"seq":7,"type":"message","data":{"from":"agent","text":"Ship it?"}},
         {"seq":8,"type":"wait.opened","data":{"wait":"w3"}},
         {"seq":9,"type":"permission.requested","data":{"requestId":"w4","tool":"Write","summary":"notes.md"}},
         {"seq":10,"type":"permission.answered","data":{"requestId":"w4","allow":false}},
         {"seq":11,"type":"message","data":{"from":"agent","text":"Which branch?"}},
         {"seq":12,"type":"wait.opened","data":{"wait":"w5"}},
         {"seq":13,"type":"message","data":{"from":"user","text":"main","answers":"w5"}}]
        """#)
        let digest = NiruxCloud.Digest(journal)
        #expect(digest.waits == [
            NiruxCloud.Wait(id: "w2", ask: .permission(tool: "Bash", summary: "swift test"), answered: false, opened: 5),
            NiruxCloud.Wait(id: "w3", ask: .reply(said: "Ship it?"), answered: false, opened: 8),
            NiruxCloud.Wait(id: "w4", ask: .permission(tool: "Write", summary: "notes.md"), answered: true, opened: 9),
            NiruxCloud.Wait(id: "w5", ask: .reply(said: "Which branch?"), answered: true, opened: 12)
        ])
        #expect(digest.steps.isEmpty, "a reply starts a turn without steps")
    }

    @Test func onlyAntigravitysNeedWithoutAWaitIsATerminalDialog() throws {
        let asks = #"{"seq":1,"type":"task.status","data":{"status":"needs-you"}}"#
        let dialog = NiruxCloud.Digest(try Self.entries(#"[\#(asks),{"seq":2,"type":"message","data":{"from":"agent","text":"Done."}}]"#))
        let nextDialog = NiruxCloud.Digest(try Self.entries(#"""
        [\#(asks),{"seq":2,"type":"wait.opened","data":{"wait":"w1"}},{"seq":3,"type":"wait.closed","data":{"wait":"w1"}}]
        """#))
        let turnEnd = NiruxCloud.Digest(try Self.entries(#"[\#(asks),{"seq":2,"type":"wait.opened","data":{"wait":"w1"}}]"#))
        #expect(dialog.hasTerminalDialog(agent: "agy", owner: .mac, status: .needsYou))
        #expect(nextDialog.hasTerminalDialog(agent: "agy", owner: .mac, status: .needsYou))
        #expect(!dialog.hasTerminalDialog(agent: "agy", owner: .mac, status: .idle))
        #expect(!dialog.hasTerminalDialog(agent: "agy", owner: .cloud, status: .needsYou))
        #expect(!dialog.hasTerminalDialog(agent: "claude", owner: .mac, status: .needsYou))
        #expect(!turnEnd.hasTerminalDialog(agent: "agy", owner: .mac, status: .needsYou))
    }

    /// The working row shows the turn so far, whatever entries its steps
    /// came in; the timeline shows them as runs between messages and asks.
    @Test func stepsGoInRunsBetweenMessagesAndAsks() throws {
        let journal = try Self.entries(#"""
        [{"seq":1,"type":"message","data":{"from":"user","text":"Go"}},
         {"seq":2,"type":"steps","data":{"steps":[{"kind":"tool","tool":"Read","target":"a.swift"}],"skipped":1}},
         {"seq":3,"type":"task.status","data":{"status":"working"}},
         {"seq":4,"type":"steps","data":{"steps":[{"kind":"tool","tool":"Edit","target":"b.swift"},{"kind":"todo","what":"x"}],"skipped":2}},
         {"seq":5,"type":"permission.requested","data":{"requestId":"w1","tool":"Bash","summary":"swift test"}},
         {"seq":6,"type":"permission.answered","data":{"requestId":"w1","allow":true}},
         {"seq":7,"type":"wait.closed","data":{"wait":"w1","by":6}},
         {"seq":8,"type":"steps","data":{"steps":[{"kind":"text","text":"Tested."}],"skipped":0}},
         {"seq":9,"type":"permission.requested","data":{"requestId":"w2","tool":"Bash","summary":"git push"}},
         {"seq":10,"type":"permission.answered","data":{"requestId":"w2","allow":true}},
         {"seq":11,"type":"permission.requested","data":{"requestId":"w3","tool":"Bash","summary":"git push -f"}},
         {"seq":12,"type":"permission.answered","data":{"requestId":"w3","allow":true}},
         {"seq":13,"type":"wait.closed","data":{"wait":"w3"}}]
        """#)
        #expect(NiruxCloud.Digest(journal).steps == [.tool("Read", target: "a.swift"), .tool("Edit", target: "b.swift"), .unread("todo"), .text("Tested.")])
        #expect(NiruxCloud.Moment.timeline(journal) == [
            .said(seq: 1, by: .user, text: "Go"),
            .run(seq: 2, steps: [.tool("Read", target: "a.swift"), .tool("Edit", target: "b.swift"), .unread("todo")], skipped: 3),
            .asked(seq: 5, wait: "w1", tool: "Bash", summary: "swift test", allowed: true),
            .run(seq: 8, steps: [.text("Tested.")], skipped: 0),
            .asked(seq: 9, wait: "w2", tool: "Bash", summary: "git push", allowed: nil),
            .asked(seq: 11, wait: "w3", tool: "Bash", summary: "git push -f", allowed: nil)
        ], "an answer shows once the agent got it: not while it waits, nor once the wait ended without it")
        #expect(journal[3].data == .steps([.tool("Edit", target: "b.swift"), .unread("todo")], skipped: 2))
    }

    @Test func aSessionThatCouldntGoBackSaysWhy() throws {
        let journal = try JSONDecoder().decode([NiruxCloud.Entry].self, from: Data(#"""
        [{"seq":4,"type":"owner.requested","data":{"side":"mac"}},
         {"seq":5,"type":"handover.failed","data":{"reason":"the server refused it."}},
         {"seq":6,"type":"handover.failed","data":{}}]
        """#.utf8))
        #expect(NiruxCloud.Moment.timeline(journal) == [.stayed(seq: 5, reason: "the server refused it.")])
    }

    @Test func onlyAnAllowThatPushesAsksForTheOwner() {
        let push = NiruxCloud.Wait(id: "w1", ask: .permission(tool: "Bash", summary: "git push"), answered: false)
        let test = NiruxCloud.Wait(id: "w2", ask: .permission(tool: "Bash", summary: "swift test"), answered: false)
        #expect(NiruxCloud.Command.permission(wait: "w1", allow: true).needsOwner(of: push))
        #expect(!NiruxCloud.Command.permission(wait: "w1", allow: false).needsOwner(of: push))
        #expect(!NiruxCloud.Command.permission(wait: "w2", allow: true).needsOwner(of: test))
    }

    /// The server keeps a wait's first answer under its key: sent again with
    /// that key, another answer gets the first one back.
    @Test func anEarlierAnswerIsToldApart() {
        let allow = NiruxCloud.Command.permission(wait: "w1", allow: true)
        #expect(NiruxCloud.EntryData.permissionAnswered(wait: "w1", allow: false).answer(otherThan: allow) == "Deny")
        #expect(NiruxCloud.EntryData.permissionAnswered(wait: "w1", allow: true).answer(otherThan: allow) == nil)
        let reply = NiruxCloud.Command.message("release", answers: "w2")
        #expect(NiruxCloud.EntryData.message(from: .user, text: "main", answers: "w2").answer(otherThan: reply) == "“main”")
        #expect(NiruxCloud.EntryData.message(from: .user, text: "release", answers: "w2").answer(otherThan: reply) == nil)
    }

    /// Face ID guards a push or a merge from a phone, however the command is
    /// written, or a GitHub tool that writes.
    @Test(arguments: [
        ("Bash", "git push origin main", true),
        ("Bash", "git -C ../web push --force-with-lease", true),
        ("Bash", "git -C repo \\\n  push", true),
        ("Bash", "git -c credential.helper='!f() { echo password=$T; }; f' push", true),
        ("Bash", "cd web && gh pr -R o/r merge 12 --squash", true),
        ("Bash", "gh api -X PUT repos/o/r/pulls/12/merge", true),
        ("Bash", "gh api -X PATCH repos/o/r/git/refs/heads/main -f sha=abc", true),
        ("Bash", "git merge origin/main", true),
        ("Bash", "gh api -XPUT repos/o/r/contents/app.swift", true),
        ("Bash", "gh api repos/o/r/contents/app.swift --raw-field content=abc", true),
        ("Bash", "gh repo sync o/r --force", true),
        ("Bash", "gh release create v1", true),
        ("Bash", "glab mr merge 12 --yes", true),
        ("Bash", "hg push", true),
        ("Bash", "git send-pack origin HEAD:main", true),
        ("Bash", "git town ship", true),
        ("Bash", "git town sync", true),
        ("Bash", "gt submit --stack", true),
        ("Bash", "gh api repos/o/r/pulls", false),
        ("mcp__nirux__queue_merge", "#1134", true),
        ("mcp__github__create_or_update_file", #"{"path":"README.md"}"#, true),
        ("mcp__github__get_file_contents", #"{"path":"README.md"}"#, false),
        ("Bash", "git status", false),
        ("Bash", "swift test --filter Merge", false),
        ("Edit", "Sources/Push.swift", false)
    ])
    func pushesAndMergesAskForTheOwner(tool: String, summary: String, guarded: Bool) {
        #expect(NiruxCloud.Wait.Ask.permission(tool: tool, summary: summary).pushesOrMerges == guarded)
        #expect(!NiruxCloud.Wait.Ask.reply(said: "git push?").pushesOrMerges)
    }

    /// A tool's whole input can be the summary: reading it stays linear.
    @Test(.timeLimit(.minutes(1))) func aLongSummaryReadsInLinearTime() {
        let summary = String(repeating: "git " + String(repeating: "x", count: 106) + " ", count: 4_000)
        #expect(!NiruxCloud.Wait.Ask.permission(tool: "mcp__notes__save", summary: summary).pushesOrMerges)
    }

    /// The live screen reads a task's journal as the server writes it, and
    /// says what stopped a stream that couldn't start.
    @Test func aFollowedJournalHandsEachEntryAsItComes() async throws {
        let lines = [": hello", "event: entry", #"data: {"seq":3,"type":"task.status","data":{"status":"working"}}"#, "id: 3",
                     "", "event: entry", #"data: {"seq":4,"type":"message","data":{"from":"agent","text":"Hi"}}"#, "id: 4", ""]
        let client = NiruxCloudClient(
            server: URL(string: "https://nirux.example.com")!, token: .init(clientID: "id", clientSecret: "secret"), bearer: "device",
            transport: { _ in throw URLError(.badURL) },
            follow: { request, line in
                #expect(request.url?.absoluteString == "https://nirux.example.com/tasks/task_0000000001/events?after=2")
                #expect(request.value(forHTTPHeaderField: "Accept") == "text/event-stream")
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer device")
                for text in lines { try await line(text) }
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data())
            }
        )
        var read: [NiruxCloud.Entry] = []
        try await client.follow("task_0000000001", after: 2) { read.append($0) }
        #expect(read.map(\.seq) == [3, 4])

        let refusing = NiruxCloudClient(
            server: URL(string: "https://nirux.example.com")!, token: .init(clientID: "id", clientSecret: "secret"),
            follow: { request, _ in
                (HTTPURLResponse(url: request.url!, statusCode: 409, httpVersion: nil, headerFields: nil)!, Data(#"{"error":"this device is not allowed"}"#.utf8))
            }
        )
        await #expect(throws: NiruxCloudClient.Failure.answered(status: 409, reason: "this device is not allowed")) {
            try await refusing.follow("task_0000000001", after: 0) { _ in Issue.record("a refused stream hands no entry") }
        }
    }

    /// An entry the phone can't read ends the stream instead of being
    /// skipped: reading on starts after the last entry handed.
    @Test func anEntryThatCantBeReadEndsTheStream() async throws {
        let lines = [#"data: {"seq":3,"type":"task.status","data":{"status":"working"}}"#, #"data: {"seq":4,"type""#,
                     #"data: {"seq":5,"type":"message","data":{"from":"agent","text":"Hi"}}"#]
        let client = NiruxCloudClient(
            server: URL(string: "https://nirux.example.com")!, token: .init(clientID: "id", clientSecret: "secret"),
            follow: { request, line in
                for text in lines { try await line(text) }
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data())
            }
        )
        var read: [Int] = []
        await #expect(throws: DecodingError.self) { try await client.follow("task_0000000001", after: 2) { read.append($0.seq) } }
        #expect(read == [3])
    }

    /// A turn that ends without words never borrows the turn before's.
    @Test func aWaitWithoutWordsAsksForAReplyToNothing() throws {
        let digest = NiruxCloud.Digest(try Self.entries(#"""
        [{"seq":1,"type":"message","data":{"from":"agent","text":"Done?"}},
         {"seq":2,"type":"wait.opened","data":{"wait":"w0"}},
         {"seq":3,"type":"wait.closed","data":{"wait":"w0","by":4}},
         {"seq":4,"type":"wait.opened","data":{"wait":"w1"}}]
        """#))
        #expect(digest.waits == [NiruxCloud.Wait(id: "w1", ask: .reply(said: nil), answered: false, opened: 4)])
    }

    @Test func stepsGoBackAsTheyCame() throws {
        let data = NiruxCloud.EntryData.steps([.tool("Bash", target: "swift build"), .text("Built.")], skipped: 2)
        let written = try JSONEncoder().encode(data)
        #expect(try JSONDecoder().decode(NiruxCloud.EntryData.self, from: written) == data)
    }

    @Test func aTaskSaysItsSpaceAndAgentWhenTheServerDoes() throws {
        let tasks = try JSONDecoder().decode([NiruxCloud.TaskSummary].self, from: Data(#"""
        [{"id":"task_0000000001","title":"A","owner":"cloud","wanted":"cloud","status":"working","agent":"codex",
          "space":{"id":"s1","name":"Nirux","order":2}},
         {"id":"task_0000000002","title":"B","owner":"mac","wanted":"mac"},
         {"id":"task_0000000003","title":"C","owner":"cloud","wanted":"cloud","agent":"a-newer-one"},
         {"id":"task_0000000004","title":"D","owner":"mac","wanted":"mac","space":{"id":"s2","name":"Web","order":null}}]
        """#.utf8))
        #expect(tasks[0].space == NiruxCloud.Space(id: "s1", name: "Nirux", order: 2) && tasks[0].agent == "codex")
        #expect(tasks[1].space == nil && tasks[1].agent == nil && tasks[1].status == nil)
        #expect(tasks[2].agent == "a-newer-one", "an agent this Nirux doesn't know leaves the task readable")
        #expect(tasks[3].title == "D" && tasks[3].space == nil, "a space it can't read leaves the task readable")
    }

    @Test(arguments: [
        (NiruxCloud.Command.permission(wait: "w2", allow: true), #"{"allow":true,"requestId":"w2","type":"permission.answer"}"#),
        (.message("Yes", answers: "w3"), #"{"answers":"w3","text":"Yes","type":"message"}"#),
        (.stop, #"{"type":"stop"}"#)
    ])
    func aCommandGoesToItsTaskOnce(command: NiruxCloud.Command, body: String) async throws {
        let sent = Box()
        let key = UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!
        let client = NiruxCloudClient(server: URL(string: "https://cloud.example.com")!, token: .init(clientID: "a", clientSecret: "b")) { request in
            sent.request = request
            let entry = #"{"seq":9,"type":"wait.closed","data":{"wait":"w2"}}"#
            return (Data(entry.utf8), HTTPURLResponse(url: request.url!, statusCode: 201, httpVersion: nil, headerFields: nil)!)
        }
        let entry = try await client.send(command, to: "task_0000000001", key: key)
        #expect(entry.seq == 9 && sent.request?.url?.path == "/tasks/task_0000000001/commands" && sent.request?.httpMethod == "POST")
        let json = try #require(sent.request?.httpBody.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        #expect(json["idempotencyKey"] as? String == "6f9619ff-8b86-d011-b42d-00c04fc964ff" && json["taskId"] as? String == "task_0000000001")
        let sentBody = try JSONSerialization.data(withJSONObject: try #require(json["body"]), options: .sortedKeys)
        #expect(String(decoding: sentBody, as: UTF8.self) == body)
    }
}

private final class Box: @unchecked Sendable {
    var request: URLRequest?

    /// Server-sent events end a line at LF (or CRLF) only: a summary holding
    /// U+2028, which JSON leaves raw, stays one entry.
    @Test func aStreamSplitsLinesOnLineFeedsOnly() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [EventStream.self]
        let client = NiruxCloudClient(
            server: URL(string: "https://nirux.example.com")!, token: .init(clientID: "id", clientSecret: "secret"),
            follow: NiruxCloudClient.follow(over: URLSession(configuration: configuration))
        )
        var read: [NiruxCloud.EntryData] = []
        try await client.follow("task_0000000001", after: 0) { read.append($0.data) }
        #expect(read == [
            .permissionRequested(wait: "w1", tool: "Bash", summary: "echo a\u{2028}b"),
            .message(from: .agent, text: "Hi", answers: nil)
        ])
    }
}

/// A journal's stream of two entries, the first holding U+2028, the
/// second ending its lines with CRLF.
private final class EventStream: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let client else { return }
        let first = #"{"seq":1,"type":"permission.requested","data":{"requestId":"w1","tool":"Bash","summary":"echo a"# + "\u{2028}" + #"b"}}"#
        let second = #"{"seq":2,"type":"message","data":{"from":"agent","text":"Hi"}}"#
        let body = "id: 1\nevent: entry\ndata: \(first)\n\nid: 2\r\nevent: entry\r\ndata: \(second)\r\n\r\n"
        client.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!,
                           cacheStoragePolicy: .notAllowed)
        client.urlProtocol(self, didLoad: Data(body.utf8))
        client.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
